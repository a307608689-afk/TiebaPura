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

import { common } from '@kit.AbilityKit';
import { CacheManager } from '../cache/CacheManager';
import { CACHE_KEY, COOKIE_BDUSS } from '../common/Constants';
import { UserInfo } from '../model/DataModel';
import { AccountRecord, AccountStore } from './AccountStore';

/**
 * 登录态管理（多账号）。
 *
 * 语义边界（三个动作严格区分）：
 *   switchTo(uid)        切换当前账号：只换活跃指针，不删任何账号；
 *   logout()             退出到游客态：当前 Cookie/资料清空，账号清单与各账号凭据保留，可随时切回；
 *   removeAccount(uid)   移除账号：删该账号凭据；若删的是当前账号，回落到最近活跃的另一个账号。
 *
 * Cookie 归属：setCookie 只更新内存并记为「待归属」，真正的落库在 setUserInfo 拿到 uid 之后，
 * 避免「登录新号时把当前账号的凭据覆盖掉」。
 *
 * 老数据兼容：首次启动时把旧的单键 `tieba_login_cookie` / `tieba_login_user` 迁成账号清单第一项；
 * 若旧数据只有 Cookie 没有用户资料（拿不到 uid），保持内存登录态、不落库，等首次 fetchUserInfo 建档。
 */
export class AuthManager {
  private static instance: AuthManager | null = null;

  private cookieStr: string = '';
  private userInfo: UserInfo | null = null;
  private inited: boolean = false;

  /** 账号清单（展示顺序由 getAccounts 统一排序） */
  private accounts: AccountRecord[] = [];
  /** 当前活跃账号 uid，空串 = 游客态 */
  private activeUid: string = '';
  /** setCookie 后、setUserInfo 前的新 Cookie（归属未定，不落库） */
  private pendingCookie: string = '';

  static getInstance(): AuthManager {
    if (AuthManager.instance === null) {
      AuthManager.instance = new AuthManager();
    }
    return AuthManager.instance;
  }

  /**
   * 初始化：恢复账号清单与当前账号；首次运行迁移旧的单键登录数据
   */
  async init(context: common.UIAbilityContext): Promise<void> {
    if (this.inited) {
      return;
    }
    this.inited = true;
    const store: AccountStore = AccountStore.getInstance();
    await store.init(context);
    this.accounts = await store.loadIndex();
    this.activeUid = await store.getActiveUid();

    if (this.accounts.length === 0) {
      await this.migrateLegacy(context, store);
      return;
    }

    if (this.activeUid.length === 0 || !this.hasAccount(this.activeUid)) {
      // 有账号记录但活跃指针失效：保持游客态，不擅自切到其它账号（防误登录）
      this.activeUid = '';
      this.cookieStr = '';
      this.userInfo = null;
      await store.setActiveUid('');
      return;
    }
    this.cookieStr = await store.getCookie(this.activeUid);
    this.userInfo = await store.getUser(this.activeUid);
    if (this.cookieStr.length === 0 && this.userInfo === null) {
      // 记录残缺：按游客处理，避免「显示已登录但请求无凭据」
      this.activeUid = '';
      await store.setActiveUid('');
    }
  }

