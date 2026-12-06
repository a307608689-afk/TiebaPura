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

import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HttpClient, BizError } from '../network/HttpClient';

const TAG: string = 'WebDav';

/**
 * WebDAV 协议客户端（收藏分类坚果云同步 §4.2）。
 * 协议与 WebDAV 服务无关：端点由「服务器地址」设置项传入（缺省坚果云），
 * 群晖 / InfiniCloud / Alist / NextCloud 等任意 WebDAV 网盘均可替换。
 */

/**
 * 错误分类（方案 §4.2）：
 *  auth    = 401/403（应用密码错误 / 账号错误）
 *  notfound= 404（文件或目录不存在，调用方可触发 MKCOL）
 *  network = rcp 抛出的连接/超时类异常
 *  server  = 其余 4xx/5xx
 */
export type DavErrKind = 'auth' | 'network' | 'server' | 'notfound';

/** WebDAV 协议错误：kind 供 UI 分文案，status 保留原始状态码（network 时为 0） */
export class DavError extends Error {
  kind: DavErrKind;
  status: number;

  constructor(kind: DavErrKind, status: number, message: string) {
    super(message);
    this.kind = kind;
    this.status = status;
    this.name = 'DavError';
  }
}

/**
 * WebDAV 协议客户端（收藏分类坚果云同步 §4.2）。
 *
 * 设计要点：
 * - 只依赖 HttpClient.requestCustom（不注入贴吧 Cookie/Referer，凭据不出域）；
 * - 成功 = 2xx（含 207 Multi-Status）。「测试连接」只依赖 2xx 状态即可判定（PROPFIND Depth:0
 *   有响应即目录存在且认证通过），无需解析 207 body——如未来要列目录，再对 body 做
 *   「是否含 href」级最小解析即可；
 * - MKCOL 幂等：坚果云对已存在目录返回 405（Method Not Allowed），内部吞掉按成功处理；
 * - 同步载荷为纯 JSON 小文件（分类千级条目 + 表情 ≤100 条），复用接口 Session 的
 *   15s connect / 30s transfer 超时档绰绰有余。
 */
export class WebDavClient {
  /** 缺省 WebDAV 端点（坚果云；设置页「服务器地址」可换成任意 WebDAV 网盘） */
  static readonly DEFAULT_SERVER: string = 'https://dav.jianguoyun.com/dav/';

  /** 服务器地址收敛：trim、空回缺省、裸域名补 https 前缀（容错）、保证以 / 结尾（拼接安全） */
  static normalizeServer(server: string): string {
    let s: string = (server ?? '').trim();
    if (s.length === 0) {
      s = WebDavClient.DEFAULT_SERVER;
    }
    if (!s.startsWith('http')) {
      s = `https://${s}`;
    }
    if (!s.endsWith('/')) {
      s = `${s}/`;
    }
    return s;
  }

  /** Basic Auth 头值（坚果云：账号邮箱 + 应用密码，非登录密码；其它网盘按其说明） */
  static basicAuth(account: string, appPassword: string): string {
    const encoder = new util.TextEncoder();
    const raw: string = `${account}:${appPassword}`;
    return `Basic ${new util.Base64Helper().encodeToStringSync(encoder.encode(raw))}`;
  }

  /**
   * 路径编码：按 '/' 分段，各段 encodeURIComponent（中文目录/账号兼容），
   * 空段收敛（重复斜杠、首尾斜杠无害）。
   */
  static encodePath(path: string): string {
    return path.split('/').filter((s: string): boolean => s.length > 0)
      .map((s: string): string => encodeURIComponent(s)).join('/');
  }

  /** 完整文件 URL：server 为 WebDAV 根端点（空/裸域名自动收敛），dir 形如 '/TiebaPura/'，segments 为其下相对路径段 */
  static fileUrl(server: string, dir: string, segments: string[]): string {
    const path: string = WebDavClient.encodePath(`${dir}/${segments.join('/')}`);
    return `${WebDavClient.normalizeServer(server)}${path}`;
  }

  /**
   * 目录 URL（末尾补 '/'，MKCOL / PROPFIND 用）。
   * dir 为 '/' 或空 = 服务器根目录（normalizeServer 已保证尾斜杠），
   * 不再额外拼 '/'——否则拼出 /dav// 双斜杠，坚果云对双斜杠返回 404。
   */
  static dirUrl(server: string, dir: string): string {
    const path: string = WebDavClient.encodePath(dir);
    if (path.length === 0) {
      return WebDavClient.normalizeServer(server);
    }
    return `${WebDavClient.normalizeServer(server)}${path}/`;
  }

  /** 写文件（同步推送 / 全量上传）：body 为 JSON 文本 */
  static async put(url: string, body: string, auth: string): Promise<void> {
    await WebDavClient.request('PUT', url, body, auth);
  }

