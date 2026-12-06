/*
 * TiebaPura - HarmonyOS 原生 ArkTS 实现的第三方百度贴吧客户端
 * Copyright (C) 2026 a307608689-afk
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { CacheManager } from '../cache/CacheManager';
import { CACHE_KEY } from '../common/Constants';
import { FavCategory, CategoryMapping, PinRecord } from '../model/DataModel';
import { FavoriteStore } from './FavoriteStore';
import { LocalMemeItem, LocalMemeStore } from './LocalMemeStore';
import { WebDavClient, DavError } from './WebDavClient';

const TAG: string = 'FavSync';

/** 同步文件 schema 版本（≠1 整体拒绝，与备份导入同口径） */
const SYNC_VERSION: number = 1;
/** 连续失败 N 次进入冷却 */
const MAX_FAIL_STREAK: number = 3;
/** 冷却时长：30 分钟（方案 §4.4），期间自动触发跳过、手动强制放行 */
const COOLDOWN_MS: number = 30 * 60 * 1000;
/** 本地表情上限（与 LocalMemeStore 内部 MAX_COUNT 同值） */
const MEME_MAX: number = 100;
/** 黄豆收藏上限（REPLY_EMOJI_FAVS 约定） */
const EMOJI_FAVS_MAX: number = 50;

/** 同步配置（FavSyncManager 构建；accountId 实时取自 AuthManager；server 空 → WebDavClient 收敛回缺省坚果云） */
export interface FavSyncConfig {
  server: string;
  account: string;
  password: string;
  dir: string;
  accountId: string;
  deviceId: string;
}

/** 上次同步结果（持久化 SYNC_LAST_STATE；msg 为机器码供 UI 映射文案） */
export interface SyncState {
  ok: boolean;
  at: number;
  msg: string;
}

/** 收藏分类同步文件载荷（schema v1，方案 §4.3） */
interface FavSyncPayload {
  app: string;
  kind: string;
  version: number;
  accountId: string;
  deviceId: string;
  updatedAt: number;
  categories: FavCategory[];
  mappings: CategoryMapping[];
  pinFolders: PinRecord[];
  pinThreads: PinRecord[];
  sortMode: number;
  sortTs: number;
  threadOrders: Record<string, string[]>;
  orderTs: Record<string, number>;
}

/** 本地表情同步文件载荷（schema v1） */
interface MemeSyncPayload {
  app: string;
  kind: string;
  version: number;
  updatedAt: number;
  localMemes: LocalMemeItem[];
  emojiFavs: string;
}

/** 本地收藏分类数据快照（读 + 合并 + 写回的最小集合） */
interface FavLocalData {
  categories: FavCategory[];
  mappings: CategoryMapping[];
  pinFolders: PinRecord[];
  pinThreads: PinRecord[];
  sortMode: number;
  sortTs: number;
  threadOrders: Record<string, string[]>;
  orderTs: Record<string, number>;
}

/**
 * 收藏分类 + 本地表情 坚果云同步引擎（方案 docs/收藏分类坚果云同步方案.md §4.4）。
 *
 * 语义定稿（已拍板 D1~D13）：
 * - 双向合并（条目级 LWW），**删除不跨设备传播**（合并 = 本地 ∪ 远端）；
 * - 分类合并：按 id 对齐、同名（name.trim 相等）合并且 **id 取本地已存在者**（禁止重生成）；
 * - 表情合并：**本地顺序优先**（LocalMemeStore.mergeForSync），远端新增只追加尾部；
 * - Mutex 单飞：一轮未结束不重入；连续失败 3 次冷却 30min（手动强制跳过冷却）；
 * - 404 = 远端无数据 → 本地全量上传；远端 JSON 损坏 / version≠1 → 本轮整体拒绝；
 * - 写回走 CacheManager 直写 + suspendSyncWatch（断「写回 → 自触发」空转链），
 *   收藏页刷新沿用 favCatChanged tick 广播惯例。
 */
