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

import { common } from '@kit.AbilityKit';
import { window, curves } from '@kit.ArkUI';
import image from '@ohos.multimedia.image';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo } from '@kit.CoreFileKit';
import { HttpClient } from '../network/HttpClient';
import { TiebaService, ThreadDetailResult } from '../service/TiebaService';
import { LocalMemeStore, LocalMemeItem } from '../service/LocalMemeStore';
import { FloorItem } from '../model/DataModel';
import { ImageCache, acquireImagePreloadSlot, releaseImagePreloadSlot } from '../cache/ImageCache';
import { Theme, Spacing, Radius, isDarkMode, MaterialManager, fs } from '../common/Theme';
import { PerfTrace } from '../common/PerfTrace';
import { isOnWifi } from '../common/NetInfo';

/**
 * 图片流式补页一次触发的最大请求页数：楼层页里可能有整页无图（纯文字楼层），
 * 需要连续翻页才能凑到新图；限 2 页既避免"滑一下拉十页"，也保证多数情况一次触发即出图。
 */
const MAX_STREAM_FETCH_PER_TRIGGER: number = 2;
/**
 * 流式补页的会话上限（相对打开浏览时的已加载页码）：防极端长帖（数百页）在浏览页
 * 无限翻页拖垮流量；到达上限即视作"到底"，行为与改造前一致（停在已补齐的图片上）。
 */
const MAX_STREAM_PAGES: number = 20;

/**
 * 流式补页产出（2026-12-11）：urls 与 origins 严格同序——
 * 补页追加 urls 时必须同步追加 origins，否则「默认显示原图」在补出来的图上会取错原图。
 */
interface StreamImageBatch {
  urls: string[];
  origins: string[];
}

/**
 * 一镜到底（2026-09-27 v2，自绘飞行层方案）：飞行/黑幕弹簧参数真源（ThreadDetail 引用）。
 * geometryTransition 的「两端内容交叉淡化」机制会造成飞行途中两个比例的图重叠、
 * 退出时大图提前淡出（闪现感），调参无法根除——改为宿主自绘单节点飞行层后，
 * 弹簧只驱动「一个矩形 + 一张图 + 一层黑幕」，时序完全自控。
 * 关闭方向 response 更大（约 650ms 落定），按用户要求「非线性、慢些」。
 */
export const PREVIEW_MORPH_SPRING_RESPONSE: number = 0.34;
export const PREVIEW_MORPH_CLOSE_SPRING_RESPONSE: number = 0.42;
export const PREVIEW_MORPH_SPRING_DAMPING: number = 0.9;
export const PREVIEW_MORPH_MS: number = 420;
export const PREVIEW_MORPH_CLOSE_MS: number = 400;

/** 打开方向弹簧（宫格 → 全屏） */
export function previewMorphOpenAnim(): AnimateParam {
  return {
    duration: PREVIEW_MORPH_MS,
    curve: curves.springMotion(PREVIEW_MORPH_SPRING_RESPONSE, PREVIEW_MORPH_SPRING_DAMPING)
  };
}

/** 关闭方向弹簧（全屏 → 宫格） */
export function previewMorphCloseAnim(): AnimateParam {
  return {
    duration: PREVIEW_MORPH_CLOSE_MS,
    curve: curves.springMotion(PREVIEW_MORPH_CLOSE_SPRING_RESPONSE, PREVIEW_MORPH_SPRING_DAMPING)
  };
}

/**
 * 图片预览主体（2026-09-27 组件化）：原 @Entry 页面逻辑整体抽为本组件——
 * ① `pages/ImagePreview` 路由页保留（楼中楼详情 SubPostDetail 仍走 pushUrl，默认转场）；
 * ② ThreadDetail 以全屏模态 bindContentCover 挂载本组件；一镜到底由**宿主自绘飞行层**
 *    完成（模态本体瞬开瞬收、与飞行层同帧交接，见 ThreadDetail morphOverlay*）。
 * 关闭链路：关闭钮/系统返回 → 复位缩放 → onClose(currentIndex) 回传当前图索引，
 * 宿主据此定位飞回的宫格格子。
 */
@Component
export struct PreviewView {
  /** 路由/宿主透传参数（urls/index/tid/sortType/seeLz/forumId/commentRn/loadedPage/totalPage） */
  previewParams: Record<string, Object> | undefined = undefined;
  /** 关闭请求（宿主置 true）：@Watch 复位缩放后回调 onClose */
  @Prop @Watch('onClosingChanged') closing: boolean = false;
  /** 请求宿主关闭（路由页=router.back；模态=宿主收模态+飞行层接管），回传当前图索引 */
  onClose: (currentIndex: number) => void = (_index: number): void => {};
  /**
   * 一镜到底交接位图（2026-09-27 v2.2）：宿主在打开 morph 时解码好的 PixelMap——
   * 预览首帧直接上屏该位图，消除新 Image 节点对本地文件的二次解码空窗。
   * initialPixelMapPath = 位图解码自哪个本地文件：仅当该图出现「不同路径」的更高清
   * 落地（720 升级）时才切回 URL 源，同文件路径变化不切（防自 swap 造成的解码闪）。
   */
  initialPixelMap: image.PixelMap | null = null;
  initialPixelMapPath: string = '';
  /** 初始图真实上屏（onLoad）时回调一次：宿主据此撤飞行层遮罩 */
  onReady: () => void = (): void => {};
  /**
   * 全部图片墙入口（2026-12-05）：true 时在「叉叉」与「下载」之间渲染九宫格钮。
   * 只有能提供图片墙的宿主（帖子详情页）传 true；路由页薄壳（楼中楼详情）保持 false → 不渲染。
   */
  galleryEnabled: boolean = false;
  /** 点九宫格钮：宿主自行收起预览并打开图片墙（预览与图片墙同属宿主页内层） */
  onOpenGallery: () => void = (): void => {};
  /**
   * 收藏图片（P4.6）：点收藏钮 → 回传当前图 url + 表情包 id（普通图为 0/0）。
   * 宿主据此弹确认弹窗并调 collect（官方语义：收藏表情 = 收藏图片，普通图与表情包统一）。
   */
  onCollectMeme: (currentUrl: string, pckId: number, picId: number) => void = (_url: string, _pckId: number, _picId: number): void => {};

  @State urls: string[] = [];
  /**
   * 原图直链（2026-12-11「默认显示原图」）：与 urls 严格同序，空串 = 该图无原图档
   * （老缓存 / 流式补页兜底 / 服务端未下发 originSrc）→ 显示侧回落 urls 同位置省流档。
   */
  private originalUrls: string[] = [];
  /** 「默认显示原图」开关（设置-使用习惯）：AppStorage 真源，@StorageLink 即时联动 */
  @StorageLink('imageOriginal') showOriginal: boolean = false;
  /** 「仅 WiFi 下显示原图」子开关：缺省 true（保守省流量），仅主开关开启时生效 */
  @StorageLink('imageOriginalWifi') originalWifiOnly: boolean = true;
  /** 当前是否允许拉原图：开关开 + （未勾仅 WiFi 或确实在 WiFi）；非 WiFi / 查询失败回落 720 */
  @State originalAllowed: boolean = false;
  /** 网络类型判定节流时间戳（翻页时最多每 3s 查一次，避免高频 getDefaultNet） */
  private originalNetCheckedAt: number = 0;
  /** 原图已落地的 URL（终态保护：原图成功后晚到的 720 不覆盖，防画质回退） */
  private origDoneUrls: Set<string> = new Set<string>();
  /**
   * 初始图双层（2026-12-12 方案 3）：底层交接位图永不换 src，高清档（原图/720）落地后
   * 在**顶层新建 Image 节点**加载，加载完成才撤底层 —— Image 任何 src 变化都会清空一帧，
   * 只有「旧节点保帧 + 新节点加载」能绕开（方案 1 的 opacity、方案 2 的 PixelMap 同类型
   * 替换都治不了，已用真机证伪）。
   */
  @State overlaySrc: string = '';
  /** 顶层高清已绘制（撤底层的时机，onComplete 后置位） */
  @State overlayReady: boolean = false;
  @State currentIndex: number = 0;
  /** 打开时的初始图索引（交接位图只服务这一页） */
  private initialIndex: number = -1;
  /** 交接位图已切回 URL 源（该图高清档升级落地时置 true，一次性） */
  @State initialPmSwapped: boolean = false;
  @State isDark: boolean = isDarkMode();
  @StorageLink('fontScale') fontScale: number = 1.0;
  // ===== 图片流式补页（2026-09-17）=====
  // 由 ThreadDetail 打开浏览时随路由参数带入分页上下文，滑到已加载图片末尾就继续拉后续楼层页，
  // 追加这些楼层（含其楼中楼）的图片，使用户不需先滚回列表加载楼层才能滑到那张图。
  /** 正在补页（顶栏计数胶囊显示"加载中"，并作为并发防重） */
  @State streamingMore: boolean = false;
  /** 是否已无更多可补页（无上下文参数 / 已到总页 / 已到会话上限） */
  @State streamEnded: boolean = true;
  /** 帖子 id（空串=不带补页能力，例如非帖子详情页调用本页） */
  private streamTid: string = '';
  private streamSortType: number = 0;
  private streamSeeLz: boolean = false;
  private streamForumId: string = '';
  private streamCommentRn: number = 3;
  /** 下一个待补的楼层页码；streamEnded 为 true 时无意义 */
  private nextStreamPage: number = 0;
  /** 本次浏览允许补到的最大页码（totalPage 与会话上限取小） */
  private maxStreamPage: number = 0;