  /**
   * 读文件（同步拉取）。etag 传入时带 If-None-Match：远端未变返回 **null**（HTTP 304 短路，
   * 调用方改用本地缓存的载荷）；outEtag 回传本次响应 ETag（200 时为服务器新值、304 时为空串）。
   * 404 抛 DavError('notfound')——调用方视为「远端无数据」走全量推送。
   */
  static async get(url: string, auth: string, etag?: string, outEtag?: string[]): Promise<string | null> {
    try {
      const extra: Record<string, string> | undefined =
        (etag !== undefined && etag.length > 0) ? { 'If-None-Match': etag } : undefined;
      return await WebDavClient.request('GET', url, undefined, auth, extra, outEtag);
    } catch (e) {
      if (e instanceof BizError && e.code === 304) {
        return null; // 远端未变（If-None-Match 命中）
      }
      throw e as Error; // arkts-limited-throw：显式 Error 类型
    }
  }

  /** PROPFIND Depth:0 探目录（测试连接专用：2xx 即认证通过且目录可达） */
  static async propfind(url: string, auth: string): Promise<void> {
    await WebDavClient.request('PROPFIND', url, undefined, auth, { 'Depth': '0' });
  }

  /** MKCOL 建目录（幂等：201=新建；405=已存在，按成功处理） */
  static async mkcol(url: string, auth: string): Promise<void> {
    try {
      await WebDavClient.request('MKCOL', url, undefined, auth, undefined);
    } catch (e) {
      if (e instanceof BizError && e.code === 405) {
        return; // 目录已存在，幂等成功
      }
      throw e as Error; // arkts-limited-throw：显式 Error 类型
    }
  }

  /** DELETE（「清除云端同步数据」兜底用；404 视为已清空，幂等成功） */
  static async del(url: string, auth: string): Promise<void> {
    try {
      await WebDavClient.request('DELETE', url, undefined, auth, undefined);
    } catch (e) {
      if (e instanceof BizError && e.code === 404) {
        return; // 本来就没有，幂等成功
      }
      throw e as Error; // arkts-limited-throw：显式 Error 类型
    }
  }

  /**
   * 统一底层请求（含一次网络重试）：Authorization 必带；有 body 时附 JSON Content-Type；
   * extra 附加协议头（Depth/Overwrite 等）。
   * 成功返回响应文本；失败抛 DavError（auth/notfound/server 分类自 BizError.code，
   * rcp 网络异常归 network）。
   * **网络异常自动重试一次**（间隔 800ms）：rcp 网络层抛错（超时/连接/DNS）存在瞬时抖动，
   * 用户实测一轮 4 请求全挂但环境正常；服务器明确拒绝（4xx/5xx）不重试。
   */
  private static async request(method: string, url: string, body: string | undefined,
    auth: string, extra?: Record<string, string>, outEtag?: string[]): Promise<string> {
    try {
      return await WebDavClient.requestOnce(method, url, body, auth, extra, outEtag);
    } catch (e) {
      if (e instanceof DavError && e.kind === 'network') {
        hilog.warn(0x0000, TAG, '%{public}s network error, retry once: %{public}s', method, e.message);
        await new Promise<void>((resolve: () => void): void => {
          setTimeout((): void => resolve(), 800);
        });
        return await WebDavClient.requestOnce(method, url, body, auth, extra, outEtag);
      }
      throw e as Error; // arkts-limited-throw：显式 Error 类型
    }
  }

  private static async requestOnce(method: string, url: string, body: string | undefined,
    auth: string, extra?: Record<string, string>, outEtag?: string[]): Promise<string> {
    const headers: Record<string, string> = {
      'Authorization': auth,
    };
    if (body !== undefined) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
    }
    if (extra) {
      Object.keys(extra).forEach((key: string): void => {
        headers[key] = extra[key];
      });
    }
    const t0: number = Date.now();
    try {
      const text: string = await HttpClient.requestCustom(url, method, body, headers, outEtag);
      hilog.info(0x0000, TAG, '%{public}s %{public}s ok %{public}dms len=%{public}d',
        method, url, Date.now() - t0, text.length);
      return text;
    } catch (e) {
      if (e instanceof BizError) {
        const code: number = e.code;
        // 304（If-None-Match 命中 = 远端未变）原样透传原始 BizError 给 GET 调用方：
        // 不能走下方按状态段分类——304 < 400 会被误归 network 且丢失 BizError 类型
        if (code === 304) {
          throw e as Error;
        }
        let kind: DavErrKind = 'server';
        if (code === 401 || code === 403) {
          kind = 'auth';
        } else if (code === 404) {
          kind = 'notfound';
        } else if (code < 400 || code >= 600) {
          kind = 'network';
        }
        hilog.error(0x0000, TAG, '%{public}s %{public}s fail status=%{public}d kind=%{public}s',
          method, url, code, kind);
        throw new DavError(kind, code, `WebDAV ${method} HTTP ${code}`);
      }
      // rcp 网络异常（超时 / 连接失败 / 重定向等）：请求可能根本没到服务器
      const msg: string = (e as Error).message ?? 'network';
      hilog.error(0x0000, TAG, '%{public}s %{public}s network error: %{public}s', method, url, msg);
      throw new DavError('network', 0, msg);
    }
  }
}