export class FavSyncStore {
  private static instance: FavSyncStore | null = null;

  static getInstance(): FavSyncStore {
    if (FavSyncStore.instance === null) {
      FavSyncStore.instance = new FavSyncStore();
    }
    return FavSyncStore.instance;
  }

  /** Mutex 单飞标记 */
  private running: boolean = false;
  /** 连续失败计数（进入冷却后清零，冷却期过后重新累计） */
  private failStreak: number = 0;
  /** 冷却截止时刻（0 = 无冷却） */
  private cooldownUntil: number = 0;

  /** 是否处于失败冷却期（自动触发跳过；手动强制不受限） */
  isCoolingDown(): boolean {
    return Date.now() < this.cooldownUntil;
  }

  /** 读取上次同步结果（无记录返回 null） */
  async loadLastState(): Promise<SyncState | null> {
    const raw = await CacheManager.getInstance().get(CACHE_KEY.SYNC_LAST_STATE);
    if (!raw) {
      return null;
    }
    try {
      return JSON.parse(raw) as SyncState;
    } catch (e) {
      return null;
    }
  }

  /**
   * 执行一轮同步（分类对象 + 表情对象，结果汇总为一个状态）。
   * force=true（手动）：跳过失败冷却；自动触发受冷却约束。
   * 门禁（已配置 / 仅 WiFi）由 FavSyncManager 判定后才进这里。
   */
  async syncOnce(force: boolean, cfg: FavSyncConfig): Promise<SyncState> {
    if (this.running) {
      // Mutex 单飞：进行中直接回上次状态，不重入（方案 §4.4）
      const last = await this.loadLastState();
      return { ok: true, at: last?.at ?? 0, msg: 'sync-running' };
    }
    if (!force && this.isCoolingDown()) {
      const last = await this.loadLastState();
      return { ok: false, at: last?.at ?? 0, msg: 'cooldown' };
    }
    this.running = true;
    const errs: string[] = [];
    try {
      const auth: string = WebDavClient.basicAuth(cfg.account, cfg.password);
      // 分类对象：按账号隔离（未登录跳过——账号态由调用方 UI 保证，这里只兜底）
      if (cfg.accountId.length > 0) {
        try {
          await this.syncFavorites(cfg, auth);
        } catch (e) {
          errs.push(`收藏分类：${FavSyncStore.errMsg(e)}`);
        }
      }
      // 表情对象：全局档（与账号无关，未登录也可同步）
      try {
        await this.syncMemes(cfg, auth);
      } catch (e) {
        errs.push(`本地表情：${FavSyncStore.errMsg(e)}`);
      }
      const ok: boolean = errs.length === 0;
      if (ok) {
        this.failStreak = 0;
        this.cooldownUntil = 0;
      } else {
        this.failStreak++;
        if (this.failStreak >= MAX_FAIL_STREAK) {
          this.cooldownUntil = Date.now() + COOLDOWN_MS;
          this.failStreak = 0;
          hilog.warn(0x0000, TAG, 'enter cooldown %{public}dms after %{public}d fails', COOLDOWN_MS, MAX_FAIL_STREAK);
        }
      }
      const state: SyncState = { ok, at: Date.now(), msg: ok ? '已同步' : errs.join('；') };
      await CacheManager.getInstance().put(CACHE_KEY.SYNC_LAST_STATE, JSON.stringify(state));
      // UI 刷新广播（设置页「立即同步」行副标题 / 测试连接状态读 SYNC_LAST_STATE）
      AppStorage.setOrCreate<number>('favSyncTick', (AppStorage.get<number>('favSyncTick') ?? 0) + 1);
      hilog.info(0x0000, TAG, 'syncOnce done ok=%{public}s msg=%{public}s', ok ? '1' : '0', state.msg);
      return state;
    } finally {
      this.running = false;
    }
  }

  // ===== 收藏分类对象（按账号文件 favorites/{accountId}.json）=====