  /** 旧单键数据 → 账号清单（仅首次、且清单为空时执行） */
  private async migrateLegacy(context: common.UIAbilityContext, store: AccountStore): Promise<void> {
    const cache: CacheManager = CacheManager.getInstance();
    await cache.init(context);
    const legacyCookie: string = (await cache.get(CACHE_KEY.LOGIN_COOKIE)) ?? '';
    const legacyUserJson: string = (await cache.get(CACHE_KEY.LOGIN_USER)) ?? '';
    let legacyUser: UserInfo | null = null;
    if (legacyUserJson.length > 0) {
      try {
        legacyUser = JSON.parse(legacyUserJson) as UserInfo;
      } catch (e) {
        legacyUser = null;
      }
    }
    if (legacyCookie.length === 0) {
      return;
    }
    const uid: string = `${legacyUser?.userId ?? ''}`.trim();
    if (uid.length > 0) {
      const now: number = Date.now();
      const record: AccountRecord = {
        uid: uid,
        name: legacyUser?.name ?? '贴吧用户',
        avatar: legacyUser?.avatar ?? '',
        addedAt: now,
        lastActiveAt: now
      };
      this.accounts = [record];
      await store.saveIndex(this.accounts);
      await store.setCookie(uid, legacyCookie);
      await store.setUser(uid, legacyUser as UserInfo);
      await store.setActiveUid(uid);
      this.activeUid = uid;
      this.cookieStr = legacyCookie;
      this.userInfo = legacyUser;
      // 建档成功才清旧键，避免与多账号库形成双源
      await cache.delete(CACHE_KEY.LOGIN_COOKIE);
      await cache.delete(CACHE_KEY.LOGIN_USER);
      return;
    }
    // 只有 Cookie 没有用户资料：内存保留登录态（旧键不删，下次启动仍可继续等建档）
    this.cookieStr = legacyCookie;
    this.userInfo = legacyUser;
    this.pendingCookie = legacyCookie;
  }

  /**
   * 是否已登录（游客态为 false；有 Cookie 或用户资料任一即可）
   */
  isLogin(): boolean {
    return this.cookieStr.includes(COOKIE_BDUSS) || (this.userInfo?.isLogin ?? false);
  }

  /**
   * 获取当前用户
   */
  getUser(): UserInfo | null {
    return this.userInfo;
  }

  /**
   * 获取完整 Cookie 头（当前账号）
   */
  getCookieHeader(): string {
    return this.cookieStr;
  }

  /**
   * 提取 BDUSS
   * v64 防护：若 BDUSS 值为 "deleted" 或过短（<20），视为无效返回空串，
   * 避免把服务端删除标记当登录态使用
   */
  getBduss(): string {
    const m = /BDUSS=([^;]+)/.exec(this.cookieStr);
    if (!m) {
      return '';
    }
    const v = m[1];
    if (v === 'deleted' || v.length < 20) {
      return '';
    }
    return v;
  }

  /** 账号清单（当前账号置顶，其余按最后使用时间倒序） */
  getAccounts(): AccountRecord[] {
    const list: AccountRecord[] = this.accounts.slice();
    list.sort((a: AccountRecord, b: AccountRecord): number => {
      if (a.uid === this.activeUid) {
        return -1;
      }
      if (b.uid === this.activeUid) {
        return 1;
      }
      return b.lastActiveAt - a.lastActiveAt;
    });
    return list;
  }

  /** 当前活跃账号 uid（空串 = 游客态） */
  getActiveUid(): string {
    return this.activeUid;
  }

  hasAccount(uid: string): boolean {
    return this.accounts.some((a: AccountRecord): boolean => a.uid === uid);
  }

  /**
   * 设置 Cookie（登录页读取的完整 Cookie，或仅 BDUSS）。
   * 只更新内存并记为待归属；setUserInfo 拿到 uid 后才写入选定账号。
   */
  async setCookie(raw: string): Promise<void> {
    let cookie: string = raw.trim();
    // 若只传了 BDUSS 值本身（不含 BDUSS=），自动补全
    if (cookie.length > 0 && !cookie.includes('=')) {
      cookie = `${COOKIE_BDUSS}=${cookie}`;
    }
    this.cookieStr = cookie;
    this.pendingCookie = cookie;
  }

