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

/**
 * WiFi 状态三态判定：true = WiFi / false = 明确非 WiFi（含无默认网络）/ null = 查询失败。
 *
 * 与 FavSyncManager.wifiState 原私有实现同源，抽出公共后两处共用
 * （「默认显示原图」的仅 WiFi 门禁 + 收藏同步的仅 WiFi 门禁）。
 * 依赖 ohos.permission.GET_NETWORK_INFO（module.json5 已声明——此前缺失导致
 * getDefaultNet 抛权限异常，catch 按 null 处理）。
 */
export async function isOnWifi(): Promise<boolean | null> {
  try {
    const net: connection.NetHandle = await connection.getDefaultNet();
    if (!net || net.netId === 0) {
      return false;
    }
    const caps: connection.NetCapabilities = await connection.getNetCapabilities(net);
    return caps.bearerTypes.indexOf(connection.NetBearType.BEARER_WIFI) >= 0;
  } catch (e) {
    return null;
  }
}