  private async syncFavorites(cfg: FavSyncConfig, auth: string): Promise<void> {
    const store: FavoriteStore = FavoriteStore.getInstance();
    const local: FavLocalData = {
      categories: await store.loadCategories(cfg.accountId),
      mappings: await store.loadMappings(cfg.accountId),
      pinFolders: await store.loadPinnedFolders(cfg.accountId),
      pinThreads: await store.loadPinnedThreads(cfg.accountId),
      sortMode: await store.loadSortMode(cfg.accountId),
      sortTs: await store.loadSyncSortTs(cfg.accountId),
      threadOrders: await store.loadThreadOrders(cfg.accountId),
      orderTs: await store.loadSyncOrderTs(cfg.accountId),
    };
    const url: string = WebDavClient.fileUrl(cfg.server, cfg.dir, ['favorites', `${cfg.accountId}.json`]);
    const cm: CacheManager = CacheManager.getInstance();
    // 拉取远端（304 增量）：带 If-None-Match，远端未变（304）改用本地缓存载荷，省整个文件下载。
    // 404 = 远端无数据 → 全量推送；其它错误上抛（本轮失败）。
    const cachedEtag: string = (await cm.get(CACHE_KEY.SYNC_ETAG_FAV)) ?? '';
    let remote: FavSyncPayload | null = null;
    try {
      const etagOut: string[] = [];
      const resp: string | null = await WebDavClient.get(url, auth,
        cachedEtag.length > 0 ? cachedEtag : undefined, etagOut);
      if (resp === null) {
        // 304：远端未变 → 本地缓存即远端；缓存丢失（异常场景）→ 去掉条件头全量重拉
        const cachedText: string = (await cm.get(CACHE_KEY.SYNC_CACHE_FAV)) ?? '';
        if (cachedText.length === 0) {
          // 无条件头重拉不会 304，类型上收窄（?? '' 仅兜签名）
          remote = FavSyncStore.parseFavPayload((await WebDavClient.get(url, auth)) ?? '');
        } else {
          remote = FavSyncStore.parseFavPayload(cachedText);
        }
      } else {
        remote = FavSyncStore.parseFavPayload(resp);
        // 200：刷新缓存（载荷 + 服务器新 ETag）
        await cm.put(CACHE_KEY.SYNC_CACHE_FAV, resp);
        await cm.put(CACHE_KEY.SYNC_ETAG_FAV, etagOut.length > 0 ? etagOut[0] : '');
      }
    } catch (e) {
      if (e instanceof DavError && e.kind === 'notfound') {
        remote = null;
      } else {
        throw e as Error; // arkts-limited-throw：显式 Error 类型
      }
    }
    const merged: FavLocalData = FavSyncStore.mergeFavorites(local, remote);
    await this.writeBackFavorites(cfg.accountId, merged);
    const payload: FavSyncPayload = {
      app: 'TiebaPura',
      kind: 'favorite_sync',
      version: SYNC_VERSION,
      accountId: cfg.accountId,
      deviceId: cfg.deviceId,
      updatedAt: Date.now(),
      categories: merged.categories,
      mappings: merged.mappings,
      pinFolders: merged.pinFolders,
      pinThreads: merged.pinThreads,
      sortMode: merged.sortMode,
      sortTs: merged.sortTs,
      threadOrders: merged.threadOrders,
      orderTs: merged.orderTs,
    };
    // 无变化跳过 PUT：合并结果与远端稳定内容一致（updatedAt/deviceId 易变字段剔除）→ 零上传
    if (remote !== null && FavSyncStore.stableFavJson(remote) === FavSyncStore.stableFavJson(payload)) {
      hilog.info(0x0000, TAG, 'favorites unchanged, skip PUT');
      return;
    }
    await this.putWithMkdir(url, JSON.stringify(payload), auth, [cfg.dir, `${cfg.dir}favorites`], cfg.server);
    // PUT 后缓存 = 推送内容；ETag 未知（实测坚果云 PUT 响应无 ETag）→ 清空，下轮 GET 全量刷新
    CacheManager.suspendSyncWatch();
    try {
      await cm.put(CACHE_KEY.SYNC_CACHE_FAV, JSON.stringify(payload));
      await cm.put(CACHE_KEY.SYNC_ETAG_FAV, '');
    } finally {
      CacheManager.resumeSyncWatch();
    }
  }

