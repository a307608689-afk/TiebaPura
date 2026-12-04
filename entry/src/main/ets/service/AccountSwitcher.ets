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

import { AuthManager } from './AuthManager';
import { TiebaService } from './TiebaService';
import { CacheManager } from '../cache/CacheManager';
import { CACHE_KEY } from '../common/Constants';

/**
 * 切号编排（AuthManager 只管凭据，本类负责「切完之后整个世界要做什么」）：
 *   1. 换凭据（AuthManager）
 *   2. STOKEN 内存缓存失效（否则会拿上一账号的 STOKEN 发写请求）
 *   3. 清掉「无账号维度」的帖子详情缓存（P2：首页流 / 关注吧 / 关注流三件套已按 uid 分，互不干扰，
 *      不再清；详情缓存体积大且内容公开，不拆账号，改为切号整段清 —— 避免上个号的点赞/收藏态串屏）
 *   4. 广播 accountEpoch + activeUid（供常驻页即时感知；页面栈复位由调用方负责）
 *
 * 注意：这里**不**自增 tabLoginRefresh / favLoginRefresh ——
 * 那两个由 Index.onPageShow 的 loginKey 比对统一发一次，重复自增会导致首页重载两次。
 */
export class AccountSwitcher {
  private static instance: AccountSwitcher | null = null;
  /** 串行保护：切换过程中的连点全部忽略 */
  private switching: boolean = false;

  static getInstance(): AccountSwitcher {
    if (AccountSwitcher.instance === null) {
      AccountSwitcher.instance = new AccountSwitcher();
    }
    return AccountSwitcher.instance;
  }

  isSwitching(): boolean {
    return this.switching;
  }

  /**
   * 切换到指定账号。成功后调用方负责 router.clear() 回首页（软重启）。
   */
  async switchTo(uid: string): Promise<boolean> {
    if (this.switching) {
      return false;
    }
    this.switching = true;
    try {
      const ok: boolean = await AuthManager.getInstance().switchTo(uid);
      if (!ok) {
        return false;
      }
      await this.applyAccountChanged();
      return true;
    } finally {
      this.switching = false;
    }
  }

  /**
   * 登录页完成「新增账号 / 重新授权」后调用（此时 AuthManager 已把该号设为活跃）。
   * 与 switchTo 的副作用相同，但不动页面栈（登录页自己 back）。
   */
  async notifyAccountChanged(): Promise<void> {
    await this.applyAccountChanged();
  }

  private async applyAccountChanged(): Promise<void> {
    TiebaService.getInstance().invalidateStokenCache();
    try {
      const cache: CacheManager = CacheManager.getInstance();
      // 详情缓存不按账号拆（体积最大、内容公开），切号整段清，防止上一账号的点赞/收藏态串屏
      await cache.deleteByPrefix(CACHE_KEY.THREAD_DETAIL);
    } catch (e) {
      // 缓存清理失败不阻断切号
    }
    AppStorage.setOrCreate<string>('activeUid', AuthManager.getInstance().getActiveUid());
    AppStorage.setOrCreate<number>('accountEpoch', (AppStorage.get<number>('accountEpoch') ?? 0) + 1);
  }
}
