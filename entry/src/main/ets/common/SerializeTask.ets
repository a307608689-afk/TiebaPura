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

/**
 * JSON 序列化下沉任务（2026-12-07 静止掉帧根治）：
 * 3 万条昵称缓存 JSON.stringify 在主线程约 30~60ms（真机 FSTAT：写盘帧 66ms，
 * 且恰在用户静止时发作——静止画面掉帧观感更差）。
 * 本任务把序列化搬进 taskpool worker，主线程只收字符串结果；
 * 参数走 taskpool 默认结构化克隆（纯对象，复制成本远低于序列化）。
 *
 * ArkTS 约束：@Concurrent 函数体内只能引用导入变量或局部变量，故独立成模块。
 */
@Concurrent
export function stringifyJsonTask(value: Object): string {
  return JSON.stringify(value);
}
