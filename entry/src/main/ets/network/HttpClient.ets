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

import { rcp } from '@kit.RemoteCommunicationKit';
import { http } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AuthManager } from '../service/AuthManager';
import { DiagBeacon } from '../common/diag/DiagBeacon';

const TAG: string = 'HttpClient';

/**
 * §IMGQ（2026-09-19）图片专用 Session 开关。
 * 背景：详情页楼层全量渲染（Scroll+Column+ForEach，见 ThreadDetail §弃用 WaterFlow 注释），
 * 进帖瞬间上百张图同时下载（实测单帖 17~27MB / 均值 152KB / 最大 3.84MB），
 * 与接口请求共用同一个 rcp Session → 实测接口耗时被拖到 3.5~5.0s（无竞争时 0.9s）。
 * 置 false 即回退「图片与接口共用一个 Session」（改造前行为），供真机 A/B 对照。
 */
const IMAGE_SEPARATE_SESSION: boolean = true;

/**
 * §PFTQ（2026-09-29）预取请求短超时开关。
 * 背景：所有接口请求共用 15s connect / 30s transfer 超时，而预取类请求（帖子详情预取、
 * 吧列表预取、feed 补货）语义是「失败即弃、页面打开时自行兜底」——弱网下它们挂满长超时
 * 只会白占连接池与内存。预取请求改走独立 Session：5s connect / 10s transfer 快速失败。
 * 置 false 即回退「预取与正常请求共用 Session/超时」（改造前行为），供 A/B 对照。
 */
const PREFETCH_SHORT_TIMEOUT: boolean = true;

/** 预取 Session 超时档：连接 5s / 传输 10s */
const PREFETCH_CONNECT_MS: number = 5000;
const PREFETCH_TRANSFER_MS: number = 10000;

/**
 * §NETQ 网络排队探针开关（2026-09-19，**临时诊断用，取证后整体删除**）。
 * 只打 4 类日志：图片洪峰起止 / 接口请求发出与完成时的在飞图片数，
 * 用于证实「图片洪峰是否与接口请求抢同一条会话」。零行为影响。
 */
const NETQ_PROBE: boolean = true;

/** 重定向探测结果 */
export interface RedirectResult {
  finalUrl: string;
  setCookies: string[];
}

/**
 * 统一网络请求封装：固定重定向上限、超时和业务错误映射。
 */
export class HttpClient {
  private static session: rcp.Session | null = null;
  private static imageSession: rcp.Session | null = null;
  private static prefetchSession: rcp.Session | null = null;

  // §NETQ：在飞图片请求数 / 本次洪峰峰值 / 累计张数 / 洪峰起点
  private static imgInflight: number = 0;
  private static imgPeak: number = 0;
  private static imgTotal: number = 0;
  private static imgFloodAt: number = 0;

  /** 两份 Session 共用同一套 transfer 配置（超时/重定向），保证 A/B 只差「是否独立连接池」 */
  private static newSession(): rcp.Session {
    return HttpClient.newSessionWithTimeout(15000, 30000);
  }

  private static newSessionWithTimeout(connectMs: number, transferMs: number): rcp.Session {
    return rcp.createSession({
      requestConfiguration: {
        transfer: {
          autoRedirect: true,
          maxAutoRedirects: 10,
          timeout: {
            connectMs: connectMs,
            transferMs: transferMs,
          },
        },
      },
    });
  }

  private static getSession(): rcp.Session {
    if (HttpClient.session === null) {
      HttpClient.session = HttpClient.newSession();
    }
    return HttpClient.session;
  }

  /**
   * 图片专用 Session（§IMGQ）：独立连接池，使后台图片下载洪峰不再挤占接口请求的排队位。
   * IMAGE_SEPARATE_SESSION=false 时直接复用接口 Session（改造前行为）。
   */
  private static getImageSession(): rcp.Session {
    if (!IMAGE_SEPARATE_SESSION) {
      return HttpClient.getSession();
    }
    if (HttpClient.imageSession === null) {
      HttpClient.imageSession = HttpClient.newSession();
    }
    return HttpClient.imageSession;
  }

