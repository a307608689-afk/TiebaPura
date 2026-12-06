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
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LocalMemeStore, LocalMemeItem } from '../service/LocalMemeStore';
import { Theme, Spacing, Radius, isDarkMode, ImmBlur, ImmMaterial, MaterialManager, fs, tabletTopFadeStop } from '../common/Theme';

const TAG: string = 'MemeManager';
/** 宫格参数（§4.6 大图宫格） */
const GRID_COLUMNS: string = '1fr 1fr 1fr';
const GRID_CELL_HEIGHT: number = 120;
const GRID_GAP: number = 6;

/**
 * 本地表情管理页（P4.20）。
 *
 * 视觉对齐设置类二级页（AccountManager / Settings 范式）：
 *   悬浮沉浸顶栏（返回钮 44 圆钮 + 标题 + 右侧「编辑/完成」动作钮）+ 全屏沉浸滚动
 *   + 顶部渐显遮罩 + 3 列大图宫格（格高 120 / 圆角 18 / gap 6）。
 *
 * 交互：
 *   编辑态：点表情 = 勾选（角标），底部悬浮条「移除（N）」；
 *   非编辑态：长按表情 = 拖拽排序（松手落定保存）；
 *   管理对象：仅本地收藏（LocalMemeStore）。
 */
@Entry
@Component
struct MemeManager {
  @State items: LocalMemeItem[] = [];
  @State isDark: boolean = isDarkMode();
  @StorageLink('fontScale') fontScale: number = 1.0;
  @StorageLink('darkTick') @Watch('onDarkTick') darkTick: number = 0;
  /** 编辑（多选）态 */
  @State editMode: boolean = false;
  /** 已选 url 集合（editMode 下有效） */
  @State selectedUrls: string[] = [];
  @State loading: boolean = true;
  /** 拖拽中的索引（拖拽预览用） */
  @State draggingIndex: number = -1;

  aboutToAppear(): void {
    MaterialManager.init();
    this.isDark = isDarkMode();
    this.load();
  }

  onPageShow(): void {
    this.load();
  }

  private onDarkTick(): void {
    this.isDark = isDarkMode();
  }

  /** 系统返回：编辑态下先退出编辑（拦截返回，不退出页面） */
  onBackPress(): boolean {
    if (this.editMode) {
      this.editMode = false;
      this.selectedUrls = [];
      return true;
    }
    return false;
  }

  private async load(): Promise<void> {
    try {
      const store: LocalMemeStore = LocalMemeStore.getInstance();
      await store.init(getContext(this) as common.Context);
      this.items = await store.load();
    } catch (e) {
      hilog.info(0x0000, TAG, 'load fail %{public}s', (e as Error).message ?? '');
    }
    this.loading = false;
  }

  /** 编辑态开关（关闭时清空选择） */
  private toggleEditMode(): void {
    this.editMode = !this.editMode;
    if (!this.editMode) {
      this.selectedUrls = [];
    }
  }

  private isSelected(url: string): boolean {
    return this.selectedUrls.indexOf(url) >= 0;
  }

  private toggleSelect(url: string): void {
    const idx: number = this.selectedUrls.indexOf(url);
    if (idx >= 0) {
      const next: string[] = this.selectedUrls.slice();
      next.splice(idx, 1);
      this.selectedUrls = next;
    } else {
      this.selectedUrls = [...this.selectedUrls, url];
    }
  }

  /** 是否已全选 */
  private isAllSelected(): boolean {
    return this.items.length > 0 && this.selectedUrls.length === this.items.length;
  }

  /** 全选 / 取消全选 */
  private toggleSelectAll(): void {
    if (this.isAllSelected()) {
      this.selectedUrls = [];
    } else {
      this.selectedUrls = this.items.map((x: LocalMemeItem): string => x.url);
    }
  }

