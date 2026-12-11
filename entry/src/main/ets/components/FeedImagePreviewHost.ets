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

import image from '@ohos.multimedia.image';
import { ImageCache } from '../cache/ImageCache';
import { PreviewView, previewMorphOpenAnim, previewMorphCloseAnim } from '../pages/ImagePreview';
import { FeedImageTapInfo } from './CommonComponents';

/**
 * 首页/吧主页「不进帖直开图片预览」宿主（2026-12-04）。
 * 机制与帖子详情页 ThreadDetail 的一镜到底（2026-09-27 v2 自绘飞行层方案）同源：
 * 页内同树挂载 PreviewView（不用 bindContentCover——独立合成层挂载首帧落后一拍是
 * 「打开后闪一下」的根源），morph 由本组件自绘飞行层完成；飞行/黑幕弹簧参数复用
 * ImagePreview.ets 导出的 previewMorphOpenAnim / previewMorphCloseAnim。
 *
 * 与详情页宿主的差异：
 * ① 不带流式补页上下文（列表卡片只有帖子前 ≤9 张图，预览只在这组图内滑动）；
 * ② 无滚动跟随（预览期间列表不可滚动，关闭时页面位置必然未变）；
 * ③ 飞行起/终矩形由卡片侧生成唯一 id（fc_<tid>_<idx>），关闭时按当前 index 查同一 id。
 *
 * 宿主根 Stack 常驻（hitTestBehavior None：空态纯透传，子节点仍参与命中），
 * 页面把本组件放在根 Stack 最后一个子级即可，交互经 FeedImagePreviewController。
 */

/** 宿主开放给页面的操作面：页面只拿这个类，不直接碰组件内部状态 */
export class FeedImagePreviewController {
  /** 打开图片预览（带一镜到底；格子矩形查不到/无宽高比时兜底直开） */
  openPreview: (info: FeedImageTapInfo) => void = (_info: FeedImageTapInfo) => {};
  /** 请求关闭（系统返回/侧滑路径）：飞行中打断反向飞回，已打开则复位缩放后走关闭 morph */
  requestClose: () => void = () => {};
  /** 是否挡返回键：预览已打开 或 打开 morph 飞行中 */
  isBlocking: () => boolean = () => false;
  /** 阻塞态变化（预览打开/关闭、飞行层挂载/卸载）：页面据此隐藏/恢复页面 chrome（顶栏胶囊、底栏） */
  onBlockingChanged: (blocking: boolean) => void = (_blocking: boolean) => {};
  /** 页面滚动偏移上报（onScroll 逐帧调）：关闭/打断飞回期间内容滚动时，飞行图贴住目标格子一起走 */
  notifyScroll: (yOffset: number) => void = (_y: number) => {};
}

@Component
export struct FeedImagePreviewHost {
  /** 页面持有的控制器实例：aboutToAppear 时被本组件注入真实实现 */
  controller: FeedImagePreviewController | undefined = undefined;
  /** 阻塞态广播（预览/飞行层挂载/卸载时触发）：页面据此隐藏/恢复 chrome（顶栏胶囊、底栏） */
  onBlockingChanged: (blocking: boolean) => void = (_blocking: boolean) => {};