  @State saving: boolean = false;
  @State showControls: boolean = true;
  @State viewportWidth: number = 360;
  @State viewportHeight: number = 800;
  @State zoomScale: number = 1;
  @State panX: number = 0;
  @State panY: number = 0;

  /**
   * 2026-09-23 预览提速（P1/P4）：url → 本地 file:// 显示路径（整体赋新对象触发重渲染，
   * 与 ThreadCard gridThumbFallbacks 同口径）。显示优先级：高清档（pv_，720 宽）>
   * 基础档（HASH 归一，与宫格/预热共用同一文件）> 原始 URL 直连（改前行为兜底）。
   * 改前预览页 Image 直喂 http URL 走 ArkUI 内置加载器——与 ImageCache 完全不相干，
   * 明明本地已有同图文件还要冷启动网络栈整图重下，这就是「第一张图慢」的根因。
   */
  @State imageSources: Record<string, string> = {};
  /** 真图已上屏（url → true；onComplete 非 200×200/238×238 占位才置位）。
   *  占位期间 Image 保持透明（黑底+转圈过渡），真图落地后 180ms 淡入——
   *  根治「本地未落地时直连回退档画出台吧贴字 logo」的突兀观感（2026-12-04）。 */
  @State imageReady: Record<string, boolean> = {};
  /** 已发起过基础档解析链的 URL（去重；同一 url 的基础档只 kick 一次） */
  private kickedUrls: Set<string> = new Set<string>();
  /** 高清档（pv_ 720/原图）已尝试次数：url → 已发起次数（1=首拉，2/3=重试中）。
   *  2026-09-26 可靠性改造：旧 Set 一次性标记导致 HD 链偶发失败后本会话永不重试，
   *  表现为「原图加载慢/不出现，退出重开才好」——现按 2s/8s 阶梯重试（上限 2 次重试）。 */
  private hdAttempts: Map<string, number> = new Map<string, number>();
  /** 高清档重试定时器（url → timer；退出页面时统一清理，防空页回调继续下载） */
  private hdRetryTimers: Map<string, number> = new Map<string, number>();
  /** 邻图高清档串行队列：滑动停歇后逐张放行、且让位于当前图 HD 链——
   *  保证闸门内任何时刻至多一张邻图 720 在途（保留 09-26 P3 丢帧治理语义） */
  private hdQueue: string[] = [];
  private hdQueueDraining: boolean = false;
  /** 在途当前图 HD 链数（>0 时邻图队列暂停放行） */
  private currentHdActive: number = 0;
  /** +2 远邻图延迟预取定时器（滑动停歇后再取；翻页/退出时作废重排） */
  private farNeighborTimer: number = -1;
  /** 已拿到高清档的 URL：防止基础档结果晚到时把高清显示降级覆盖回去 */
  private hdDoneUrls: Set<string> = new Set<string>();
  /** 显示失败已重试过一次的 URL（onError 兜底防死循环；本地/直连两分支共用一次性守卫） */
  private directRetryUrls: Set<string> = new Set<string>();

