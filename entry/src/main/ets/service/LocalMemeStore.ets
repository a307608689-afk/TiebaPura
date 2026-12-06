/*
 * Copyright (c) 2024 TiebaPure
 *
 * 本地表情收藏（P4.17）：纯本地 Preferences 存储，无任何网络接口。
 * 长按帖子正文里的表情包 → 收藏到本地 → 表情面板「本地」tab 展示 / 发送 / 移除。
 */

import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { FavSyncManager } from './FavSyncManager';

/** 本地收藏的单条表情 */
export interface LocalMemeItem {
  /** 图床原图 url（发送走图片通道，A2 直接引用） */
  url: string;
  /** 缩略图 url（面板展示） */
  thumb: string;
  width: number;
  height: number;
  /** 收藏时间戳（倒序排序） */
  addedAt: number;
}

const STORE_NAME: string = 'tieba_local_memes';
const KEY_ITEMS: string = 'local_memes';
const MAX_COUNT: number = 100;
const TAG: string = 'LocalMemeStore';

export class LocalMemeStore {
  private static instance: LocalMemeStore | null = null;
  private store: preferences.Preferences | null = null;

  static getInstance(): LocalMemeStore {
    if (LocalMemeStore.instance === null) {
      LocalMemeStore.instance = new LocalMemeStore();
    }
    return LocalMemeStore.instance;
  }

