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

import { CacheManager } from '../cache/CacheManager';
import { CACHE_KEY } from '../common/Constants';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG: string = 'WriteGuard';

/** 发布类型：主楼/楼层回复、楼中楼回复、带图回复（图片类间隔更保守） */
export type WriteKind = 'reply' | 'comment' | 'image';

/** 间隔档位（毫秒） */
export const REPLY_INTERVAL_OFF: number = 0;
export const REPLY_INTERVAL_8S: number = 8000;
export const REPLY_INTERVAL_15S: number = 15000;

/** 单日发送上限（远高于正常使用，只拦脚本式批量） */
const DAILY_CAP: number = 50;
/** 完全相同的同帖同楼层内容去重窗口 */
const DUP_WINDOW_MS: number = 10 * 60 * 1000;
/** 连续风控失败对应的冷却时长（分钟）：第 1/2/3 次失败 */
const COOLDOWN_MINUTES: number[] = [5, 15, 60];
/** 图片类发布的间隔下限（ms）：多图/连续带图回复比纯文字更慢 */
const IMAGE_MIN_INTERVAL_MS: number = 15000;
/** 「操作太频繁」类错误的直接冷却时长（分钟） */
const FREQUENT_COOLDOWN_MINUTES: number = 15;
/** 风控类错误识别（服务端错误文案已是人话，按文案分类，零跨模块耦合） */
const RISK_PATTERN: RegExp = /验证码|风控|拦截|频繁|禁言|敏感|审核|不适当|广告/;
/** 登录凭证失效（tbs 过期/被刷新）：不是风控，但需要放行「立即重试」 */
const AUTH_PATTERN: RegExp = /登录凭证|tbs/i;

/**
 * 闸门持久化状态（单一 JSON 键，跨重启保留冷却与当日计数）。
 * 刻意不按账号分：同一设备上频繁切换账号批量回复本身就是高危行为。
 */
interface GuardState {
  /** 记账日（yyyy-MM-dd）：跨日清零 count */
  day: string;
  /** 当日已发送条数 */
  count: number;
  /** 上一次成功记账的发送时刻 */
  lastAt: number;
  /** 冷却截止时刻（0 = 无冷却） */
  cooldownUntil: number;
  /** 连续风控失败次数（成功清零） */
  failStreak: number;
  /** 上一条内容指纹（tid|pid|长度|前缀） */
  lastKey: string;
  /** 上一条内容指纹的发送时刻 */
  lastKeyAt: number;
}

/**
 * 写操作闸门（2026-12-06 回帖防封）。
 *
 * 【接入约定】所有「发布内容」的入口都必须显式过闸：
 *   发布前 await acquire(...)（不通过会抛 Error，文案直接进调用方现有 toast 通道）；
 *   结果出来后 await settle(kind, ok, 错误文案)（风控类失败才进冷却）。
 * 当前唯一接入点：ReplySheet.publish（主楼/楼层/带图/楼中楼四个分支共用）。
 * 新增发布入口（如批量回复、转发）时必须在**发起网络请求之前**接入，否则闸门对该入口无效。
 *
 * 【设计边界】
 * - 只拦「高频 / 重复内容 / 风控后继续重试」三类高危行为；正常单条回复完全无感。
 * - 失败不计入配额、不占用间隔（请求没发出去就不该惩罚用户）；仅风控类失败进冷却。
 * - 缓存不可用时降级为纯内存状态，绝不因持久化失败阻断发布。
 */
export class WriteGuard {
  private static instance: WriteGuard | null = null;

  private state: GuardState = {
    day: '',
    count: 0,
    lastAt: 0,
    cooldownUntil: 0,
    failStreak: 0,
    lastKey: '',
    lastKeyAt: 0,
  };
  /** 当前生效的最小间隔（ms；0 = 关闭间隔，只保留冷却与去重） */
  private intervalMs: number = REPLY_INTERVAL_8S;
  /** 持久化状态是否已加载（懒加载一次，之后常驻内存） */
  private loaded: boolean = false;
  private loading: Promise<void> | null = null;

  static getInstance(): WriteGuard {
    if (WriteGuard.instance === null) {
      WriteGuard.instance = new WriteGuard();
    }
    return WriteGuard.instance;
  }