  /**
   * 分类对象合并（LWW，D3）：
   * - categories 按 id 对齐；同名（trim 相等）异 id 合并且 **id 取本地**（远端 mapping 重映射）；
   *   新分类追加（远端 id 直接采用）；字段（name/icon/cover/sortOrder）取 u 新者；
   * - mappings 按 (tid, categoryId) 复合键，u 新者胜；指向「合并后不存在分类」的映射丢弃；
   * - pins 按 id 对齐，pinnedAt 新者胜；
   * - sortMode / threadOrders：伴随时间戳新者胜（threadOrders 逐键）；
   * - 删除不传播：合并 = 本地 ∪ 远端（D1 固有语义）。
   */
  private static mergeFavorites(local: FavLocalData, remote: FavSyncPayload | null): FavLocalData {
    if (remote === null) {
      return local;
    }
    const now: number = Date.now();
    // ===== categories =====
    const merged: FavCategory[] = local.categories.map((c: FavCategory): FavCategory => ({
      id: c.id,
      name: c.name,
      icon: c.icon,
      sortOrder: c.sortOrder,
      createdAt: c.createdAt,
      cover: c.cover,
      u: c.u ?? c.createdAt,
    }));
    const byId: Map<string, FavCategory> = new Map<string, FavCategory>();
    const byName: Map<string, FavCategory> = new Map<string, FavCategory>();
    for (const c of merged) {
      byId.set(c.id, c);
      byName.set(c.name.trim(), c);
    }
    const remap: Map<string, string> = new Map<string, string>();
    let maxSort: number = 0;
    for (const c of merged) {
      if (c.sortOrder > maxSort) {
        maxSort = c.sortOrder;
      }
    }
    const remoteCats: FavCategory[] = Array.isArray(remote.categories) ? remote.categories : [];
    for (const rc of remoteCats) {
      if (!rc || typeof rc.id !== 'string' || rc.id.length === 0
        || typeof rc.name !== 'string' || rc.name.trim().length === 0) {
        continue; // 无效条目跳过（与备份导入容错同口径）
      }
      const ru: number = rc.u ?? rc.createdAt ?? 0;
      const exist: FavCategory | undefined = byId.get(rc.id);
      if (exist !== undefined) {
        // 同 id：字段取 u 新者（含改名/封面/图标/排序）
        if (ru > (exist.u ?? exist.createdAt)) {
          exist.name = rc.name;
          exist.icon = rc.icon ?? exist.icon;
          exist.cover = rc.cover ?? exist.cover;
          exist.sortOrder = rc.sortOrder ?? exist.sortOrder;
          exist.u = ru;
        }
        continue;
      }
      const sameName: FavCategory | undefined = byName.get(rc.name.trim());
      if (sameName !== undefined) {
        // 同名异 id：合并到本地分类（id 稳定），远端映射重定向到本地 id（D3 关键）
        remap.set(rc.id, sameName.id);
        if (ru > (sameName.u ?? sameName.createdAt)) {
          sameName.icon = rc.icon ?? sameName.icon;
          sameName.cover = rc.cover ?? sameName.cover;
          sameName.sortOrder = rc.sortOrder ?? sameName.sortOrder;
          sameName.u = ru;
        }
        continue;
      }
      // 新分类：远端 id 直接采用（首次到达，无冲突面）
      maxSort += 1;
      const nc: FavCategory = {
        id: rc.id,
        name: rc.name.trim(),
        icon: rc.icon ?? '📁',
        sortOrder: maxSort,
        createdAt: rc.createdAt ?? now,
        cover: rc.cover ?? '',
        u: Math.max(ru, now),
      };
      merged.push(nc);
      byId.set(nc.id, nc);
      byName.set(nc.name, nc);
    }
    // 排序归一化：按 sortOrder 升序（u 新者优先断平）稳定排序后重写 1..n（新旧序号混合防冲突）
    merged.sort((a: FavCategory, b: FavCategory): number =>
      (a.sortOrder - b.sortOrder) || ((b.u ?? 0) - (a.u ?? 0)));
    for (let i = 0; i < merged.length; i++) {
      merged[i].sortOrder = i + 1;
    }
    // ===== mappings =====
    const finalCatIds: Set<string> = new Set<string>(merged.map((c: FavCategory): string => c.id));
    const mMap: Map<string, CategoryMapping> = new Map<string, CategoryMapping>();
    for (const m of local.mappings) {
      if (!finalCatIds.has(m.categoryId)) {
        continue;
      }
      mMap.set(`${m.tid}|${m.categoryId}`, {
        tid: m.tid,
        categoryId: m.categoryId,
        forumName: m.forumName,
        addedAt: m.addedAt,
        u: m.u ?? m.addedAt,
      });
    }
    const remoteMaps: CategoryMapping[] = Array.isArray(remote.mappings) ? remote.mappings : [];
    for (const rm of remoteMaps) {
      if (!rm || typeof rm.tid !== 'string' || rm.tid.length === 0 || typeof rm.categoryId !== 'string') {
        continue;
      }
      const cid: string = remap.get(rm.categoryId) ?? rm.categoryId;
      if (!finalCatIds.has(cid)) {
        continue; // 指向不存在分类的映射丢弃（远端分类删除场景防幽灵映射）
      }
      const key: string = `${rm.tid}|${cid}`;
      const cur: CategoryMapping | undefined = mMap.get(key);
      const ru: number = rm.u ?? rm.addedAt ?? 0;
      if (cur === undefined) {
        mMap.set(key, {
          tid: rm.tid,
          categoryId: cid,
          forumName: rm.forumName ?? '',
          addedAt: rm.addedAt ?? now,
          u: Math.max(ru, now),
        });
      } else if (ru > (cur.u ?? cur.addedAt)) {
        cur.forumName = rm.forumName ?? cur.forumName;
        cur.addedAt = rm.addedAt ?? cur.addedAt;
        cur.u = ru;
      }
    }
    const mappings: CategoryMapping[] = Array.from(mMap.values());
    // ===== pins（pinnedAt 新者胜）=====
    const pinFolders: PinRecord[] = FavSyncStore.mergePins(local.pinFolders, remote.pinFolders);
    const pinThreads: PinRecord[] = FavSyncStore.mergePins(local.pinThreads, remote.pinThreads);
    // ===== sortMode / threadOrders（伴随时间戳 LWW）=====
    const remoteSortTs: number = remote.sortTs ?? 0;
    const sortTs: number = Math.max(local.sortTs, remoteSortTs);
    const sortMode: number = remoteSortTs > local.sortTs ? (remote.sortMode ?? local.sortMode) : local.sortMode;
    const orders: Record<string, string[]> = {};
    const orderTs: Record<string, number> = {};
    for (const k of Object.keys(local.threadOrders)) {
      if (!finalCatIds.has(k)) {
        continue;
      }
      orders[k] = local.threadOrders[k];
      orderTs[k] = local.orderTs[k] ?? 0;
    }
    const remoteOrders: Record<string, string[]> =
      (remote.threadOrders && typeof remote.threadOrders === 'object') ? remote.threadOrders : {};
    const remoteOrderTs: Record<string, number> =
      (remote.orderTs && typeof remote.orderTs === 'object') ? remote.orderTs : {};
    for (const k of Object.keys(remoteOrders)) {
      if (!finalCatIds.has(k)) {
        continue;
      }
      const rt: number = remoteOrderTs[k] ?? 0;
      if (orders[k] === undefined || rt > (orderTs[k] ?? 0)) {
        orders[k] = remoteOrders[k];
        orderTs[k] = rt;
      }
    }
    return {
      categories: merged,
      mappings: mappings,
      pinFolders: pinFolders,
      pinThreads: pinThreads,
      sortMode: sortMode,
      sortTs: sortTs,
      threadOrders: orders,
      orderTs: orderTs,
    };
  }