  // ===== 预览（同 ThreadDetail 口径）=====
  /** @Watch 驱动 onBlockingChanged（页面 chrome 显隐）+ 撤打开方向触摸屏障 */
  @State @Watch('onPreviewShowChange') previewShow: boolean = false;
  /** 打开方向触摸屏障（2026-12-06）：openPreview 点击 → 解码空窗/飞行层期间下层页面完全可交互
   *  （飞行层 hitTest None 纯视觉），快速连点第二击落到列表卡会误进帖。全屏透明屏障
   *  hitTest Default 拦截（命中与透明度无关）；previewShow=true 即撤（预览根黑底自身命中接管）。
   *  关闭飞回方向不挂屏障（保留滚动跟随特性），该方向穿透由页面入口门控兜底。 */
  @State shieldShow: boolean = false;
  /** 关闭请求（PreviewView @Watch 复位缩放后回调 finishClosePreview） */
  @State previewClosing: boolean = false;
  @State previewParams: Record<string, Object> = {};
  // ----- 飞行层 -----
  @State @Watch('emitBlocking') morphOverlayShow: boolean = false;
  @State morphBgOpacity: number = 0;
  @State morphX: number = 0;
  @State morphY: number = 0;
  @State morphW: number = 0;
  @State morphH: number = 0;
  /** 飞行容器圆角：起点=宫格圆角(Radius.md=12)，落点全屏 0 */
  @State morphRadius: number = 0;
  @State morphSrc: string = '';
  /** 交接位图：打开 morph 前把本地文件解码为 PixelMap，飞行层与预览首帧共用（无二次解码空窗） */
  @State morphPixelMap: image.PixelMap | null = null;
  /** morph 代次：异步解码回调据此校验，防连点/重复开关的过期回调污染状态 */
  private morphEpoch: number = 0;
  private openingMorph: boolean = false;
  private openCellNodeId: string = '';
  private openStartRect: number[] | null = null;
  // ----- 打开时的会话数据（关闭 morph 飞回格子用）-----
  private openUrls: string[] = [];
  private openCellIds: string[] = [];
  // ----- 窗口尺寸（containRectFor 用）：根 Stack 全屏铺窗后 onAreaChange 读实值 -----
  @State winW: number = 0;
  @State winH: number = 0;

  aboutToAppear(): void {
    if (this.controller !== undefined) {
      this.controller.openPreview = (info: FeedImageTapInfo): void => {
        this.openPreview(info);
      };
      this.controller.requestClose = (): void => {
        this.requestClose();
      };
      this.controller.isBlocking = (): boolean => {
        return this.previewShow || this.openingMorph || this.morphOverlayShow;
      };
      this.controller.notifyScroll = (y: number): void => {
        this.onPageScroll(y);
      };
    }
  }

  /** 阻塞态广播（@Watch 源）：预览/飞行层任一在场即 true。位图解码窗口（openingMorph 独真）
   *  不广播——飞行层尚未出现，chrome 多亮 50~200ms 与飞行起点同步隐没，视觉无感 */
  private emitBlocking(): void {
    this.onBlockingChanged(this.previewShow || this.openingMorph || this.morphOverlayShow);
  }

  /** previewShow 变化（@Watch）：预览已挂载/已收起，撤打开方向触摸屏障并广播阻塞态 */
  private onPreviewShowChange(): void {
    this.shieldShow = false;
    this.emitBlocking();
  }

  // ===== 关闭/打断飞回的滚动跟随（照搬 ThreadDetail morphFollowY v2.3，2026-12-04）=====
  /** 飞行容器滚动补偿量（vp）：飞回期间内容滚动的反向值，让飞行图贴住目标格子一起走 */
  @State morphFollowY: number = 0;
  /** 页面最近一次上报的滚动偏移（vp）：飞回起飞瞬间取它当基线（页面逐帧上报，恒为当前值） */
  private lastReportedOffset: number = 0;
  /** 跟随基线 = 起飞瞬间的内容偏移；跟随量 = -(当前上报 - 基线) */
  private morphStartScrollY: number = 0;

  /** 页面滚动上报入口（onScroll 逐帧调） */
  private onPageScroll(yOffset: number): void {
    this.lastReportedOffset = yOffset;
    // 仅关闭/打断飞回窗口生效（打开方向目标是屏幕固定位置，不跟随——与 ThreadDetail 同口径）
    if (this.morphOverlayShow && !this.previewShow && !this.openingMorph) {
      this.morphFollowY = -(yOffset - this.morphStartScrollY);
    }
  }

  // ===== 打开 =====