  /** 首次使用前懒加载持久化状态；并发调用合流为一次 */
  async init(): Promise<void> {
    if (this.loaded) {
      return;
    }
    if (this.loading !== null) {
      await this.loading;
      return;
    }
    this.loading = this.load();
    try {
      await this.loading;
    } finally {
      this.loading = null;
    }
  }

  /** 当前间隔（ms），供设置页显示 */
  getIntervalMs(): number {
    return this.intervalMs;
  }

  /** 设置页改档：只改内存 + 落盘，下一次发布立即生效 */
  setIntervalMs(ms: number): void {
    let next: number = REPLY_INTERVAL_8S;
    if (ms === REPLY_INTERVAL_OFF) {
      next = REPLY_INTERVAL_OFF;
    } else if (ms === REPLY_INTERVAL_15S) {
      next = REPLY_INTERVAL_15S;
    }
    this.intervalMs = next;
    CacheManager.getInstance().put(CACHE_KEY.REPLY_SEND_INTERVAL, `${Math.round(next / 1000)}`)
      .catch(() => { /* 落盘失败只影响下次启动，内存值本会话仍生效 */ });
  }

  /**
   * 发布前闸门。判定顺序：冷却 → 日上限 → 最小间隔 → 同内容去重 → 通过记账。
   * 不通过直接抛 Error（中文文案由调用方 toast 展示）。
   */
  async acquire(kind: WriteKind, tid: string, pid: string, content: string): Promise<void> {
    await this.init();
    this.rollDay();
    const now: number = Date.now();

    if (this.state.cooldownUntil > now) {
      const mins: number = Math.max(1, Math.ceil((this.state.cooldownUntil - now) / 60000));
      throw new Error(`已暂停发送，请 ${mins} 分钟后再试（保护账号）`);
    }

    if (this.state.count >= DAILY_CAP) {
      throw new Error(`今天已发送 ${this.state.count} 条回复，已达本地上限，请明天再试`);
    }

    const interval: number = this.intervalFor(kind);
    if (interval > 0 && this.state.lastAt > 0) {
      const wait: number = this.state.lastAt + interval - now;
      if (wait > 0) {
        throw new Error(`发送太快，请 ${Math.max(1, Math.ceil(wait / 1000))} 秒后再试`);
      }
    }

    const key: string = this.fingerprint(tid, pid, content);
    if (this.state.lastKey.length > 0 && this.state.lastKey === key
      && now - this.state.lastKeyAt < DUP_WINDOW_MS) {
      throw new Error('刚刚发过相同内容，请勿重复发送');
    }

    // 通过：记账并落盘（CacheManager 内部 300ms 防抖 flush）
    this.state.count += 1;
    this.state.lastAt = now;
    this.state.lastKey = key;
    this.state.lastKeyAt = now;
    this.state.day = this.todayKey();
    await this.persist();
    hilog.info(0x0000, TAG, 'acquire pass kind=%{public}s count=%{public}d', kind, this.state.count);
  }

  /**
   * 结果回报。
   * 成功：清零失败计数与冷却。
   * 失败：回滚配额与间隔（请求没发出去不该惩罚用户）；风控类失败按次数进冷却 5/15/60 分钟，
   *      「操作太频繁」直接 15 分钟；登录凭证失效额外清内容指纹（允许立刻原样重试）。
   */
  async settle(kind: WriteKind, ok: boolean, detail: string): Promise<void> {
    await this.init();
    const now: number = Date.now();
    const text: string = detail ?? '';

    if (ok) {
      this.state.failStreak = 0;
      this.state.cooldownUntil = 0;
      await this.persist();
      return;
    }

    // 失败回滚：不占日配额、不占发送间隔（否则「凭证更新后请再点一次」会立刻被间隔挡住）
    if (this.state.count > 0) {
      this.state.count -= 1;
    }
    this.state.lastAt = 0;
    if (AUTH_PATTERN.test(text)) {
      // 明确未发出（tbs/登录态问题）：清内容指纹，允许原样立即重试
      this.state.lastKey = '';
      this.state.lastKeyAt = 0;
    }

    if (!RISK_PATTERN.test(text)) {
      // 网络/参数类失败：请求未到服务端，不进冷却
      hilog.info(0x0000, TAG, 'settle non-risk fail kind=%{public}s msg=%{public}s',
        kind, text.substring(0, 60));
      await this.persist();
      return;
    }

    if (/频繁/.test(text)) {
      this.state.cooldownUntil = now + FREQUENT_COOLDOWN_MINUTES * 60 * 1000;
      this.state.failStreak = 0;
    } else {
      this.state.failStreak += 1;
      const idx: number = Math.min(this.state.failStreak, COOLDOWN_MINUTES.length) - 1;
      const mins: number = COOLDOWN_MINUTES[idx];
      this.state.cooldownUntil = now + mins * 60 * 1000;
    }
    await this.persist();
    hilog.warn(0x0000, TAG, 'settle risk fail kind=%{public}s streak=%{public}d cooldownUntil=%{public}d',
      kind, this.state.failStreak, this.state.cooldownUntil);
  }

