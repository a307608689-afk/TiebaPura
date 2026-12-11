/*
 * TiebaPura - 诊断日志：统一门面
 *
 * 铁律（方案 §9）：
 * - **所有入口首行 `if (!DiagBeacon.enabled) return;`** —— 关闭时零开销，且不拼字符串；
 * - 运行期不落盘（只在 `exportJsonl` / `crashSnapshot` 时做同步 IO）；
 * - 崩溃链路**不在这里注册** `errorManager`：复用 `EntryAbility` 既有 §CRASHGUARD，
 *   它已在 `recordGlobalError` 里做同步落盘，这里只提供 `crashSnapshot()` 文本。
 */

import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog, hidebug } from '@kit.PerformanceAnalysisKit';
import { CacheManager } from '../../cache/CacheManager';
import {
  DiagLevel, DiagEvent,
  DIAG_TAG, DIAG_CAP_STANDARD, DIAG_CAP_DETAILED, DIAG_CRASH_SNAPSHOT_KEEP,
  DIAG_AUTO_OFF_MS, DIAG_EVENT_EST_BYTES, DIAG_MAX_BYTES,
  DIAG_KEY_ENABLED, DIAG_KEY_LEVEL, DIAG_KEY_LAST_EXPORT, DIAG_KEY_CRASH_PENDING,
  DIAG_CAT_SCENE, DIAG_CAT_ERR
} from './DiagTypes';
import { DiagRecorder } from './DiagRecorder';
import { DiagEnv } from './DiagEnv';
import { DiagFrameSampler } from './DiagFrameSampler';
import { PerfTrace } from '../PerfTrace';

export class DiagBeacon {
  /** 总开关：关闭时所有入口直接 return（零开销） */
  static enabled: boolean = false;
  static level: DiagLevel = DiagLevel.Standard;

  private static recorder: DiagRecorder = new DiagRecorder();
  private static cache: CacheManager | null = null;
  private static filesDir: string = '';
  private static autoOffAt: number = 0;
  private static inited: boolean = false;

  // ===== P1 帧采样（2026-12-11）=====
  /** 当前页面标签（由 `scene/enter` 维护），供长帧事件归因 */
  private static lastPage: string = '';
  /** 帧采样器（首次开启诊断时创建） */
  private static frameSampler: DiagFrameSampler | null = null;

  /** 长帧场景标签：页面 / 是否滚动（`PerfTrace` 已有滚动活跃判定，不新增埋点） */
  private static sceneTag(): string {
    const page: string = DiagBeacon.lastPage.length > 0 ? DiagBeacon.lastPage : 'unknown';
    const scroll: string = PerfTrace.isScrollingRecent(300) ? 'scroll' : 'idle';
    return `${page}/${scroll}`;
  }

  /** 按开关状态启停帧采样（关闭时不留回调） */
  private static syncFrameSampler(): void {
    if (DiagBeacon.enabled) {
      if (DiagBeacon.frameSampler === null) {
        DiagBeacon.frameSampler = new DiagFrameSampler(
          (ms: number, scene: string, run: number): void => {
            DiagBeacon.recorder.push('frame', 'long', `ms=${ms}&scene=${DiagBeacon.esc(scene)}&run=${run}`);
          },
          (frames: number, longCount: number, maxMs: number): void => {
            DiagBeacon.recorder.push('frame', 'stat', `frames=${frames}&long=${longCount}&max=${maxMs}`);
          },
          (): string => DiagBeacon.sceneTag()
        );
      }
      DiagBeacon.frameSampler.setVerbose(DiagBeacon.level === DiagLevel.Detailed);
      DiagBeacon.frameSampler.start();
    } else if (DiagBeacon.frameSampler !== null) {
      DiagBeacon.frameSampler.stop();
    }
  }

  // ===== 生命周期 =====

