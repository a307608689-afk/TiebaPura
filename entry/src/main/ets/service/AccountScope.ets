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
import { CacheManager } from '../cache/CacheManager';

/** 游客态的缓存后缀：与任何真实 uid 都不冲突 */
const GUEST_SCOPE: string = 'guest';

/**
 * 账号级缓存键的统一出口（P2）。
 *
 * 语义：`accountKey('tieba_thread_list')` → `tieba_thread_list_<uid>`。
 * 换号后自动指向另一个账号的独立缓存，两个账号各自保留、来回切互不覆盖。
 *
 * 纪律：凡是「内容强依赖登录身份」的缓存都必须经过本函数生成键，
 * 禁止调用点各自拼 `_${uid}`（漏拼一处就变成跨账号串数据）。
 */
export function accountKey(base: string): string {
  const uid: string = AuthManager.getInstance().getActiveUid();
  return `${base}_${uid.length > 0 ? uid : GUEST_SCOPE}`;
}

/**
 * 一次性清理 P1 遗留的无账号维度缓存键（升级到按账号隔离后不再被任何调用点读取）。
 * 幂等，可在每次启动时调用。
 */
export async function cleanupLegacyAccountCaches(): Promise<void> {
  const cache: CacheManager = CacheManager.getInstance();
  await cache.delete('tieba_thread_list');
  await cache.delete('tieba_follow_list');
  await cache.delete('followfeed_cursors_v1');
  await cache.delete('followfeed_consumed_v1');
  await cache.delete('followfeed_pool_v1');
}