  private openPreview(info: FeedImageTapInfo): void {
    if (info.urls.length === 0) {
      return;
    }
    this.openUrls = info.urls;
    this.openCellIds = [];
    for (let i = 0; i < info.urls.length; i++) {
      this.openCellIds.push(`fc_${info.tid}_${i}`);
    }
    this.previewParams = { 'urls': info.urls, 'origins': info.origins, 'index': info.index } as Record<string, Object>;
    this.previewClosing = false;
    // 打开方向触摸屏障：从这一帧起拦住下层列表所有点击，直到预览挂载（@Watch 撤）
    this.shieldShow = true;
    this.openCellNodeId = info.cellId;
    this.openStartRect = null;
    this.openingMorph = true;
    // 清掉上一轮飞回的滚动跟随残留
    this.morphFollowY = 0;
    const rect = this.getVpRectById(info.cellId);
    if (rect === null) {
      // 兜底直开：清掉上一次 morph 的交接位图，否则预览首帧会闪出上一张旧图
      this.openingMorph = false;
      this.morphPixelMap = null;
      this.previewShow = true;
      return;
    }
    this.openStartRect = rect;
    const local = this.getMorphLocalPath(info.urls[info.index]);
    if (local === null) {
      // 无本地缓存：用卡片 onComplete 登记的宽高比 + 卡片当前显示源（解码缓存即时）照常起飞；
      // 预览挂载后走自身加载链，首图 onLoad 才撤飞行层
      const aspect = info.aspect;
      if (aspect <= 0) {
        this.openingMorph = false;
        this.morphPixelMap = null;
        this.previewShow = true;
        return;
      }
      const epoch = ++this.morphEpoch;
      const target = this.containRectFor(aspect);
      this.morphPixelMap = null;
      this.morphSrc = info.displaySrc;
      this.morphX = rect[0];
      this.morphY = rect[1];
      this.morphW = rect[2];
      this.morphH = rect[3];
      this.morphRadius = 12;
      this.morphBgOpacity = 0;
      this.morphOverlayShow = true;
      const anim = previewMorphOpenAnim();
      anim.onFinish = (): void => {
        if (this.morphEpoch !== epoch) {
          return;
        }
        this.openingMorph = false;
        this.previewShow = true;
        setTimeout((): void => {
          if (this.morphEpoch === epoch) {
            this.morphOverlayShow = false;
          }
        }, 250);
      };
      this.getUIContext().animateTo(anim, () => {
        this.morphX = target[0];
        this.morphY = target[1];
        this.morphW = target[2];
        this.morphH = target[3];
        this.morphRadius = 0;
        this.morphBgOpacity = 1;
      });
      return;
    }
    // 本地缓存命中：先解码交接位图（毫秒级），再起飞
    const epoch = ++this.morphEpoch;
    this.decodeMorphPixelMap(local).then((pm: image.PixelMap | null): void => {
      if (this.morphEpoch !== epoch) {
        return;
      }
      if (pm === null) {
        this.openingMorph = false;
        this.morphPixelMap = null;
        this.previewShow = true;
        return;
      }
      pm.getImageInfo().then((info2: image.ImageInfo): void => {
        if (this.morphEpoch !== epoch) {
          return;
        }
        if (info2.size.width <= 0 || info2.size.height <= 0) {
          this.openingMorph = false;
          this.morphPixelMap = null;
          this.previewShow = true;
          return;
        }
        const aspect = info2.size.width / info2.size.height;
        const target = this.containRectFor(aspect);
        this.morphPixelMap = pm;
        this.morphSrc = local;
        this.morphX = rect[0];
        this.morphY = rect[1];
        this.morphW = rect[2];
        this.morphH = rect[3];
        this.morphRadius = 12;
        this.morphBgOpacity = 0;
        this.morphOverlayShow = true;
        const anim = previewMorphOpenAnim();
        anim.onFinish = (): void => {
          if (this.morphEpoch !== epoch) {
            return;
          }
          this.openingMorph = false;
          this.previewShow = true;
          setTimeout((): void => {
            if (this.morphEpoch === epoch) {
              this.morphOverlayShow = false;
            }
          }, 250);
        };
        this.getUIContext().animateTo(anim, () => {
          this.morphX = target[0];
          this.morphY = target[1];
          this.morphW = target[2];
          this.morphH = target[3];
          this.morphRadius = 0;
          this.morphBgOpacity = 1;
        });
      });
    });
  }

  // ===== 关闭 / 打断 =====

  /** 页面系统返回/侧滑入口 */
  private requestClose(): void {
    if (this.openingMorph) {
      this.interruptOpenMorph();
      return;
    }
    if (this.previewShow) {
      this.previewClosing = true;
    }
  }