  // ===== 内部实现 =====

  private async load(): Promise<void> {
    let raw: string | undefined = undefined;
    let iv: string | undefined = undefined;
    try {
      raw = await CacheManager.getInstance().get(CACHE_KEY.WRITE_GUARD_STATE);
      iv = await CacheManager.getInstance().get(CACHE_KEY.REPLY_SEND_INTERVAL);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'load fail, fallback memory only: %{public}s', (e as Error).message ?? '');
    }
    if (typeof iv === 'string') {
      const sec: number = Number(iv);
      if (sec === 0) {
        this.intervalMs = REPLY_INTERVAL_OFF;
      } else if (sec === 15) {
        this.intervalMs = REPLY_INTERVAL_15S;
      } else {
        this.intervalMs = REPLY_INTERVAL_8S;
      }
    }
    if (typeof raw === 'string' && raw.length > 0) {
      this.fromJson(raw);
    }
    this.rollDay();
    this.loaded = true;
  }

  /** JSON 回填（字段逐个做类型/数值防御，损坏数据按初始态处理） */
  private fromJson(raw: string): void {
    try {
      const o = JSON.parse(raw) as Record<string, Object>;
      this.state.day = typeof o.day === 'string' ? o.day as string : '';
      this.state.count = this.num(o.count);
      this.state.lastAt = this.num(o.lastAt);
      this.state.cooldownUntil = this.num(o.cooldownUntil);
      this.state.failStreak = this.num(o.failStreak);
      this.state.lastKey = typeof o.lastKey === 'string' ? o.lastKey as string : '';
      this.state.lastKeyAt = this.num(o.lastKeyAt);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'state json broken, reset: %{public}s', (e as Error).message ?? '');
      this.state = { day: '', count: 0, lastAt: 0, cooldownUntil: 0, failStreak: 0, lastKey: '', lastKeyAt: 0 };
    }
  }

  private num(v: Object | undefined): number {
    if (typeof v !== 'number') {
      return 0;
    }
    const n: number = v as number;
    return Number.isFinite(n) ? n : 0;
  }

  private async persist(): Promise<void> {
    try {
      await CacheManager.getInstance().put(CACHE_KEY.WRITE_GUARD_STATE, JSON.stringify(this.state));
    } catch (e) {
      // 落盘失败不阻断发布（本会话内存值仍生效）
      hilog.warn(0x0000, TAG, 'persist fail: %{public}s', (e as Error).message ?? '');
    }
  }

  /** 跨日清零当日计数（冷却不受跨日影响，仍按截止时刻生效） */
  private rollDay(): void {
    const today: string = this.todayKey();
    if (this.state.day !== today) {
      this.state.day = today;
      this.state.count = 0;
      // 内容指纹窗口只有 10 分钟，跨日保留无意义
      this.state.lastKey = '';
      this.state.lastKeyAt = 0;
    }
  }

  private intervalFor(kind: WriteKind): number {
    if (this.intervalMs <= 0) {
      return 0;
    }
    return kind === 'image' ? Math.max(this.intervalMs, IMAGE_MIN_INTERVAL_MS) : this.intervalMs;
  }

  /** 内容指纹：正文只取前 120 字，避免把上万字塞进持久化状态 */
  private fingerprint(tid: string, pid: string, content: string): string {
    const body: string = (content ?? '').trim();
    return `${tid}|${pid}|${body.length}|${body.substring(0, 120)}`;
  }

  private todayKey(): string {
    const d: Date = new Date();
    const m: number = d.getMonth() + 1;
    const day: number = d.getDate();
    return `${d.getFullYear()}-${m < 10 ? '0' : ''}${m}-${day < 10 ? '0' : ''}${day}`;
  }
}