  /** 置顶记录合并：按 id 对齐，pinnedAt 新者胜（新增 = 并集） */
  private static mergePins(localPins: PinRecord[], remotePins: PinRecord[] | undefined): PinRecord[] {
    const list: PinRecord[] = localPins.map((p: PinRecord): PinRecord => ({ id: p.id, pinnedAt: p.pinnedAt }));
    if (!Array.isArray(remotePins)) {
      return list;
    }
    for (const rp of remotePins) {
      if (!rp || typeof rp.id !== 'string' || rp.id.length === 0) {
        continue;
      }
      const rt: number = rp.pinnedAt ?? 0;
      const cur: PinRecord | undefined = list.find((p: PinRecord): boolean => p.id === rp.id);
      if (cur === undefined) {
        list.push({ id: rp.id, pinnedAt: rt });
      } else if (rt > cur.pinnedAt) {
        cur.pinnedAt = rt;
      }
    }
    return list;
  }

  /**
   * 分类数据写回本地。
   * 刻意走 CacheManager 直写（不经 FavoriteStore.save*）：后者已挂同步观察，
   * 直写 + suspendSyncWatch 断「写回 → 自触发 2min 再同步」的空转链。
   * UI 刷新经 favCatChanged tick 广播（收藏页既有重读惯例）。
   */
  private async writeBackFavorites(accountId: string, d: FavLocalData): Promise<void> {
    const cm: CacheManager = CacheManager.getInstance();
    CacheManager.suspendSyncWatch();
    try {
      await cm.put(`${CACHE_KEY.FAVORITE_CUSTOM_FOLDER}_${accountId}`, JSON.stringify(d.categories));
      await cm.put(`${CACHE_KEY.FAVORITE_CUSTOM_MAPPING}_${accountId}`, JSON.stringify(d.mappings));
      await cm.put(`${CACHE_KEY.FAVORITE_PIN_FOLDER}_${accountId}`, JSON.stringify(d.pinFolders));
      await cm.put(`${CACHE_KEY.FAVORITE_PIN_THREAD}_${accountId}`, JSON.stringify(d.pinThreads));
      await cm.put(`${CACHE_KEY.FAVORITE_SORT_MODE}_${accountId}`, String(d.sortMode));
      await cm.put(`${CACHE_KEY.FAVORITE_CUSTOM_THREAD_ORDER}_${accountId}`, JSON.stringify(d.threadOrders));
      await cm.put(`${CACHE_KEY.SYNC_ORDER_TS}_${accountId}`, JSON.stringify(d.orderTs));
      await cm.put(`${CACHE_KEY.SYNC_SORT_TS}_${accountId}`, String(d.sortTs));
    } finally {
      CacheManager.resumeSyncWatch();
    }
    AppStorage.setOrCreate<number>('favCatChanged', (AppStorage.get<number>('favCatChanged') ?? 0) + 1);
  }

