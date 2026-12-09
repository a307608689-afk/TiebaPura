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
 * 图片落地分批泵（2026-12-07 全站掉帧根治）。
 *
 * 背景：图片从「直连缩略图」换源到「本地 960 全尺寸图」时，主线程要做两件事——
 * 写 @State 触发组件重渲染 + CreatePixelMap 解码（真机 7~9ms/张）。
 * 同一帧里多张集中落地就是一次成片长帧：
 *   - 详情页：首屏 6 层 × 9 图同步命中 → img33 → 75ms；
 *   - 列表卡（ThreadCard）：停手后所有卡的 300ms 定时器同时 flush → img19 → 180~254ms。
 *
 * 做法：所有「换源写入」都排进队列，每 16ms 最多落地 2 张。
 * 代价：图片比原来晚约 80~100ms 上屏，肉眼基本不可辨。
 *
 * 用法：
 *   queueImgLand((): void => {
 *     if (!this.disposed) { this.current = local; }
 *   });
 *
 * 注意：回调里必须先判断组件是否已销毁（disposed），否则会写到已释放的组件上。
 */
const imgLandQueue: Array<() => void> = [];
let imgLandPumpTimer: number = -1;

/** 单帧最多落地张数（每 16ms） */
const IMG_LAND_PER_FRAME: number = 2;

/**
 * 首帧直出配额（2026-12-08 图片「滑到才出图」根治）。
 *
 * 背景：命中本地缓存的图片本可首帧直接用 file://（零闪、不白块），但全量直出会让
 * 首屏 6 层 × 9 图同帧写入 → 实测 75ms 大帧；全部排队又会让图片晚 16ms×N 上屏，
 * 用户体感是「滑到了才从白块变成图片」。
 *
 * 折中：每帧最多允许 4 张**首帧直出**（不排队、不闪），超出部分排队落地（不产生大帧）。
 * 配额按 16ms 窗口重置。
 */
const IMG_DIRECT_PER_FRAME: number = 4;
let directQuotaUsed: number = 0;
let directQuotaAt: number = 0;

export function canLandDirectly(): boolean {
  const now: number = Date.now();
  if (now - directQuotaAt > 16) {
    directQuotaAt = now;
    directQuotaUsed = 0;
  }
  if (directQuotaUsed >= IMG_DIRECT_PER_FRAME) {
    return false;
  }
  directQuotaUsed += 1;
  return true;
}

export function queueImgLand(task: () => void): void {
  imgLandQueue.push(task);
  if (imgLandPumpTimer !== -1) {
    return;
  }
  const step = (): void => {
    imgLandPumpTimer = -1;
    const n: number = Math.min(IMG_LAND_PER_FRAME, imgLandQueue.length);
    for (let i: number = 0; i < n; i++) {
      const fn: (() => void) | undefined = imgLandQueue.shift();
      if (fn !== undefined) {
        fn();
      }
    }
    if (imgLandQueue.length > 0) {
      imgLandPumpTimer = setTimeout(step, 16);
    }
  };
  imgLandPumpTimer = setTimeout(step, 16);
}
