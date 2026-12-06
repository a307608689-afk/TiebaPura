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

import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { CacheManager } from '../cache/CacheManager';
import { CACHE_KEY } from '../common/Constants';
import { AuthManager } from './AuthManager';
import { FavSyncStore, FavSyncConfig, SyncState } from './FavSyncStore';

const TAG: string = 'FavSync';

/** 数据变更防抖：2min 后合并为一轮同步（方案 D8） */
const DEBOUNCE_MS: number = 2 * 60 * 1000;
/** 启动延迟触发：15s（等首屏渲染与网络就绪） */
const BOOT_DELAY_MS: number = 15 * 1000;
/** 同步目录缺省值 */
const DEFAULT_DIR: string = '/TiebaPura/';

// AppStorage 键（设置页开关 @StorageLink 绑定；FavSyncManager 冷启动恢复 = 第二写入方，
// 页面 Toggle 必须走设计规范 §5.7「纯显示 + 外层 Row.onClick」写法）
const APP_KEY_ENABLED: string = 'favSyncEnabled';
const APP_KEY_WIFI: string = 'favSyncWifiOnly';

/**
 * 收藏与表情同步 · 配置/调度管理（方案 §4.4，模式对齐 UsageHabitsManager）。
 *
 * 职责：SYNC_* 配置读写与冷启动恢复写 AppStorage、deviceId 生成、数据变更观察注册
 * （CacheManager 键前缀 watch）、触发调度（启动延迟 / 变更防抖 2min / 退后台 / 手动）、
 * 仅 WiFi 门禁（与 TiebaService.isOnWifi 同源逻辑，其 private 不可复用）。
 * 引擎本体在 FavSyncStore（本类只编排，不碰协议与合并）。
 */
export class FavSyncManager {
  private static instance: FavSyncManager | null = null;

  static getInstance(): FavSyncManager {
    if (FavSyncManager.instance === null) {
      FavSyncManager.instance = new FavSyncManager();
    }
    return FavSyncManager.instance;
  }

  private initDone: boolean = false;
  /** 数据变更防抖定时器（-1 = 无待办） */
  private debounceTimer: number = -1;
  /** 启动延迟触发定时器（-1 = 无待办） */
  private bootTimer: number = -1;
  /** 本机设备标识（首次 init 生成并持久化） */
  private deviceId: string = '';

  /** 冷启动恢复（EntryAbility loadContent 回调尾部 await；CacheManager 已 init） */
  async init(): Promise<void> {
    if (this.initDone) {
      return;
    }
    this.initDone = true;
    const cm: CacheManager = CacheManager.getInstance();
    const enabled: boolean = (await cm.get(CACHE_KEY.SYNC_ENABLED)) === '1';
    const wifiOnly: boolean = (await cm.get(CACHE_KEY.SYNC_WIFI_ONLY)) !== '0';
    AppStorage.setOrCreate<boolean>(APP_KEY_ENABLED, enabled);
    AppStorage.setOrCreate<boolean>(APP_KEY_WIFI, wifiOnly);
    // deviceId：schema 写入方标记（不参与合并逻辑）
    let dev = await cm.get(CACHE_KEY.SYNC_DEVICE_ID);
    if (!dev || dev.length === 0) {
      dev = `dev_${Date.now()}_${Math.floor(Math.random() * 100000)}`;
      await cm.put(CACHE_KEY.SYNC_DEVICE_ID, dev);
    }
    this.deviceId = dev;
    // 注册数据变更观察：分类/映射/置顶/排序/黄豆收藏键前缀（SYNC_*/伴随键天然不命中）。
    // 数据层（FavoriteStore/ReplySheet）零 import 零改动；同步引擎写回走 suspendSyncWatch 静默。
    CacheManager.setSyncWatch(
      ['favorite_custom_', 'favorite_pin_', 'favorite_sort_mode', 'tieba_reply_emoji_favs'],
      (): void => {
        FavSyncManager.getInstance().notifyDataChanged();
      }
    );
    // 启动延迟触发一轮（受门禁/冷却约束；未启用不排）
    if (enabled) {
      this.bootTimer = setTimeout((): void => {
        this.bootTimer = -1;
        this.triggerSync(false).catch((): void => {
        });
      }, BOOT_DELAY_MS);
    }
    hilog.info(0x0000, TAG, 'init done enabled=%{public}s wifiOnly=%{public}s',
      enabled ? '1' : '0', wifiOnly ? '1' : '0');
  }

