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
import { preferences } from '@kit.ArkData';
import { UserInfo } from '../model/DataModel';

/** 账号清单项：只放展示与排序用字段，凭据/资料另存独立键 */
export interface AccountRecord {
  uid: string;
  name: string;
  avatar: string;
  addedAt: number;
  lastActiveAt: number;
}

/**
 * 账号持久化（多账号）。
 *
 * 独立 preferences 库 `tieba_accounts`，与内容缓存库 `tieba_cache` 分离：
 * 清理内容缓存 / 容量裁剪永远不会波及登录态。
 *
 * 存储布局：
 *   accounts_index       AccountRecord[] JSON（账号清单）
 *   active_uid           当前活跃账号 uid（空串 = 游客态，但账号记录仍保留）
 *   login_cookie_<uid>   该账号完整 Cookie（含 BDUSS / STOKEN）
 *   login_user_<uid>     UserInfo JSON
 */
const STORE_NAME: string = 'tieba_accounts';
const KEY_INDEX: string = 'accounts_index';
const KEY_ACTIVE: string = 'active_uid';
const KEY_COOKIE_PREFIX: string = 'login_cookie_';
const KEY_USER_PREFIX: string = 'login_user_';

export class AccountStore {
  private static instance: AccountStore | null = null;
  private store: preferences.Preferences | null = null;

  static getInstance(): AccountStore {
    if (AccountStore.instance === null) {
      AccountStore.instance = new AccountStore();
    }
    return AccountStore.instance;
  }

  /** 幂等初始化：已持有 store 时直接返回 */
  async init(context: common.UIAbilityContext): Promise<void> {
    if (this.store !== null) {
      return;
    }
    this.store = await preferences.getPreferences(context, STORE_NAME);
  }

  private requireStore(): preferences.Preferences {
    if (this.store === null) {
      throw new Error('AccountStore 未初始化');
    }
    return this.store;
  }

  async loadIndex(): Promise<AccountRecord[]> {
    const raw: string = await this.requireStore().get(KEY_INDEX, '[]') as string;
    try {
      const list: AccountRecord[] = JSON.parse(raw) as AccountRecord[];
      if (!Array.isArray(list)) {
        return [];
      }
      // 逐项规范化：防历史/损坏数据缺字段导致 UI 取 length 时崩
      const safe: AccountRecord[] = [];
      for (const item of list) {
        if (!item || !item.uid) {
          continue;
        }
        safe.push({
          uid: item.uid,
          name: item.name ?? '贴吧用户',
          avatar: item.avatar ?? '',
          addedAt: item.addedAt ?? 0,
          lastActiveAt: item.lastActiveAt ?? 0
        });
      }
      return safe;
    } catch (e) {
      return [];
    }
  }

  async saveIndex(list: AccountRecord[]): Promise<void> {
    const store: preferences.Preferences = this.requireStore();
    await store.put(KEY_INDEX, JSON.stringify(list));
    await store.flush();
  }

  async getActiveUid(): Promise<string> {
    return await this.requireStore().get(KEY_ACTIVE, '') as string;
  }

  async setActiveUid(uid: string): Promise<void> {
    const store: preferences.Preferences = this.requireStore();
    await store.put(KEY_ACTIVE, uid);
    await store.flush();
  }

  async getCookie(uid: string): Promise<string> {
    return await this.requireStore().get(KEY_COOKIE_PREFIX + uid, '') as string;
  }

  async setCookie(uid: string, cookie: string): Promise<void> {
    const store: preferences.Preferences = this.requireStore();
    await store.put(KEY_COOKIE_PREFIX + uid, cookie);
    await store.flush();
  }

  async getUser(uid: string): Promise<UserInfo | null> {
    const json: string = await this.requireStore().get(KEY_USER_PREFIX + uid, '') as string;
    if (json.length === 0) {
      return null;
    }
    try {
      return JSON.parse(json) as UserInfo;
    } catch (e) {
      return null;
    }
  }

  async setUser(uid: string, info: UserInfo): Promise<void> {
    const store: preferences.Preferences = this.requireStore();
    await store.put(KEY_USER_PREFIX + uid, JSON.stringify(info));
    await store.flush();
  }

  /** 删除某账号的凭据与资料（清单项由调用方维护） */
  async remove(uid: string): Promise<void> {
    const store: preferences.Preferences = this.requireStore();
    await store.delete(KEY_COOKIE_PREFIX + uid);
    await store.delete(KEY_USER_PREFIX + uid);
    await store.flush();
  }
}
