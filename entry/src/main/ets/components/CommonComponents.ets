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

import { Theme, Spacing, Radius, isDarkMode, ImmBlur, ImmMaterial, fs, isWideBarColumnDev } from '../common/Theme';
import { PerfTrace } from '../common/PerfTrace';
// 图片落地分批泵（2026-12-07）：与详情页共用同一队列，避免多卡同帧换源挤爆主线程
import { queueImgLand } from '../common/ImgLandPump';
import { ImageCache } from '../cache/ImageCache';
import { DiagBeacon } from '../common/diag/DiagBeacon';
import {
  acquireImagePreloadSlot as acquireImagePreloadSlotInner,
  releaseImagePreloadSlot as releaseImagePreloadSlotInner
} from '../cache/ImageCache';
import { TiebaService } from '../service/TiebaService';
import { display } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

const LOG_DOMAIN: number = 0x0A01;
const TAG: string = 'TiebaImgCard';
const MAX_URL_LOG: number = 120;

/**
 * 列表卡「预载视口门控」探针（2026-12-05）：
 * 任一张卡的可见性回调触发即置 true。若某张卡挂载 1.5s 后仍为 false ——
 * 说明可见性回调在本容器不生效（窗口化挂载 / 分桶 Column 等），该卡退回「挂载即预载」的旧行为，
 * 保证缓存不会因门控失效而永不落地。
 */
let CARD_PRELOAD_PROBE_FIRED: boolean = false;
const CARD_PRELOAD_FALLBACK_MS: number = 1500;
/** 2026-12-06（转场保护窗）：与 ThreadList.PAGE_GUARD_MS 同口径——页面转场期内暂缓整卡预载 */
const CARD_PAGE_GUARD_MS: number = 650;

function shortUrl(url: string): string {
  return url.length > MAX_URL_LOG ? url.substring(0, MAX_URL_LOG) + '...' : url;
}

/**
 * 2026-12-05 宫格「闪一下」诊断打点（临时，定位完成后删除或置 false）。
 * 事件口径（hilog TAG=GSHINE，行首自带毫秒时间，抓法：
 *   hdc shell hilog | findstr GSHINE）：
 *   mount   卡片实例创建（窗口化滑入 = 新卡）
 *   seed    创建时同步命中已验证缓存数（命中则首帧直接 file://，不闪）
 *   preload 整卡预载发起（视口门控 / 1.5s 兜底）
 *   srcsw   同一格显示源种类变化（T=srcPic 直连 / B=bigPic 直连 / F=本地 file）
 *           —— T>F 即「落地换源」，if/else 分支切换导致 Image 节点重建，闪的首要嫌疑
 *   land    setCachedImage 回填本地路径（整体换 Record 触发卡级重渲染）
 *   done    宫格 onComplete（st=1 完成；srcsw 后的 done 间隔即节点重解码的空窗）
 *   ph      识别到 200/238 占位图
 *   err     宫格 onError（T>B 回退伴随项）
 */
const SHINE_DIAG: boolean = true;
function sdMark(msg: string): void {
  if (!SHINE_DIAG) {
    return;
  }
  hilog.info(LOG_DOMAIN, 'GSHINE', '%{public}s', msg);
}

/** URL 尾段（图片文件名/HASH 部分，够区分且不打印整条签名链接） */
function tailUrl(url: string): string {
  return url.length > 28 ? url.substring(url.length - 28) : url;
}

// 图片预下载全局并发闸门：限制同时下载的图片数，避免首屏大量卡片图片同时请求抢占带宽，
// 让列表正文先渲染、图片逐个到达（下载本身仍在 ImageCache 内以沙箱缓存串起复用）
// §IMGQ（2026-09-19）：由模块私有改为 export，供 ThreadDetail 楼层宫格/头像共用同一口闸门——
// 详情页楼层是全量渲染（Scroll+Column+ForEach），进帖瞬间上百张图同时下载，
// 此前只有列表卡片走闸门、详情页完全裸奔。
// v1.24（2026-09-19）：8 → 16。配合 ThreadDetail 宫格/头像的「进入视口才发起」门控后，
// 排队量本身已被压到「一屏左右」，可以放宽并发让首屏一次到位（8 并发下首屏 9~18 张要排 2~3 批）。
// 接口侧已有独立 Session（§IMGQ）隔离，小体积缩略图并发提高对接口的影响可忽略。
// v1.26（2026-09-19）：实现移至 cache/ImageCache.ets —— 服务层「点击即预热」也要用同一口闸门，
// 并发原语归图片缓存管；此处保留同名转发，既有调用点（本文件卡片预载 / ThreadDetail 宫格与头像）零改动。
export function acquireImagePreloadSlot(priority: number = 0): Promise<boolean> {
  // 2026-12-06：返回值 = 是否拿到槽位（false = 排队期间被 cancelPendingImagePrefetch 取消，
  // 调用方直接放弃且不得 release）
  return acquireImagePreloadSlotInner(priority);
}

export function releaseImagePreloadSlot(): void {
  releaseImagePreloadSlotInner();
}

// 预取详情的位移阈值（2026-12-05）：抬起时位移超过该值视为滚动/拖动，不预取；
// 旧的「按下 60ms 即预取」计时器已删除（滑动起手犹豫就会误触发整帖预取，是退帖后一滑掉帧的主因）。
const CARD_PRESS_MOVE_LIMIT: number = 12;   // vp

// 用于 @Prop 的帖子卡片数据结构
export interface ThreadItemData {
  tid: string;
  postId?: string;       // 首个楼层ID，用于点赞
  forumId?: string;
  title: string;
  forumName: string;
  forumAvatar?: string;
  author: string;
  authorAvatar?: string;
  authorId?: string;     // 作者用户 ID，用于头像点击跳转用户主页
  replyNum: number;
  likeCount?: number;
  isLiked?: boolean;     // 是否已点赞
  abstract: string;
  firstImage: string;
  images?: string[];
  // 2026-09-20 宫格秒加载：与 images 同序的官方缩略图（首页 feed media.srcPic）。
  // ThreadCard 多图宫格首画直连小图，本地 960 真图落地后自动升级；单图分支不用（大图区会糊）。
  // 缺省/空串回退原 URL，其它页面数据源不携带时行为与改造前一致。
  imageThumbs?: string[];
  // 2026-12-11「默认显示原图」：与 images 同序的官方原图直链（首页 feed media.originPic）。
  // 仅预览（ImagePreview）在开关打开时消费，列表卡渲染完全不读；缺省回落省流档。
  imageOrigins?: string[];
  createTime: string;
  isTop: boolean;
  isGood?: boolean;
}

/**
 * 列表页图片直开预览（2026-12-04）的点击透传信息：ThreadCard 图片区点击时组装，
 * 经 onImageTap 回调交宿主页面 → FeedImagePreviewController.openPreview 一镜到底打开。
 * urls 只含卡片实际展示的前 ≤9 张（与 index/cellId 对齐）；本地缓存未命中时
 * displaySrc = 卡片当前渲染源（飞行层首帧同源，解码零空窗）、aspect = onComplete 登记的真实宽高比。
 */
export interface FeedImageTapInfo {
  tid: string;
  urls: string[];
  /* 原图直链（与 urls 同序；2026-12-11「默认显示原图」，缺省/空串回落 urls 同位置） */
  origins: string[];
  index: number;
  cellId: string;
  displaySrc: string;
  aspect: number;
}

// 分享回调传入的帖子 payload，保证ArkTS对象字面量类型安全（禁止未声明类型的内联对象）
export interface ThreadSharePayload {
  tid: string;
  title: string;
  forumName: string;
  author: string;
  abstract: string;
  firstImage: string;
}

/**
 * 通用加载态组件：居中转圈 + 文案
 */
@Component
export struct LoadingView {
  @Prop message: string = '加载中...';
  @StorageLink('fontScale') fontScale: number = 1.0;

  build() {
    Column({ space: Spacing.md }) {
      LoadingProgress()
        .width(36)
        .height(36)
        .color(Theme.brand())
      Text(this.message)
        .fontSize(fs(14, this.fontScale))
        .fontColor(Theme.textSecondary(isDarkMode()))
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(Theme.bg(isDarkMode()))
  }
}

/**
 * 空态组件
 */
@Component
export struct EmptyView {
  @Prop message: string = '暂无内容';
  @Prop icon: string = '📭';
  @BuilderParam action: () => void = this.emptyBuilder;
  @Prop actionText: string = '';
  @StorageLink('fontScale') fontScale: number = 1.0;

  @Builder
  emptyBuilder() {
  }

