/*
 * TiebaPura - 诊断日志：环形缓冲 + JSONL 序列化
 *
 * 设计要点（见方案 §9 开销硬约束）：
 * - 固定长度数组 + 写指针，push 是 O(1)，**不用 shift/slice**（大缓冲下 shift 是 O(n)）；
 * - 满了覆盖最旧并累计 dropped（导出时写进文件头，便于判断是否被截断）；
 * - 序列化统一走 JSON.stringify（手工拼字符串会被正文引号 / 换行破坏）；
 * - 运行期**不落盘**，只在导出 / 崩溃快照时取文本。
 */

import { DiagEvent, DIAG_CAP_STANDARD, DIAG_EVENT_EST_BYTES } from './DiagTypes';

export class DiagRecorder {
  private buf: DiagEvent[] = [];
  private cap: number = DIAG_CAP_STANDARD;
  /** 下一个写入位置（未满时等于 count） */
  private head: number = 0;
  /** 有效条数 */
  private count: number = 0;
  private droppedCount: number = 0;
  private t0: number = Date.now();

  /** 重置（切换开关 / 清空时调用） */
  reset(cap: number): void {
    this.cap = Math.max(1, cap);
    this.buf = new Array<DiagEvent>(this.cap);
    this.head = 0;
    this.count = 0;
    this.droppedCount = 0;
    this.t0 = Date.now();
  }

  /**
   * 调整容量（切换级别）：**保留已有数据**，只改后续上限。
   * 新容量小于当前条数时，保留最近 cap 条。
   */
  setCap(cap: number): void {
    const next: number = Math.max(1, cap);
    if (next === this.cap) {
      return;
    }
    const all: DiagEvent[] = this.snapshot();
    const keep: number = Math.min(all.length, next);
    const tail: DiagEvent[] = all.slice(all.length - keep);
    this.cap = next;
    this.buf = new Array<DiagEvent>(this.cap);
    for (let i: number = 0; i < keep; i++) {
      this.buf[i] = tail[i];
    }
    this.count = keep;
    this.head = keep % this.cap;
  }

  /** 写入一条（关闭时调用方已短路，这里不再判断） */
  push(cat: string, n: string, d?: string): void {
    const ev: DiagEvent = { t: Date.now() - this.t0, cat: cat, n: n };
    if (d !== undefined && d.length > 0) {
      ev.d = d;
    }
    if (this.count < this.cap) {
      this.buf[this.count] = ev;
      this.count++;
      this.head = this.count % this.cap;
    } else {
      this.buf[this.head] = ev;
      this.head = (this.head + 1) % this.cap;
      this.droppedCount++;
    }
  }

  /** 按时间顺序取出全部有效事件（拷贝） */
  snapshot(): DiagEvent[] {
    const out: DiagEvent[] = [];
    if (this.count < this.cap) {
      for (let i: number = 0; i < this.count; i++) {
        out.push(this.buf[i]);
      }
      return out;
    }
    for (let i: number = 0; i < this.count; i++) {
      out.push(this.buf[(this.head + i) % this.cap]);
    }
    return out;
  }

  /** 最近 keep 条（崩溃快照用） */
  tail(keep: number): DiagEvent[] {
    const all: DiagEvent[] = this.snapshot();
    return all.length <= keep ? all : all.slice(all.length - keep);
  }

  size(): number {
    return this.count;
  }

  /** 体积估算（字节）：状态行展示与 20MB 上限判断 */
  byteSize(): number {
    return this.count * DIAG_EVENT_EST_BYTES;
  }

  dropped(): number {
    return this.droppedCount;
  }

  clear(): void {
    this.reset(this.cap);
  }

  /**
   * 序列化为 JSONL：首行环境，后续每行一条事件。
   * `headEnv` 由 DiagEnv 生成（已是 JSON 字符串）。
   */
  toJsonl(headEnv: string): string {
    const lines: string[] = [];
    lines.push(headEnv);
    const all: DiagEvent[] = this.snapshot();
    for (let i: number = 0; i < all.length; i++) {
      lines.push(JSON.stringify(all[i]));
    }
    return lines.join('\n') + '\n';
  }

  /** 只序列化事件（崩溃快照追加到 crash log 用，不带 env） */
  eventsToJsonl(events: DiagEvent[]): string {
    const lines: string[] = [];
    for (let i: number = 0; i < events.length; i++) {
      lines.push(JSON.stringify(events[i]));
    }
    return lines.length > 0 ? lines.join('\n') + '\n' : '';
  }
}