  /**
   * 预取专用 Session（§PFTQ）：独立连接池 + 短超时档。
   * 预取请求语义是「失败即弃、页面打开时自行兜底」，弱网下快速失败释放资源，
   * 不会拖住正常接口请求的排队位。PREFETCH_SHORT_TIMEOUT=false 时复用接口 Session（改造前行为）。
   */
  private static getPrefetchSession(): rcp.Session {
    if (!PREFETCH_SHORT_TIMEOUT) {
      return HttpClient.getSession();
    }
    if (HttpClient.prefetchSession === null) {
      HttpClient.prefetchSession = HttpClient.newSessionWithTimeout(PREFETCH_CONNECT_MS, PREFETCH_TRANSFER_MS);
    }
    return HttpClient.prefetchSession;
  }

  // §NETQ 探针：图片请求进出计数（洪峰起点/终点各打一条，中间不打，避免上百行刷屏）
  private static probeImgBegin(): void {
    HttpClient.imgTotal++;
    HttpClient.imgInflight++;
    if (HttpClient.imgInflight > HttpClient.imgPeak) {
      HttpClient.imgPeak = HttpClient.imgInflight;
    }
    if (HttpClient.imgInflight === 1) {
      HttpClient.imgFloodAt = Date.now();
      console.info(`[NETQ] img-flood START`);
    }
  }

  private static probeImgEnd(): void {
    HttpClient.imgInflight--;
    if (HttpClient.imgInflight <= 0) {
      HttpClient.imgInflight = 0;
      console.info(`[NETQ] img-flood END total=${HttpClient.imgTotal} peak=${HttpClient.imgPeak} span=${Date.now() - HttpClient.imgFloodAt}ms`);
      HttpClient.imgPeak = 0;
      HttpClient.imgTotal = 0;
    }
  }

  private static buildHeaders(extra?: Record<string, string>, withCookie: boolean = true): Record<string, string> {
    // 先放入调用方传入的 headers（如 User-Agent、Content-Type），
    // 再用默认值填充缺失项，确保调用方自定义值不被覆盖
    const headers: Record<string, string> = {};
    if (extra) {
      Object.keys(extra).forEach((key: string) => {
        headers[key] = extra[key];
      });
    }
    // 仅在调用方未设置时才填充默认值
    if (!headers['User-Agent']) {
      headers['User-Agent'] = 'Mozilla/5.0 (Linux; HarmonyOS) AppleWebKit/537.36 Chrome/120 Safari/537.36';
    }
    if (!headers['Accept']) {
      headers['Accept'] = 'text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8';
    }
    if (!headers['Accept-Language']) {
      headers['Accept-Language'] = 'zh-CN,zh;q=0.9';
    }
    if (!headers['Referer']) {
      headers['Referer'] = 'https://tieba.baidu.com/';
    }
    // 注入 Cookie（含 BDUSS），确保写接口携带登录态；withCookie=false 时跳过（web 搜索游客态）
    const cookie = AuthManager.getInstance().getCookieHeader();
    if (withCookie && cookie.length > 0 && !headers['Cookie']) {
      headers['Cookie'] = cookie;
    }
    return headers;
  }

  static async get(url: string, extraHeaders?: Record<string, string>, withCookie: boolean = true): Promise<string> {
    return HttpClient.request(url, 'GET', undefined, extraHeaders, withCookie);
  }