  /**
   * 保存用户信息：此时才确定 Cookie 的归属账号。
   * - uid 已知且清单里已有该号 → 更新资料与 Cookie（重新授权）
   * - uid 已知且是新号 → 追加到清单并设为当前账号
   * - uid 未知（接口解析失败）→ 仅保留内存登录态，不落库（等下次 profile 校准建档）
   */
  async setUserInfo(info: UserInfo): Promise<void> {
    this.userInfo = info;
    const uid: string = `${info.userId ?? ''}`.trim();
    if (uid.length === 0) {
      return;
    }
    const store: AccountStore = AccountStore.getInstance();
    const cookie: string = this.pendingCookie.length > 0 ? this.pendingCookie : this.cookieStr;
    const now: number = Date.now();
    const existing: AccountRecord | undefined = this.accounts.find((a: AccountRecord): boolean => a.uid === uid);
    if (existing) {
      if (info.name.length > 0) {
        existing.name = info.name;
      }
      if ((info.avatar ?? '').length > 0) {
        existing.avatar = info.avatar as string;
      }
      existing.lastActiveAt = now;
    } else {
      const record: AccountRecord = {
        uid: uid,
        name: info.name.length > 0 ? info.name : '贴吧用户',
        avatar: info.avatar ?? '',
        addedAt: now,
        lastActiveAt: now
      };
      this.accounts.push(record);
    }
    this.accounts.sort((a: AccountRecord, b: AccountRecord): number => b.lastActiveAt - a.lastActiveAt);
    await store.saveIndex(this.accounts);
    await store.setCookie(uid, cookie);
    await store.setUser(uid, info);
    await store.setActiveUid(uid);
    this.activeUid = uid;
    this.pendingCookie = '';
    // 老单键迁移兜底清理（幂等）
    try {
      const cache: CacheManager = CacheManager.getInstance();
      await cache.delete(CACHE_KEY.LOGIN_COOKIE);
      await cache.delete(CACHE_KEY.LOGIN_USER);
    } catch (e) {
      // 清理失败不影响登录态
    }
  }

  /**
   * 切换当前账号：只换活跃指针，不删除任何账号
   */
  async switchTo(uid: string): Promise<boolean> {
    if (uid === this.activeUid) {
      return true;
    }
    const record: AccountRecord | undefined = this.accounts.find((a: AccountRecord): boolean => a.uid === uid);
    if (!record) {
      return false;
    }
    const store: AccountStore = AccountStore.getInstance();
    const cookie: string = await store.getCookie(uid);
    if (cookie.length === 0) {
      return false;
    }
    this.cookieStr = cookie;
    this.userInfo = await store.getUser(uid);
    this.activeUid = uid;
    this.pendingCookie = '';
    record.lastActiveAt = Date.now();
    this.accounts.sort((a: AccountRecord, b: AccountRecord): number => b.lastActiveAt - a.lastActiveAt);
    await store.saveIndex(this.accounts);
    await store.setActiveUid(uid);
    return true;
  }

  /**
   * 移除账号（本机凭据）。若移除的是当前账号，回落到最近活跃的另一个账号；没有则游客态。
   */
  async removeAccount(uid: string): Promise<boolean> {
    const index: number = this.accounts.findIndex((a: AccountRecord): boolean => a.uid === uid);
    if (index < 0) {
      return false;
    }
    const removedActive: boolean = uid === this.activeUid;
    this.accounts.splice(index, 1);
    const store: AccountStore = AccountStore.getInstance();
    await store.remove(uid);
    if (removedActive) {
      this.activeUid = '';
      this.cookieStr = '';
      this.userInfo = null;
      this.pendingCookie = '';
      await store.setActiveUid('');
      if (this.accounts.length > 0) {
        const next: AccountRecord = this.accounts[0];
        await this.switchTo(next.uid);
      }
    }
    await store.saveIndex(this.accounts);
    return true;
  }

  /**
   * 退出登录（回游客态）：清空当前凭据，账号清单与各账号 Cookie 保留，可随时切回
   */
  async logout(): Promise<void> {
    this.cookieStr = '';
    this.userInfo = null;
    this.pendingCookie = '';
    this.activeUid = '';
    try {
      await AccountStore.getInstance().setActiveUid('');
    } catch (e) {
      // 未初始化时忽略：下一次 init 会按游客态处理
    }
  }
}