  // ===== 本地表情对象（全局文件 memes.json）=====

  private async syncMemes(cfg: FavSyncConfig, auth: string): Promise<void> {
    const url: string = WebDavClient.fileUrl(cfg.server, cfg.dir, ['memes.json']);
    const cm: CacheManager = CacheManager.getInstance();
    // 拉取远端（304 增量，同分类对象）：远端未变（304）改用本地缓存载荷，省整个文件下载
    const cachedEtag: string = (await cm.get(CACHE_KEY.SYNC_ETAG_MEME)) ?? '';
    let remote: MemeSyncPayload | null = null;
    try {
      const etagOut: string[] = [];
      const resp: string | null = await WebDavClient.get(url, auth,
        cachedEtag.length > 0 ? cachedEtag : undefined, etagOut);
      if (resp === null) {
        // 304：远端未变 → 本地缓存即远端；缓存丢失（异常场景）→ 去掉条件头全量重拉
        const cachedText: string = (await cm.get(CACHE_KEY.SYNC_CACHE_MEME)) ?? '';
        if (cachedText.length === 0) {
          // 无条件头重拉不会 304，类型上收窄（?? '' 仅兜签名）
          remote = FavSyncStore.parseMemePayload((await WebDavClient.get(url, auth)) ?? '');
        } else {
          remote = FavSyncStore.parseMemePayload(cachedText);
        }
      } else {
        remote = FavSyncStore.parseMemePayload(resp);
        // 200：刷新缓存（载荷 + 服务器新 ETag）
        await cm.put(CACHE_KEY.SYNC_CACHE_MEME, resp);
        await cm.put(CACHE_KEY.SYNC_ETAG_MEME, etagOut.length > 0 ? etagOut[0] : '');
      }
    } catch (e) {
      if (e instanceof DavError && e.kind === 'notfound') {
        remote = null;
      } else {
        throw e as Error; // arkts-limited-throw：显式 Error 类型
      }
    }
    // 表情合并：本地顺序优先（D12，mergeForSync 内部已落盘 save）。
    // ensureInit：用户从未打开过表情面板/管理页时 store 为 null（其 init 只在表情链路调用），
    // 同步前必须补初始化，否则抛「LocalMemeStore 未初始化」整轮失败。
    const memeStore: LocalMemeStore = LocalMemeStore.getInstance();
    await memeStore.ensureInit();
    const mergedMemes: LocalMemeItem[] = (remote !== null && Array.isArray(remote.localMemes))
      ? await memeStore.mergeForSync(remote.localMemes)
      : await memeStore.load();
    // 黄豆收藏 CSV 合并：本地顺序在前、远端新增追加、去重、上限 50（保序与 D12 同语义）
    const favs: string[] = FavSyncStore.splitFavs(await cm.get(CACHE_KEY.REPLY_EMOJI_FAVS));
    if (remote !== null) {
      const seen: Set<string> = new Set<string>(favs);
      for (const name of FavSyncStore.splitFavs(remote.emojiFavs ?? '')) {
        if (!seen.has(name)) {
          seen.add(name);
          favs.push(name);
        }
      }
    }
    const mergedFavs: string = favs.slice(0, EMOJI_FAVS_MAX).join('|');
    CacheManager.suspendSyncWatch();
    try {
      await cm.put(CACHE_KEY.REPLY_EMOJI_FAVS, mergedFavs);
    } finally {
      CacheManager.resumeSyncWatch();
    }
    const payload: MemeSyncPayload = {
      app: 'TiebaPura',
      kind: 'meme_sync',
      version: SYNC_VERSION,
      updatedAt: Date.now(),
      localMemes: mergedMemes,
      emojiFavs: mergedFavs,
    };
    // 无变化跳过 PUT（同分类对象）
    if (remote !== null && FavSyncStore.stableMemeJson(remote) === FavSyncStore.stableMemeJson(payload)) {
      hilog.info(0x0000, TAG, 'memes unchanged, skip PUT');
      return;
    }
    await this.putWithMkdir(url, JSON.stringify(payload), auth, [cfg.dir], cfg.server);
    // PUT 后缓存 = 推送内容；ETag 清空（实测坚果云 PUT 响应无 ETag）
    CacheManager.suspendSyncWatch();
    try {
      await cm.put(CACHE_KEY.SYNC_CACHE_MEME, JSON.stringify(payload));
      await cm.put(CACHE_KEY.SYNC_ETAG_MEME, '');
    } finally {
      CacheManager.resumeSyncWatch();
    }
  }