  /**
   * 网络栈降级 GET（NetworkKit http，独立于 rcp 指纹）。
   * 用途：web 端点风控按请求指纹判空（success + 空数据 + blank_type:1）时，换栈重试。
   * 只给全站搜索用：2xx 返回响应原文；失败/非 2xx 返回 null（调用方沿用 rcp 原结果）。
   */
  static async httpStackGet(url: string, headers: Record<string, string>): Promise<string | null> {
    const httpRequest = http.createHttp();
    try {
      const response = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 30000,
      });
      if (response.responseCode >= 200 && response.responseCode < 300) {
        const data: Object = response.result as Object;
        return typeof data === 'string' ? data as string : '';
      }
      return null;
    } catch (e) {
      const biz = e as BusinessError;
      console.info(`[http-stack] GET fail url=${url} code=${biz.code ?? -1} msg=${biz.message ?? ''}`);
      return null;
    } finally {
      httpRequest.destroy();
    }
  }

  static async getBinary(url: string, extraHeaders?: Record<string, string>): Promise<ArrayBuffer> {
    return HttpClient.requestBinaryGet(url, extraHeaders);
  }

  static async postForm(url: string, formData: Record<string, string>, extraHeaders?: Record<string, string>): Promise<string> {
    const pairs: string[] = [];
    Object.keys(formData).forEach((key: string) => {
      pairs.push(`${encodeURIComponent(key)}=${encodeURIComponent(formData[key])}`);
    });
    const headers: Record<string, string> = {
      'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
    };
    if (extraHeaders) {
      Object.keys(extraHeaders).forEach((key: string) => {
        headers[key] = extraHeaders[key];
      });
    }
    // 注入 Cookie（含 BDUSS）等默认 headers，确保写接口携带登录态
    const mergedHeaders = HttpClient.buildHeaders(headers);
    return HttpClient.request(url, 'POST', pairs.join('&'), mergedHeaders);
  }

  static async postBinary(url: string, body: ArrayBuffer, extraHeaders?: Record<string, string>): Promise<string> {
    const headers: Record<string, string> = {
      'Content-Type': 'application/octet-stream',
    };
    if (extraHeaders) {
      Object.keys(extraHeaders).forEach((key: string) => {
        headers[key] = extraHeaders[key];
      });
    }
    return HttpClient.request(url, 'POST', body, headers);
  }

  static async postProtoMultipart(url: string, body: ArrayBuffer, extraHeaders?: Record<string, string>, usePrefetch: boolean = false): Promise<ArrayBuffer> {
    const boundary = '--------7da3d81520810*';
    const prefix = `--${boundary}\r\nContent-Disposition: form-data; name="data"; filename="file"\r\nContent-Type: application/octet-stream\r\n\r\n`;
    const suffix = `\r\n--${boundary}--\r\n`;
    const encoder = new util.TextEncoder();
    const prefixBytes = encoder.encode(prefix);
    const suffixBytes = encoder.encode(suffix);
    const merged = new Uint8Array(prefixBytes.length + body.byteLength + suffixBytes.length);
    merged.set(prefixBytes, 0);
    merged.set(new Uint8Array(body), prefixBytes.length);
    merged.set(suffixBytes, prefixBytes.length + body.byteLength);
    const headers: Record<string, string> = {
      'Content-Type': `multipart/form-data; boundary=${boundary}`,
      'Accept': 'application/octet-stream',
    };
    if (extraHeaders) {
      Object.keys(extraHeaders).forEach((key: string) => {
        headers[key] = extraHeaders[key];
      });
    }
    return HttpClient.requestBinary(url, merged.buffer as ArrayBuffer, headers, usePrefetch);
  }

  static async postEncoded(url: string, body: string, extraHeaders?: Record<string, string>): Promise<string> {
    const headers: Record<string, string> = {
      'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
    };
    if (extraHeaders) {
      Object.keys(extraHeaders).forEach((key: string) => {
        headers[key] = extraHeaders[key];
      });
    }
    return HttpClient.request(url, 'POST', body, headers);
  }

  /** JSON body POST（application/json）——客户端写接口（如收藏表情）实测走 JSON，非表单 */
  static async postJson(url: string, jsonBody: string, extraHeaders?: Record<string, string>): Promise<string> {
    const headers: Record<string, string> = {
      'Content-Type': 'application/json; charset=UTF-8',
    };
    if (extraHeaders) {
      Object.keys(extraHeaders).forEach((key: string) => {
        headers[key] = extraHeaders[key];
      });
    }
    return HttpClient.request(url, 'POST', jsonBody, headers);
  }

  /**
   * 非贴吧协议统一请求入口（收藏分类坚果云 WebDAV 同步专用，方案 docs/收藏分类坚果云同步方案.md §4.2）。
   * 与 request() 的三点差异：
   * 1. **不注入贴吧默认头**——Cookie/Referer/UA 由调用方全权决定。WebDAV 绝不能带贴吧登录态，
   *    否则 BDUSS 会随请求发往第三方云盘（凭据泄漏面）。
   * 2. method 任意（PROPFIND/PUT/MKCOL/DELETE 直传 rcp.Request），body 任意方法可挂
   *    （request() 仅 POST 挂载；此处放开但限定本入口，不触碰贴吧核心链路，零回归）。
   * 3. 错误极简：非 2xx（含 207 之外的 4xx/5xx）抛 BizError(status)，由 WebDavClient 按
   *    auth/network/server/notfound 分类；网络异常原样上抛。
   */
  static async requestCustom(url: string, method: string, body: string | ArrayBuffer | undefined,
    headers?: Record<string, string>, outEtag?: string[]): Promise<string> {
    const request = new rcp.Request(url, method);
    if (headers) {
      request.headers = headers;
    }
    if (body !== undefined) {
      request.content = body;
    }
    const response = await HttpClient.getSession().fetch(request);
    const status = response.statusCode;
    // ETag 提取（304 增量优化）：响应头下标读取（探针实证坚果云 GET 返回 etag、rcp 下标可用）。
    // 探针阶段的多路日志收敛为单条 info。
    try {
      const rec = response.headers as Record<string, string>;
      const etag: string = rec['etag'] ?? rec['ETag'] ?? rec['Etag'] ?? '';
      if (etag.length > 0) {
        hilog.info(0x0000, 'WebDavProbe', '%{public}s %{public}s etag=%{public}s', method, url, etag);
      }
      if (outEtag) {
        outEtag.push(etag);
      }
    } catch (e) {
      hilog.error(0x0000, 'WebDavProbe', 'etag extract fail: %{public}s', JSON.stringify(e));
    }
    if (status >= 200 && status < 300) {
      return await response.toString() ?? '';
    }
    // 非 2xx 状态日志（304/401/404 等诊断用：304 验证 If-None-Match 行为、401/404 验证凭据与路径）
    hilog.info(0x0000, 'WebDavProbe', 'non-2xx status=%{public}d method=%{public}s url=%{public}s', status, method, url);
    throw new BizError(status, `HTTP ${status}`);
  }

  static async md5(value: string): Promise<string> {
    const md = cryptoFramework.createMd('MD5');
    const encoder = new util.TextEncoder();
    await md.update({ data: encoder.encode(value) });
    const digest = await md.digest();
    let result = '';
    for (const byte of digest.data) {
      result += byte.toString(16).padStart(2, '0');
    }
    return result.toUpperCase();
  }

  private static async requestBinaryGet(url: string, headers?: Record<string, string>): Promise<ArrayBuffer> {
    if (NETQ_PROBE) {
      HttpClient.probeImgBegin();
    }
    try {
      const request = new rcp.Request(url, 'GET');
      request.headers = HttpClient.buildHeaders(headers);
      // §IMGQ：图片走独立 Session，与接口请求各自独立连接池
      const response = await HttpClient.getImageSession().fetch(request);
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return response.body ?? new ArrayBuffer(0);
      }
      throw new BizError(response.statusCode, `图片下载失败，状态码 ${response.statusCode}`);
    } catch (error) {
      const businessError = error as BusinessError;
      if (error instanceof BizError) {
        throw error;
      }
      throw new BizError(businessError.code ?? -1, businessError.message ?? '图片下载失败');
    } finally {
      if (NETQ_PROBE) {
        HttpClient.probeImgEnd();
      }
    }
  }

  private static async requestBinary(url: string, body: ArrayBuffer, headers?: Record<string, string>, usePrefetch: boolean = false): Promise<ArrayBuffer> {
    // §NETQ 探针：接口请求（含 pb/page 详情）发出/完成时的在飞图片数
    const __nq0: number = Date.now();
    if (NETQ_PROBE) {
      console.info(`[NETQ] api-SEND imgInflight=${HttpClient.imgInflight}`);
    }
    try {
      const request = new rcp.Request(url, 'POST');
      request.headers = HttpClient.buildHeaders(headers);
      request.content = body;
      // §PFTQ：预取请求走短超时独立 Session（usePrefetch=true 时）
      const response = await (usePrefetch ? HttpClient.getPrefetchSession() : HttpClient.getSession()).fetch(request);
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return response.body ?? new ArrayBuffer(0);
      }
      throw new BizError(response.statusCode, `二进制请求失败，状态码 ${response.statusCode}`);
    } catch (error) {
      const businessError = error as BusinessError;
      if (error instanceof BizError) {
        throw error;
      }
      throw new BizError(businessError.code ?? -1, businessError.message ?? '二进制请求失败');
    } finally {
      if (NETQ_PROBE) {
        console.info(`[NETQ] api-DONE cost=${Date.now() - __nq0}ms imgInflight=${HttpClient.imgInflight}`);
      }
    }
  }

  /** 手动跟随重定向的 GET，返回最终 URL + 从每个跳转响应头收集的 Set-Cookie
   * 用途：BDUSS → tieba 域 STOKEN 换取（贴吧首页 302 链最后一跳写入 STOKEN）
   * v63：支持自定义 UA；跨跳 Cookie 用 Map 累积（只取 name=value，剔除 Path/Domain 属性）
   */
  static async getWithRedirectCookies(url: string, cookieHeader: string, userAgent?: string): Promise<RedirectResult> {
    const collected: string[] = [];
    let currentUrl = url;
    const ua: string = userAgent ?? 'Mozilla/5.0 (Linux; HarmonyOS) AppleWebKit/537.36 Chrome/120 Safari/537.36';
    // Map 累积 Cookie（同名覆盖）
    const cookieMap = new Map<string, string>();
    const cookieOrder: string[] = [];
    const putCookie = (name: string, value: string): void => {
      // 跳过服务端删除标记（BDUSS=deleted 等），保护有效登录态
      if (value === 'deleted' || value.length === 0) {
        return;
      }
      if (!cookieMap.has(name)) {
        cookieOrder.push(name);
      }
      cookieMap.set(name, value);
    };
    for (const part of cookieHeader.split(';')) {
      const kv: string = part.trim();
      const idx: number = kv.indexOf('=');
      if (idx > 0) {
        putCookie(kv.substring(0, idx), kv.substring(idx + 1));
      }
    }
    const serialize = (): string => {
      const parts: string[] = [];
      for (const name of cookieOrder) {
        parts.push(`${name}=${cookieMap.get(name)}`);
      }
      return parts.join('; ');
    };
    // 最多跟随 8 跳，防止死循环
    for (let hop = 0; hop < 8; hop++) {
      const session = rcp.createSession({
        requestConfiguration: {
          transfer: {
            autoRedirect: false,
            timeout: { connectMs: 15000, transferMs: 30000 },
          },
        },
      });
      try {
        const request = new rcp.Request(currentUrl, 'GET');
        request.headers = {
          'User-Agent': ua,
          'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
          'Referer': 'https://tieba.baidu.com/',
        };
        const cookieStr: string = serialize();
        if (cookieStr.length > 0) {
          request.headers['Cookie'] = cookieStr;
        }
        const response = await session.fetch(request);
        const status = response.statusCode;
        // 收集本跳的 Set-Cookie（可能数组或字符串）
        const respHeaders = response.headers ?? {};
        const rawSetCookie = (respHeaders as Record<string, Object>)['set-cookie']
          ?? (respHeaders as Record<string, Object>)['Set-Cookie'];
        if (rawSetCookie !== undefined && rawSetCookie !== null) {
          const list: string[] = Array.isArray(rawSetCookie)
            ? (rawSetCookie as Object[]).map((c: Object) => `${c}`)
            : [`${rawSetCookie}`];
          for (const raw of list) {
            collected.push(raw);
            const kv: string = raw.split(';')[0].trim();
            const idx: number = kv.indexOf('=');
            if (idx > 0) {
              putCookie(kv.substring(0, idx), kv.substring(idx + 1));
            }
          }
        }
        console.info(`[rcp] hop=${hop} url=${currentUrl} status=${status}`);
        // 非重定向 → 到达终点
        if (status < 300 || status >= 400) {
          await session.close();
          return { finalUrl: currentUrl, setCookies: collected };
        }
        // 30x：取 Location 继续跳
        const location = `${(respHeaders as Record<string, Object>)['location'] ?? (respHeaders as Record<string, Object>)['Location'] ?? ''}`;
        if (location.length === 0) {
          await session.close();
          return { finalUrl: currentUrl, setCookies: collected };
        }
        currentUrl = location.startsWith('http') ? location : HttpClient.resolveRelativeUrl(location, currentUrl);
        await session.close();
      } catch (e) {
        try {
          await session.close();
        } catch (closeErr) {
        }
        throw new BizError(-1, `重定向请求失败: ${(e as Error).message}`);
      }
    }
    return { finalUrl: currentUrl, setCookies: collected };
  }

  /** 安全版手动跟随重定向 GET（v64 新增）
   * 与 getWithRedirectCookies 相同，但遇到 passport/wappass 域的 Location 立即停止，
   * 避免触发百度 passport 风控（"Auth Login Params Not Corret" + BDUSS=deleted）
   */
  static async getWithRedirectCookiesSafe(url: string, cookieHeader: string, userAgent?: string): Promise<RedirectResult> {
    const collected: string[] = [];
    let currentUrl = url;
    const ua: string = userAgent ?? 'Mozilla/5.0 (Linux; HarmonyOS) AppleWebKit/537.36 Chrome/120 Safari/537.36';
    const cookieMap = new Map<string, string>();
    const cookieOrder: string[] = [];
    const putCookie = (name: string, value: string): void => {
      if (value === 'deleted' || value.length === 0) {
        return;
      }
      if (!cookieMap.has(name)) {
        cookieOrder.push(name);
      }
      cookieMap.set(name, value);
    };
    for (const part of cookieHeader.split(';')) {
      const kv: string = part.trim();
      const idx: number = kv.indexOf('=');
      if (idx > 0) {
        putCookie(kv.substring(0, idx), kv.substring(idx + 1));
      }
    }
    const serialize = (): string => {
      const parts: string[] = [];
      for (const name of cookieOrder) {
        parts.push(`${name}=${cookieMap.get(name)}`);
      }
      return parts.join('; ');
    };
    for (let hop = 0; hop < 8; hop++) {
      const session = rcp.createSession({
        requestConfiguration: {
          transfer: {
            autoRedirect: false,
            timeout: { connectMs: 15000, transferMs: 30000 },
          },
        },
      });
      try {
        const request = new rcp.Request(currentUrl, 'GET');
        request.headers = {
          'User-Agent': ua,
          'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
          'Referer': 'https://tieba.baidu.com/',
        };
        const cookieStr: string = serialize();
        if (cookieStr.length > 0) {
          request.headers['Cookie'] = cookieStr;
        }
        const response = await session.fetch(request);
        const status = response.statusCode;
        const respHeaders = response.headers ?? {};
        const rawSetCookie = (respHeaders as Record<string, Object>)['set-cookie']
          ?? (respHeaders as Record<string, Object>)['Set-Cookie'];
        if (rawSetCookie !== undefined && rawSetCookie !== null) {
          const list: string[] = Array.isArray(rawSetCookie)
            ? (rawSetCookie as Object[]).map((c: Object) => `${c}`)
            : [`${rawSetCookie}`];
          for (const raw of list) {
            collected.push(raw);
            const kv: string = raw.split(';')[0].trim();
            const idx: number = kv.indexOf('=');
            if (idx > 0) {
              putCookie(kv.substring(0, idx), kv.substring(idx + 1));
            }
          }
        }
        console.info(`[rcp-safe] hop=${hop} url=${currentUrl} status=${status}`);
        if (status < 300 || status >= 400) {
          await session.close();
          return { finalUrl: currentUrl, setCookies: collected };
        }
        const location = `${(respHeaders as Record<string, Object>)['location'] ?? (respHeaders as Record<string, Object>)['Location'] ?? ''}`;
        // 安全停止：下一跳是 passport/wappass 域则不跟随（保护登录态）
        if (location.includes('passport.baidu.com') || location.includes('wappass.baidu.com')) {
          console.info(`[rcp-safe] 下一跳为 passport 域，停止跟随: ${location.substring(0, 80)}`);
          await session.close();
          return { finalUrl: currentUrl, setCookies: collected };
        }
        if (location.length === 0) {
          await session.close();
          return { finalUrl: currentUrl, setCookies: collected };
        }
        currentUrl = location.startsWith('http') ? location : HttpClient.resolveRelativeUrl(location, currentUrl);
        await session.close();
      } catch (e) {
        try {
          await session.close();
        } catch (closeErr) {
        }
        throw new BizError(-1, `重定向请求失败: ${(e as Error).message}`);
      }
    }
    return { finalUrl: currentUrl, setCookies: collected };
  }

  /** 相对 URL 解析（ArkTS 无 URL 构造器，手动拼接） */
  private static resolveRelativeUrl(relative: string, baseUrl: string): string {
    try {
      // 从 baseUrl 提取 scheme://host[:port]
      const schemeMatch = /^[a-zA-Z]+:\/\/[^/]+/.exec(baseUrl);
      const origin = schemeMatch !== null ? schemeMatch[0] : '';
      if (origin.length === 0) {
        return relative;
      }
      if (relative.startsWith('/')) {
        return `${origin}${relative}`;
      }
      // 相对当前路径：取 baseUrl 目录
      const dirMatch = /^(.*\/)/.exec(baseUrl);
      const dir = dirMatch !== null ? dirMatch[1] : `${origin}/`;
      return `${dir}${relative}`;
    } catch (e) {
      return relative;
    }
  }

  /** 用 NetworkKit http 模块手动跟随重定向并收集每跳 Set-Cookie
   * v60 新增：rcp session 读不到 Set-Cookie 响应头（导致 STOKEN 永远换不到），
   * http.createHttp 可以完整读取响应头，用于 BDUSS → tieba 域 STOKEN 换取
   * v61：支持自定义 UA（桌面 UA 才能触发 STOKEN 下发）
   * v62：Cookie 跨跳用 Map 累积（同名覆盖），修复桌面站 BAIDUID 重定向循环
   */
  static async fetchRedirectSetCookies(url: string, cookieHeader: string, userAgent?: string): Promise<RedirectResult> {
    const collected: string[] = [];
    let currentUrl: string = url;
    const ua: string = userAgent ?? 'Mozilla/5.0 (Linux; HarmonyOS) AppleWebKit/537.36 Chrome/120 Safari/537.36';
    // 用 Map 累积 Cookie（同名覆盖，保持插入顺序）
    const cookieMap = new Map<string, string>();
    const cookieOrder: string[] = [];
    const putCookie = (name: string, value: string): void => {
      // 跳过服务端删除标记（BDUSS=deleted 等），保护有效登录态
      if (value === 'deleted' || value.length === 0) {
        return;
      }
      if (!cookieMap.has(name)) {
        cookieOrder.push(name);
      }
      cookieMap.set(name, value);
    };
    for (const part of cookieHeader.split(';')) {
      const kv: string = part.trim();
      const idx: number = kv.indexOf('=');
      if (idx > 0) {
        putCookie(kv.substring(0, idx), kv.substring(idx + 1));
      }
    }
    const serialize = (): string => {
      const parts: string[] = [];
      for (const name of cookieOrder) {
        parts.push(`${name}=${cookieMap.get(name)}`);
      }
      return parts.join('; ');
    };
    for (let hop = 0; hop < 8; hop++) {
      const httpRequest = http.createHttp();
      try {
        const headers: Record<string, string> = {
          'User-Agent': ua,
          'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
          'Referer': 'https://tieba.baidu.com/',
        };
        const cookieStr: string = serialize();
        if (cookieStr.length > 0) {
          headers['Cookie'] = cookieStr;
        }
        const response = await httpRequest.request(currentUrl, {
          method: http.RequestMethod.GET,
          header: headers,
          connectTimeout: 15000,
          readTimeout: 30000,
        });
        const status: number = response.responseCode;
        const respHeaders = response.header as Record<string, Object>;
        const rawSetCookie: Object | undefined = respHeaders['set-cookie'] ?? respHeaders['Set-Cookie'];
        if (rawSetCookie !== undefined && rawSetCookie !== null) {
          const list: string[] = Array.isArray(rawSetCookie)
            ? (rawSetCookie as Object[]).map((c: Object) => `${c}`)
            : [`${rawSetCookie}`];
          for (const raw of list) {
            collected.push(raw);
            const kv: string = raw.split(';')[0].trim();
            const idx: number = kv.indexOf('=');
            if (idx > 0) {
              putCookie(kv.substring(0, idx), kv.substring(idx + 1));
            }
          }
        }
        console.info(`[http] hop=${hop} url=${currentUrl} status=${status}`);
        if (status < 300 || status >= 400) {
          return { finalUrl: currentUrl, setCookies: collected };
        }
        const location: string = `${respHeaders['location'] ?? respHeaders['Location'] ?? ''}`;
        if (location.length === 0) {
          return { finalUrl: currentUrl, setCookies: collected };
        }
        currentUrl = location.startsWith('http') ? location : HttpClient.resolveRelativeUrl(location, currentUrl);
      } finally {
        httpRequest.destroy();
      }
    }
    return { finalUrl: currentUrl, setCookies: collected };
  }

  /** 单次 GET（不跟随重定向链合并），返回 Set-Cookie 列表，用于 STOKEN 两跳预热
   * v61 新增：第一跳拿 BAIDUID，第二跳带 BAIDUID+BDUSS 才下发 STOKEN
   */
  static async fetchSetCookiesOnce(url: string, cookieHeader: string, userAgent: string): Promise<string[]> {
    const httpRequest = http.createHttp();
    try {
      const headers: Record<string, string> = {
        'User-Agent': userAgent,
        'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
        'Referer': 'https://tieba.baidu.com/',
      };
      if (cookieHeader.length > 0) {
        headers['Cookie'] = cookieHeader;
      }
      const response = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: headers,
        connectTimeout: 15000,
        readTimeout: 30000,
      });
      const respHeaders = response.header as Record<string, Object>;
      const rawSetCookie: Object | undefined = respHeaders['set-cookie'] ?? respHeaders['Set-Cookie'];
      const collected: string[] = [];
      if (rawSetCookie !== undefined && rawSetCookie !== null) {
        if (Array.isArray(rawSetCookie)) {
          for (const c of rawSetCookie as Object[]) {
            collected.push(`${c}`);
          }
        } else {
          collected.push(`${rawSetCookie}`);
        }
      }
      console.info(`[http-once] url=${url} status=${response.responseCode} setCookies=${collected.length}`);
      return collected;
    } finally {
      httpRequest.destroy();
    }
  }

  /**
   * §DIAG（2026-12-11）诊断用路径：只保留「host + path」，**去掉 query**。
   * query 里可能带 tbs / 搜索词 / 签名等敏感信息，且会把日志体积放大数倍。
   */
  private static diagPath(url: string): string {
    const q: number = url.indexOf('?');
    const s: string = q >= 0 ? url.substring(0, q) : url;
    return s.length > 120 ? s.substring(0, 120) : s;
  }

  private static async request(url: string, method: string, body: string | ArrayBuffer | undefined, headers?: Record<string, string>, withCookie: boolean = true): Promise<string> {
    // §DIAG：请求耗时（取时间戳成本极低，可无条件；字符串拼接只在诊断开启时做）
    const t0: number = Date.now();
    try {
      const request = new rcp.Request(url, method);
      request.headers = HttpClient.buildHeaders(headers, withCookie);
      if (body !== undefined && method === 'POST') {
        request.content = body;
      }
      const response = await HttpClient.getSession().fetch(request);
      const status = response.statusCode;
      if (status >= 200 && status < 300) {
        const text: string = await response.toString() ?? '';
        if (DiagBeacon.enabled) {
          DiagBeacon.event('req', 'ok',
            `api=${HttpClient.diagPath(url)}&code=${status}&ms=${Date.now() - t0}&len=${text.length}`);
        }
        return text;
      }
      if (status >= 300 && status < 400) {
        throw new BizError(status, '网络重定向过多，请稍后重试');
      }
      if (status === 403) {
        throw new BizError(403, '访问被拒绝，可能触发贴吧风控');
      }
      if (status === 404) {
        throw new BizError(404, '内容不存在');
      }
      throw new BizError(status, `请求失败，状态码 ${status}`);
    } catch (error) {
      const businessError = error as BusinessError;
      if (error instanceof BizError) {
        if (DiagBeacon.enabled) {
          const biz: BizError = error as BizError;
          DiagBeacon.event('req', 'fail',
            `api=${HttpClient.diagPath(url)}&code=${biz.code}&ms=${Date.now() - t0}&kind=biz&msg=${biz.message.substring(0, 60)}`);
        }
        throw error;
      }
      const message: string = businessError.message ?? '网络请求失败，请检查网络连接';
      hilog.error(0x0000, TAG, 'request error: %{public}s', message);
      if (DiagBeacon.enabled) {
        DiagBeacon.event('req', 'fail',
          `api=${HttpClient.diagPath(url)}&code=${businessError.code ?? -1}&ms=${Date.now() - t0}&kind=net&msg=${message.substring(0, 60)}`);
      }
      if (businessError.code === 1007900047 || message.toLowerCase().includes('redirect')) {
        throw new BizError(31001, '网络重定向过多，请稍后重试');
      }
      if (message.toLowerCase().includes('timeout')) {
        throw new BizError(31002, '网络请求超时，请检查网络连接');
      }
      throw new BizError(businessError.code ?? -1, message);
    }
  }
}

export class BizError extends Error {
  code: number;

  constructor(code: number, message: string) {
    super(message);
    this.code = code;
    this.name = 'BizError';
  }
}