  /** 移除已选（多选） */
  private async removeSelected(): Promise<void> {
    if (this.selectedUrls.length === 0) {
      return;
    }
    const count: number = this.selectedUrls.length;
    try {
      const store: LocalMemeStore = LocalMemeStore.getInstance();
      await store.init(getContext(this) as common.Context);
      this.items = await store.removeBatch(this.selectedUrls);
      this.selectedUrls = [];
      this.editMode = false;
      this.getUIContext().getPromptAction().showToast({ message: `已移除 ${count} 个表情` });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '移除失败，请重试' });
    }
  }

  /** 拖拽落定 → 交换位置并保存 */
  private async handleReorder(fromIndex: number, toIndex: number): Promise<void> {
    if (fromIndex === toIndex || fromIndex < 0 || toIndex < 0
      || fromIndex >= this.items.length || toIndex >= this.items.length) {
      return;
    }
    const next: LocalMemeItem[] = this.items.slice();
    const moved: LocalMemeItem[] = next.splice(fromIndex, 1);
    if (moved.length === 0) {
      return;
    }
    next.splice(toIndex, 0, moved[0]);
    this.items = next;
    try {
      const store: LocalMemeStore = LocalMemeStore.getInstance();
      await store.init(getContext(this) as common.Context);
      await store.reorder(next);
    } catch (e) {
      hilog.info(0x0000, TAG, 'reorder fail %{public}s', (e as Error).message ?? '');
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 内容层：全屏沉浸滚动
      Scroll() {
        Column({ space: Spacing.md }) {
          // 预留顶栏高度
          Column()
            .width('100%')
            .height(90)

          if (this.loading) {
            Column() {
              LoadingProgress()
                .width(28)
                .height(28)
                .color(Theme.brand())
            }
            .width('100%')
            .height(200)
            .justifyContent(FlexAlign.Center)
          } else if (this.items.length === 0) {
            Column({ space: 6 }) {
              Text('还没有本地收藏的表情')
                .fontSize(fs(14, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
              Text('在帖子里长按表情即可收藏到本地')
                .fontSize(fs(12, this.fontScale))
                .fontColor(Theme.textTertiary(this.isDark))
            }
            .width('100%')
            .height(240)
            .justifyContent(FlexAlign.Center)
          } else {
            // 3 列大图宫格
            Grid() {
              ForEach(this.items, (item: LocalMemeItem, index: number) => {
                GridItem() {
                  Stack({ alignContent: Alignment.TopEnd }) {
                    Image(item.thumb.length > 0 ? item.thumb : item.url)
                      .width('100%')
                      .height(GRID_CELL_HEIGHT)
                      .borderRadius(Radius.lg)
                      .objectFit(ImageFit.Cover)
                      .hitTestBehavior(HitTestMode.None)
                    // 编辑态勾选角标
                    if (this.editMode) {
                      Stack() {
                        if (this.isSelected(item.url)) {
                          SymbolGlyph($r('sys.symbol.checkmark'))
                            .fontColor([Color.White])
                            .fontSize(fs(14, this.fontScale))
                        }
                      }
                      .width(22)
                      .height(22)
                      .borderRadius(11)
                      .backgroundColor(this.isSelected(item.url) ? Theme.brand() : '#66000000')
                      .border({ width: 1.5, color: Color.White })
                      .margin({ top: 6, right: 6 })
                    }
                  }
                  .width('100%')
                  .height(GRID_CELL_HEIGHT)
                  .onClick(() => {
                    if (this.editMode) {
                      this.toggleSelect(item.url);
                    }
                  })
                }
              }, (item: LocalMemeItem) => `mgr_${item.url}`)
            }
            .columnsTemplate(GRID_COLUMNS)
            .columnsGap(GRID_GAP)
            .rowsGap(GRID_GAP)
            .width('100%')
            .height(this.gridHeight())
            .scrollBar(BarState.Off)
            .editMode(!this.editMode)
            .onItemDragStart((event: ItemDragInfo, itemIndex: number) => {
              this.draggingIndex = itemIndex;
              return this.DragPreview;
            })
            .onItemDrop((event: ItemDragInfo, itemIndex: number, insertIndex: number, isSuccess: boolean) => {
              this.draggingIndex = -1;
              if (isSuccess) {
                this.handleReorder(itemIndex, insertIndex);
              }
            })
          }

          Column()
            .width('100%')
            .height(80)
        }
        .width('100%')
        .padding({ left: Spacing.lg, right: Spacing.lg })
      }
      .scrollBar(BarState.Off)
      .scrollable(ScrollDirection.Vertical)
      .edgeEffect(EdgeEffect.Spring)
      .width('100%')
      .layoutWeight(1)
      .clip(false)
      .align(Alignment.TopStart)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      .overlay(this.TopFadeOverlay())
      .blendMode(BlendMode.SRC_OVER, BlendApplyType.OFFSCREEN)

      // 悬浮沉浸顶栏
      this.TopBar()

      // 编辑态底部悬浮操作条（全屏容器贴底，Transparent 使空白区域点击穿透到列表）
      if (this.editMode) {
        Column() {
          Row({ space: Spacing.sm }) {
            // 全选 / 取消全选
            Button(this.isAllSelected() ? '取消全选' : '全选')
              .fontSize(fs(14, this.fontScale))
              .fontColor(Theme.textPrimary(this.isDark))
              .backgroundColor(Theme.manualGlass(this.isDark))
              .border({ width: 0.5, color: Theme.manualGlassBorder() })
              .height(40)
              .borderRadius(Radius.full)
              .padding({ left: 16, right: 16 })
              .onClick(() => { this.toggleSelectAll(); })

            Button(`移除（${this.selectedUrls.length}）`)
              .fontSize(fs(14, this.fontScale))
              .fontColor(Color.White)
              .backgroundColor(this.selectedUrls.length > 0 ? Theme.danger() : '#33FFFFFF')
              .enabled(this.selectedUrls.length > 0)
              .height(40)
              .borderRadius(Radius.full)
              .layoutWeight(1)
              .onClick(() => { this.removeSelected(); })
          }
          .width('100%')
          .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.lg })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.End)
        .hitTestBehavior(HitTestMode.Transparent)
        .zIndex(20)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.bg(this.isDark))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 宫格显式总高（行数 = ceil(n/3)，行高 120 + 行间距 6） */
  private gridHeight(): number {
    const rows: number = Math.ceil(this.items.length / 3);
    return rows * GRID_CELL_HEIGHT + Math.max(0, rows - 1) * GRID_GAP;
  }

  /** 拖拽预览（读 draggingIndex） */
  @Builder
  DragPreview() {
    if (this.draggingIndex >= 0 && this.draggingIndex < this.items.length) {
      Image(this.items[this.draggingIndex].thumb.length > 0 ? this.items[this.draggingIndex].thumb : this.items[this.draggingIndex].url)
        .width(GRID_CELL_HEIGHT)
        .height(GRID_CELL_HEIGHT)
        .borderRadius(Radius.lg)
        .objectFit(ImageFit.Cover)
        .opacity(0.9)
    }
  }

  /** 悬浮沉浸顶栏（返回 + 标题 + 编辑/完成） */
  @Builder
  TopBar() {
    Row({ space: Spacing.sm }) {
      Button() {
        SymbolGlyph($r('sys.symbol.chevron_left'))
          .fontColor([$r('sys.color.icon_primary')])
          .fontSize(fs(22, this.fontScale))
      }
      .width(44)
      .height(44)
      .backgroundColor(Theme.manualGlass(this.isDark))
      .border({ width: 0.5, color: Theme.manualGlassBorder() })
      .shadow(Theme.glassShadowStyle())
      .backgroundEffect(ImmBlur.control())
      .systemMaterial(ImmMaterial.control())
      .borderRadius(Radius.full)
      .accessibilityText('返回')
      .onClick(() => { this.getUIContext().getRouter().back(); })

      Text('表情管理')
        .fontSize(fs(18, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
        .layoutWeight(1)

      if (this.items.length > 0) {
        Button(this.editMode ? '完成' : '编辑')
          .fontSize(fs(14, this.fontScale))
          .fontColor(Theme.brand())
          .backgroundColor(Theme.manualGlass(this.isDark))
          .border({ width: 0.5, color: Theme.manualGlassBorder() })
          .borderRadius(Radius.full)
          .height(36)
          .padding({ left: 14, right: 14 })
          .onClick(() => { this.toggleEditMode(); })
      }
    }
    .width('100%')
    .padding({ left: Spacing.lg, right: Spacing.lg, top: 44, bottom: 10 })
    .backgroundColor(Color.Transparent)
    .zIndex(14)
  }

  /** 顶部渐显遮罩（同 Settings / AccountManager 范式） */
  @Builder
  TopFadeOverlay() {
    Stack()
      .height('100%')
      .width('100%')
      .linearGradient({
        direction: GradientDirection.Bottom,
        colors: [['#00FFFFFF', 0.0], ['#FFFFFFFF', tabletTopFadeStop(98)], ['#FFFFFFFF', 1.0]]
      })
      .blendMode(BlendMode.DST_IN, BlendApplyType.OFFSCREEN)
      .hitTestBehavior(HitTestMode.None)
  }
}