  isEnabled(): boolean {
    return AppStorage.get<boolean>(APP_KEY_ENABLED) ?? false;
  }

  isWifiOnly(): boolean {
    return AppStorage.get<boolean>(APP_KEY_WIFI) ?? true;
  }

  async setEnabled(v: boolean): Promise<void> {
    AppStorage.setOrCreate<boolean>(APP_KEY_ENABLED, v);
    await CacheManager.getInstance().put(CACHE_KEY.SYNC_ENABLED, v ? '1' : '0');
    if (v) {
      // 开启即排一轮（3s；未配置时 triggerSync 以 no-config 短路，无害）
      this.scheduleSync(3000);
    } else {
      this.cancelPending();
    }
  }

  async setWifiOnly(v: boolean): Promise<void> {
    AppStorage.setOrCreate<boolean>(APP_KEY_WIFI, v);
    await CacheManager.getInstance().put(CACHE_KEY.SYNC_WIFI_ONLY, v ? '1' : '0');
  }

  /** 保存坚果云配置（dir 空串回缺省） */
  async saveConfig(account: string, password: string, dir: string): Promise<void> {
    const cm: CacheManager = CacheManager.getInstance();
    await cm.put(CACHE_KEY.SYNC_ACCOUNT, account.trim());
    await cm.put(CACHE_KEY.SYNC_APP_PASSWORD, password);
    await cm.put(CACHE_KEY.SYNC_DIR, dir.trim().length > 0 ? dir.trim() : DEFAULT_DIR);
  }

  /** 读取同步目录（空回缺省） */
  async getConfigDir(): Promise<string> {
    const dir = await CacheManager.getInstance().get(CACHE_KEY.SYNC_DIR);
    return (dir && dir.length > 0) ? dir : DEFAULT_DIR;
  }

  /** 账号与应用密码均已配置 */
  async hasConfig(): Promise<boolean> {
    const cm: CacheManager = CacheManager.getInstance();
    const a = await cm.get(CACHE_KEY.SYNC_ACCOUNT);
    const p = await cm.get(CACHE_KEY.SYNC_APP_PASSWORD);
    return (a ?? '').length > 0 && (p ?? '').length > 0;
  }

  private async buildConfig(): Promise<FavSyncConfig> {
    const cm: CacheManager = CacheManager.getInstance();
    const account: string = (await cm.get(CACHE_KEY.SYNC_ACCOUNT)) ?? '';
    const password: string = (await cm.get(CACHE_KEY.SYNC_APP_PASSWORD)) ?? '';
    let dir: string = (await cm.get(CACHE_KEY.SYNC_DIR)) ?? '';
    if (dir.length === 0) {
      dir = DEFAULT_DIR;
    }
    // accountId 实时取（切号后跟随当前账号；未登录 = 空串，引擎跳过分类对象）
    const user = AuthManager.getInstance().getUser();
    const accountId: string = `${user?.userId ?? ''}`.trim();
    // server 空 → WebDavClient.normalizeServer 收敛回缺省坚果云（其它网盘经设置页覆盖）
    const server: string = (await cm.get(CACHE_KEY.SYNC_SERVER)) ?? '';
    return { server, account, password, dir, accountId, deviceId: this.deviceId };
  }

  /**
   * 数据变更钩子（CacheManager watch / LocalMemeStore 用户操作）：2min 防抖后同步一轮。
   * 未启用直接短路。
   */
  notifyDataChanged(): void {
    if (!this.isEnabled()) {
      return;
    }
    this.scheduleSync(DEBOUNCE_MS);
  }