  /**
   * 打断打开 morph（返回键在飞行途中触发）：反向 animateTo 从当前实时位置接续飞回格子。
   */
  private interruptOpenMorph(): void {
    // 打断/作废链路必须撤打开方向触摸屏障（2026-12-06 回归修复）：屏障的常规撤销点只有
    // previewShow=true 的 @Watch，打断路径（解码在途作废/飞行层反向飞回）到不了那里，
    // 屏障滞留会把整页点击/滑动全部挡死
    this.shieldShow = false;
    this.openingMorph = false;
    if (!this.morphOverlayShow) {
      this.morphEpoch++;
      return;
    }
    // 反向飞回目标是格子：启用滚动跟随（与 ThreadDetail 同口径），基线取当前内容偏移
    this.morphFollowY = 0;
    this.morphStartScrollY = this.lastReportedOffset;
    const epoch = ++this.morphEpoch;
    const rect = this.getVpRectById(this.openCellNodeId) ?? this.openStartRect;
    if (rect === null) {
      this.morphOverlayShow = false;
      return;
    }
    const anim = previewMorphCloseAnim();
    anim.onFinish = (): void => {
      if (this.morphEpoch !== epoch) {
        return;
      }
      this.morphOverlayShow = false;
    };
    this.getUIContext().animateTo(anim, () => {
      this.morphX = rect[0];
      this.morphY = rect[1];
      this.morphW = rect[2];
      this.morphH = rect[3];
      this.morphRadius = 12;
      this.morphBgOpacity = 0;
    });
  }

  /**
   * 关闭预览：按当前图索引定位本地文件与卡片格子 → 飞行层先落到「全屏终态」→
   * 同帧瞬收预览 → 弹簧飞回格子矩形、黑幕同步淡出。无本地文件/无格子 → 兜底瞬关。
   */
  private finishClosePreview(index: number): void {
    if (!this.previewShow) {
      return;
    }
    // 滚动跟随基线：飞回起飞瞬间的内容偏移（期间页面可滚动，跟随量 = -(当前 - 基线)）
    this.morphFollowY = 0;
    this.morphStartScrollY = this.lastReportedOffset;
    const epoch = ++this.morphEpoch;
    const url: string = index >= 0 && index < this.openUrls.length ? this.openUrls[index] : '';
    const cellId: string = index >= 0 && index < this.openCellIds.length ? this.openCellIds[index] : '';
    const local = url.length > 0 ? this.getMorphLocalPath(url) : null;
    const rect = cellId.length > 0 ? this.getVpRectById(cellId) : null;
    if (local === null || rect === null) {
      this.previewShow = false;
      return;
    }
    this.decodeMorphPixelMap(local).then((pm: image.PixelMap | null): void => {
      if (this.morphEpoch !== epoch) {
        return;
      }
      if (pm === null) {
        this.previewShow = false;
        return;
      }
      pm.getImageInfo().then((info: image.ImageInfo): void => {
        if (this.morphEpoch !== epoch) {
          return;
        }
        if (info.size.width <= 0 || info.size.height <= 0) {
          this.previewShow = false;
          return;
        }
        const aspect = info.size.width / info.size.height;
        const start = this.containRectFor(aspect);
        // 同帧交接：飞行层先呈现预览当前帧（已解码位图，零空窗），预览随即卸载
        this.morphPixelMap = pm;
        this.morphSrc = local;
        this.morphX = start[0];
        this.morphY = start[1];
        this.morphW = start[2];
        this.morphH = start[3];
        this.morphRadius = 0;
        this.morphBgOpacity = 1;
        this.morphOverlayShow = true;
        this.previewShow = false;
        const anim = previewMorphCloseAnim();
        anim.onFinish = (): void => {
          if (this.morphEpoch !== epoch) {
            return;
          }
          this.morphOverlayShow = false;
        };
        this.getUIContext().animateTo(anim, () => {
          this.morphX = rect[0];
          this.morphY = rect[1];
          this.morphW = rect[2];
          this.morphH = rect[3];
          this.morphRadius = 12;
          this.morphBgOpacity = 0;
        });
      });
    });
  }

  // ===== 几何 / 位图工具（与 ThreadDetail 同口径）=====