  /** 应用启动调用一次（`EntryAbility.onCreate`，fire-and-forget） */
  static async init(ctx: common.UIAbilityContext): Promise<void> {
    if (DiagBeacon.inited) {
      return;
    }
    DiagBeacon.inited = true;
    try {
      DiagBeacon.filesDir = ctx.filesDir;
      const cache: CacheManager = CacheManager.getInstance();
      await cache.init(ctx);
      DiagBeacon.cache = cache;
      const en: string | undefined = await cache.get(DIAG_KEY_ENABLED);
      const lv: string | undefined = await cache.get(DIAG_KEY_LEVEL);
      DiagBeacon.level = lv === '1' ? DiagLevel.Detailed : DiagLevel.Standard;
      DiagBeacon.enabled = en === '1';
      DiagBeacon.recorder.reset(DiagBeacon.capOf(DiagBeacon.level));
      hilog.info(0x0000, DIAG_TAG,
        '[DIAG] init enabled=%{public}d level=%{public}d filesDir=%{public}s',
        DiagBeacon.enabled ? 1 : 0, DiagBeacon.level, DiagBeacon.filesDir);
      if (DiagBeacon.enabled) {
        DiagBeacon.armAutoOff();
        DiagBeacon.scene('start', `level=${DiagBeacon.level}`);
        DiagBeacon.syncFrameSampler();
      }
    } catch (e) {
      hilog.error(0x0000, DIAG_TAG, '[DIAG] init failed: %{public}s', JSON.stringify(e));
    }
  }

  private static capOf(level: DiagLevel): number {
    return level === DiagLevel.Detailed ? DIAG_CAP_DETAILED : DIAG_CAP_STANDARD;
  }

  /** 30 分钟自动关闭（方案 §6） */
  private static armAutoOff(): void {
    DiagBeacon.autoOffAt = Date.now() + DIAG_AUTO_OFF_MS;
    setTimeout((): void => {
      if (DiagBeacon.enabled && Date.now() >= DiagBeacon.autoOffAt) {
        DiagBeacon.setEnabled(false, true);
      }
    }, DIAG_AUTO_OFF_MS + 500);
  }

  /** 开关（持久化 + 立即生效） */
  static async setEnabled(on: boolean, byAutoOff: boolean = false): Promise<void> {
    DiagBeacon.enabled = on;
    if (on) {
      DiagBeacon.recorder.reset(DiagBeacon.capOf(DiagBeacon.level));
      DiagBeacon.armAutoOff();
      DiagBeacon.scene('start', `level=${DiagBeacon.level}auto=${byAutoOff ? 1 : 0}`);
    } else {
      DiagBeacon.scene('stop', byAutoOff ? 'autoOff=1' : '');
    }
    // 帧采样跟随开关（关闭时立即注销回调，不留后台开销）
    DiagBeacon.syncFrameSampler();
    const cache: CacheManager | null = DiagBeacon.cache;
    if (cache !== null) {
      try {
        await cache.put(DIAG_KEY_ENABLED, on ? '1' : '0');
      } catch (_) { /* 持久化失败不阻断 */ }
    }
    hilog.info(0x0000, DIAG_TAG, '[DIAG] setEnabled=%{public}d auto=%{public}d', on ? 1 : 0, byAutoOff ? 1 : 0);
  }

  /** 级别切换：保留已有数据，只改后续上限（方案 §15.1 #3） */
  static async setLevel(level: DiagLevel): Promise<void> {
    DiagBeacon.level = level;
    DiagBeacon.recorder.setCap(DiagBeacon.capOf(level));
    // 详细级别才输出每秒聚合（标准只记长帧，体积更省）
    if (DiagBeacon.frameSampler !== null) {
      DiagBeacon.frameSampler.setVerbose(level === DiagLevel.Detailed);
    }
    const cache: CacheManager | null = DiagBeacon.cache;
    if (cache !== null) {
      try {
        await cache.put(DIAG_KEY_LEVEL, level === DiagLevel.Detailed ? '1' : '0');
      } catch (_) { /* 同上 */ }
    }
  }

  // ===== 写入入口（全部首行短路）=====

