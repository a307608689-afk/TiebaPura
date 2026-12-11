/*
 * TiebaPura - 诊断日志：类型与常量
 * 方案见 docs/03-performance/诊断日志采集与导出方案.md
 *
 * ArkTS 约束：**不支持索引签名**（`[key: string]: T`），故事件附加数据用预格式化字符串
 * （`k=v&k=v`）而不是嵌套对象；环境信息用显式 interface，可安全 JSON.stringify。
 */

/** 采集级别：标准（默认）/ 详细 */
export enum DiagLevel {
  Standard = 0,
  Detailed = 1
}

/** hilog tag：便于真机 `hilog | grep DIAG` 过滤 */
export const DIAG_TAG: string = 'DIAG';

/** 标准容量（条）：约 0.8MB */
export const DIAG_CAP_STANDARD: number = 4000;
/** 详细容量（条）：约 4MB */
export const DIAG_CAP_DETAILED: number = 20000;
/** 单文件体积上限（20MB）：超出截断最旧并提示 */
export const DIAG_MAX_BYTES: number = 20 * 1024 * 1024;
/** 崩溃时随 crash log 追加的最近事件条数 */
export const DIAG_CRASH_SNAPSHOT_KEEP: number = 200;
/** 开启后自动关闭（30 分钟） */
export const DIAG_AUTO_OFF_MS: number = 30 * 60 * 1000;
/** 单条事件体积估算（字节），用于状态行与上限判断 */
export const DIAG_EVENT_EST_BYTES: number = 200;

/** 持久化键（走 CacheManager / Preferences） */
export const DIAG_KEY_ENABLED: string = 'diag_enabled';
export const DIAG_KEY_LEVEL: string = 'diag_level';
export const DIAG_KEY_LAST_EXPORT: string = 'diag_last_export';
/** 上次异常退出待提示（由 EntryAbility §CRASHGUARD 写入，用户导出后清除） */
export const DIAG_KEY_CRASH_PENDING: string = 'diag_crash_pending_ts';

/** 事件类别 */
export const DIAG_CAT_ENV: string = 'env';
export const DIAG_CAT_SCENE: string = 'scene';
export const DIAG_CAT_FRAME: string = 'frame';
export const DIAG_CAT_REQ: string = 'req';
export const DIAG_CAT_DATA: string = 'data';
export const DIAG_CAT_IMG: string = 'img';
export const DIAG_CAT_ERR: string = 'err';
export const DIAG_CAT_UI: string = 'ui';

/** 单条事件 */
export interface DiagEvent {
  /** 启动后相对毫秒（省体积） */
  t: number;
  /** 类别（见 DIAG_CAT_*） */
  cat: string;
  /** 事件名 */
  n: string;
  /** 附加数据：`k=v&k=v` 预格式化字符串（ArkTS 不支持索引签名，故不嵌套） */
  d?: string;
}

/** 环境信息：文件首行，一次性 */
export interface DiagEnvInfo {
  model: string;
  productModel: string;
  api: number;
  app: string;
  /** 屏宽 / 高（vp） */
  w: number;
  h: number;
  density: number;
  /** 窗口宽 / 高（vp，由页面 onAreaChange 回填） */
  winW: number;
  winH: number;
  landscape: boolean;
  wideBar: boolean;
  wideForm: boolean;
  largeFold: boolean;
  bootTs: number;
}