  build() {
    Column({ space: Spacing.md }) {
      Text(this.icon)
        .fontSize(fs(48, this.fontScale))
      Text(this.message)
        .fontSize(fs(15, this.fontScale))
        .fontColor(Theme.textSecondary(isDarkMode()))
      if (this.actionText.length > 0) {
        Button(this.actionText)
          .fontSize(fs(14, this.fontScale))
          .fontColor($r('sys.color.font_on_primary'))
          .backgroundColor(Theme.manualGlass(isDarkMode(), true))
          .border({ width: 0.5, color: Theme.manualGlassBorder() })
          .shadow(Theme.glassShadowStyle()).backgroundEffect(ImmBlur.accent())
          .systemMaterial(ImmMaterial.accent(isDarkMode()))
          .borderRadius(Radius.full)
          .padding({ left: 20, right: 20, top: 8, bottom: 8 })
          .onClick(() => {
            this.action();
          })
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(Theme.bg(isDarkMode()))
  }
}

/**
 * 错误态组件：显示错误信息 + 重试按钮
 */
@Component
export struct ErrorView {
  @Prop message: string = '加载失败';
  onRetry: () => void = () => {};
  @StorageLink('fontScale') fontScale: number = 1.0;

  build() {
    Column({ space: Spacing.md }) {
      Text('⚠️')
        .fontSize(fs(44, this.fontScale))
      Text(this.message)
        .fontSize(fs(15, this.fontScale))
        .fontColor(Theme.textSecondary(isDarkMode()))
        .textAlign(TextAlign.Center)
        .padding({ left: 24, right: 24 })
      Button('重试')
        .fontSize(fs(14, this.fontScale))
        .fontColor($r('sys.color.font_on_primary'))
        .backgroundColor(Color.Transparent)
        .shadow(Theme.glassShadowStyle()).backgroundEffect(ImmBlur.accent())
        .systemMaterial(ImmMaterial.accent(isDarkMode()))
        .borderRadius(Radius.full)
        .padding({ left: 24, right: 24, top: 8, bottom: 8 })
        .onClick(() => {
          this.onRetry();
        })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(Theme.bg(isDarkMode()))
  }
}

/**
 * 置顶帖子卡片（仅显示标题，带置顶徽章）
 */
@Component
export struct PinnedThreadItem {
  @Prop item: ThreadItemData = {
    tid: '', title: '', forumName: '', author: '',
    replyNum: 0, abstract: '', firstImage: '', createTime: '', isTop: false,
  };
  onTap: (tid: string) => void = () => {};
  @StorageLink('fontScale') fontScale: number = 1.0;

  build() {
    Row({ space: 12 }) {
      Text(this.getItem().isGood === true ? '精品' : '置顶')
        .fontSize(fs(13, this.fontScale))
        .fontColor(Color.White)
        .backgroundColor(this.getItem().isGood === true ? Theme.brand() : Theme.badgePin(isDarkMode()))
        .borderRadius(4)
        .padding({ left: 8, right: 8, top: 4, bottom: 4 })

      Text(this.getItem().title)
        .fontSize(fs(15, this.fontScale))
        .fontColor(Theme.textPrimary(isDarkMode()))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .onClick(() => {
      if (this.getItem().tid.length > 0) {
        this.onTap(this.getItem().tid);
      }
    })
  }

  private getItem(): ThreadItemData {
    return this.item;
  }
}

/**
 * 帖子列表单项（新版样式：头像+昵称+时间+标题+内容+图片+操作栏）
 */
@Component
export struct ThreadCard {
  // 2026-09-20 性能优化：@Prop 深拷贝改普通成员。卡数据只在创建时传入，后续更新全部走
  // 「key 变更 → 整卡重建」（HomeTab/ThreadList 的 key 均含 isLiked/likeCount/replyNum），
  // @Prop 的深拷贝纯属创建期浪费（多列瀑布流一次建 6+ 卡时最明显）。
  item: ThreadItemData = {
    tid: '',
    postId: '',
    forumId: '',
    title: '',
    forumName: '',
    forumAvatar: '',
    author: '',
    authorAvatar: '',
    replyNum: 0,
    likeCount: 0,
    isLiked: false,
    abstract: '',
    firstImage: '',
    images: [],
    imageThumbs: [],
    imageOrigins: [],
    createTime: '',
    isTop: false,
    isGood: false,
  };
  onTap: (tid: string) => void = () => {};
  onLike: (tid: string, postId: string, liked: boolean) => void = () => {};
  // 分享回调：由父组件(Index/ThreadList)注入实现，拉起鸿蒙系统分享面板
  onShare: (data: ThreadSharePayload) => void = () => {};
  // 评论回调：由父组件(Index/ThreadList)注入实现，跳转帖子详情
  onComment: (tid: string) => void = () => {};
  // 头像点击回调：由父组件(Index/ThreadList)注入实现，跳转用户主页
  onAvatarTap: (authorId: string, author: string) => void = () => {};
  // 图片直开预览回调（2026-12-04）：首页/吧主页注入实现 → FeedImagePreviewHost 一镜到底。
  // 不注入（UserProfile/Search 等其它页面）时图片点击保持原行为（冒泡进帖详情）。
  onImageTap: (info: FeedImageTapInfo) => void = (_info: FeedImageTapInfo) => {};
  /**
   * 实测卡宽（vp，2026-12-11 §8.7）：0 = 未注入 → 卡宽档按 `display` 物理屏宽估算（与 actionCompact 同式）。
   * 仅有阔直屏专属档位的页面可传值；其它调用点不传，行为零变化。
   */
  @Prop cardWidthVp: number = 0;
  // v1.26（P2）按下即预取：计时器句柄与按下起点（Move 位移判滚动用）
  private pressPrefetchTimer: number = -1;
  private pressX: number = 0;
  private pressY: number = 0;
  // 2026-09-20：本次触摸已判定为滚动手势（Move 超限取消）后置位 —— 后续高频 Move 事件直接早退，
  // 不再逐事件算位移；Down 时复位。
  private pressPrefetchDead: boolean = false;
  // 图片直开预览（2026-12-04）：图片区 onClick 与卡片内容区 onClick 都会收到（ArkUI 点击冒泡），
  // 图片点击置位后由内容区 onClick 消费掉（跳过进帖）；卡片 onTouch Down 时复位。
  private pendingImageTap: boolean = false;
  // 图片真实宽高比登记（onComplete 上报，URL → w/h）：直开预览无本地缓存时算 Contain 落点用。
  // 占位图尺寸（200/238 方图）不登记。
  private gridAspects: Record<string, number> = {};

  private cancelPressPrefetch(): void {
    if (this.pressPrefetchTimer >= 0) {
      clearTimeout(this.pressPrefetchTimer);
      this.pressPrefetchTimer = -1;
    }
  }

  /**
   * 预取详情（挂在卡片内容区根节点的 onTouch）：
   * **2026-12-05 改版（治「滑动 / 退帖后立刻滑」掉帧）：只在抬起且几乎没移动时预取。**
   *
   * 旧实现是 Down 起 60ms 计时器、到点即预取整帖详情 —— 滑动起手只要犹豫 60ms 就会误触发，
   * 一次滑动反复换卡 = 连续预取多帖。真机 644ms 卡顿帧里的现场就是：
   * `[TD] proto cost=805ms` + 整页楼层头像预热 + 宫格图预热 + 写盘，全压在滚动同一时段。
   *
   * 现行为：
   * - Down：只记坐标（不预取）；
   * - Move：位移超过 12vp 视为滚动/拖动 → 本卡作废；
   * - Up：未作废（真正的点击意图）→ 立即预取 —— 点击到页面打开的转场约 600ms，足够预取起跑；
   * - Cancel：作废。
   * prefetchThreadDetail 自带「内存缓存有效 / 在途」判重，与 onClick 路径天然互斥，不会重复请求。
   */
  private handlePressPrefetch(event: TouchEvent): void {
    const tid: string = this.getItem().tid;
    if (tid.length === 0) {
      return;
    }
    if (event.type === TouchType.Down) {
      this.pressX = event.touches[0].x;
      this.pressY = event.touches[0].y;
      this.pressPrefetchDead = false;
      this.cancelPressPrefetch();
      return;
    }
    if (event.type === TouchType.Move) {
      if (this.pressPrefetchDead) {
        return;
      }
      const p: TouchObject = event.touches[0];
      if (Math.abs(p.x - this.pressX) + Math.abs(p.y - this.pressY) > CARD_PRESS_MOVE_LIMIT) {
        this.pressPrefetchDead = true;
      }
      return;
    }
    if (event.type === TouchType.Up) {
      if (!this.pressPrefetchDead) {
        this.pressPrefetchDead = true;
        TiebaService.getInstance().prefetchThreadDetail(tid, this.getItem().forumId ?? '');
      }
      return;
    }
    this.pressPrefetchDead = true;
  }

  /**
   * 操作栏收紧判定（docs/TiebaPura阔直屏适配.md，2026-09-15 用户云调试反馈：阔直屏竖 2 列
   * 窄卡下分享/评论/点赞三胶囊「文字图标比按钮大」溢出）。
   * 根因：胶囊 layoutWeight(1) 均分、内容（图标 18 + 内距 6 + 文字 13 号）恒占 ~50vp，
   * 卡宽 < 240 时胶囊被压到 ~55vp 以下内容必溢出（Row 不裁剪、直接画出界）。
   * 触发档位 = 阔直屏竖 2 列（卡 ~210）；平板竖 2 列卡 ~370 / 平板横 3 列 ~408 /
   * 阔直屏横 3 列 ~258 / 手机单列均 > 240 不收紧，平板与手机观感零变化。
   * 卡宽按「屏宽 − 页面左右边距(Spacing.lg×2) − 列间距((列数−1)×Spacing.md)」÷ 列数估算
   * （不求像素准只求相对准，同 PersonalContent 分桶估算口径）。
   */
  /** actionCompact() 记忆化缓存：key = 上次求值时的列数（-1 表示尚未求值） */
  private actionCompactCachedKey: number = -1;
  private actionCompactCachedValue: boolean = false;

  private actionCompact(): boolean {
    if (this.cardColumns <= 1) {
      return false;
    }
    // 记忆化（2026-09-19 性能优化）：本方法在 build 里被调用 10+ 次/卡（每处
    // height/borderRadius/fontSize/space 三元都要算一次），每次都 display.getDefaultDisplaySync()
    // 跨进程取屏参 + px2vp，纯属浪费。判定只取决于「列数」：display 取的是**物理屏宽**，
    // 仅随旋转/折叠变化，而这两种情况各页列数必然同步变化，故按列数记忆等价。
    if (this.cardColumns === this.actionCompactCachedKey) {
      return this.actionCompactCachedValue;
    }
    let compact: boolean = false;
    try {
      const d: display.Display = display.getDefaultDisplaySync();
      const screenW: number = this.getUIContext().px2vp(d.width);
      const cardW: number =
        (screenW - Spacing.lg * 2 - Spacing.md * (this.cardColumns - 1)) / this.cardColumns;
      compact = cardW < 240;
    } catch (e) {
      compact = false;
    }
    this.actionCompactCachedKey = this.cardColumns;
    this.actionCompactCachedValue = compact;
    return compact;
  }

  // ===== 卡宽档（2026-12-11，文档 §8.7「Pura X View 专属档位」）=====
  // 仅 isWideBarColumnDev()（阔直屏直板：Pura X View 及其同规格套壳）且多列时生效；
  // 其它形态 cardTier() 恒 0 → 所有几何逐像素维持现状（手机 / 平板 / 折叠 / Pura X 展开 / X Max）。
  // 档位由**实测卡宽**决定：≥240 标准 / 180~239 窄版 / 150~179 迷你 / <150 迷你+。
  // 注：列距沿用现状 12vp（暂不引入「≥3 列取 8」），故卡宽公式与 actionCompact 同源同式。
  private cardTierCachedKey: string = '';
  private cardTierCachedValue: number = 0;

  private cardTier(): number {
    if (!isWideBarColumnDev() || this.cardColumns <= 1) {
      return 0;
    }
    const key: string = `${this.cardColumns}|${this.cardWidthVp}`;
    if (key === this.cardTierCachedKey) {
      return this.cardTierCachedValue;
    }
    let w: number = this.cardWidthVp;
    if (w <= 0) {
      try {
        const d: display.Display = display.getDefaultDisplaySync();
        const screenW: number = this.getUIContext().px2vp(d.width);
        w = (screenW - Spacing.lg * 2 - Spacing.md * (this.cardColumns - 1)) / this.cardColumns;
      } catch (e) {
        w = 400;
      }
    }
    let tier: number = 0;
    if (w < 150) {
      tier = 3;
    } else if (w < 180) {
      tier = 2;
    } else if (w < 240) {
      tier = 1;
    }
    this.cardTierCachedKey = key;
    this.cardTierCachedValue = tier;
    return tier;
  }

  /** 卡内左右内边距（标准 16 / 窄版 14 / 迷你 12 / 迷你+ 10） */
  private padH(): number {
    const t: number = this.cardTier();
    return t >= 3 ? 10 : (t >= 2 ? 12 : (t >= 1 ? 14 : 16));
  }

  /** 头部上内边距 */
  private headerTopPad(): number {
    const t: number = this.cardTier();
    return t >= 3 ? 10 : (t >= 2 ? 12 : 16);
  }

  /** 头像边长（40 / 36 / 32 / 24） */
  private avatarSize(): number {
    const t: number = this.cardTier();
    return t >= 3 ? 24 : (t >= 2 ? 32 : (t >= 1 ? 36 : 40));
  }

  /** 标题字号（17 / 16 / 15 / 14） */
  private titleSize(): number {
    const t: number = this.cardTier();
    return t >= 3 ? 14 : (t >= 2 ? 15 : (t >= 1 ? 16 : 17));
  }

  /** 迷你+ 不显示作者时间行 */
  private showTimeText(): boolean {
    return this.cardTier() < 3;
  }

  /** 迷你+ 不渲染摘要 */
  private showAbstract(): boolean {
    return this.cardTier() < 3;
  }

  /** 摘要行数：迷你 1 行 / 窄版 2 行（单列档仍由调用点维持 4 行） */
  private abstractLines(): number {
    return this.cardTier() >= 2 ? 1 : 2;
  }

  /** 宫格列数：迷你及以下固定 2 列（格更大更好辨认），其余沿用现状 2/3 列 */
  private gridCols(): number {
    if (this.cardTier() >= 2) {
      return 2;
    }
    return (this.getImageCount() === 2 || this.getImageCount() === 4) ? 2 : 3;
  }

  /** 宫格格高封顶（迷你及以下不限高，1:1 按列宽走） */
  private gridCellMaxH(): number {
    if (this.cardTier() >= 2) {
      return 999;
    }
    return (this.getImageCount() === 2 || this.getImageCount() === 4) ? 140 : 100;
  }

  /** 卡片圆角（26 / 22 / 20 / 16） */
  private cardRadius(): number {
    const t: number = this.cardTier();
    return t >= 3 ? 16 : (t >= 2 ? 20 : (t >= 1 ? 22 : 26));
  }

  /** 操作栏是否显示文字标签（迷你及以下改「图标 + 数字」） */
  private actionShowText(): boolean {
    return this.cardTier() < 2;
  }

  /** 迷你+ 只保留评论 / 点赞两枚（分享移入详情） */
  private actionTwoOnly(): boolean {
    return this.cardTier() >= 3;
  }

  /** 操作栏胶囊高度（36 标准 / 30 窄版 / 28 迷你及以下；非专属形态回落 actionCompact） */
  private actionHeight(): number {
    const t: number = this.cardTier();
    if (t >= 2) {
      return 28;
    }
    if (t === 1) {
      return 30;
    }
    return this.actionCompact() ? 30 : 36;
  }

  /** 操作栏图标字号（迷你档 16 / 窄版沿用收缩 15~16 / 标准原尺寸） */
  private actionIconSize(isHeart: boolean): number {
    const t: number = this.cardTier();
    if (t >= 2) {
      return isHeart ? 17 : 16;
    }
    if (this.actionCompact()) {
      return isHeart ? 16 : 15;
    }
    return isHeart ? 19 : 18;
  }

  /** 互动数文案：迷你+ 档 ≥10000 显示「x.x万」（两枚胶囊各约 48vp，四位数必挤） */
  private countText(n: number): string {
    if (this.cardTier() >= 3 && n >= 10000) {
      return `${(n / 10000).toFixed(1)}万`;
    }
    return `${n}`;
  }
  /**
   * 图片加载失败标记：任一图加载失败时降级为作者头像缩略 + 失败提示，
   * 避免大图区域显示占位（看起来像"图片没出来"）。
   */
  /**
   * 全局只读列数标记（平板适配文档 §4.2 决策 6）：
   * 仅在多列档（> 1）才比例化卡内几何；单列（手机 / 窄窗）逐像素保持改造前取值。
   * 由各多列页**无条件**写入（单列也写 1），避免跨页残留（§6.1 D1 / D6）。
   */
  @StorageProp('cardColumns') cardColumns: number = 1;
  @State imageFailed: boolean = false;
  /** 正在阶梯重试的图片 URL 集合：防 preload/onError/onComplete 多路径对同一 URL 重复启动重试阶梯 */
  private retryingUrls: Set<string> = new Set<string>();
  /**
   * 已下载到沙箱缓存的图片本地路径（file://...）。首次渲染走原 URL（可能命中贴吧防盗链
   * 200×200 占位），后台异步下载到沙箱缓存后写入本表并触发重新渲染，Image 切换到本地路径，
   * 彻底绕开贴吧图床对 Image 组件的防盗链 / UA 拦截。
   */
  @State cachedImageMap: Record<string, string> = {};
  /**
   * 2026-12-06（mount 帧治理）：图片区「新卡延迟挂载」。
   * 窗口推进一次新建 5 张卡，旧行为同帧创建 5 卡×数十个 Image 节点 + seedCachedImages 的
   * 同步 statSync（每卡最多 9 次）+ 冷解码 —— 真机实测单帧 150~390ms，用户体感
   * 「退帖后滑一两帖一瞬间掉帧」。现在：
   * - 滚动中挂载的卡：图片区先只出等高图位底色，等 onVisibleAreaChange 首次可见
   *   （视口外卡在真正滚入前完全不建 Image 节点）或 1.5s 安全网兜底再挂；
   * - 非滚动场景（首屏/静止）：立即挂载 + 立即 seed，秒出体验零变化。
   */
  @State private imgMountReady: boolean = true;
  /**
   * 操作栏（分享/评论/点赞三胶囊）是否已挂载（2026-12-07 卡片瘦身）。
   * 三枚胶囊各带 backgroundBlurStyle（背景模糊），是单卡创建成本的大头之一；
   * 滚动中创建的卡先出等高占位，下一帧再挂载，首帧成本从 ~20ms 降到 ~8ms。
   * 非滚动场景（首屏/静止）保持立即挂载，秒出体验零变化。
   */
  @State private actionReady: boolean = true;
  /**
   * 作者头像是否已挂载（2026-12-07 卡片瘦身）。
   * 尺寸固定 40×40，滚动中创建的卡先出等大圆形占位，下一帧再挂 Image 节点；
   * 非滚动场景（首屏/静止）立即挂载，秒出体验零变化。
   */
  @State private avatarReady: boolean = true;
  /** 图片延迟挂载安全网定时器（视口回调失效/兜底），组件销毁时必须清理 */
  private imgMountTimer: number = -1;
  /** 组件已销毁标记（2026-12-07）：落地泵是延迟回调，回调里必须先判它，否则会写到已释放组件 */
  private disposed: boolean = false;
  /** 诊断（GSHINE）：每格上一次渲染的显示源种类（T/B/F），只在变化时打 srcsw 点（非状态，不触发渲染） */
  private shineSrcKind: Map<string, string> = new Map<string, string>();
  /**
   * 2026-12-05 换源防闪（双层结构）：本地 file 真图层已完成上屏的格（键=原图 URL）。
   * 双层结构 = 底层网络直连图（srcPic/bigPic）常驻 + 顶层本地图（命中缓存才挂）。
   * 本地层 onComplete(st=1) 置位后移除底层，释放其解码内存（本地层已完全覆盖，无视觉影响）。
   */
  @State gridLocalReady: Record<string, boolean> = {};
  /**
   * 缓存命中后检查自愈：单图渲染失败(imageFailed=true)进入降级占位后,后台异步预下载若终于命中本地缓存,
   * 由 setCachedImage 写入并主动调用本方法。命中所有图后清除 imageFailed,组件切回 Image 分支走本地路径,
   * 实现"图片加载失败"短暂闪烁后自动恢复,而不是永久占位。
   * （替代 @Watch：避免 ArkTS 严格模式下 @Watch 在嵌套 Component 中的解析问题）
   */
  private tryRecoverFromCache(): void {
    if (!this.imageFailed) {
      return;
    }
    const imgs: string[] | undefined = this.item.images;
    if (!imgs || imgs.length === 0) {
      return;
    }
    for (const u of imgs) {
      if (!this.cachedImageMap[u]) {
        return;
      }
    }
    this.imageFailed = false;
  }
  @StorageLink('fontScale') fontScale: number = 1.0;

  /**
   * onError 后重试 ImageCache.resolve（带贴吧 UA/Referer/Cookie + 镜像域候选）。
   * 命中本地缓存时由 setCachedImage 写入并触发 tryRecoverFromCache 自愈检查。
   * v1.21 实抓(0902_154709 / 0902_155150):
   *   - 新发布帖子图片 CDN 异步同步延迟可达 30s+(imgsrc/tiebapic 初次均返回占位);
   *   - v1.20 retryOrFail 中 tryLoad 遇到占位 local==='' 立即 imageFailed=true + return true,
   *     提前退出阶梯重试链 —— 这导致"图片加载失败"在第一次 resolve 失败后就显示,
   *     阶梯重试从未真正执行(0902_155150 日志验证:无 retry HEALED 也无 FINAL FAIL)。
   *   - 修正:占位时返回 false 让阶梯继续,只在所有重试都失败后才 imageFailed。
   *     阶梯序列 [0, 2s, 8s, 30s] 覆盖 0~40s 的 CDN 同步窗口。
   */
  private async retryOrFail(u: string | undefined): Promise<void> {
    if (!u) {
      this.imageFailed = true;
      return;
    }
    // 防重入：同一 URL 只允许一条阶梯(preload / onError / onComplete 可能并发触发)
    if (this.retryingUrls.has(u)) {
      return;
    }
    this.retryingUrls.add(u);
    try {
      const tryLoad = async (): Promise<boolean> => {
        try {
          // 2026-12-06：重试链同样按列表卡档位（360/720），避免自愈后回落到 960 全尺寸解码
          const local: string = await this.resolveCardImage(u);
          // 占位(local===''):不立即 imageFailed,留给阶梯结束再判定,
          // 给 CDN 异步同步延迟(可达 30s+)留窗口。重复重试仍然有意义。
          if (local === '') {
            ImageCache.debugLog(`card retry PLACEHOLDER continue url=${shortUrl(u)}`);
            return false;
          }
          if (local !== u && !local.startsWith('http')) {
            hilog.info(LOG_DOMAIN, TAG, 'retry healed url=%{public}s', shortUrl(u));
            ImageCache.debugLog(`card retry HEALED url=${shortUrl(u)}`);
            this.setCachedImage(u, local);
            return true;
          }
        } catch (e) {
          /* 重试仍失败,继续阶梯 */
        }
        return false;
      };
      // 阶梯重试序列:立即 + 2s + 8s + 30s,覆盖 ~40s CDN 同步窗口。
      // 第一次延迟 0 不阻塞,直接进入 tryLoad(命中本地缓存场景);后续每次延迟再试。
      // Z5（2026-09-19 掉帧治理,零视觉影响）:后三档加 ±20% 随机抖动。
      // 新兴帖子的图在 CDN 未同步时会集中失败;若延迟严格为定值,同一批卡会在 30s 档
      // 同一时刻集体唤醒 → 单帧内 N 次 resolve + 解码,锁 120Hz(8.3ms)下必然掉帧。
      // 抖动只打散唤醒时刻,重试次数/判定逻辑/总窗口(~40s,最坏 36s)均不变。
      const delays: number[] = [
        0,
        Math.round(2000 * (0.8 + Math.random() * 0.4)),
        Math.round(8000 * (0.8 + Math.random() * 0.4)),
        Math.round(30000 * (0.8 + Math.random() * 0.4))
      ];
      for (const d of delays) {
        if (d > 0) {
          await new Promise<void>((resolve) => setTimeout(resolve, d));
        }
        // v1.22: 仅缓存命中时提前结束。不再以 imageFailed 中断阶梯——
        // 旧 onComplete 会先把占位误判为失败并置位，反过来把重试链提前掐断。
        if (this.cachedImageMap[u]) {
          return; // 已被其它路径自愈
        }
        if (await tryLoad()) {
          return; // 已自愈
        }
      }
      // 阶梯全失败,无论最终是网络失败还是持续占位,统一标记 imageFailed。
      if (!this.cachedImageMap[u]) {
        hilog.error(LOG_DOMAIN, TAG, 'retry final fail url=%{public}s', shortUrl(u));
        ImageCache.debugLog(`card retry FINAL FAIL url=${shortUrl(u)}`);
        this.imageFailed = true;
      }
    } finally {
      this.retryingUrls.delete(u);
    }
  }

  /**
   * 写入本地缓存路径（触发重渲染）+ 检查自愈（替代 @Watch）。
   *
   * 2026-09-30 留痕（跨卡错峰已撤销）：曾试「给每张卡一个由 tid 决定的 0~160ms 稳定相位，
   * 把同一瞬间到期的多次落地摊到不同帧上」。机制**确实生效**（同毫秒提交数上限从 7~8 降到 ≤3），
   * 但对长帧**无改善** —— 两轮实测 avgMax 68→50/48、worstMax 125→67 的改善全部来自
   * CacheManager.pruneByPrefix 的修复（见该文件 §T1），把这次错峰单独拆出来看没有可测收益。
   * 而它的代价是实打实的：图片（本地高清档替换 srcPic 缩略图）上屏最多延后 160ms，
   * 且每张卡多挂一个待决定时器。按「无收益即回退」撤销，避免把未论证的行为改动带进发布版，
   * 否则下一份 AGC 报告的增量无法干净归因。
   * 2026-09-29 留痕：更早一版「80ms 卡内合并」同样真机证伪（合并比仅 1.23:1，且新增 293 个定时器）。
   */
  /** 滚动活跃期挂起的换源（2026-12-06「卡一下」治理）：键=原图 URL，值=本地 file:// */
  private pendingCached: Record<string, string> = {};
  /** 挂起换源的停歇落地定时器（每卡至多一个，多张图共用） */
  private pendingFlushTimer: number = -1;

  private setCachedImage(u: string, local: string): void {
    // 2026-12-06（「卡一下」真凶治理）：**滚动活跃期内不换源**。
    // 图片下载完成后把直连缩略图切成本地 960 全尺寸图，会在主线程做 7~9ms/张的解码
    //（渐进式 JPEG 软解更慢，真机日志：CreatePixelMap 960×960 cost 7210us / 360×484 cost 8662us
    //  连续出现），滚动中几张连续落地 = 用户体感的「一瞬间顿挫」，且「停一会再滑」即消失。
    // 滚动中先挂起（不写 @State、不换 Image 源、零解码），停歇 300ms 后统一写入一次。
    if (PerfTrace.isScrollingRecent(300)) {
      this.pendingCached[u] = local;
      if (this.pendingFlushTimer === -1) {
        this.pendingFlushTimer = setTimeout(() => {
          this.pendingFlushTimer = -1;
          this.flushPendingCached();
        }, 300);
      }
      return;
    }
    this.applyCachedImage(u, local);
  }

  /** 停歇后统一落地挂起的换源（仍在滚动则再顺延一轮，直到停手） */
  private flushPendingCached(): void {
    if (PerfTrace.isScrollingRecent(300)) {
      if (this.pendingFlushTimer === -1) {
        this.pendingFlushTimer = setTimeout(() => {
          this.pendingFlushTimer = -1;
          this.flushPendingCached();
        }, 300);
      }
      return;
    }
    const keys: string[] = Object.keys(this.pendingCached);
    if (keys.length === 0) {
      return;
    }
    // 2026-12-07（掉帧根治）：不再一次性写整卡——每张 7~9ms 解码，9 张同帧 60~80ms，
    // 多卡同时 flush 实测 180~254ms。改为逐张进落地泵（applyCachedImage 内部已排队）。
    for (const k of keys) {
      this.applyCachedImage(k, this.pendingCached[k]);
    }
    this.pendingCached = {};
  }

  /** 真正的换源写回（整体换 Record 触发本卡重渲染；P0-2 imgLand 打点在调用方或此处计） */
  private applyCachedImage(u: string, local: string): void {
    // 2026-12-07（列表卡掉帧根治）：走全局落地泵（每 16ms 最多 2 张）。
    // 原来换源是同步写入，多张卡的 300ms 停歇定时器会在同一时刻 flush → 19 张图同帧解码
    //（真机 img19 → 180~254ms）。排队后图片约晚 80~100ms 上屏，肉眼不可辨。
    queueImgLand((): void => {
      if (this.disposed) {
        return;
      }
      PerfTrace.mark('imgLand');
      sdMark(`land tid=${this.getItem().tid} size=${Object.keys(this.cachedImageMap).length + 1} u=${tailUrl(u)}`);
      const next: Record<string, string> = {};
      const keys: string[] = Object.keys(this.cachedImageMap);
      for (const k of keys) {
        next[k] = this.cachedImageMap[k];
      }
      next[u] = local;
      this.cachedImageMap = next;
      this.tryRecoverFromCache();
    });
  }

  aboutToAppear(): void {
    sdMark(`mount tid=${this.getItem().tid} n=${this.getImageCount()}`);
    // Z1（2026-09-19）：先把「已在磁盘且已确认安全」的图同步填进 cachedImageMap，
    // 使首帧 Image 直接拿到 file:// 真图，省掉「先请求 CDN 拿回 238×238 占位图 →
    // onComplete 判占位 → 阶梯重试 → 才切本地路径」的整条往返。
    // 2026-12-06（mount 帧治理）：滚动中新挂载的卡把 seed（同步 statSync）与图片节点创建
    // 一并延迟到「进入视口」或 1.5s 兜底（见 imgMountReady 注释）；静止场景保持原样秒出。
    if (this.getImageCount() > 0 && PerfTrace.isScrollingRecent(300)) {
      this.imgMountReady = false;
      // 2026-12-08（滑到才出图根治）：原来只靠 onVisibleAreaChange 首次可见或 1.5s 兜底，
      // 用户体感是「图片要滑到了才从白块变成图片」。改为挂载后 1~2 帧就挂图片节点（不等可见），
      // 并走分批泵（每帧 2 张）避免滚动中多张卡同帧建 Image 节点（每张 7~9ms 解码）。
      queueImgLand((): void => {
        if (!this.disposed) {
          this.mountImagesNow();
        }
      });
      // 兜底：泵异常/队列积压时 1.5s 后强制挂
      this.imgMountTimer = setTimeout(() => {
        this.imgMountTimer = -1;
        this.mountImagesNow();
      }, CARD_PRELOAD_FALLBACK_MS);
    } else {
      // 2026-12-07 卡片瘦身：seed 里的 getVerifiedCachedPath 是同步 statSync（每卡最多 9 次），
      // 延后一帧执行，首帧不被它阻塞（图片晚 1 帧出现，肉眼不可辨）。
      setTimeout(() => {
        if (!this.disposed) {
          this.seedCachedImages();
        }
      }, 16);
    }
    // 2026-12-07 卡片瘦身：滚动中创建的卡，操作栏延后一帧挂载（三枚带背景模糊的胶囊），
    // 首帧只建头像/标题/摘要/图片位，单卡成本从 ~20ms 降到 ~8ms；非滚动场景立即挂载。
    if (PerfTrace.isScrollingRecent(300)) {
      this.actionReady = false;
      this.avatarReady = false;
      setTimeout(() => {
        if (!this.disposed) {
          this.actionReady = true;
        }
      }, 16);
      // 头像再晚一帧：首帧建完文本骨架，第二帧挂头像，第三帧挂操作栏（成本摊到三帧）
      setTimeout(() => {
        if (!this.disposed) {
          this.avatarReady = true;
        }
      }, 32);
    }
    // 2026-12-05 预载视口门控：不再「挂载即预下载整卡图片」。
    // 窗口化挂载一次推进挂 6 张卡 × 每卡最多 9 图 = 几十个下载同帧涌入（真机日志
    // DownloadManager×100 / PreloadNative×96 集中回调，解码挤爆主线程 → 退帖后一滑就顿）。
    // 改为进入视口才发起；可见性回调失效时由 1.5s 安全网兜底（退回旧行为）。
    setTimeout(() => {
      if (!CARD_PRELOAD_PROBE_FIRED && !this.preloadStarted) {
        this.startPreloadOnce();
      }
    }, CARD_PRELOAD_FALLBACK_MS);
  }

  /** 是否已发起整卡预载（视口门控：同一实例只发起一次） */
  private preloadStarted: boolean = false;
  /** 转场保护窗内的预载暂缓轮询定时器（2026-12-06） */
  private preloadGuardTimer: number = -1;

  /** 进入视口（或安全网兜底）后发起一次整卡预载 */
  private startPreloadOnce(): void {
    if (this.preloadStarted) {
      return;
    }
    // 2026-12-06（转场保护窗）：页面转场期内（系统 pop 退场默认 ~606ms，其 finalize 帧
    // 实测固定掉 100~220ms）不立即起整卡预载——与 ThreadList.onPageShow 的保护窗同口径，
    // 轮询到窗口结束后再发起（最多约 5 次）。
    if (PerfTrace.isPageTransitionRecent(CARD_PAGE_GUARD_MS)) {
      if (this.preloadGuardTimer === -1) {
        this.preloadGuardTimer = setTimeout(() => {
          this.preloadGuardTimer = -1;
          this.startPreloadOnce();
        }, 120);
      }
      return;
    }
    this.preloadStarted = true;
    this.preloadImages();
  }

  // 2026-09-29 撤销 @Reusable 复用（P1）：复用路径的正确性完全依赖 aboutToReuse 完整恢复
  // item 与全部回调，任一参数缺失/时序异常即「卡片显示 A、点开却是 B」（真机实测复现）。
  // 且 HomeTab 的 onTap 闭包捕获 item 而非转发 tid，放大了脱钩后果。流畅度收益已由
  // 吧主页窗口化挂载（ThreadList v2）覆盖大半，正确性优先，整体回退。

  /**
   * 2026-12-06（解码降档）：列表卡图片的下载档位与命名空间。
   * 背景：本地缓存此前是 960 全尺寸变体，Image 组件上屏要按原尺寸解码
   *（真机日志 `CreatePixelMap 960×960 cost 7210us`，渐进式 JPEG 软解更慢）——
   * 滚动中新卡挂图、退帖返回后可见图重新上屏都会连着解几张 = 「卡一下」。
   * 现档位：宫格 → 360（格宽 100~140vp × 3x ≈ 300~420px，无损失感）；
   * 单图 → 720（220vp × 3x ≈ 660px），且沿用预览的 pv_ 命名空间与预览高清档共用文件。
   * 独立命名空间（g_ / pv_）与详情页 960 档（默认空间）互不覆盖，详情清晰度不受影响。
   */
  private cardImageVariant(u: string): string {
    if (!u || (!u.startsWith('http://') && !u.startsWith('https://'))) {
      return u;
    }
    return this.getImageCount() === 1 ? ImageCache.toPreviewUrl(u) : ImageCache.toThumbUrl(u);
  }

  private cardImageNs(): string {
    return this.getImageCount() === 1 ? 'pv_' : 'g_';
  }

  /** 按列表卡档位解析本地图（下载/校验/镜像重试全链路复用 ImageCache.resolve） */
  private resolveCardImage(u: string): Promise<string> {
    return ImageCache.resolve(this.cardImageVariant(u), false, this.cardImageNs());
  }

  /**
   * Z1：同步预填已确认安全的本地缓存路径（组件创建时执行一次，整表一次性赋值）。
   * 判定走 ImageCache.getVerifiedCachedPath（命中缓存且文件大小已达灰阶校验豁免档），
   * 未命中或过小的图不填，仍由 preloadImages 的异步路径处理（含像素灰阶兜底），
   * 行为与改动前完全一致（2026-12-06：路径改按列表卡档位查，见 cardImageVariant）。
   */
  private seedCachedImages(): void {
    const imgs: string[] | undefined = this.item.images;
    if (!imgs || imgs.length === 0) {
      return;
    }
    const next: Record<string, string> = {};
    let hits: number = 0;
    for (const u of imgs) {
      if (!u) continue;
      // 2026-12-06：按列表卡档位（360/720）查缓存，避免命中详情页的 960 文件导致全尺寸解码
      const local: string | null = ImageCache.getVerifiedCachedPath(this.cardImageVariant(u), this.cardImageNs());
      if (local !== null) {
        next[u] = local;
        hits++;
      }
    }
    if (hits > 0) {
      this.cachedImageMap = next;
    }
    sdMark(`seed tid=${this.getItem().tid} hit=${hits}/${imgs.length}`);
  }

  /** 挂载图片区（幂等）：补一次 seed（同步命中本地缓存）+ 置位渲染开关。
   *  由 onVisibleAreaChange 首次可见、或 1.5s 安全网定时器触发。 */
  private mountImagesNow(): void {
    if (this.imgMountReady) {
      return;
    }
    if (this.imgMountTimer !== -1) {
      clearTimeout(this.imgMountTimer);
      this.imgMountTimer = -1;
    }
    this.seedCachedImages();
    this.imgMountReady = true;
  }

  /** 组件销毁：清理图片延迟挂载的兜底定时器与预载暂缓轮询（回调不得落到已销毁组件） */
  aboutToDisappear(): void {
    // 2026-12-07：落地泵是延迟回调，销毁后必须短路（见 applyCachedImage）
    this.disposed = true;
    if (this.imgMountTimer !== -1) {
      clearTimeout(this.imgMountTimer);
      this.imgMountTimer = -1;
    }
    if (this.preloadGuardTimer !== -1) {
      clearTimeout(this.preloadGuardTimer);
      this.preloadGuardTimer = -1;
    }
    if (this.pendingFlushTimer !== -1) {
      clearTimeout(this.pendingFlushTimer);
      this.pendingFlushTimer = -1;
    }
  }

  /** 通过 ImageCache（带贴吧 UA + Referer + Cookie）预下载图片到沙箱缓存 */
  private async preloadImages(): Promise<void> {
    const imgs: string[] | undefined = this.item.images;
    if (!imgs || imgs.length === 0) {
      ImageCache.debugLog(`card preload SKIP imgs-empty tid=${this.item.tid}`);
      return;
    }
    ImageCache.debugLog(`card preload START tid=${this.item.tid} n=${imgs.length} u0=${shortUrl(imgs[0])}`);
    sdMark(`preload tid=${this.item.tid} n=${imgs.length}`);
    // 单图走 resolve（命中即同步返回，未命中阻塞到下载完成），多图经并发闸门预下载
    const tasks: Promise<void>[] = [];
    for (const u of imgs) {
      if (!u || this.cachedImageMap[u]) continue;
      tasks.push((async () => {
        const granted: boolean = await acquireImagePreloadSlot();
        if (!granted) {
          return; // 排队期间被取消（如帖子退页）：放弃，未占槽不 release
        }
        try {
          // 2026-12-06：按列表卡档位下载（宫格 360 / 单图 720，见 cardImageVariant）
          const local: string = await this.resolveCardImage(u);
          // v1.21.1 修复：占位(local==='')不再立即 imageFailed,
          // 改为启动阶梯重试 [0, 2s, 8s, 30s],见 retryOrFail。
          // 真图(本地缓存命中或网络成功)走 setCachedImage 自愈。
          if (local !== u && !local.startsWith('http') && local !== '') {
            this.setCachedImage(u, local);
            return;
          }
          if (local === '') {
            ImageCache.debugLog(`card preload PLACEHOLDER schedule-retry url=${shortUrl(u)}`);
            // 启动阶梯重试(不阻塞当前批次其它图片预下载)
            this.retryOrFail(u);
            return;
          }
          ImageCache.debugLog(`card preload resolve-NOCACHE url=${shortUrl(u)}`);
        } catch (e) {
          ImageCache.debugLog(`card preload EXCEPTION url=${shortUrl(u)} err=${JSON.stringify(e)}`);
        } finally {
          releaseImagePreloadSlot();
        }
      })());
    }
    await Promise.all(tasks);
  }

  /** 把原 URL 解析为本地缓存路径（命中）或原 URL（未命中） */
  private resolveImgUrl(u: string | undefined): string {
    if (!u) return '';
    return this.cachedImageMap[u] ?? u;
  }

  /**
   * 2026-09-20 宫格秒加载：srcPic 缩略图直连失败标记（键=原图 URL）。
   * 置位后 gridDisplayUrl 对该格回退原图 bigPic 直连，行为与改造前一致。
   */
  @State gridThumbFallbacks: Record<string, boolean> = {};

  /**
   * 2026-09-20 宫格秒加载：多图宫格显示 URL 三级解析（单图分支不用，保持 bigPic 直连）。
   * ① 本地缓存 file://（HASH 归一真图，全尺寸解码——autoResize 真机实测对百分比尺寸本地图解码失败已回退）；
   * ② 官方 srcPic 缩略图（首页 feed media.srcPic，几十 KB 级直连秒出，原版贴吧 App 同源）；
   * ③ bigPic 的 360 档（toThumbUrl）——srcPic 缺失 / 已标记加载失败时回退。
   * 闸门下载落地后 cachedImageMap 命中即自动升级高清本地图；布局/尺寸/占位检测零改动。
   * 2026-12-17（起步档对齐）：③ 由 960 改为 360，与本地 g_ 档同档（见 gridNetworkUrl 注释）。
   */
  private gridDisplayUrl(img: string, idx: number): string {
    const cached: string | undefined = this.cachedImageMap[img];
    if (cached !== undefined) {
      this.shineNoteSrc(img, idx, 'F');
      return cached;
    }
    if (this.gridThumbFallbacks[img] !== true) {
      const thumbs: string[] | undefined = this.getItem().imageThumbs;
      if (thumbs !== undefined && idx >= 0 && idx < thumbs.length) {
        const t: string = thumbs[idx];
        if (t.length > 0) {
          this.shineNoteSrc(img, idx, 'T');
          return t;
        }
      }
    }
    this.shineNoteSrc(img, idx, 'B');
    return ImageCache.toThumbUrl(img);
  }

  /**
   * 诊断（GSHINE）：同一格显示源种类变化打点。T=srcPic 直连 / B=bigPic 直连 / F=本地 file。
   * T>F 是「落地换源」——GridCellContent 的 if/else 分支切换会销毁重建 Image 节点，
   * 新节点解码完成前只剩图位底色 = 肉眼一次闪。B>F 同理；T>B 是缩略失败回退。
   */
  private shineNoteSrc(img: string, idx: number, kind: string): void {
    if (!SHINE_DIAG) {
      return;
    }
    const prev: string | undefined = this.shineSrcKind.get(img);
    if (prev === kind) {
      return;
    }
    this.shineSrcKind.set(img, kind);
    if (prev !== undefined) {
      sdMark(`srcsw tid=${this.getItem().tid} i=${idx} ${prev}>${kind} u=${tailUrl(img)}`);
    }
  }

  /**
   * 2026-12-05 换源防闪（双层结构底层）：宫格网络直连源（srcPic 优先、失败回退 bigPic 档）。
   * 与 gridDisplayUrl 的唯一区别 = 不看 cachedImageMap —— 底层始终挂网络源，
   * 本地层（顶层）挂载/完成都不会改动它，换源过程零节点重建、零空白帧。
   * 2026-12-17（起步档对齐）：回退源由 bigPic（960，实测均值 207KB）改为 toThumbUrl 的 360 档，
   * 与顶层本地 g_ 360 同档 —— 起步流量与解码成本下降、换源不再「由清变糊」，最终清晰度不变。
   */
  private gridNetworkUrl(img: string, idx: number): string {
    if (this.gridThumbFallbacks[img] !== true) {
      const thumbs: string[] | undefined = this.getItem().imageThumbs;
      if (thumbs !== undefined && idx >= 0 && idx < thumbs.length) {
        const t: string = thumbs[idx];
        if (t.length > 0) {
          return t;
        }
      }
    }
    return ImageCache.toThumbUrl(img);
  }

  /** 2026-12-05 换源防闪：本地图（顶层）完成上屏 → 记录并移除底层直连层（释放其解码内存） */
  private markGridLocalReady(img: string): void {
    if (this.gridLocalReady[img] === true) {
      return;
    }
    const next: Record<string, boolean> = {};
    const keys: string[] = Object.keys(this.gridLocalReady);
    for (const k of keys) {
      next[k] = this.gridLocalReady[k];
    }
    next[img] = true;
    this.gridLocalReady = next;
    sdMark(`topready tid=${this.getItem().tid} u=${tailUrl(img)}`);
  }

  private getItem(): ThreadItemData {
    return this.item;
  }

  private getImageCount(): number {
    const imgs = this.getItem().images;
    if (imgs && imgs.length > 0) {
      return Math.min(imgs.length, 9);
    }
    return 0;
  }

  // ===== 图片直开预览（2026-12-04）=====

  /** 图片格飞行定位 id：tid + 组内序号（组内唯一；详情页同款机制，id 查实时窗口矩形） */
  private feedCellId(idx: number): string {
    return `fc_${this.getItem().tid}_${idx}`;
  }

  /** 占位图尺寸（贴吧对失效图返回的方图），其宽高比不登记 */
  private isPlaceholderSize(w: number, h: number): boolean {
    return (w === 200 && h === 200) || (w === 238 && h === 238);
  }

  /** onComplete 登记真实宽高比（单图/宫格共用；仅完成态且非占位尺寸） */
  private recordImageAspect(url: string, w: number, h: number): void {
    if (w > 0 && h > 0 && !this.isPlaceholderSize(w, h)) {
      this.gridAspects[url] = w / h;
    }
  }

  /** 组装图片直开预览透传信息；tid/图片缺失返回 null（维持原行为：冒泡进帖） */
  private buildFeedImageTapInfo(url: string, idx: number): FeedImageTapInfo | null {
    const tid: string = this.getItem().tid;
    const imgs: string[] | undefined = this.getItem().images;
    if (tid.length === 0 || !imgs || imgs.length === 0) {
      return null;
    }
    const count: number = Math.min(imgs.length, 9);
    const srcOrigins: string[] = this.getItem().imageOrigins ?? [];
    const urls: string[] = [];
    const origins: string[] = [];
    for (let i = 0; i < count; i++) {
      urls.push(imgs[i]);
      origins.push(i < srcOrigins.length ? srcOrigins[i] : '');
    }
    const info: FeedImageTapInfo = {
      tid: tid,
      urls: urls,
      origins: origins,
      index: idx,
      cellId: this.feedCellId(idx),
      // 无本地缓存时的飞行层首帧源：与该格子当前渲染源同 URL（解码缓存即时，无空窗）
      displaySrc: count > 1 ? this.gridDisplayUrl(url, idx) : this.resolveImgUrl(url),
      aspect: this.gridAspects[url] ?? 0,
    };
    return info;
  }

  /** 图片区点击统一入口：预热缓存 + 上报宿主直开预览（onImageTap 未注入时维持原冒泡行为） */
  private handleImageTap(url: string, idx: number): void {
    const info = this.buildFeedImageTapInfo(url, idx);
    if (info === null) {
      return;
    }
    // 与详情页 ImageGrid 点击同口径：点击即拉（基础档插队 + 720 高清档并行），
    // 预览首图同步直出/高清升级都吃这条在途链
    ImageCache.warmImages([ImageCache.toThumbUrl(url)], 1, 1, 'g_');
    ImageCache.resolvePreview(url).catch((): void => {});
    this.pendingImageTap = true;
    this.onImageTap(info);
  }

  build() {
    Column() {
      // ========== 跳转详情区域：作者→标题→摘要→图片→吧标签（点击跳帖子详情）==========
      Column() {
        // 作者信息行（卡宽档：头像 40/36/32/24、间距 10/6、迷你+ 隐藏时间）
        Row({ space: this.cardTier() >= 2 ? 6 : 10 }) {
          // 作者头像（独立点击进用户主页；stopPropagation 避免触发整卡跳详情）
          // 2026-12-07 卡片瘦身：滚动中创建的卡先出等大占位，下一帧再挂 Image 节点
          //（尺寸固定，延后不影响布局；见 avatarReady 注释）
          if (!this.avatarReady) {
            Column()
              .width(this.avatarSize())
              .height(this.avatarSize())
              .borderRadius(this.avatarSize() / 2)
              .backgroundColor(Theme.bgCard(isDarkMode()))
          } else if (this.getItem().authorAvatar && this.getItem().authorAvatar!.length > 0) {
            Image(this.getItem().authorAvatar!)
              .width(this.avatarSize())
              .height(this.avatarSize())
              .borderRadius(this.avatarSize() / 2)
              .objectFit(ImageFit.Cover)
              .clip(true)
              .hitTestBehavior(HitTestMode.Block)
              .onClick(() => {
                this.onAvatarTap(this.getItem().authorId ?? '', this.getItem().author);
              })
          } else {
            Stack() {
              Text(this.getItem().author.charAt(0))
                .fontSize(fs(this.cardTier() >= 2 ? 14 : 18, this.fontScale))
                .fontWeight(FontWeight.Bold)
                .fontColor(Color.White)
            }
            .width(this.avatarSize())
            .height(this.avatarSize())
            .borderRadius(this.avatarSize() / 2)
            .backgroundColor(Theme.brand())
            .alignContent(Alignment.Center)
            .hitTestBehavior(HitTestMode.Block)
            .onClick(() => {
              this.onAvatarTap(this.getItem().authorId ?? '', this.getItem().author);
            })
          }

          // 作者名和时间
          Column({ space: 2 }) {
            Text(this.getItem().author)
              .fontSize(fs(this.cardTier() >= 2 ? 13 : 15, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Theme.textPrimary(isDarkMode()))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .hitTestBehavior(HitTestMode.Block)
              .onClick(() => {
                // 点击作者名跳用户主页（Block 阻断冒泡，避免触发整卡跳详情）
                this.onAvatarTap(this.getItem().authorId ?? '', this.getItem().author);
              })
            if (this.showTimeText()) {
              Text(this.getItem().createTime)
                .fontSize(fs(12, this.fontScale))
                .fontColor(Theme.textTertiary(isDarkMode()))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: this.padH(), right: this.padH(), top: this.headerTopPad() })

        // 标题（卡宽档：17/16/15/14sp）
        Text(this.getItem().title)
          .fontSize(fs(this.titleSize(), this.fontScale))
          .fontWeight(FontWeight.Bold)
          .fontColor(Theme.textPrimary(isDarkMode()))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .padding({ left: this.padH(), right: this.padH(), top: 8 })

        // 正文摘要：多列档 2 行（迷你档 1 行、迷你+ 不渲染），单列逐像素维持现状 4 行
        if (this.showAbstract() && this.getItem().abstract.length > 0) {
          Text(this.getItem().abstract)
            .fontSize(fs(this.cardTier() >= 2 ? 13 : 14, this.fontScale))
            .fontColor(Theme.textSecondary(isDarkMode()))
            .maxLines(this.cardColumns > 1 ? this.abstractLines() : 4)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .padding({ left: this.padH(), right: this.padH(), top: 6 })
        }

        // 图片区域
        if (this.getImageCount() > 0) {
          Column() {
            this.ImageGallery()
          }
          .width('100%')
          .padding({ left: this.padH(), right: this.padH(), top: 10 })
        }

        // 吧标签
        Row() {
          if (this.getItem().forumName.length > 0) {
            Row({ space: 4 }) {
              // 吧头像
              if (this.getItem().forumAvatar && this.getItem().forumAvatar!.length > 0) {
                Image(this.getItem().forumAvatar!)
                  .width(20)
                  .height(20)
                  .borderRadius(10)
                  .objectFit(ImageFit.Cover)
                  .clip(true)
              }
              Text(this.getItem().forumName)
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(isDarkMode()))
            }
          }
        }
        .width('100%')
        .padding({ left: this.padH(), right: this.padH(), top: 10 })
      }
      .width('100%')
      .hitTestBehavior(HitTestMode.Default)
      .onClick(() => {
        // 图片直开预览（2026-12-04）：ArkUI 点击冒泡——图片区 onClick 先触发并置位，
        // 这里消费掉本次冒泡（跳过进帖）；Down 复位保证下次正常。
        if (this.pendingImageTap) {
          this.pendingImageTap = false;
          return;
        }
        // 点击卡片上半部分（内容区）跳帖子详情；底部三胶囊不在此区域，避免事件互吞
        const tid = this.getItem().tid;
        if (tid.length > 0) {
          this.onTap(tid);
        }
      })
      // v1.26（P2）按下即预取：手指按下（且非滚动）就把详情数据请求发出去，吃掉"按下到抬起"这一拍
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down) {
          this.pendingImageTap = false;
        }
        this.handlePressPrefetch(event);
      })

      // ========== 操作栏（独立区域）：分享/评论/点赞三胶囊，完全不在跳转详情的点击区域内 ==========
      // 窄卡收紧模式（actionCompact）：图标 15/文字 11/内距 4/高 30/圆角 15/外距 8——
      // 阔直屏竖 2 列卡 ~210vp 时胶囊 ~50vp，原尺寸内容 ~50vp 必溢出（Row 不裁剪直接画出界）
      // 2026-12-07 卡片瘦身：滚动中创建的卡先出等高占位，下一帧再挂载三枚带背景模糊的胶囊
      //（见 actionReady 注释）；非滚动场景立即挂载，观感零变化。
      if (this.actionReady) {
      Row({ space: this.cardTier() >= 2 ? 6 : (this.actionCompact() ? 8 : 12) }) {
        // 分享按钮 - 圆角胶囊（玻璃光感背景不变）+ 简约黑色分享图标（与帖子详情页右上角同款 sys.symbol.share）
        // 卡宽档：迷你及以下不显示「分享」文字（迷你+ 整枚隐藏，分享移入详情）
        if (!this.actionTwoOnly()) {
        Row({ space: this.actionCompact() ? 4 : 6 }) {
          SymbolGlyph($r('sys.symbol.share'))
            .fontSize(fs(this.actionIconSize(false), this.fontScale))
            .fontColor([Theme.textPrimary(isDarkMode())])
          if (this.actionShowText()) {
            Text('分享')
              .fontSize(fs(this.actionCompact() ? 11 : 13, this.fontScale))
              .fontColor(Theme.textPrimary(isDarkMode()))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1)
        .height(this.actionHeight())
        .justifyContent(FlexAlign.Center)
        .borderRadius(this.actionHeight() / 2)
        .backgroundColor(Theme.sheetGlass(isDarkMode()))
        .backgroundBlurStyle(BlurStyle.Regular, { scale: 0.85 })
        .border({ width: 0.5, color: Theme.manualGlassBorder() })
        // 2026-09-19 性能优化：删除 .shadow(Theme.glassShadowStyle()) —— 该函数恒返回全零阴影
        // { radius: 0, color: '#00000000' }，渲染无痕迹，只是每卡白付一次阴影属性；
        // 删除 .systemMaterial(ImmMaterial.cardAction()) —— 页面主体内材质判 out of scope 不渲染
        // （见 docs/immersive-material-guide.md），胶囊玻璃观感由上方 backgroundColor(sheetGlass)
        // + backgroundBlurStyle(Regular) 独立提供，故两处删除对画面零差异、每卡省 3 次材质挂载。
        // 若后续真机实拍发现差异，把这两行原样加回即可（其余属性无需变动）。
        .onClick(() => {
          const payload: ThreadSharePayload = {
            tid: this.getItem().tid,
            title: this.getItem().title,
            forumName: this.getItem().forumName,
            author: this.getItem().author,
            abstract: this.getItem().abstract,
            firstImage: this.getItem().firstImage
          };
          this.onShare(payload);
        })
        }
        
        // 评论按钮 - 玻璃胶囊背景不变 + 实心气泡三点图标 ellipsis_message_fill（与分享 sys.symbol.share 同为填充风格，避免描边图标过细）
        Row({ space: this.actionCompact() ? 4 : 6 }) {
          SymbolGlyph($r('sys.symbol.ellipsis_message_fill'))
            .fontSize(fs(this.actionIconSize(false), this.fontScale))
            .fontColor([Theme.textPrimary(isDarkMode())])
          Text(this.countText(this.getItem().replyNum))
            .fontSize(fs(this.actionCompact() ? 11 : 13, this.fontScale))
            .fontColor(Theme.textPrimary(isDarkMode()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .height(this.actionHeight())
        .justifyContent(FlexAlign.Center)
        .borderRadius(this.actionHeight() / 2)
        .backgroundColor(Theme.sheetGlass(isDarkMode()))
        .backgroundBlurStyle(BlurStyle.Regular, { scale: 0.85 })
        .border({ width: 0.5, color: Theme.manualGlassBorder() })
        // 同分享钮：删除恒空阴影与页面主体内不生效的 cardAction 材质（理由见上）
        .onClick(() => {
          const tid = this.getItem().tid;
          if (tid.length > 0) {
            this.onComment(tid);
          }
        })
        
        // 点赞按钮 - 玻璃胶囊背景不变 + 简约心形轮廓/实心SymbolGlyph（匹配参考图一）
        Row({ space: this.actionCompact() ? 4 : 6 }) {
          if (this.getItem().isLiked) {
            SymbolGlyph($r('sys.symbol.heart_fill'))
              .fontSize(fs(this.actionIconSize(true), this.fontScale))
              .fontColor([Theme.textPrimary(isDarkMode())])
          } else {
            SymbolGlyph($r('sys.symbol.heart'))
              .fontSize(fs(this.actionIconSize(true), this.fontScale))
              .fontColor([Theme.textPrimary(isDarkMode())])
          }
          Text(this.countText(this.getItem().likeCount ?? 0))
            .fontSize(fs(this.actionCompact() ? 11 : 13, this.fontScale))
            .fontColor(Theme.textPrimary(isDarkMode()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .height(this.actionHeight())
        .justifyContent(FlexAlign.Center)
        .borderRadius(this.actionHeight() / 2)
        .backgroundColor(Theme.sheetGlass(isDarkMode()))
        .backgroundBlurStyle(BlurStyle.Regular, { scale: 0.85 })
        .border({ width: 0.5, color: Theme.manualGlassBorder() })
        // 同分享钮：删除恒空阴影与页面主体内不生效的 cardAction 材质（理由见上）
        .onClick(() => {
          const tid = this.getItem().tid;
          const postId = this.getItem().postId ?? '';
          const targetPid = postId.length > 0 ? postId : '0';
          const liked = !this.getItem().isLiked;
          if (tid.length > 0) {
            this.onLike(tid, targetPid, liked);
          }
        })
      }
      .width('100%')
      .padding({
        left: this.padH(),
        right: this.padH(),
        top: this.cardTier() >= 2 ? 8 : 12,
        bottom: this.cardTier() >= 2 ? 10 : 14
      })
      } else {
        // 等高占位（12 + 胶囊 36 + 14 = 62；compact 档 12 + 30 + 14 = 56；
        // 迷你档 8 + 28 + 10 = 46），保证操作栏延后挂载时布局零跳动
        Row()
          .width('100%')
          .height(this.cardTier() >= 2 ? 46 : (this.actionCompact() ? 56 : 62))
      }
    }
    .width('100%')
    .backgroundColor(Theme.bgCard(isDarkMode()))
    // 卡片圆角 26：与帖子详情页卡片（楼主卡 / 楼层卡）统一口径，不借用全局 Radius.lg（=16）。
    // 注：卡内「分享/评论/点赞」胶囊圆角 18、距卡片底 14，严格同心应为 18 + 14 = 32；
    // 26 是按统一视觉口径取的值（比 32 略收敛，胶囊与外角不再严格同心，观感更克制）。
    // 操作栏内边距与三枚胶囊尺寸一律不动（卡宽档见 cardTier）。
    .borderRadius(this.cardRadius())
    // 2026-12-05 预载视口门控：进入视口才发起整卡图片预载（见 aboutToAppear 注释）
    .onVisibleAreaChange([0.0, 1.0], (isVisible: boolean, ratio: number) => {
      CARD_PRELOAD_PROBE_FIRED = true;
      if (isVisible) {
        // 2026-12-06（mount 帧治理）：进入视口即挂图片区（延迟态在此刻结束；非延迟态幂等空转）
        this.mountImagesNow();
        this.startPreloadOnce();
      }
    })
  }

  /** P2（2026-09-28）宫格解码降采样 —— 真机证伪并已撤销（2026-09-29 丢帧治理 S1）。
   *  模拟器探针曾判定 `sourceSize {w,0}` = 等比缩放解码；真机 95s 手动滑动实测给出反证：
   *  `AceImage: Invalid SourceSize, using image size.` 出现 **501 次**，随后
   *  `ImageSource: CreatePixelMap success, dSize:(0,0), sSize:(960,960)` —— sourceSize 被判无效、
   *  实际按**全尺寸**解码：优化零收益，反而每次多一次属性设置 + 一条告警（每 2s 数条）。
   *  故直接删除，回到 P2 之前的全尺寸解码行为（零视觉差异），此处留痕备日后重做。
   *  ⚠️ 若将来重做，必须真机单点验证「Invalid SourceSize 是否仍出现」并逐像素比对不变形。 */

  /**
   * 2026-12-05 换源防闪（双层结构，替代原 if/else 双分支）：
   * 旧结构在缓存回填时整棵 Image 子树切换分支 → 节点销毁重建 → 「加载中」底色帧 = 肉眼一次闪
   * （日志实测：land→6ms→srcsw→2ms→st=0→6ms→st=1，每回填一张闪一次，30s 滑动 106 次）。
   * 新结构：底层=网络直连图常驻（srcPic/bigPic），顶层=本地 file 真图仅在命中缓存后挂载。
   * Image 加载完成前不绘制，底层始终可见 → 换源零空白帧；顶层完成上屏后再移除底层释放解码内存。
   */
  @Builder
  GridCellLayers(img: string, idx: number) {
    if (this.gridLocalReady[img] !== true) {
      Image(this.gridNetworkUrl(img, idx))
        .width('100%')
        .height('100%')
        .objectFit(ImageFit.Cover)
        .onError(() => {
          this.handleGridImageError(img);
        })
        .onComplete((event) => {
          if (!event) return;
          this.handleGridImageComplete(img, event.loadingStatus, event.width, event.height);
        })
    }
    if (this.cachedImageMap[img] !== undefined) {
      Image(this.cachedImageMap[img])
        .width('100%')
        .height('100%')
        .objectFit(ImageFit.Cover)
        .onComplete((event) => {
          if (!event) return;
          if (event.loadingStatus === 1) {
            this.markGridLocalReady(img);
          }
          this.handleGridImageComplete(img, event.loadingStatus, event.width, event.height);
        })
        .onError(() => {
          this.handleGridImageError(img);
        })
    }
  }

  @Builder
  GridCellContent(img: string, idx: number) {
    if (this.cardColumns > 1) {
      Stack() {
        if (this.imgMountReady) {
          this.GridCellLayers(img, idx)
        }
      }
      .width('100%')
      .aspectRatio(1)
      .constraintSize({
        maxHeight: this.gridCellMaxH()
      })
      .borderRadius(Radius.md)
      // 图位底色（2026-09-30）：图未到达、或已被判定为"确认占位"（贴吧对失效图返回长条/贴字占位图，
      // 客户端识别后拒绝上屏）时，阶梯重试窗口 [0,2s,8s,30s] 内不再是一片纯空白 ——
      // 与页面底色同源，视觉上是一个凹陷的"图位"，重试成功或整卡降级后自动被覆盖/替换。
      .backgroundColor(Theme.bg(isDarkMode()))
      .clip(true)
    } else {
      Stack() {
        if (this.imgMountReady) {
          this.GridCellLayers(img, idx)
        }
      }
      .width('100%')
      .height((this.getImageCount() === 2 || this.getImageCount() === 4) ? 140 : 100)
      .borderRadius(Radius.md)
      .backgroundColor(Theme.bg(isDarkMode()))
      .clip(true)
    }
  }

  /**
   * 2026-12-05 换源防闪（单图双层，与 GridCellLayers 同构）：
   * 底层=网络直连图常驻，顶层=本地 file 真图仅命中缓存后挂载，换源零空白帧；
   * 顶层完成上屏后移除底层释放解码内存。onError/占位检测语义与原单图链路完全一致。
   */
  @Builder
  SingleImageLayers(u: string) {
    if (this.gridLocalReady[u] !== true) {
      Image(u)
        .width('100%')
        .height('100%')
        .objectFit(ImageFit.Cover)
        .onError(() => {
          this.handleSingleImageError();
        })
        .onComplete((event) => {
          if (!event) return;
          this.handleSingleImageComplete(event.loadingStatus, event.width, event.height);
        })
    }
    if (this.cachedImageMap[u] !== undefined) {
      Image(this.cachedImageMap[u])
        .width('100%')
        .height('100%')
        .objectFit(ImageFit.Cover)
        .onComplete((event) => {
          if (!event) return;
          if (event.loadingStatus === 1) {
            this.markGridLocalReady(u);
          }
          this.handleSingleImageComplete(event.loadingStatus, event.width, event.height);
        })
        .onError(() => {
          this.handleSingleImageError();
        })
    }
  }

  /**
   * 单图加载失败：onError 后重试一次 ImageCache.resolve（带贴吧 UA/Referer/Cookie 的下载），
   * 多数偶发失败(网络抖动/原 URL 被防盗链)能命中本地缓存自愈，不立即锁死降级。
   */
  private handleSingleImageError(): void {
    // 2026-09-28 崩溃护栏：模拟器深滑实测 jscrash（shortUrl 读 undefined.length）——
    // onError 异步到达时 images 可能已被数据侧清空（同步源刷新/合并路径），images![0] 取到
    // undefined 直接崩进程。此处只防御不改变行为：无有效 URL 直接 return（retryOrFail 对
    // undefined 本就按 imageFailed 处理，return 与其等价且免崩溃）。
    const imgs: string[] | undefined = this.getItem().images;
    if (!imgs || imgs.length === 0 || !imgs[0]) {
      hilog.warn(LOG_DOMAIN, TAG, 'onError single SKIP: images empty/invalid');
      return;
    }
    const u: string = imgs[0];
    hilog.warn(LOG_DOMAIN, TAG, 'onError single url=%{public}s', shortUrl(u));
    ImageCache.debugLog(`card onError single url=${shortUrl(u)}`);
    // §DIAG（P3）：图片失败（单图）——「图不出来」的直接证据
    DiagBeacon.event('img', 'fail', `kind=single&url=${shortUrl(u)}`);
    this.retryOrFail(u);
  }

  /**
   * 单图加载完成：贴吧 CDN 对非移动端 UA/IP 的图床请求会返回占位图（HTTP 200 + 200/238 方图），
   * onError 不会触发（因为"加载成功"），必须靠尺寸识别。
   * v1.22: 识别到占位不立即 imageFailed（避免新帖图"先失败后恢复"的闪烁），改为确保 retryOrFail
   * 阶梯在跑：命中本地缓存(带 UA 下载成功)后自愈切真图，仅当整条阶梯(0~40s CDN 同步窗口)
   * 全部失败后才降级。命中本地真实图时走 file:// 不受影响。
   */
  private handleSingleImageComplete(loadingStatus: number, w: number, h: number): void {
    // 图片直开预览（2026-12-04）：登记真实宽高比（无本地缓存直开时算 Contain 落点）
    const imgs0: string[] | undefined = this.getItem().images;
    if (imgs0 && imgs0.length > 0 && imgs0[0]) {
      this.recordImageAspect(imgs0[0], w, h);
    }
    if (loadingStatus === 1 && ((w === 200 && h === 200) || (w === 238 && h === 238))) {
      // 同 handleSingleImageError 的崩溃护栏：onComplete 异步到达时 images 可能已空
      const imgs: string[] | undefined = this.getItem().images;
      if (!imgs || imgs.length === 0 || !imgs[0]) {
        return;
      }
      ImageCache.debugLog(`card onComplete PLACEHOLDER ${w}x${h} url=${shortUrl(imgs[0])}`);
      if (!this.cachedImageMap[imgs[0]]) {
        this.retryOrFail(imgs[0]);
      }
    }
  }

  /** 多图格加载失败：重试沙箱缓存，命中后自愈（与单图同口径，各自重试、不整卡降级） */
  private handleGridImageError(img: string): void {
    hilog.warn(LOG_DOMAIN, TAG, 'onError grid url=%{public}s', shortUrl(img));
    ImageCache.debugLog(`card onError grid url=${shortUrl(img)}`);
    // §DIAG（P3）：图片失败（宫格）
    DiagBeacon.event('img', 'fail', `kind=grid&url=${shortUrl(img)}`);
    sdMark(`err tid=${this.getItem().tid} k=${this.shineSrcKind.get(img) ?? '-'} u=${tailUrl(img)}`);
    // 2026-09-20 宫格秒加载：若当前显示的是 srcPic 缩略图且加载失败，标记回退原图 bigPic 直连
    //（重试逻辑不变，仍按原 URL 解析本地缓存）。整体赋新对象触发重渲染，与 setCachedImage 同口径。
    if (this.gridThumbFallbacks[img] !== true) {
      const next: Record<string, boolean> = {};
      const keys: string[] = Object.keys(this.gridThumbFallbacks);
      for (const k of keys) {
        next[k] = this.gridThumbFallbacks[k];
      }
      next[img] = true;
      this.gridThumbFallbacks = next;
    }
    this.retryOrFail(img);
  }

  /** 多图格占位图识别：同单图口径，各自走 retryOrFail 等 CDN 同步，命中缓存后自愈 */
  private handleGridImageComplete(img: string, loadingStatus: number, w: number, h: number): void {
    // 图片直开预览（2026-12-04）：登记真实宽高比（无本地缓存直开时算 Contain 落点）
    this.recordImageAspect(img, w, h);
    sdMark(`done tid=${this.getItem().tid} st=${loadingStatus} ${w}x${h} k=${this.shineSrcKind.get(img) ?? '-'} u=${tailUrl(img)}`);
    if (loadingStatus === 1 && ((w === 200 && h === 200) || (w === 238 && h === 238))) {
      ImageCache.debugLog(`card onComplete PLACEHOLDER ${w}x${h} grid url=${shortUrl(img)}`);
      sdMark(`ph tid=${this.getItem().tid} ${w}x${h} u=${tailUrl(img)}`);
      if (!this.cachedImageMap[img]) {
        this.retryOrFail(img);
      }
    }
  }

  @Builder
  ImageGallery() {
    if (this.imageFailed) {
      // 降级：图加载失败时不渲染大图区，避免占位看起来像"没图"；改为作者头像缩略 + 提示
      Row({ space: 10 }) {
        if (this.getItem().authorAvatar && this.getItem().authorAvatar!.length > 0) {
          Image(this.getItem().authorAvatar!)
            .width(48)
            .height(48)
            .borderRadius(24)
            .objectFit(ImageFit.Cover)
            .clip(true)
            .backgroundColor(Theme.bgCard(isDarkMode()))
        }
        Text(this.getItem().authorAvatar ? '图片加载失败，点击查看' : '图片加载失败，点击查看')
          .fontSize(fs(13, this.fontScale))
          .fontColor(Theme.textSecondary(isDarkMode()))
          .layoutWeight(1)
      }
      .width('100%')
      .padding(12)
      .backgroundColor(Theme.bgCard(isDarkMode()))
      .borderRadius(Radius.md)
      .hitTestBehavior(HitTestMode.Block)
      .onClick(() => {
        this.onTap(this.getItem().tid);
      })
    } else if (this.getImageCount() === 1) {
          // 单图：单列档逐像素保持 height(220)；多列档列宽变窄，改 16:10 比例，
          // 避免"列宽 240 时接近方形 / 列宽 400 时明显变扁"（§4.2 决策 6）。
          // 封顶 220：列宽变宽时 aspectRatio(1.6) 会等比放大高度，真机上出现"图比手机还大"，
          // 锁死手机基线高度后只横向扩展、纵向不再无限放大。
          // 2026-12-05 换源防闪：宫格同款双层结构（底层网络直连常驻 + 顶层本地真图）。
          if (this.cardColumns > 1) {
            Stack() {
              if (this.imgMountReady) {
                this.SingleImageLayers(this.getItem().images![0])
              } else {
                Column()
                  .width('100%')
                  .height('100%')
                  .backgroundColor(Theme.bg(isDarkMode()))
              }
            }
            .width('100%')
            .aspectRatio(1.6)
            .constraintSize({ maxHeight: 220 })
            .borderRadius(Radius.md)
            .clip(true)
            // 图片直开预览（2026-12-04）：单图同样直开（id 对应组内序号 0）
            .id(this.feedCellId(0))
            .onClick(() => {
              this.handleImageTap(this.getItem().images![0], 0);
            })
          } else {
            Stack() {
              if (this.imgMountReady) {
                this.SingleImageLayers(this.getItem().images![0])
              } else {
                Column()
                  .width('100%')
                  .height('100%')
                  .backgroundColor(Theme.bg(isDarkMode()))
              }
            }
            .width('100%')
            .height(220)
            .borderRadius(Radius.md)
            .clip(true)
            // 图片直开预览（2026-12-04）：单图同样直开（id 对应组内序号 0）
            .id(this.feedCellId(0))
            .onClick(() => {
              this.handleImageTap(this.getItem().images![0], 0);
            })
          }
        } else {
          // 多图网格（2-9张），使用 Grid 实现均匀间距
          Grid() {
            ForEach(this.getItem().images!.slice(0, this.getImageCount()), (img: string, idx: number) => {
              GridItem() {
                // 多图格几何：单列档保持现状格高（2/4 张 140、其余 100）；多列档列宽随列数变，
                // 改 1:1 比例，避免比例失真（§4.2 决策 6）。两种写法互斥（height 与 aspectRatio 同设会冲突）。
                // 封顶同单列档：防止列宽变宽后多图格也变得比手机大。
                this.GridCellContent(img, idx)
              }
              // 图片直开预览（2026-12-04）：格子挂 URL 定位 id（飞行层起/终点矩形查询）+ 点击直开。
              // onClick 冒泡到卡片内容区的进帖 onClick 由 pendingImageTap 消费掉。
              .id(this.feedCellId(idx))
              .onClick(() => {
                this.handleImageTap(img, idx);
              })
            }, (img: string, idx: number) => `${idx}`)
          }
          .columnsTemplate(this.gridCols() === 2 ? '1fr 1fr' : '1fr 1fr 1fr')
          .columnsGap(8)
          .rowsGap(8)
          .width('100%')
          // 关键：Grid 是可滚动容器，嵌在页面 Scroll 内会抢先接管 pan 手势判定，
          // 内容不超高时它自己滚不动、外层 Scroll 又拿不到拖动 → 多图区域"断触/滑不动"。
          // 关闭其自身滚动交互，手势全部交还外层 Scroll（纯手势开关，不影响布局与视觉）。
          .enableScrollInteraction(false)
          // 嵌套滚动策略：父容器（页面 Scroll）优先。
          // 与上面的 enableScrollInteraction(false) 是同向的防御性双保险——若该开关将来被改回
          // true，仍由 PARENT_FIRST 保证拖动优先交给外层 Scroll，不会回到"内层 Grid 抢手势"的老问题。
          .nestedScroll({
            scrollForward: NestedScrollMode.PARENT_FIRST,
            scrollBackward: NestedScrollMode.PARENT_FIRST
          })
        }
  }
}