  static scene(n: string, d?: string): void {
    if (!DiagBeacon.enabled) {
      return;
    }
    // 维护页面标签（供长帧归因）：从 `enter` 事件的 `page=` 里取
    if (n === 'enter' && d !== undefined) {
      const idx: number = d.indexOf('page=');
      if (idx >= 0) {
        const rest: string = d.substring(idx + 5);
        const end: number = rest.indexOf('&');
        DiagBeacon.lastPage = end > 0 ? rest.substring(0, end) : rest;
      }
      // §DIAG（P3）：内存水位（仅详细级别，页面进入时一次；getPss 读 /proc，耗时 < 1ms）
      if (DiagBeacon.level === DiagLevel.Detailed) {
        try {
          const pssKb: number = Number(hidebug.getPss());
          DiagBeacon.recorder.push('mem', 'pss', `kb=${pssKb}&page=${DiagBeacon.esc(DiagBeacon.lastPage)}`);
          hilog.info(0x0000, DIAG_TAG, '[DIAG] mem pss=%{public}dkb page=%{public}s', pssKb, DiagBeacon.lastPage);
        } catch (e) {
          // 取不到内存不影响主流程；留一行日志便于排查（hidebug 在部分设备/版本可能受限）
          hilog.warn(0x0000, DIAG_TAG, '[DIAG] mem pss failed: %{public}s', JSON.stringify(e));
        }
      }
    }
    DiagBeacon.recorder.push(DIAG_CAT_SCENE, n, d);
  }

  static event(cat: string, n: string, d?: string): void {
    if (!DiagBeacon.enabled) {
      return;
    }
    DiagBeacon.recorder.push(cat, n, d);
  }

  static error(msg: string, stack: string): void {
    if (!DiagBeacon.enabled) {
      return;
    }
    const brief: string = stack.length > 600 ? stack.substring(0, 600) : stack;
    DiagBeacon.recorder.push(DIAG_CAT_ERR, 'js', `msg=${DiagBeacon.esc(msg)}&stack=${DiagBeacon.esc(brief)}`);
  }

  /** 窗口尺寸回填（页面 onAreaChange 调用；关闭时零成本） */
  static updateWindow(w: number, h: number): void {
    if (!DiagBeacon.enabled) {
      return;
    }
    DiagEnv.updateWindow(w, h);
  }

  /** `k=v` 值里的分隔符转义（避免破坏解析） */
  private static esc(v: string): string {
    return v.replace(/&/g, ' ').replace(/=/g, ':').replace(/\n/g, ' ');
  }

  // ===== 读取 =====

  static size(): number {
    return DiagBeacon.recorder.size();
  }

  static byteSize(): number {
    return DiagBeacon.recorder.byteSize();
  }

  static dropped(): number {
    return DiagBeacon.recorder.dropped();
  }

  static lastExport(): string {
    return DiagBeacon.lastExportTs;
  }

  private static lastExportTs: string = '';

  static setLastExport(ts: string): void {
    DiagBeacon.lastExportTs = ts;
  }

  static clear(): void {
    DiagBeacon.recorder.reset(DiagBeacon.capOf(DiagBeacon.level));
    hilog.info(0x0000, DIAG_TAG, '[DIAG] cleared');
  }

  // ===== 崩溃快照（供 EntryAbility §CRASHGUARD 同步调用）=====

  /** 最近 N 条事件的 JSONL 文本（不含 env）；关闭时返回空串 */
  static crashSnapshot(): string {
    if (!DiagBeacon.enabled) {
      return '';
    }
    try {
      const events: DiagEvent[] = DiagBeacon.recorder.tail(DIAG_CRASH_SNAPSHOT_KEEP);
      return DiagBeacon.recorder.eventsToJsonl(events);
    } catch (_) {
      return '';
    }
  }

  // ===== 导出 =====

  /**
   * 导出 JSONL 到沙箱 `filesDir/diagnostics/diag_<ts>.jsonl`，返回绝对路径。
   * 导出成功后**默认清空缓冲**（方案 §15.1 #5），并记录最近导出时间。
   */
  static async exportJsonl(): Promise<string> {
    const content: string = DiagBeacon.peekJsonl();
    if (content.length === 0) {
      return '';
    }
    const ts: string = DiagBeacon.stamp();
    const dir: string = `${DiagBeacon.filesDir}/diagnostics`;
    try {
      fileIo.mkdirSync(dir, true);
    } catch (_) { /* 已存在 */ }
    const path: string = `${dir}/diag_${ts}.jsonl`;
    const f: fileIo.File = fileIo.openSync(path,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(f.fd, content);
    } finally {
      fileIo.closeSync(f);
    }
    DiagBeacon.consume();
    hilog.info(0x0000, DIAG_TAG, '[DIAG] exported path=%{public}s bytes=%{public}d',
      path, content.length);
    return path;
  }