  private static splitFavs(raw: string | undefined): string[] {
    if (!raw || raw.length === 0) {
      return [];
    }
    return raw.split('|').filter((s: string): boolean => s.length > 0);
  }

  /** 解析 + 校验远端分类载荷（kind/version）；不合法抛错（本轮整体拒绝，防坏数据覆盖本地） */
  private static parseFavPayload(text: string): FavSyncPayload {
    const parsed = JSON.parse(text) as FavSyncPayload;
    if (!parsed || parsed.kind !== 'favorite_sync') {
      throw new Error('云端文件不是本应用的同步数据');
    }
    if (parsed.version !== SYNC_VERSION) {
      throw new Error(`云端同步文件版本不支持（${parsed.version}）`);
    }
    return parsed;
  }

  /** 解析 + 校验远端表情载荷（kind/version），同上 */
  private static parseMemePayload(text: string): MemeSyncPayload {
    const parsed = JSON.parse(text) as MemeSyncPayload;
    if (!parsed || parsed.kind !== 'meme_sync') {
      throw new Error('云端文件不是本应用的同步数据');
    }
    if (parsed.version !== SYNC_VERSION) {
      throw new Error(`云端同步文件版本不支持（${parsed.version}）`);
    }
    return parsed;
  }

  /**
   * 分类稳定内容指纹（跳过 PUT 判定）：剔除 updatedAt/deviceId/sortTs/orderTs 等每轮易变字段，
   * 只比数据本体；mappings/pins 排序后比较，消除双端插入序差异导致的误判（最坏情形只是多传一次，无害）。
   */
  private static stableFavJson(p: FavSyncPayload): string {
    const maps: CategoryMapping[] = (p.mappings ?? []).slice().sort((a: CategoryMapping, b: CategoryMapping): number =>
      `${a.tid}|${a.categoryId}` < `${b.tid}|${b.categoryId}` ? -1 : 1);
    const pinF: PinRecord[] = (p.pinFolders ?? []).slice().sort((a: PinRecord, b: PinRecord): number =>
      a.id < b.id ? -1 : 1);
    const pinT: PinRecord[] = (p.pinThreads ?? []).slice().sort((a: PinRecord, b: PinRecord): number =>
      a.id < b.id ? -1 : 1);
    return JSON.stringify([p.categories, maps, pinF, pinT, p.sortMode, p.threadOrders]);
  }