  private pinchBaseScale: number = 1;
  private pinchBasePanX: number = 0;
  private pinchBasePanY: number = 0;
  private pinchCenterX: number = 180;
  private pinchCenterY: number = 400;
  private panStartX: number = 0;
  private panStartY: number = 0;
  private panBaseX: number = 0;
  private panBaseY: number = 0;
  private dragReady: boolean = false;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    MaterialManager.init();
    this.hideStatusBar();
    // 组件化（2026-09-27）：参数由宿主/路由页透传（previewParams），不再读路由
    const params: Record<string, Object> | undefined = this.previewParams;
    const routeUrls: Object | undefined = params ? params.urls : undefined;
    if (Array.isArray(routeUrls)) {
      this.urls = (routeUrls as Object[])
        .map((item: Object) => `${item}`)
        .filter((item: string) => item.length > 0);
    } else if (typeof routeUrls === 'string') {
      this.urls = routeUrls.split(',')
        .filter((item: string) => item.length > 0)
        .map((item: string) => decodeURIComponent(item));
    } else if (params && typeof params.url === 'string') {
      this.urls = [decodeURIComponent(`${params.url}`)];
    }
    // 原图直链（2026-12-11，与 urls 严格同序）：缺省/非数组 → 空表，所有图回落省流档；
    // 不过滤空串（必须保持索引对齐，空串由 originOf 判定回落）
    const routeOrigins: Object | undefined = params ? params.origins : undefined;
    if (Array.isArray(routeOrigins)) {
      this.originalUrls = (routeOrigins as Object[]).map((item: Object) => `${item}`);
    }
    if (params && params.index !== undefined) {
      this.currentIndex = Number(params.index) || 0;
    }
    this.initialIndex = this.currentIndex;
    this.isDark = isDarkMode();
    // 「默认显示原图」网络门禁：异步判定不阻塞首帧；判定前按不允许处理（回落 720，安全）
    this.refreshOriginalAllowed();
    // 流式补页上下文：只有从帖子详情页带上下文进来才有补页能力，其它调用点（单图预览等）保持原行为
    this.initImageStream(params);
    // 缓冲①：打开即预取下一页，滑到最后一张时数据大概率已在路上
    if (!this.streamEnded) {
      TiebaService.getInstance().prefetchThreadNextPage(
        this.streamTid, this.nextStreamPage - 1, this.streamSortType, this.streamSeeLz,
        this.streamForumId, this.streamCommentRn);
    }
    // 缓冲②：初始位置已贴近已加载图片末尾（例如从中部楼层点开靠后的一张图）时立即补一页，
    // 否则首屏就是"最后一张"、要等用户先滑动一次才触发
    if (this.currentIndex >= this.urls.length - 3) {
      this.appendStreamPage();
    }
    // 预览提速（P1 同步直出 + P2 邻图预取 / P3 收紧 2026-09-26）：当前图闸门插队（priority=1）
    // 且含高清档；左右紧邻图普通档只拉基础档，其 720 高清档由滑动停歇后的串行队列预热；
    // +2 远邻图延迟到滑动停歇后（350ms）再拉基础档。基础档与详情宫格共用 HASH 归一缓存，
    // 大多数字图已是本地文件。
    for (const off of [-1, 0, 1]) {
      this.kickImage(this.currentIndex + off, off === 0 ? 1 : 0, off === 0);
    }
    this.scheduleFarNeighborKick();
  }

  /**
   * 解析路由带入的补页上下文（ThreadDetail.ImageGrid 跳转时携带）。
   * 缺任一关键参数即判定"无补页能力"，streamEnded 保持 true，浏览行为与改造前完全一致。
   */
  private initImageStream(params: Record<string, Object> | undefined): void {
    if (!params) {
      return;
    }
    const tid: string = params.tid !== undefined ? `${params.tid}`.trim() : '';
    const loadedPage: number = params.loadedPage !== undefined ? Number(params.loadedPage) || 0 : 0;
    const totalPage: number = params.totalPage !== undefined ? Number(params.totalPage) || 0 : 0;
    if (tid.length === 0 || loadedPage <= 0 || totalPage <= loadedPage) {
      return;
    }
    this.streamTid = tid;
    this.streamSortType = params.sortType !== undefined ? Number(params.sortType) || 0 : 0;
    this.streamSeeLz = `${params.seeLz}` === 'true';
    this.streamForumId = params.forumId !== undefined ? `${params.forumId}` : '';
    this.streamCommentRn = params.commentRn !== undefined ? Number(params.commentRn) || 3 : 3;
    this.nextStreamPage = loadedPage + 1;
    this.maxStreamPage = Math.min(totalPage, loadedPage + MAX_STREAM_PAGES);
    this.streamEnded = false;
  }

  /**
   * 关闭请求（宿主经 closing 置 true 触发，系统返回/侧滑路径）：
   * 先复位缩放（带缩放的图片参与反向 morph 会以放大态飞行，观感错误），再走统一 onClose。
   */
  onClosingChanged(): void {
    if (this.closing) {
      this.resetZoom();
      this.onClose(this.currentIndex);
    }
  }

  aboutToDisappear(): void {
    if (this.farNeighborTimer >= 0) {
      clearTimeout(this.farNeighborTimer);
      this.farNeighborTimer = -1;
    }
    // 高清档重试定时器统一作废：页面已销毁，回调不应再触发下载
    this.hdRetryTimers.forEach((t: number): void => {
      clearTimeout(t);
    });
    this.hdRetryTimers.clear();
    // 双层状态复位（顶层图片节点随组件销毁；交接位图归宿主管，不碰）
    this.overlaySrc = '';
    this.overlayReady = false;
    this.restoreStatusBar();
  }

  private async hideStatusBar(): Promise<void> {
    try {
      const win = await window.getLastWindow(this.context);
      await win.setWindowSystemBarEnable(['navigation']);
    } catch (e) {
    }
  }

  private async restoreStatusBar(): Promise<void> {
    try {
      const win = await window.getLastWindow(this.context);
      await win.setWindowSystemBarEnable(['status', 'navigation']);
    } catch (e) {
    }
  }

  build() {
    Stack() {
      if (this.urls.length > 0) {
        Swiper() {
          ForEach(this.urls, (url: string, idx: number) => {
            Stack() {
              // ===== 初始图双层（2026-12-12 方案 3）=====
              // 底层交接位图（PixelMap）永不换 src 保帧；高清档（原图/720）落地后由**顶层新建节点**
              // 加载，onComplete 后才撤底层 —— Image 任何 src 变化都会清空一帧，只有这一路径能根治。
              // 第二张起实测 string→string 换源不闪，保持原单层逻辑零改动。
              if (this.isInitialDualLayer(idx)) {
                // 底层常驻、永不隐藏/移除：任何"撤层"时机（条件渲染或 opacity 0）都会在
                // 顶层纹理未上传完成时空出一帧（真机日志：overlay set → ready 仅 1~3ms，
                // 1.8MB 原图不可能就绪，立即撤底层即闪）。底层保持可见，顶层就绪后再淡入覆盖。
                Image(this.initialPmSrc())
                  .width('100%')
                  .height('100%')
                  .objectFit(ImageFit.Contain)
                  .onComplete(() => {
                    // 底层位图首帧即真实上屏：通知宿主撤飞行层遮罩
                    if (idx === this.initialIndex) {
                      this.onReady();
                    }
                  })
                  .scale({ x: this.getScale(idx), y: this.getScale(idx) })
                  .translate({ x: this.getPanX(idx), y: this.getPanY(idx) })
                if (this.overlaySrc.length > 0) {
                  Image(this.overlaySrc)
                    .width('100%')
                    .height('100%')
                    .objectFit(ImageFit.Contain)
                    .onComplete(() => { this.onOverlayComplete(url); })
                    .onError(() => { this.onOverlayError(); })
                    // 就绪前完全透明（不遮挡底层保帧），就绪后 120ms 淡入覆盖（变清晰而非跳变）
                    .opacity(this.overlayReady ? 1 : 0)
                    .animation({ duration: 120, curve: Curve.EaseOut })
                    .scale({ x: this.getScale(idx), y: this.getScale(idx) })
                    .translate({ x: this.getPanX(idx), y: this.getPanY(idx) })
                }
              } else {
                // 图片节点常驻：缩放/平移只改属性，节点永不销毁重建，
                // 双击放大/缩回瞬间不再重新解码位图，消除"闪一下"
                // src 三级解析（P1/P4）：本地高清 > 本地基础档 > 原始 URL 直连（改前行为）；
                // 后台解析落地后经 imageSources 整体赋值热替换，布局/手势/几何零改动
                Image(this.displaySrc(idx))
                  .width('100%')
                  .height('100%')
                  .objectFit(ImageFit.Contain)
                  .onComplete((event) => {
                    // 初始图真实上屏：通知宿主撤飞行层遮罩（预览首帧稳定后才露全貌）
                    if (idx === this.initialIndex) {
                      this.onReady();
                    }
                    if (!event || event.loadingStatus !== 1) {
                      return;
                    }
                    // 贴吧图床对无 UA/Referer 的直连请求返回 200×200 / 238×238 贴字 logo
                    // （HTTP 200，onError 不触发）→ 命中即不上屏（保持透明），按失败兜底重 kick 一次
                    const ph: boolean = (event.width === 200 && event.height === 200)
                      || (event.width === 238 && event.height === 238);
                    if (ph) {
                      this.handlePlaceholder(idx);
                      return;
                    }
                    // 真图：淡入上屏（加载期为黑底+转圈，替代旧 logo 突现）
                    this.markImageReady(url);
                  })
                  .onError(() => { this.handleImageError(idx); })
                  // 未就绪保持透明：opacity+animation 必须放在 scale/translate 之前——
                  // animation 只作用于其上方属性，放后面会把缩放/平移手势也变成动画（破坏跟手性）
                  .opacity(this.isPageReady(idx) ? 1 : 0)
                  .animation({ duration: 180, curve: Curve.EaseOut })
                  .scale({ x: this.getScale(idx), y: this.getScale(idx) })
                  .translate({ x: this.getPanX(idx), y: this.getPanY(idx) })
              }

              // 加载中指示层：当前页未就绪时居中转圈（黑底无图，logo 永不上屏）
              if (idx === this.currentIndex && !this.isPageReady(idx)) {
                LoadingProgress()
                  .width(32)
                  .height(32)
                  .color('#99FFFFFF')
              }

              // 透明手势层：只切换手势集合，不触碰图片节点生命周期
              if (idx === this.currentIndex && this.getScale(idx) > 1.05) {
                // 放大态：双击缩小 + 捏合缩放 + 拖动平移 + 单击控制条
                Stack()
                  .width('100%')
                  .height('100%')
                  .gesture(
                    GestureGroup(
                      GestureMode.Exclusive,
                      TapGesture({ count: 2 }).onAction(() => { this.toggleZoom(); }),
                      PinchGesture({ fingers: 2, distance: 5 })
                        .onActionStart((event: GestureEvent) => { this.startPinch(event); })
                        .onActionUpdate((event: GestureEvent) => { this.updatePinch(event); })
                        .onActionEnd(() => { this.finishZoom(); }),
                      PanGesture({ fingers: 1, direction: PanDirection.All, distance: 3 })
                        .onActionStart((event: GestureEvent) => { this.startPan(event); })
                        .onActionUpdate((event: GestureEvent) => { this.updatePan(event); })
                        .onActionEnd((event: GestureEvent) => { this.finishPan(event); }),
                      TapGesture({ count: 1 }).onAction(() => { this.showControls = !this.showControls; })
                    )
                  )
              } else {
                // 未放大态：不挂 Pan，水平滑动让给 Swiper 翻页
                Stack()
                  .width('100%')
                  .height('100%')
                  .gesture(
                    GestureGroup(
                      GestureMode.Exclusive,
                      TapGesture({ count: 2 }).onAction(() => {
                        if (idx === this.currentIndex) this.toggleZoom();
                      }),
                      PinchGesture({ fingers: 2, distance: 5 })
                        .onActionStart((event: GestureEvent) => { if (idx === this.currentIndex) this.startPinch(event); })
                        .onActionUpdate((event: GestureEvent) => { if (idx === this.currentIndex) this.updatePinch(event); })
                        .onActionEnd(() => { if (idx === this.currentIndex) this.finishZoom(); }),
                      TapGesture({ count: 1 }).onAction(() => {
                        this.showControls = !this.showControls;
                      })
                    )
                  )
              }
            }
            .width('100%')
            .height('100%')
            // 一镜到底 v2（2026-09-27）：morph 由宿主自绘飞行层完成——模态本体瞬开瞬收、
            // 与飞行层同帧交接（终态帧逐像素一致），本页不再挂 geometryTransition
            // （其「两端内容交叉淡化」机制是双影/闪现感的根源）。
            .onAreaChange((_oldArea: Area, newArea: Area) => {
              if (idx === this.currentIndex) {
                const w = Math.max(1, Number(newArea.width));
                const h = Math.max(1, Number(newArea.height));
                this.viewportWidth = w;
                this.viewportHeight = h;
                this.panX = this.clampPanX(this.panX, this.zoomScale);
                this.panY = this.clampPanY(this.panY, this.zoomScale);
              }
            })
          }, (url: string, idx: number) => `${idx}_${url}`)
        }
        .index(this.currentIndex)
        .vertical(false)
        .autoPlay(false)
        .indicator(false)
        .itemSpace(0)
        .curve(Curve.EaseOut)
        .duration(220)
        .onChange((index: number) => {
          this.currentIndex = index;
          this.resetZoom();
          // 翻页时刷新原图网络许可（3s 节流）：WiFi 断开/切到数据后及时回落 720，不再继续烧流量
          this.refreshOriginalAllowed();
          // P2 邻图预取 / P3 收紧（2026-09-26）：翻到新页即补齐 ±1 邻域基础档（kickedUrls 去重，
          // 重复触发零开销）；新当前图此时才拉高清档（hdAttempts 去重，已拉过/在途则跳过）；
          // +2 远邻图延迟到滑动停歇后再取，避免翻页动画期叠加 720 下载/解码突发
          for (const off of [-1, 0, 1]) {
            this.kickImage(index + off, off === 0 ? 1 : 0, off === 0);
          }
          this.scheduleFarNeighborKick();
          // 流式补页触发：距已加载图片末尾还剩 3 张时开始拉下一页，尽量让用户滑到头时新图已就位
          if (index >= this.urls.length - 3) {
            this.appendStreamPage();
          }
        })
        .width('100%')
        .height('100%')
      }

      if (this.showControls) {
        Column() {
          Row() {
            Stack() {
              // 补页中追加"加载中"后缀：长帖补页有网络耗时，需给出可见反馈（不新增胶囊、不改几何）
              Text(this.streamingMore
                ? `${this.currentIndex + 1} / ${this.urls.length} · 加载中`
                : `${this.currentIndex + 1} / ${this.urls.length}`)
                .fontSize(fs(14, this.fontScale))
                .fontColor(Color.White)
            }
            .backgroundColor(Theme.glassControlSolid(true))
            .border({ width: 0.5, color: Theme.glassControlLine(true) })
            .shadow({ radius: 8, color: '#33000000', offsetY: 1 })
            // 圆角 26：与全局卡片统一口径（本胶囊高约 28vp，圆角已被裁为全圆，视觉不变）
            .borderRadius(26)
            .padding({ left: 12, right: 12, top: 4, bottom: 4 })

            Blank()
          }
          .width('100%')
          .padding({ left: Spacing.lg, right: Spacing.lg, top: 12, bottom: 10 })

          Blank().layoutWeight(1)

          Row({ space: 12 }) {
            Blank().layoutWeight(1)
            Stack() {
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontColor([Color.White])
                .fontSize(fs(20, this.fontScale))
            }
            .width(48)
            .height(48)
            .borderRadius(24)
            .backgroundColor(Theme.glassControlSolid(true))
            .border({ width: 0.5, color: Theme.glassControlLine(true) })
            .shadow({ radius: 12, color: '#40000000', offsetY: 2 })
            .onClick(() => {
              // 关闭钮：复位缩放后统一走 onClose（路由页=router.back；模态=宿主收起+飞行层接管）
              this.resetZoom();
              this.onClose(this.currentIndex);
            })

            // 全部图片（2026-12-05）：位于「叉叉」与「下载」之间，尺寸/材质与左右两钮逐项一致。
            // 图标自绘 2×2 方块（不依赖 sys.symbol 名称，避免该符号在部分 SDK 缺失导致报错）
            if (this.galleryEnabled) {
              Stack() {
                Column({ space: 3 }) {
                  Row({ space: 3 }) {
                    Column().width(8).height(8).borderRadius(2).backgroundColor(Color.White)
                    Column().width(8).height(8).borderRadius(2).backgroundColor(Color.White)
                  }
                  Row({ space: 3 }) {
                    Column().width(8).height(8).borderRadius(2).backgroundColor(Color.White)
                    Column().width(8).height(8).borderRadius(2).backgroundColor(Color.White)
                  }
                }
              }
              .width(48)
              .height(48)
              .borderRadius(24)
              .backgroundColor(Theme.glassControlSolid(true))
              .border({ width: 0.5, color: Theme.glassControlLine(true) })
              .shadow({ radius: 12, color: '#40000000', offsetY: 2 })
              .accessibilityText('全部图片')
              // 节点 id：宿主打开图墙动画从这里取「起点矩形」（黑块接力膨胀的起点）
              .id('preview_gallery_btn')
              .onClick(() => {
                // 先复位缩放：图片墙从 1× 态接管，避免带着放大矩阵切层
                this.resetZoom();
                this.onOpenGallery();
              })
            }

            // 收藏图片（P4.6）：位于图片墙与保存之间，所有图片都显示（官方「收藏表情=收藏图片」）。
            // 点击回传当前图 url + 表情包 id（普通图为 0/0），宿主弹确认弹窗。
            Stack() {
              SymbolGlyph($r('sys.symbol.star'))
                .fontSize(fs(20, this.fontScale))
                .fontColor([Color.White])
            }
            .width(48)
            .height(48)
            .borderRadius(24)
            .backgroundColor(Theme.glassControlSolid(true))
            .border({ width: 0.5, color: Theme.glassControlLine(true) })
            .shadow({ radius: 12, color: '#40000000', offsetY: 2 })
            .accessibilityText('收藏图片')
            .onClick(() => {
              const url: string = this.urls.length > 0 ? this.urls[this.currentIndex] : '';
              const params: Record<string, Object> | undefined = this.previewParams;
              const pckId: number = params !== undefined && params['memePckId'] !== undefined ? Number(params['memePckId']) : 0;
              const picId: number = params !== undefined && params['memePicId'] !== undefined ? Number(params['memePicId']) : 0;
              this.onCollectMeme(url, pckId, picId);
            })

            // 保存改用系统安全控件 SaveButton：点击即临时获得图库写入授权（约 10 秒），
            // 因此无需在 module.json5 声明 READ/WRITE_IMAGEVIDEO，也无需运行时弹权限申请。
            // 外观为 48×48 实底圆钮（与左侧关闭钮逐项一致：同色实底 + 0.5vp 白描边 + 同款阴影），
            // 只把内层图标换成系统保存图标。
            Stack() {
              SaveButton({
                icon: SaveIconStyle.LINES,
                buttonType: ButtonType.Circle
              })
                .iconSize(fs(24, this.fontScale))
                .iconColor(Color.White)
                // 实底（不用 Color.Transparent）：安全控件自带不透明背托，透明底会被系统判为非法样式而回退，
                // 观感变成与外壳割裂的纯黑圆盘；改传不透明实底后与背托同源，和关闭钮逐项一致
                // （坑 29：backgroundColor 属安全控件白名单，材质类属性则不在白名单，禁止挂）
                .backgroundColor(Theme.glassControlSolid(true))
                .borderWidth(0)
                // 44 < 外壳 48：border 绘制在子节点之下，控件填满会把外壳 0.5vp 白描边整圈盖掉，缩小后描边露出
                .width(44)
                .height(44)
                .enabled(this.urls.length > 0)
                .onClick(async (_event: ClickEvent, result: SaveButtonOnClickResult) => {
                  if (this.saving || this.urls.length === 0) {
                    return;
                  }
                  if (result !== SaveButtonOnClickResult.SUCCESS) {
                    this.getUIContext().getPromptAction().showToast({ message: '未获得保存授权，请重试' });
                    return;
                  }
                  await this.saveCurrentImage();
                })
              if (this.saving) {
                LoadingProgress()
                  .width(20)
                  .height(20)
                  .color(Color.White)
              }
            }
            .width(48)
            .height(48)
            .borderRadius(24)
            .backgroundColor(Theme.glassControlSolid(true))
            .border({ width: 0.5, color: Theme.glassControlLine(true) })
            .shadow({ radius: 12, color: '#40000000', offsetY: 2 })
            .clip(true)
          }
          .width('100%')
          .padding({ left: Spacing.lg, right: Spacing.lg, bottom: 28 })
        }
        .width('100%')
        .height('100%')
        .alignItems(HorizontalAlign.Start)
        .hitTestBehavior(HitTestMode.Transparent)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
  }

  /**
   * 显示 src 三级解析：imageSources 里的本地路径（高清/基础档）> 原始 URL（改前直连行为）。
   * 纯函数读 @State Record：整体赋值后所有 Image 的 src 自动重算。
   */
  private srcOf(idx: number): string {
    const url: string = this.urls[idx] ?? '';
    if (url.length === 0) {
      return url;
    }
    const local: string | undefined = this.imageSources[url];
    return local !== undefined ? local : url;
  }

  /**
   * 初始图的显示源（2026-09-27 v2.2）：优先用宿主解码好的交接位图（零解码空窗），
   * 直到该图出现「不同路径」的更高清落地（720 升级到与位图不同的文件）才切回 URL 源。
   * 同文件路径反复写不触发切换（防自 swap 造成二次解码闪）。
   */
  private displaySrc(idx: number): string | image.PixelMap {
    if (idx === this.initialIndex && this.initialPixelMap !== null
      && !this.initialPmSwapped && this.initialPixelMapPath.length > 0) {
      // 2026-12-12 方案 2：初始图在「升级完成」前恒用交接位图（不再被 360 基础档落地打断）——
      // 保证与原图位图的替换是 PixelMap → PixelMap，而不是 PixelMap → string → PixelMap 两次换源。
      // 不开原图时 720 落地路径与位图来源同文件、initialPmSwapped 不置位，行为与改前一致。
      return this.initialPixelMap;
    }
    return this.srcOf(idx);
  }

  /**
   * 写入本地显示路径（整体赋新对象触发重渲染）。isHd=false 的基础档结果若晚于高清档
   * 到达则丢弃，避免显示被降级覆盖。
   */
  private setLocalSrc(url: string, path: string, isHd: boolean): void {
    if (this.imageSources[url] === path) {
      return;
    }
    if (!isHd && this.hdDoneUrls.has(url)) {
      return;
    }
    // 初始图的交接位图：仅当高清落地文件与位图来源不同（真升级）时切回 URL 源；
    // 同文件（位图本来就是高清档）不切，防自 swap 造成二次解码闪
    if (isHd && this.initialPixelMap !== null && !this.initialPmSwapped
      && path !== this.initialPixelMapPath
      && this.initialIndex >= 0 && url === this.urls[this.initialIndex]) {
      this.initialPmSwapped = true;
    }
    const next: Record<string, string> = {};
    const keys: string[] = Object.keys(this.imageSources);
    for (const k of keys) {
      next[k] = this.imageSources[k];
    }
    next[url] = path;
    this.imageSources = next;
  }

  /**
   * 标记真图已上屏（整体赋新对象触发重渲染）。占位图/错误永不置位——
   * 对应 Image 保持透明，转圈指示层接管，直到真图落地后淡入。
   */
  private markImageReady(url: string): void {
    if (url.length === 0 || this.imageReady[url] === true) {
      return;
    }
    const next: Record<string, boolean> = {};
    const keys: string[] = Object.keys(this.imageReady);
    for (const k of keys) {
      next[k] = this.imageReady[k];
    }
    next[url] = true;
    this.imageReady = next;
  }

  /**
   * 页面是否可显示真图：url 已确认真图；或初始页仍在用宿主交接位图——
   * morph 首帧必须立即全量上屏，不能吃淡入，否则与宿主飞行层交接出现黑帧。
   */
  private isPageReady(idx: number): boolean {
    if (idx === this.initialIndex && this.initialPixelMap !== null
      && !this.initialPmSwapped && this.initialPixelMapPath.length > 0) {
      return true;
    }
    const url: string = this.urls[idx] ?? '';
    if (url.length === 0) {
      return false;
    }
    // 2026-12-12「加载完再闪一下」修复：已有本地源（imageSources 命中）即视为可显示，
    // 不再依赖 onComplete 的 imageReady —— 否则「交接位图 → 原图 string」切换瞬间
    // initialPmSwapped 置位后本函数回落到 imageReady，opacity 1→0→1 淡出淡入（就是那一闪）。
    // 本地文件损坏仍由 onError 撤 imageSources 后回到未就绪（转圈 + 重试），不会白屏。
    if (this.imageSources[url] !== undefined) {
      return true;
    }
    return this.imageReady[url] === true;
  }

  /**
   * 直连回退档命中贴吧贴字占位（200×200/238×238）：HTTP 200、onError 不触发，
   * 主动按失败兜底重 kick 基础档解析链一次（directRetryUrls 一次性守卫与
   * handleImageError 同口径，防「重 kick → 同一占位 → 再 kick」死循环）。
   * 显示侧保持透明+转圈，真图落地后淡入。
   */
  private handlePlaceholder(idx: number): void {
    if (idx < 0 || idx >= this.urls.length) {
      return;
    }
    const url: string = this.urls[idx];
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return;
    }
    if (this.directRetryUrls.has(url)) {
      return;
    }
    this.directRetryUrls.add(url);
    this.kickedUrls.delete(url);
    this.kickImage(idx, 1, false);
  }

  /**
   * 显示失败兜底（2026-09-26 可靠性改造）：此前预览页 Image 无 onError——
   * 无本地缓存且直连失败即黑屏，本地文件偶发损坏则永久空白，都是「重开才能加载」的另一来源。
   * ① 本地 file:// 失败：撤本地 src 回退直连显示，并清一次性标记重 kick 解析链一次；
   * ② 直连失败：清 kickedUrls 重 kick 基础档链一次。
   * directRetryUrls 一次性守卫：同一 url 每会话只兜底一次，防「重 kick → 同一坏文件 →
   * 再 error」死循环（校验通过的缓存仍坏属极罕见场景，放弃重试维持现状）。
   */
  private handleImageError(idx: number): void {
    if (idx < 0 || idx >= this.urls.length) {
      return;
    }
    const url: string = this.urls[idx];
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return;
    }
    const local: string | undefined = this.imageSources[url];
    if (local !== undefined && local.startsWith('file://')) {
      if (this.directRetryUrls.has(url)) {
        return;
      }
      this.directRetryUrls.add(url);
      // 撤本地路径（整体赋新对象触发重渲染），显示回落原始 URL 直连
      const next: Record<string, string> = {};
      for (const k of Object.keys(this.imageSources)) {
        if (k !== url) {
          next[k] = this.imageSources[k];
        }
      }
      this.imageSources = next;
      this.kickedUrls.delete(url);
      this.kickImage(idx, 1, false);
      return;
    }
    if (this.directRetryUrls.has(url)) {
      return;
    }
    this.directRetryUrls.add(url);
    this.kickedUrls.delete(url);
    this.kickImage(idx, 1, false);
  }

  /**
   * 单图解析链（2026-09-23 预览提速；P3 收紧 2026-09-26）：
   * ① P1 同步直出：getVerifiedCachedPath 命中（宫格显示/预热已落地的同 HASH 文件，
   *    90% 以上场景）→ 本帧即 file:// 上屏，零网络等待——这是「第一张图慢」的根治点；
   * ② 基础档：未命中时 resolve（与宫格在途请求按缓存文件名合流，不重复下载），落地即显示；
   * ③ P4 高清档：resolvePreview 拉 w%3D720（独立 pv_ 缓存），落地后静默替换——
   *    全屏 Contain 与双击/捏合放大的清晰度终态，高于改前的 400 档。
   *    P3：高清档只在 includeHd=true（当前图）时拉取；邻图滑到成为当前图时由翻页回调补拉。
   * 每条链各占一个闸门槽位（priority：当前图 1 插队 / 邻图 0），失败静默回落直连。
   */
  /** 初始图 url（越界返回空串） */
  private initialUrlOf(): string {
    return this.initialIndex >= 0 && this.initialIndex < this.urls.length
      ? this.urls[this.initialIndex] : '';
  }

  /**
   * 是否走双层：仅「初始图 + 宿主给了交接位图 + 开着原图开关 + 该图确有原图档」。
   * 不开原图 / 无原图档时保持单层旧逻辑（360→720 换源实测不闪，零回归）。
   */
  private isInitialDualLayer(idx: number): boolean {
    if (idx !== this.initialIndex || this.initialPixelMap === null
      || this.initialPixelMapPath.length === 0 || !this.showOriginal) {
      return false;
    }
    const url: string = this.urls[idx] ?? '';
    return url.length > 0 && this.originalOf(url).length > 0;
  }

  /** 底层位图 src（isInitialDualLayer 为真时非空；类型收窄用） */
  private initialPmSrc(): image.PixelMap {
    return this.initialPixelMap as image.PixelMap;
  }

  /**
   * 设置初始图顶层高清源（2026-12-12 方案 3）：与底层同文件则跳过（无需替换）。
   * 顶层用新建 Image 节点加载，加载完成才撤底层 → 全程无同节点换源，零清空帧。
   */
  private setOverlaySrc(url: string, fileUri: string): void {
    // imageSources 同步（保存到图库 / 切页回来等非显示路径使用）
    this.setLocalSrc(url, fileUri, true);
    if (url !== this.initialUrlOf() || !this.isInitialDualLayer(this.initialIndex)) {
      return;
    }
    if (fileUri === this.initialPixelMapPath || this.overlaySrc === fileUri) {
      return;
    }
    // 顶层只允许设置一次：原图落地后不再被任何档替换（防同节点二次换源）
    if (this.overlaySrc.length > 0) {
      return;
    }
    this.overlayReady = false;
    this.overlaySrc = fileUri;
  }

  /**
   * 顶层高清加载完成：延迟一拍再淡入。onComplete 早于纹理真正上屏
   * （真机日志：overlay set → ready 仅 1~3ms，且每次连触发两次、间隔 7~21ms），
   * 立即显示仍会空一帧；60ms 足够纹理上传，配合底层常驻做到零空窗。
   */
  private onOverlayComplete(url: string): void {
    if (this.overlaySrc.length === 0 || this.overlayReady) {
      return;
    }
    const src: string = this.overlaySrc;
    setTimeout(() => {
      if (this.overlaySrc !== src || this.overlayReady) {
        return;
      }
      this.overlayReady = true;
      this.markImageReady(url);
    }, 60);
  }

  /** 顶层高清加载失败：撤顶层、保留底层（不降级、不闪） */
  private onOverlayError(): void {
    this.overlaySrc = '';
    this.overlayReady = false;
  }

  /**
   * 原图直链查询（2026-12-11）：按 url 定位同序原图档；无更高清档返回空串。
   * 判定「更高清」用 o !== url：服务端只给 originSrc 的图（URL 本身无 w 参数）原图与省流档同源，
   * 拉原图不会更清晰，直接回落 720 链。
   */
  private originalOf(url: string): string {
    const idx: number = this.urls.indexOf(url);
    if (idx < 0) {
      return '';
    }
    const o: string = idx < this.originalUrls.length ? this.originalUrls[idx] : '';
    if (o.length === 0 || o === url) {
      return '';
    }
    return o;
  }

  /**
   * 刷新原图网络许可（2026-12-11）：开关关 → 不允许；未勾「仅 WiFi」→ 允许；
   * 勾了仅 WiFi → 查网络类型，WiFi 才允许，非 WiFi / 查询失败一律不允许（保守省流量）。
   * 翻页时调用有 3s 节流，避免高频 getDefaultNet；首次打开必查（时间戳初值 0）。
   */
  private async refreshOriginalAllowed(force: boolean = false): Promise<void> {
    if (!this.showOriginal) {
      this.originalAllowed = false;
      return;
    }
    if (!this.originalWifiOnly) {
      this.originalAllowed = true;
      return;
    }
    const now: number = Date.now();
    if (!force && now - this.originalNetCheckedAt < 3000) {
      return;
    }
    this.originalNetCheckedAt = now;
    let wifi: boolean | null = null;
    try {
      wifi = await isOnWifi();
    } catch (e) {
      wifi = null;
    }
    const prev: boolean = this.originalAllowed;
    this.originalAllowed = wifi === true;
    if (!prev && this.originalAllowed) {
      // 异步判定从「不允许」升到「允许」：当前图补拉原图（首帧按未知态只拉了 720 兜底）
      this.upgradeCurrentToOriginal();
    }
  }

  /**
   * 把当前图升级到原图档：清掉 720 链占位的 hdAttempts 标记后重新踢一次高清链。
   * 仅当开关开、有更高清档、原图尚未落地时执行；幂等（hdAttempts 重设后不会重复进入）。
   */
  private upgradeCurrentToOriginal(): void {
    const idx: number = this.currentIndex;
    const url: string = idx >= 0 && idx < this.urls.length ? this.urls[idx] : '';
    if (url.length === 0 || this.originalOf(url).length === 0 || this.origDoneUrls.has(url)) {
      return;
    }
    this.hdAttempts.delete(url);
    this.kickImage(idx, 1, true);
  }

  private kickImage(idx: number, priority: number, includeHd: boolean): void {
    if (idx < 0 || idx >= this.urls.length) {
      return;
    }
    const url: string = this.urls[idx];
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return;
    }
    // ① 同步直出基础档（2026-12-06 图片档位收敛）：查列表卡/详情宫格共用的 g_ 空间 360 档——
    // 降档后默认空间已无列表缓存，不改则「帖子外打开图片」同步直出必 miss → 直连低清起步 + 转圈
    const local: string | null = ImageCache.getVerifiedCachedPath(ImageCache.toThumbUrl(url), 'g_');
    if (local !== null) {
      this.setLocalSrc(url, local, false);
    }
    // ② 同步直出高清档（2026-09-26；2026-12-11 增补原图档）：原图档（o_）已在盘上 >
    //    pv_ 720 已在盘上 → 首帧即高清终态，零网络、零二次替换闪变；标记终态后基础档晚到不会降级覆盖。
    //    只有 720 在盘上时不置 hdAttempts —— 开关开时仍要由 ④ 拉原图（720 先上屏兜底）。
    //    本地原图查询不受网络许可影响（读盘零流量）：开关开且本地有原图就直出。
    const origUrl: string = this.showOriginal ? this.originalOf(url) : '';
    const origSync: string | null = origUrl.length > 0 ? ImageCache.getOriginalCachedPath(origUrl) : null;
    const hdSync: string | null = ImageCache.getPreviewCachedPath(url);
    if (origSync !== null) {
      // 初始图走双层顶层（原图已在盘 = 二次打开场景，也零换源）；其余页普通换源
      this.setOverlaySrc(url, origSync);
      this.hdDoneUrls.add(url);
      this.origDoneUrls.add(url);
      this.hdAttempts.set(url, 1);
    } else if (hdSync !== null) {
      this.setLocalSrc(url, hdSync, true);
      this.hdDoneUrls.add(url);
      if (origUrl.length === 0) {
        this.hdAttempts.set(url, 1);
      }
    }
    if (!this.kickedUrls.has(url)) {
      this.kickedUrls.add(url);
      (async (): Promise<void> => {
        const granted: boolean = await acquireImagePreloadSlot(priority);
        if (!granted) {
          return; // 排队期间被取消（如帖子退页）：放弃，未占槽不 release
        }
        try {
          if (local === null) {
            // ③ 基础档：in-flight 合流——宫格那条解析还在路上时这里直接等它，不排第二次队
            // 2026-12-06 图片档位收敛：基础档用 g_ 空间 360 档（列表/帖内已看过的图零下载秒出）
            const basic: string = await ImageCache.resolve(ImageCache.toThumbUrl(url), false, 'g_');
            if (basic.startsWith('file://')) {
              this.setLocalSrc(url, basic, false);
            }
          }
        } catch (e) {
          // 静默：显示侧维持原始 URL 直连（与改前行为一致），不影响浏览
        } finally {
          releaseImagePreloadSlot();
        }
      })();
    }
    if (includeHd && !this.hdAttempts.has(url)) {
      // ④ 高清档：当前图直跑（闸门 priority 插队）；邻图只经串行队列（scheduleFarNeighborKick）。
      //    2026-12-11：开关开且网络许可 + 有更高清档 → 拉原图（失败自动回落 720）
      this.hdAttempts.set(url, 1);
      this.currentHdActive++;
      this.runHdChain(url, priority, (): void => {
        this.currentHdActive = Math.max(0, this.currentHdActive - 1);
        this.pumpHdQueue();
      }, this.originalAllowed && origUrl.length > 0);
    }
  }

  /**
   * 高清档下载链（2026-09-26 可靠性改造）：失败按 2s/8s 阶梯重试、上限 2 次重试——
   * 旧版一次性标记（hdKickedUrls）导致偶发失败后本会话永不重试，只能「退出重开」自愈。
   * onSettled：首次终局（成功或首次失败）回调一次，供当前图放行邻图串行队列；
   * 重试链传 null（队列早已放行，重试在后台独立继续，不把队列卡死整个重试窗口）。
   */
  private runHdChain(url: string, priority: number, onSettled: (() => void) | null,
    allowOriginal: boolean = false): void {
    (async (): Promise<void> => {
      let done: boolean = false;
      try {
        const granted: boolean = await acquireImagePreloadSlot(priority);
        if (!granted) {
          // 排队期间被取消（如帖子退页）：放弃本轮高清档（重试链后续兜底），未占槽不 release
          if (onSettled !== null) {
            onSettled();
          }
          return;
        }
        try {
          // 2026-12-11：原图优先（开关开 + 网络许可 + 有更高清档）。原图失败 / 被占位检测
          // 拦截一律回落 720 链 —— 保证开关打开后画质下限不低于现状，不会「开了原图反而更糊」。
          let hd: string = '';
          let fromOriginal: boolean = false;
          const origUrl: string = allowOriginal ? this.originalOf(url) : '';
          if (origUrl.length > 0) {
            try {
              hd = await ImageCache.resolveOriginal(origUrl);
            } catch (e) {
              hd = '';
            }
            if (hd.startsWith('file://')) {
              fromOriginal = true;
            } else {
              hd = '';
            }
          }
          if (hd.length === 0) {
            hd = await ImageCache.resolvePreview(url);
          }
          if (hd.startsWith('file://')) {
            done = true;
            if (fromOriginal) {
              this.origDoneUrls.add(url);
              // 初始图走双层顶层（新建节点加载，零换源）；其余页普通换源
              this.setOverlaySrc(url, hd);
            } else if (!this.origDoneUrls.has(url)) {
              // 原图已是终态时，晚到的 720 不覆盖（防画质回退）；无原图则正常上屏
              this.setLocalSrc(url, hd, true);
            }
          }
        } catch (e) {
          // 静默：显示侧维持基础档/原始 URL 直连
        } finally {
          releaseImagePreloadSlot();
        }
      } catch (e) {
        // 闸门等待异常：按失败走重试链
      }
      if (done) {
        this.hdDoneUrls.add(url);
      } else {
        const attempt: number = this.hdAttempts.get(url) ?? 0;
        if (attempt <= 2) {
          this.hdAttempts.set(url, attempt + 1);
          const timer: number = setTimeout(() => {
            this.hdRetryTimers.delete(url);
            this.runHdChain(url, priority, null, allowOriginal);
          }, attempt === 1 ? 2000 : 8000);
          this.hdRetryTimers.set(url, timer);
        }
        // attempt>2：首拉 + 2 次重试全败，放弃，显示维持现状
      }
      if (onSettled !== null) {
        onSettled();
      }
    })();
  }

  /**
   * 邻图高清档串行泵：队首逐张放行、一次一张；当前图 HD 在途时暂停——
   * 全局任何时刻至多「当前图一张 + 邻图一张」720 在途，且下载全部走既有并发闸门。
   */
  private pumpHdQueue(): void {
    if (this.hdQueueDraining || this.currentHdActive > 0) {
      return;
    }
    const next: string | undefined = this.hdQueue.shift();
    if (next === undefined) {
      return;
    }
    this.hdQueueDraining = true;
    this.runHdChain(next, 0, (): void => {
      this.hdQueueDraining = false;
      this.pumpHdQueue();
    });
  }

  /**
   * P3（2026-09-26）：+2 远邻图延迟预取——翻页动画与当前图高清档下载/解码期间不抢
   * 闸门与网络，停歇 350ms 后再以普通档拉基础档（清旧定时器防连翻堆积）。
   * B2（2026-09-26 可靠性改造）：±1 紧邻图的高清档也在停歇后预热——只入串行队列
   * （当前图 HD 在途时暂停、一次一张，不在翻页动画期抢带宽），滑到该图时 720
   * 大概率已落地或已在途；hdAttempts 去重，同一张全会话只排一次。
   */
  private scheduleFarNeighborKick(): void {
    if (this.farNeighborTimer >= 0) {
      clearTimeout(this.farNeighborTimer);
    }
    this.farNeighborTimer = setTimeout(() => {
      this.farNeighborTimer = -1;
      this.kickImage(this.currentIndex + 2, 0, false);
      for (const off of [-1, 1]) {
        const nIdx: number = this.currentIndex + off;
        if (nIdx < 0 || nIdx >= this.urls.length) {
          continue;
        }
        const nUrl: string = this.urls[nIdx];
        if (!nUrl.startsWith('http://') && !nUrl.startsWith('https://')) {
          continue;
        }
        if (this.hdAttempts.has(nUrl) || this.hdQueue.indexOf(nUrl) >= 0) {
          continue;
        }
        this.hdAttempts.set(nUrl, 1);
        this.hdQueue.push(nUrl);
      }
      this.pumpHdQueue();
    }, 350);
  }

  private getScale(idx: number): number {
    return idx === this.currentIndex ? this.zoomScale : 1;
  }

  private getPanX(idx: number): number {
    return idx === this.currentIndex ? this.panX : 0;
  }

  private getPanY(idx: number): number {
    return idx === this.currentIndex ? this.panY : 0;
  }

  private toggleZoom(): void {
    if (this.zoomScale > 1.05) {
      // 缩回原位：动画平滑回正
      this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
        this.zoomScale = 1;
        this.panX = 0;
        this.panY = 0;
      });
      this.dragReady = false;
    } else {
      // 双击放大：动画平滑放大到 2x
      this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
        this.zoomScale = 2;
        this.panX = this.clampPanX(this.panX, this.zoomScale);
        this.panY = this.clampPanY(this.panY, this.zoomScale);
      });
    }
  }

  private startPinch(event: GestureEvent): void {
    this.pinchBaseScale = this.zoomScale;
    this.pinchBasePanX = this.panX;
    this.pinchBasePanY = this.panY;
    this.pinchCenterX = Number(event.pinchCenterX);
    this.pinchCenterY = Number(event.pinchCenterY);
  }

  private updatePinch(event: GestureEvent): void {
    const rawScale: number = this.pinchBaseScale * Number(event.scale);
    const nextScale: number = Math.max(1, Math.min(4, rawScale));
    const centerX: number = Number(event.pinchCenterX);
    const centerY: number = Number(event.pinchCenterY);
    const baseScale: number = Math.max(0.01, this.pinchBaseScale);
    const scaleRatio: number = nextScale / baseScale;
    const baseCenterX: number = this.viewportWidth / 2;
    const baseCenterY: number = this.viewportHeight / 2;
    const contentX: number = (this.pinchBasePanX + this.pinchCenterX - baseCenterX) / baseScale;
    const contentY: number = (this.pinchBasePanY + this.pinchCenterY - baseCenterY) / baseScale;
    const nextPanX: number = (centerX - baseCenterX) - contentX * nextScale;
    const nextPanY: number = (centerY - baseCenterY) - contentY * nextScale;
    this.zoomScale = nextScale;
    this.panX = this.clampPanX(nextPanX, nextScale);
    this.panY = this.clampPanY(nextPanY, nextScale);
  }

  private finishZoom(): void {
    if (this.zoomScale < 1.05) {
      this.zoomScale = 1;
    }
    if (this.zoomScale === 1) {
      this.panX = 0;
      this.panY = 0;
    } else {
      this.panX = this.clampPanX(this.panX, this.zoomScale);
      this.panY = this.clampPanY(this.panY, this.zoomScale);
    }
  }

  private startPan(event: GestureEvent): void {
    this.panStartX = event.offsetX;
    this.panStartY = event.offsetY;
    this.panBaseX = this.panX;
    this.panBaseY = this.panY;
    this.dragReady = this.zoomScale > 1.05;
  }

  private updatePan(event: GestureEvent): void {
    if (this.dragReady && this.zoomScale > 1.05) {
      this.panX = this.clampPanX(this.panBaseX + event.offsetX - this.panStartX, this.zoomScale);
      this.panY = this.clampPanY(this.panBaseY + event.offsetY - this.panStartY, this.zoomScale);
    }
  }

  private finishPan(event: GestureEvent): void {
    if (this.dragReady && this.zoomScale > 1.05) {
      this.panX = this.clampPanX(this.panX, this.zoomScale);
      this.panY = this.clampPanY(this.panY, this.zoomScale);
      this.dragReady = false;
    }
  }

  private clampPanX(value: number, scale: number): number {
    const limit: number = Math.max(0, (this.viewportWidth * Math.max(1, scale - 1)) / 2);
    return Math.max(-limit, Math.min(limit, value));
  }

  private clampPanY(value: number, scale: number): number {
    const limit: number = Math.max(0, (this.viewportHeight * Math.max(1, scale - 1)) / 2);
    return Math.max(-limit, Math.min(limit, value));
  }

  private resetZoom(): void {
    this.zoomScale = 1;
    this.panX = 0;
    this.panY = 0;
    this.dragReady = false;
  }

  /**
   * 流式补页（2026-09-17）：拉取后续楼层页，把其中的图片追加到 `urls`。
   * - 复用详情页同一套分页参数与同一份"下一页"缓存（`takeThreadNextPage`），顺序口径与
   *   `ThreadDetail.collectAllImages()` 完全一致：逐楼层 images → 该楼 comments[].images。
   *   刻意不含 `result.detail.images`：那是主楼（第 1 页）内容，打开浏览时已随 urls 带入，
   *   若每页都收会造成主楼图片重复。
   * - 单次触发最多翻 `MAX_STREAM_FETCH_PER_TRIGGER` 页：楼层页可能整页无图（纯文字楼层），
   *   需连续翻页才能凑到新图；凑到即停，剩余交给下一次滑动触发，避免"滑一下就拉好几页"。
   * - 失败静默：保持已加载图片可用，用户滑到末尾会再次触发（自然重试），不弹错误打断浏览。
   */
  private async appendStreamPage(): Promise<void> {
    if (this.streamingMore || this.streamEnded) {
      return;
    }
    this.streamingMore = true;
    try {
      let fetched: number = 0;
      while (fetched < MAX_STREAM_FETCH_PER_TRIGGER && !this.streamEnded) {
        fetched++;
        const page: number = this.nextStreamPage;
        const cached: ThreadDetailResult | undefined =
          TiebaService.getInstance().takeThreadNextPage(this.streamTid, this.streamSortType, this.streamSeeLz, page);
        const result: ThreadDetailResult = cached !== undefined
          ? cached
          : await TiebaService.getInstance().fetchThreadDetail(
            this.streamTid, page, this.streamSortType, this.streamSeeLz, this.streamForumId, this.streamCommentRn, 0);
        // 游标先行推进：本页即使无图也必须前进，否则会在纯文字页上原地打转
        this.nextStreamPage = page + 1;
        if (this.nextStreamPage > this.maxStreamPage) {
          this.streamEnded = true;
        }
        const fresh: StreamImageBatch = this.extractStreamImages(result.floors ?? []);
        if (fresh.urls.length > 0) {
          this.urls = [...this.urls, ...fresh.urls];
          // 原图直链同步追加（与 urls 严格同序）：缺失由 originalOf 判定回落省流档
          this.originalUrls = [...this.originalUrls, ...fresh.origins];
          break;
        }
      }
    } catch (e) {
      console.error('[IMGSTREAM] 补页失败:', (e as Error).message);
    } finally {
      this.streamingMore = false;
    }
    // 缓冲：本次补完后立刻预取下一页，令下一次滑动直接命中内存缓存（与详情页共用同一份缓存，
    // 返回详情页继续下滑时也能命中，等于顺带帮忙预取）
    if (!this.streamEnded) {
      TiebaService.getInstance().prefetchThreadNextPage(
        this.streamTid, this.nextStreamPage - 1, this.streamSortType, this.streamSeeLz,
        this.streamForumId, this.streamCommentRn);
    }
  }

  /**
   * 从楼层页结果提取图片，顺序与 `ThreadDetail.collectAllImages()` 逐项一致。
   * 2026-09-20 预览解耦：**只收楼层图，不再收集楼中楼（comments）图片**——
   * 楼中楼图片预览已独立（宫格点击走单张预览），主图流左右滑/补页均不应出现楼中楼图。
   * 空串过滤仅为防御：空 url 不可渲染，正常解析不应产生。
   */
  private extractStreamImages(floors: FloorItem[]): StreamImageBatch {
    const urls: string[] = [];
    const origins: string[] = [];
    for (const floor of floors) {
      if (floor.images && floor.images.length > 0) {
        // 单循环同时产出两数组：urls 跳过空串，origins 用同一下标取值 →
        // 与改造前 filter 语义一致，且两侧索引严格对齐（空串 origin 由消费侧回落）
        const floorOrigins: string[] = floor.imageOrigins ?? [];
        for (let i = 0; i < floor.images.length; i++) {
          const u: string = floor.images[i];
          if (u.length === 0) {
            continue;
          }
          urls.push(u);
          origins.push(i < floorOrigins.length ? floorOrigins[i] : '');
        }
      }
    }
    return { urls, origins };
  }

  private async saveCurrentImage(): Promise<void> {
    if (this.urls.length === 0 || this.saving) {
      return;
    }
    this.saving = true;
    let createdUri: string = '';
    try {
      const helper = photoAccessHelper.getPhotoAccessHelper(this.context);
      // SaveButton 的临时授权窗口很短（约 10 秒），因此先在窗口内建好媒体库资源并拿到 fd，
      // 之后的网络下载与写文件不再受该窗口限制。
      createdUri = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, 'jpg');
      const dest = await fileIo.open(createdUri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE);
      try {
        const imageUrl: string = this.urls[this.currentIndex];
        // 2026-12-12：保存链与「默认显示原图」开关解耦 —— 保存始终优先原图（最高画质）：
        // ① o_ 原图本地（零网络拷贝）→ ② pv_ 720 本地 → ③ 下载原图 URL → ④ 下载 720 兜底。
        const origUrl: string = this.originalOf(imageUrl);
        const hasOrigin: boolean = origUrl.length > 0;
        let localPath: string | null = hasOrigin ? ImageCache.getOriginalCachedPath(origUrl) : null;
        if (localPath === null) {
          localPath = ImageCache.getPreviewCachedPath(imageUrl);
        }
        if (localPath !== null) {
          const srcFile: fileIo.File =
            fileIo.openSync(localPath.substring('file://'.length), fileIo.OpenMode.READ_ONLY);
          try {
            await fileIo.copyFile(srcFile.fd, dest.fd);
          } finally {
            fileIo.closeSync(srcFile);
          }
        } else {
          const headers: Record<string, string> = {
            'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
            'Referer': 'https://tieba.baidu.com/'
          };
          let bytes: ArrayBuffer = new ArrayBuffer(0);
          if (hasOrigin) {
            try {
              bytes = await HttpClient.getBinary(origUrl, headers);
            } catch (e) {
              bytes = new ArrayBuffer(0);
            }
          }
          if (bytes.byteLength === 0) {
            // 原图不可用 / 无原图档：回落 720 档（比省流 URL 清晰）
            bytes = await HttpClient.getBinary(ImageCache.toPreviewUrl(imageUrl), headers);
          }
          if (bytes.byteLength === 0) {
            throw new Error('图片内容为空');
          }
          await fileIo.write(dest.fd, bytes);
        }
      } finally {
        await fileIo.close(dest);
      }
      this.getUIContext().getPromptAction().showToast({ message: '已保存到图库' });
    } catch (e) {
      // 写入失败时清掉刚建好的空资源，避免图库里残留空白图片
      if (createdUri.length > 0) {
        try {
          await photoAccessHelper.MediaAssetChangeRequest.deleteAssets(this.context, [createdUri]);
        } catch (cleanupError) {
        }
      }
      this.getUIContext().getPromptAction().showToast({ message: '保存失败，请重试' });
    } finally {
      this.saving = false;
    }
  }
}