  /**
   * 生成 JSONL 文本（供 UI 层经 Picker 写入「下载」目录），并清空缓冲、记录导出时间。
   * 与 `exportJsonl()` 的区别：不写沙箱（沙箱文件用户拿不到）。
   */
  /**
   * 生成 JSONL 文本但**不清空缓冲**（供 UI 先走 Picker，写盘成功后再 `consume()`）。
   * 这样用户在 Picker 里取消时数据不会丢（2026-12-11 修正：原实现在弹 Picker 前就清了缓冲）。
   * 空缓冲返回空串（避免生成「只有 env 行」的伪日志）。
   */
  static peekJsonl(): string {
    const events: number = DiagBeacon.recorder.size();
    if (events === 0) {
      hilog.info(0x0000, DIAG_TAG, '[DIAG] peekJsonl skipped: empty buffer');
      return '';
    }
    // 记录本次导出本身（文件里至少有这一条，也能看出导出时的缓冲规模）
    DiagBeacon.recorder.push(DIAG_CAT_SCENE, 'export', `size=${events}&level=${DiagBeacon.level}`);
    const head: string = DiagEnv.headLine(DiagBeacon.recorder.dropped(), DiagBeacon.level);
    let content: string = DiagBeacon.recorder.toJsonl(head);
    if (content.length > DIAG_MAX_BYTES) {
      const all: DiagEvent[] = DiagBeacon.recorder.snapshot();
      const keep: number = Math.max(100, Math.floor(all.length / 2));
      const tail: DiagEvent[] = all.slice(all.length - keep);
      content = head + '\n' + DiagBeacon.recorder.eventsToJsonl(tail);
    }
    hilog.info(0x0000, DIAG_TAG, '[DIAG] peekJsonl bytes=%{public}d events=%{public}d',
      content.length, events);
    // 镜像长度 3000：1200 时中段事件（mem / data）常被截掉，联调看不到
    const mirror: string = content.length > 3000 ? content.substring(0, 3000) : content;
    hilog.info(0x0000, DIAG_TAG, '[DIAG] head=%{public}s', mirror.replace(/\n/g, '\\n'));
    return content;
  }

  /** 写盘成功后调用：清空缓冲 + 记录导出时间 */
  static consume(): void {
    const ts: string = DiagBeacon.stamp();
    DiagBeacon.lastExportTs = ts;
    const cache: CacheManager | null = DiagBeacon.cache;
    if (cache !== null) {
      cache.put(DIAG_KEY_LAST_EXPORT, ts).catch((): void => {
      });
    }
    DiagBeacon.recorder.reset(DiagBeacon.capOf(DiagBeacon.level));
    hilog.info(0x0000, DIAG_TAG, '[DIAG] consumed ts=%{public}s', ts);
  }

  /** 兼容旧调用：生成 + 立即清空（沙箱导出路径用） */
  static buildJsonl(): string {
    const content: string = DiagBeacon.peekJsonl();
    if (content.length > 0) {
      DiagBeacon.consume();
    }
    return content;
  }

  /** 导出文件名（供 Picker 预填） */
  static suggestFileName(): string {
    return `diag_${DiagBeacon.stamp()}.jsonl`;
  }

  /** 上次异常退出待提示（由 EntryAbility 写入） */
  static async readCrashPending(): Promise<string> {
    const cache: CacheManager | null = DiagBeacon.cache;
    if (cache === null) {
      return '';
    }
    try {
      const v: string | undefined = await cache.get(DIAG_KEY_CRASH_PENDING);
      return v ?? '';
    } catch (_) {
      return '';
    }
  }

  static async clearCrashPending(): Promise<void> {
    const cache: CacheManager | null = DiagBeacon.cache;
    if (cache === null) {
      return;
    }
    try {
      await cache.put(DIAG_KEY_CRASH_PENDING, '');
    } catch (_) { /* 忽略 */ }
  }

  private static stamp(): string {
    const d: Date = new Date();
    const p = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}_${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
  }
}