  /** 排一轮同步（重置既有定时器；delayMs 后触发，受门禁/冷却约束） */
  scheduleSync(delayMs: number): void {
    if (this.debounceTimer >= 0) {
      clearTimeout(this.debounceTimer);
    }
    this.debounceTimer = setTimeout((): void => {
      this.debounceTimer = -1;
      this.triggerSync(false).catch((): void => {
      });
    }, delayMs);
  }

  /** 取消待执行的防抖/启动触发（开关关闭、退后台收口用） */
  cancelPending(): void {
    if (this.debounceTimer >= 0) {
      clearTimeout(this.debounceTimer);
      this.debounceTimer = -1;
    }
    if (this.bootTimer >= 0) {
      clearTimeout(this.bootTimer);
      this.bootTimer = -1;
    }
  }

  /**
   * 同步入口（手动/自动统一）。
   * manual=true：跳过失败冷却（用户显式意图）；仅 WiFi 门禁不跳（方案 D9 门禁对两者一致，
   * 手动被拦时 UI 按 msg='wifi-gate' 提示）。
   */
  async triggerSync(manual: boolean): Promise<SyncState> {
    if (!this.initDone) {
      return { ok: false, at: 0, msg: 'sync-not-ready' };
    }
    if (!(await this.hasConfig())) {
      return { ok: false, at: 0, msg: 'no-config' };
    }
    if (this.isWifiOnly()) {
      // 三态：true=WiFi 放行；false=明确非 WiFi 拦；null=查询失败——手动放行（用户显式意图）、自动保守拦
      const wifi: boolean | null = await this.wifiState();
      if (wifi === false || (wifi === null && !manual)) {
        hilog.info(0x0000, TAG, 'triggerSync skipped: wifi gate (wifiOnly=1, state=%{public}s manual=%{public}s)',
          wifi === null ? 'unknown' : (wifi ? 'wifi' : 'non-wifi'), manual ? '1' : '0');
        return { ok: false, at: 0, msg: 'wifi-gate' };
      }
    }
    const cfg: FavSyncConfig = await this.buildConfig();
    return await FavSyncStore.getInstance().syncOnce(manual, cfg);
  }

  /**
   * 退后台收口（EntryAbility.onBackground 调用）：有待执行的防抖变更 → 立即同步一次
   * （fire-and-forget，受门禁/冷却约束；无待办不打扰）。
   */
  onBackground(): void {
    const pending: boolean = this.debounceTimer >= 0;
    this.cancelPending();
    if (pending && this.isEnabled()) {
      this.triggerSync(false).catch((): void => {
      });
    }
  }

  /**
   * WiFi 状态三态判定（true=WiFi / false=明确非 WiFi / null=查询失败）。
   * 与 TiebaService.isOnWifi 同源逻辑（其 private 不可复用）；依赖
   * ohos.permission.GET_NETWORK_INFO（module.json5 已声明——此前缺失导致
   * getDefaultNet 抛权限异常，catch 按 false 处理，明明在 WiFi 也提示「当前非 WiFi」）。
   */
  private async wifiState(): Promise<boolean | null> {
    try {
      const net: connection.NetHandle = await connection.getDefaultNet();
      if (!net || net.netId === 0) {
        hilog.warn(0x0000, TAG, 'wifiState: no default net');
        return false;
      }
      const caps: connection.NetCapabilities = await connection.getNetCapabilities(net);
      const isWifi: boolean = caps.bearerTypes.indexOf(connection.NetBearType.BEARER_WIFI) >= 0;
      hilog.info(0x0000, TAG, 'wifiState=%{public}s bearers=%{public}s',
        isWifi ? '1' : '0', JSON.stringify(caps.bearerTypes));
      return isWifi;
    } catch (e) {
      hilog.error(0x0000, TAG, 'wifiState query failed: %{public}s', JSON.stringify(e));
      return null;
    }
  }
}