  /** 幂等初始化 */
  async init(context: common.Context): Promise<void> {
    if (this.store !== null) {
      return;
    }
    try {
      this.store = await preferences.getPreferences(context, STORE_NAME);
    } catch (e) {
      hilog.error(0x0000, TAG, 'init error: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 懒初始化兜底：store 未就绪时取全局 UIAbilityContext 自动补 init。
   * 场景：同步引擎在用户从未打开过表情面板/管理页的会话里触发同步（store 为 null，
   * 直接 load/mergeForSync 会抛「未初始化」）。AppStorage 'abilityContext' 由
   * EntryAbility.onWindowStageCreate 最早写入，且 EntryAbility 启动链也会主动 init，此处仅兜底。
   */
  async ensureInit(): Promise<void> {
    if (this.store !== null) {
      return;
    }
    const ctx: common.Context | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') as common.Context | undefined;
    if (ctx !== undefined && ctx !== null) {
      await this.init(ctx);
    }
  }

  private requireStore(): preferences.Preferences {
    if (this.store === null) {
      throw new Error('LocalMemeStore 未初始化');
    }
    return this.store;
  }

  /** 读取全部本地收藏（倒序，过滤无效项） */
  async load(): Promise<LocalMemeItem[]> {
    try {
      const raw: string = await this.requireStore().get(KEY_ITEMS, '[]') as string;
      const list: LocalMemeItem[] = JSON.parse(raw) as LocalMemeItem[];
      if (!Array.isArray(list)) {
        return [];
      }
      const safe: LocalMemeItem[] = [];
      for (const item of list) {
        if (item === null || item === undefined || item.url === undefined || item.url.length === 0) {
          continue;
        }
        safe.push({
          url: item.url,
          thumb: item.thumb ?? item.url,
          width: Number(item.width ?? 0),
          height: Number(item.height ?? 0),
          addedAt: Number(item.addedAt ?? 0)
        } as LocalMemeItem);
      }
      return safe;
    } catch (e) {
      hilog.info(0x0000, TAG, 'load fail: %{public}s', (e as Error).message ?? '');
      return [];
    }
  }

  /**
   * 落盘。notify=true（用户操作默认）：通知同步层排 2min 防抖同步；
   * 同步引擎写回（importBatch/mergeForSync）显式传 false——防「同步写回 → 自触发 → 空转循环」。
   */
  private async save(list: LocalMemeItem[], notify: boolean = true): Promise<void> {
    const store: preferences.Preferences = this.requireStore();
    await store.put(KEY_ITEMS, JSON.stringify(list.slice(0, MAX_COUNT)));
    await store.flush();
    if (notify) {
      FavSyncManager.getInstance().notifyDataChanged();
    }
  }

  /** 新增收藏（同 url 去重 → 置顶，超上限裁剪最旧） */
  async add(item: LocalMemeItem): Promise<LocalMemeItem[]> {
    const list: LocalMemeItem[] = await this.load();
    const next: LocalMemeItem[] = list.filter((x: LocalMemeItem): boolean => x.url !== item.url);
    next.unshift(item);
    const trimmed: LocalMemeItem[] = next.slice(0, MAX_COUNT);
    await this.save(trimmed);
    return trimmed;
  }

  /** 移除一条（按 url） */
  async remove(url: string): Promise<LocalMemeItem[]> {
    const list: LocalMemeItem[] = await this.load();
    const next: LocalMemeItem[] = list.filter((x: LocalMemeItem): boolean => x.url !== url);
    await this.save(next);
    return next;
  }

  /** 批量移除（管理页多选移除） */
  async removeBatch(urls: string[]): Promise<LocalMemeItem[]> {
    const list: LocalMemeItem[] = await this.load();
    const set: Set<string> = new Set<string>(urls);
    const next: LocalMemeItem[] = list.filter((x: LocalMemeItem): boolean => !set.has(x.url));
    await this.save(next);
    return next;
  }

  /** 整体重排保存（管理页拖拽排序后调用） */
  async reorder(list: LocalMemeItem[]): Promise<void> {
    await this.save(list);
  }

  /** 是否已收藏（按 url） */
  async has(url: string): Promise<boolean> {
    const list: LocalMemeItem[] = await this.load();
    return list.some((x: LocalMemeItem): boolean => x.url === url);
  }

  /** 批量导入（P4.38 备份导入，合并去重）：现有保留，备份里的新表情追加；按收藏时间倒序，上限裁剪 */
  async importBatch(items: LocalMemeItem[]): Promise<LocalMemeItem[]> {
    const existing: LocalMemeItem[] = await this.load();
    const seen: Set<string> = new Set<string>();
    const merged: LocalMemeItem[] = [];
    for (const item of existing) {
      if (item.url.length > 0 && !seen.has(item.url)) {
        seen.add(item.url);
        merged.push(item);
      }
    }
    for (const item of items) {
      if (item === null || item === undefined || item.url === undefined || item.url.length === 0 || seen.has(item.url)) {
        continue;
      }
      seen.add(item.url);
      merged.push({
        url: item.url,
        thumb: item.thumb ?? item.url,
        width: Number(item.width ?? 0),
        height: Number(item.height ?? 0),
        addedAt: Number(item.addedAt ?? Date.now())
      } as LocalMemeItem);
    }
    merged.sort((a: LocalMemeItem, b: LocalMemeItem): number => b.addedAt - a.addedAt);
    const trimmed: LocalMemeItem[] = merged.slice(0, MAX_COUNT);
    await this.save(trimmed, false);  // 备份导入写回：不触发同步防抖
    return trimmed;
  }

  /**
   * 同步合并（坚果云「本地表情收藏」双向同步专用，方案 docs/收藏分类坚果云同步方案.md D12：本地顺序优先）。
   * 与 importBatch 的关键差异：importBatch 按 addedAt 倒序**整体重排**（会冲掉 MemeManager 的
   * 手动拖拽排序），本方法**保留本地顺序**——
   *  - 远端 url 已存在：仅当远端 addedAt 更新时原地更新元数据（thumb/width/height），位置不动；
   *  - 远端 url 不存在：按远端 addedAt 倒序**追加到本地末尾**（本地既有顺序永不被动）；
   *  - 上限 100 从尾部裁剪（最旧/最新追加的被裁）。
   */
  async mergeForSync(remote: LocalMemeItem[]): Promise<LocalMemeItem[]> {
    const local: LocalMemeItem[] = await this.load();
    const byUrl: Map<string, number> = new Map<string, number>();
    for (let i = 0; i < local.length; i++) {
      byUrl.set(local[i].url, i);
    }
    const additions: LocalMemeItem[] = [];
    for (const item of remote) {
      if (item === null || item === undefined || typeof item.url !== 'string' || item.url.length === 0) {
        continue;
      }
      const idx: number | undefined = byUrl.get(item.url);
      if (idx !== undefined) {
        // 双端都有：元数据取 addedAt 新者，位置不动
        const cur: LocalMemeItem = local[idx];
        const rAdded: number = Number(item.addedAt ?? 0);
        if (rAdded > cur.addedAt) {
          local[idx] = {
            url: cur.url,
            thumb: item.thumb ?? cur.thumb,
            width: Number(item.width ?? cur.width),
            height: Number(item.height ?? cur.height),
            addedAt: rAdded
          } as LocalMemeItem;
        }
      } else {
        byUrl.set(item.url, -1);
        additions.push({
          url: item.url,
          thumb: item.thumb ?? item.url,
          width: Number(item.width ?? 0),
          height: Number(item.height ?? 0),
          addedAt: Number(item.addedAt ?? 0)
        } as LocalMemeItem);
      }
    }
    additions.sort((a: LocalMemeItem, b: LocalMemeItem): number => b.addedAt - a.addedAt);
    const merged: LocalMemeItem[] = local.concat(additions);
    const trimmed: LocalMemeItem[] = merged.slice(0, MAX_COUNT);
    await this.save(trimmed, false);  // 同步引擎写回：不触发同步防抖（断自触发链）
    return trimmed;
  }
}