/**
 * 路由页薄壳（2026-09-27 组件化）：保留 `pages/ImagePreview` 的 @Entry 注册——
 * 楼中楼详情（SubPostDetail）仍走 pushUrl 打开本页（系统默认转场，零变化）。
 * 主体逻辑全部在上方 PreviewView 组件内；ThreadDetail 的一镜到底模态也挂载同一组件。
 */
@Entry
@Component
struct ImagePreview {
  @State pageParams: Record<string, Object> | undefined = undefined;

  aboutToAppear(): void {
    // P0-2 归因打点：预览页是报告 TOP5 之一（单机强度高、设备数少），登记页面上下文
    PerfTrace.setPage('ImagePreview');
    this.pageParams = this.getUIContext().getRouter().getParams() as Record<string, Object> | undefined;
  }

  /** 路由页内收藏图片（P4.17：改本地收藏，不走账号级 collect 接口） */
  private async doCollectInRoute(url: string, pckId: number, picId: number): Promise<void> {
    try {
      const store: LocalMemeStore = LocalMemeStore.getInstance();
      await store.init(getContext(this) as common.Context);
      const item: LocalMemeItem = {
        url: url,
        thumb: url,
        width: 0,
        height: 0,
        addedAt: Date.now()
      };
      await store.add(item);
      this.getUIContext().getPromptAction().showToast({ message: '已收藏到本地' });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '收藏失败，请重试' });
    }
  }

  build() {
    // @Entry build 根必须是容器：薄壳包一层全屏 Stack
    Stack() {
      PreviewView({
        previewParams: this.pageParams,
        onClose: (): void => {
          this.getUIContext().getRouter().back();
        },
        onCollectMeme: (url: string, pckId: number, picId: number): void => {
          this.doCollectInRoute(url, pckId, picId);
        }
      })
    }
    .width('100%')
    .height('100%')
  }
}