  /** 查组件窗口矩形（vp）。componentUtils 返回 px，统一转 vp；查不到/尺寸非法返回 null */
  private getVpRectById(nodeId: string): number[] | null {
    if (nodeId.length === 0) {
      return null;
    }
    try {
      const rect = this.getUIContext().getComponentUtils().getRectangleById(nodeId);
      const w = px2vp(rect.size.width);
      const h = px2vp(rect.size.height);
      if (w <= 0 || h <= 0) {
        return null;
      }
      return [px2vp(rect.windowOffset.x), px2vp(rect.windowOffset.y), w, h];
    } catch (e) {
      return null;
    }
  }

  /** 飞行图源：优先高清档（pv_）→ 基础档（与宫格、预览共用同一缓存文件，交接帧逐像素一致） */
  private getMorphLocalPath(url: string): string | null {
    return ImageCache.getPreviewCachedPath(url) ?? ImageCache.getVerifiedCachedPath(url);
  }

  /** 解码本地文件为 PixelMap；失败返回 null */
  private async decodeMorphPixelMap(localPath: string): Promise<image.PixelMap | null> {
    try {
      const source = image.createImageSource(localPath.substring('file://'.length));
      const pm = await source.createPixelMap();
      await source.release();
      return pm;
    } catch (e) {
    }
    return null;
  }

  /** 给定宽高比的全屏 Contain 矩形（基于窗口尺寸）[x, y, w, h]（vp） */
  private containRectFor(aspect: number): number[] {
    const w0 = this.winW > 0 ? this.winW : 360;
    const h0 = this.winH > 0 ? this.winH : 780;
    let w = w0;
    let h = w / aspect;
    if (h > h0) {
      h = h0;
      w = h * aspect;
    }
    return [(w0 - w) / 2, (h0 - h) / 2, w, h];
  }

  build() {
    Stack() {
      // ===== 打开方向触摸屏障（2026-12-06）：openPreview 到预览挂载之间的全屏透明拦截层 =====
      // 透明层默认命中（Default），拦住解码空窗/飞行期落在下层列表的快速连点；
      // 飞行层（hitTest None）叠在其上不受影响。previewShow=true 后由 @Watch 撤除。
      if (this.shieldShow) {
        Column()
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.Default)
      }
      // ===== 预览（页内同树挂载，时序与飞行层完全受控）=====
      if (this.previewShow) {
        PreviewView({
          previewParams: this.previewParams,
          closing: this.previewClosing,
          initialPixelMap: this.morphPixelMap,
          initialPixelMapPath: this.morphSrc,
          onClose: (index: number): void => this.finishClosePreview(index),
          onReady: (): void => {
            if (this.previewShow) {
              this.morphOverlayShow = false;
            }
          }
        })
      }
      // ===== 一镜到底飞行层（自绘，与 ThreadDetail 同款）=====
      // hitTestBehavior None：纯视觉层；None 只豁免自身，子节点默认仍参与命中，
      // 各子节点逐个显式穿透（同 ThreadDetail 飞行层的坑）。
      if (this.morphOverlayShow) {
        Stack() {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(Color.Black)
            .opacity(this.morphBgOpacity)
            .hitTestBehavior(HitTestMode.None)
          Stack() {
            Image(this.morphPixelMap !== null ? this.morphPixelMap : this.morphSrc)
              .width('100%')
              .height('100%')
              .objectFit(ImageFit.Cover)
              .draggable(false)
              .hitTestBehavior(HitTestMode.None)
          }
          .width(this.morphW)
          .height(this.morphH)
          .position({ x: this.morphX, y: this.morphY })
          // 滚动跟随补偿：关闭/打断飞回期间内容滚动时，飞行图贴住目标格子一起走
          // （translate 与弹簧驱动的 position 分属不同属性，互不干扰——ThreadDetail 同款）
          .translate({ x: 0, y: this.morphFollowY })
          .borderRadius(this.morphRadius)
          .clip(true)
          .hitTestBehavior(HitTestMode.None)
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
    // 空态纯透传（不挡列表任何交互）；None 只豁免自身，预览/飞行层挂载时子节点照常命中
    .hitTestBehavior(HitTestMode.None)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onAreaChange((_old: Area, n: Area) => {
      const w = n.width as number;
      const h = n.height as number;
      if (w > 0) {
        this.winW = w;
      }
      if (h > 0) {
        this.winH = h;
      }
    })
  }
}