  /** 表情稳定内容指纹（同上）：localMemes 保序（顺序即语义），emojiFavs 按拆分后数组比较 */
  private static stableMemeJson(p: MemeSyncPayload): string {
    return JSON.stringify([p.localMemes, FavSyncStore.splitFavs(p.emojiFavs ?? '')]);
  }

  // ===== 通用 =====

  /**
   * PUT（409 = 父目录缺失 → 逐层 MKCOL 后重试一次）。
   * dirs 为需确保存在的目录链（先根后子）；MKCOL 幂等（405 已存在按成功）。
   */
  private async putWithMkdir(url: string, body: string, auth: string, dirs: string[], server: string): Promise<void> {
    try {
      await WebDavClient.put(url, body, auth);
      return;
    } catch (e) {
      if (!(e instanceof DavError) || e.status !== 409) {
        throw e as Error; // arkts-limited-throw：显式 Error 类型
      }
      hilog.info(0x0000, TAG, 'put 409, mkdir chain then retry');
    }
    for (const d of dirs) {
      await WebDavClient.mkcol(WebDavClient.dirUrl(server, d), auth);
    }
    await WebDavClient.put(url, body, auth);
  }

  /** 错误文案映射（DavError.kind → 人话；其余取 message） */
  private static errMsg(e: Object): string {
    if (e instanceof DavError) {
      if (e.kind === 'auth') {
        return '应用密码错误';
      }
      if (e.kind === 'network') {
        return '网络异常';
      }
      if (e.kind === 'notfound') {
        return '远端数据异常';
      }
      return `服务异常（HTTP ${e.status}）`;
    }
    return (e as Error).message ?? '未知错误';
  }
}
