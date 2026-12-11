/*
 * TiebaPura - 诊断日志：帧采样（P1）
 *
 * 用 `@ohos.graphics.displaySync` 的 VSync 回调算相邻帧间隔：
 * - 基准帧时长按设备刷新率算（`base = 1000 / refreshRate`），**不写死 16.7ms**
 *   （高刷屏 90/120Hz 下 20ms 的帧已算卡，用固定 33ms 阈值会漏掉）；
 * - 长帧阈值 = `base × 2`（60Hz → 33.3ms，120Hz → 16.7ms）；
 * - 标准级别：只记长帧（每秒最多 5 条，防连续掉帧刷爆缓冲）；
 * - 详细级别：额外记每秒聚合（fps / 长帧数 / 最大帧耗时）；
 * - 关闭时 `stop()`，回调里也不再做任何写入。
 *
 * 依赖方向：**本文件不 import DiagBeacon**（避免循环依赖），由 DiagBeacon 注入 sink 与场景标签。
 */

import displaySync from '@ohos.graphics.displaySync';
import { display } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG: string = 'DiagFrame';

/** 每帧最多记多少条长帧（连续掉帧时防止刷爆缓冲） */
const LONG_FRAME_BUDGET_PER_SEC: number = 5;

/*
 * 采样结果出口用**函数类型参数**而不是 interface + 对象字面量：
 * ArkTS 禁止无类型对象字面量（arkts-no-untyped-obj-literals），箭头函数可显式标注类型。
 */

export class DiagFrameSampler {
  private ds: displaySync.DisplaySync | null = null;
  /** 上一帧时间戳（ns） */
  private lastTs: number = 0;
  /** 基准帧时长（ms） */
  private baseMs: number = 1000 / 60;
  /** 长帧阈值（ms）= base × 2 */
  private longMs: number = (1000 / 60) * 2;
  /** 连续长帧计数 */
  private run: number = 0;
  /** 本秒统计 */
  private secStart: number = 0;
  private secFrames: number = 0;
  private secLong: number = 0;
  private secMax: number = 0;
  private longBudget: number = LONG_FRAME_BUDGET_PER_SEC;
  /** 是否输出每秒聚合（详细级别） */
  private verbose: boolean = false;

  /** 长帧出口：耗时 ms / 场景标签 / 连续长帧序号 */
  private readonly onLong: (ms: number, scene: string, run: number) => void;
  /** 每秒聚合出口：帧数 / 长帧数 / 最大帧耗时 ms */
  private readonly onStat: (frames: number, longCount: number, maxMs: number) => void;
  /** 场景标签提供者 */
  private readonly sceneOf: () => string;

  constructor(
    onLong: (ms: number, scene: string, run: number) => void,
    onStat: (frames: number, longCount: number, maxMs: number) => void,
    sceneOf: () => string
  ) {
    this.onLong = onLong;
    this.onStat = onStat;
    this.sceneOf = sceneOf;
  }

  setVerbose(on: boolean): void {
    this.verbose = on;
  }

  /** 按设备刷新率确定基准帧时长与长帧阈值 */
  private resolveBase(): void {
    let hz: number = 60;
    try {
      const d: display.Display = display.getDefaultDisplaySync();
      if (d.refreshRate > 0) {
        hz = d.refreshRate;
      }
    } catch (e) {
      hz = 60;
    }
    this.baseMs = 1000 / hz;
    this.longMs = this.baseMs * 2;
    // hilog 不支持 %.2f，用字符串化参数
    hilog.info(0x0000, TAG, '[DIAG] frame base=%{public}sms long=%{public}sms',
      this.baseMs.toFixed(2), this.longMs.toFixed(2));
  }

  start(): void {
    if (this.ds !== null) {
      return;
    }
    try {
      this.resolveBase();
      const ds: displaySync.DisplaySync = displaySync.create();
      ds.on('frame', (info: displaySync.IntervalInfo): void => this.onFrame(info));
      ds.start();
      this.ds = ds;
      this.lastTs = 0;
      this.run = 0;
      this.secStart = 0;
      this.secFrames = 0;
      this.secLong = 0;
      this.secMax = 0;
      this.longBudget = LONG_FRAME_BUDGET_PER_SEC;
      hilog.info(0x0000, TAG, '[DIAG] frame sampler started');
    } catch (e) {
      hilog.error(0x0000, TAG, '[DIAG] frame sampler start failed: %{public}s', JSON.stringify(e));
      this.ds = null;
    }
  }

  stop(): void {
    const ds: displaySync.DisplaySync | null = this.ds;
    this.ds = null;
    this.lastTs = 0;
    if (ds === null) {
      return;
    }
    try {
      ds.off('frame');
      ds.stop();
      hilog.info(0x0000, TAG, '[DIAG] frame sampler stopped');
    } catch (e) {
      hilog.warn(0x0000, TAG, '[DIAG] frame sampler stop failed: %{public}s', JSON.stringify(e));
    }
  }

  private onFrame(info: displaySync.IntervalInfo): void {
    const ts: number = info.timestamp;
    if (this.lastTs > 0) {
      const ms: number = (ts - this.lastTs) / 1e6;
      this.secFrames++;
      if (ms > this.secMax) {
        this.secMax = ms;
      }
      if (ms > this.longMs) {
        this.run++;
        this.secLong++;
        if (this.longBudget > 0) {
          this.longBudget--;
          this.onLong(Math.round(ms), this.sceneOf(), this.run);
        }
      } else {
        this.run = 0;
      }
    }
    this.lastTs = ts;

    const now: number = Date.now();
    if (this.secStart === 0) {
      this.secStart = now;
      return;
    }
    if (now - this.secStart >= 1000) {
      if (this.verbose && this.secFrames > 0) {
        this.onStat(this.secFrames, this.secLong, Math.round(this.secMax));
      }
      this.secStart = now;
      this.secFrames = 0;
      this.secLong = 0;
      this.secMax = 0;
      this.longBudget = LONG_FRAME_BUDGET_PER_SEC;
    }
  }
}
