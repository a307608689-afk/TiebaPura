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
import { display } from '@kit.ArkUI';
import { UsageHabitsManager } from '../service/UsageHabitsManager';
import { CacheManager } from '../cache/CacheManager';
import { Theme, Spacing, Radius, isDarkMode, ImmBlur, ImmMaterial, MaterialManager, fs, tabletTopFadeStop, isWideBarFlatDevice } from '../common/Theme';
import { BRAND_BLUE, CACHE_KEY } from '../common/Constants';
import { WriteGuard, REPLY_INTERVAL_8S, REPLY_INTERVAL_15S, REPLY_INTERVAL_OFF } from '../service/WriteGuard';

/** 「吧主页默认进入界面」档位选项：0 = 热门（默认）/ 1 = 最新。 */
const FORUM_SORT_OPTIONS: number[] = [0, 1];

/**
 * 「吧主页默认进入界面」二选一弹窗（系统 CustomDialog + API 26 沉浸光感）。
 * 玻璃层交给 options.systemMaterial（ImmMaterial.dialog()），卡内不再自绘
 * backgroundColor / border / backgroundBlurStyle / shadow（与工程既有弹窗约定一致）。
 */
@CustomDialog
struct ForumDefaultSortDialog {
  /** 系统弹窗必须声明 CustomDialogController 类型属性（ArkTS 编译期强校验） */
  controller?: CustomDialogController;
  @Link isDark: boolean;
  @Link fontScale: number;
  /** 当前档位（0 = 热门 / 1 = 最新）：选中项高亮用 */
  @Link mode: number;
  /** 选定档位回调（写 AppStorage + 落盘） */
  onPick: (mode: number) => void = () => {};
  onDismiss: () => void = () => {};

  /** 档位说明（选项副文案） */
  private optionNote(m: number): string {
    if (m === 1) {
      return '吧主页打开先显示最新排序';
    }
    return '吧主页打开先显示热门排序';
  }

  /** 档位名称 */
  private optionLabel(m: number): string {
    return m === 1 ? '最新' : '热门';
  }

  build() {
    Column({ space: Spacing.md }) {
      Text('吧主页默认进入界面')
        .fontSize(fs(17, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
        .textAlign(TextAlign.Center)
        .width('100%')

      Text('选择进入任意吧主页时默认显示的排序')
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
        .textAlign(TextAlign.Center)
        .width('100%')

      ForEach(FORUM_SORT_OPTIONS, (m: number) => {
        Row({ space: Spacing.sm }) {
          Column({ space: 2 }) {
            Text(this.optionLabel(m))
              .fontSize(fs(15, this.fontScale))
              .fontWeight(this.mode === m ? FontWeight.Bold : FontWeight.Medium)
              .fontColor(Theme.textPrimary(this.isDark))
            Text(this.optionNote(m))
              .fontSize(fs(11, this.fontScale))
              .fontColor(Theme.textTertiary(this.isDark))
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          if (this.mode === m) {
            SymbolGlyph($r('sys.symbol.checkmark_circle'))
              .fontColor([Theme.brand()])
              .fontSize(fs(20, this.fontScale))
          }
        }
        .width('100%')
        .padding({ left: Spacing.md, right: Spacing.md, top: Spacing.md, bottom: Spacing.md })
        .backgroundColor(this.mode === m ? (this.isDark ? '#333173FF' : '#1A3173FF') : Color.Transparent)
        .borderRadius(Radius.md)
        .onClick(() => { this.onPick(m); })
      }, (m: number) => `forum_sort_${m}`)

      Button() {
        Text('取消')
          .fontSize(fs(15, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
      }
      .width('100%')
      .height(44)
      .systemMaterial(ImmMaterial.cardAction())
      .backgroundColor(this.isDark ? '#B31B1E24' : '#B3FFFFFF')
      .borderRadius(Radius.full)
      .shadow({ radius: 10, color: this.isDark ? '#4D000000' : '#1F101824', offsetY: 3 })
      .onClick(() => { this.onDismiss(); })
    }
    .width('100%')
    .padding(Spacing.lg)
  }
}

@Entry
@Component
struct UsageHabitsPage {
  @StorageLink('homeOnlyFollow') onlyFollow: boolean = false;
  /** 「关闭自动旋转」开关（仅阔直屏直板显示；true = 已关闭自动旋转、固定竖屏） */
  @StorageLink('autoRotateOff') autoRotateOff: boolean = false;
  /** 「吧主页默认进入界面」档位（0 = 热门 / 1 = 最新；持久化，弹窗点选即写） */
  @StorageLink('forumDefaultSort') forumDefaultSort: number = 0;
  /** 「默认显示原图」开关（2026-12-11）：打开大图预览时加载未压缩原图，默认关 */
  @StorageLink('imageOriginal') imageOriginal: boolean = false;
  /** 「仅 WiFi 下显示原图」子开关：缺省 true（保守省流量），仅主开关开启时显示/生效 */
  @StorageLink('imageOriginalWifi') imageOriginalWifi: boolean = true;
  @State isDark: boolean = isDarkMode();
  @StorageLink('fontScale') fontScale: number = 1.0;
  /** 页面可见时自增，强制组件重建使字号实时生效 */
  @State fontSizeTick: number = 0;
  /** 「回复风险提醒」开关（true = 每次点回复入口弹提醒弹窗，默认开；与弹窗「不再提示」勾选共用 CACHE_KEY.REPLY_NOTICE_OFF） */
  @State replyNoticeOn: boolean = true;
  /** 「回复发送间隔」档位（秒）：8 默认 / 15 / 0 = 关闭（防封，2026-12-06） */
  @State replyIntervalSec: number = 8;
  /** 「吧主页默认进入界面」二选一弹窗控制器（几何与工程既有 CustomDialog 同源：宽 dialogCardWidth、圆角 32、底部锚点 dy -110） */
  private forumSortController: CustomDialogController = new CustomDialogController({
    builder: ForumDefaultSortDialog({
      isDark: $isDark,
      fontScale: $fontScale,
      mode: $forumDefaultSort,
      onPick: (m: number) => { this.pickForumDefaultSort(m); },
      onDismiss: () => { this.closeForumSortDialog(); }
    }),
    autoCancel: true,
    alignment: DialogAlignment.Bottom,
    offset: { dx: 0, dy: -110 },
    maskColor: '#06000000',
    cornerRadius: 32,
    width: this.dialogCardWidth(),
    customStyle: false,
    systemMaterial: ImmMaterial.dialog(),
    openAnimation: { duration: 220, curve: Curve.EaseOut },
    closeAnimation: { duration: 200, curve: Curve.EaseInOut },
    onWillDismiss: () => { }
  });

  onPageShow(): void {
    this.fontSizeTick++;
  }

  aboutToAppear(): void {
    MaterialManager.init();
    this.isDark = isDarkMode();
    UsageHabitsManager.getInstance().init(this.getUIContext().getHostContext() as common.UIAbilityContext);
    // 回复风险提醒：恢复持久化标记（'1' = 不再提示 → 开关关；缺省 = 每次弹 → 开关开）
    CacheManager.getInstance().get(CACHE_KEY.REPLY_NOTICE_OFF).then((v: string | undefined) => {
      this.replyNoticeOn = v !== '1';
    }).catch(() => { /* 缺省开 */ });
    // 回复发送间隔（防封，2026-12-06）：'0' = 关闭 / '15' / 缺省 '8'（秒）
    CacheManager.getInstance().get(CACHE_KEY.REPLY_SEND_INTERVAL).then((v: string | undefined) => {
      if (v === '0') {
        this.replyIntervalSec = 0;
      } else if (v === '15') {
        this.replyIntervalSec = 15;
      } else {
        this.replyIntervalSec = 8;
      }
    }).catch(() => { /* 缺省 8 秒 */ });
  }

  /** 「回复风险提醒」开关翻转：写 CACHE_KEY.REPLY_NOTICE_OFF（'1' = 关提醒），弹窗勾选实时联动 */
  private setReplyNotice(on: boolean): void {
    this.replyNoticeOn = on;
    CacheManager.getInstance().put(CACHE_KEY.REPLY_NOTICE_OFF, on ? '0' : '1').catch(() => { /* 落盘失败仅影响下次 */ });
  }

  /** 「回复发送间隔」当前档位文案 */
  private replyIntervalLabel(): string {
    return this.replyIntervalSec === 0 ? '关闭' : `${this.replyIntervalSec} 秒`;
  }

  /**
   * 「回复发送间隔」循环切档：8 秒 → 15 秒 → 关闭 → 8 秒。
   * 立即同步 WriteGuard 内存值（下一次发布生效），并落盘供下次启动恢复。
   */
  private cycleReplyInterval(): void {
    const nextSec: number = this.replyIntervalSec === 8 ? 15 : (this.replyIntervalSec === 15 ? 0 : 8);
    this.replyIntervalSec = nextSec;
    const ms: number = nextSec === 0 ? REPLY_INTERVAL_OFF : (nextSec === 15 ? REPLY_INTERVAL_15S : REPLY_INTERVAL_8S);
    WriteGuard.getInstance().setIntervalMs(ms);
    this.getUIContext().getPromptAction().showToast({
      message: nextSec === 0 ? '已关闭发送间隔（仍保留风控冷却）' : `回复间隔已设为 ${nextSec} 秒`
    });
  }

  /** 「吧主页默认进入界面」选定档位：走 manager 写 AppStorage + 落盘，随后关闭弹窗（显示值经 @StorageLink 自动同步） */
  private pickForumDefaultSort(mode: number): void {
    UsageHabitsManager.getInstance().setForumDefaultSort(mode).catch(() => {
    });
    this.closeForumSortDialog();
  }

  /** 关闭「吧主页默认进入界面」弹窗 */
  private closeForumSortDialog(): void {
    this.forumSortController.close();
  }

  /**
   * 「吧主页默认进入界面」弹窗宽度（vp 数值）—— 与个性化页 / 收藏页同款：`max(200, min(400, 屏宽 − 48))`。
   * 必须给数值：`CustomDialogControllerOptions.width` 类型是 `Dimension`，不接受 `calc(100% - 48vp)` 字符串。
   */
  private dialogCardWidth(): number {
    try {
      const info: display.Display = display.getDefaultDisplaySync();
      const widthVp: number = info.width / info.densityPixels;
      return Math.max(200, Math.min(400, widthVp - 48));
    } catch (e) {
      return 312;
    }
  }

  /** 当前档位显示文案（设置行右侧） */
  private forumSortLabel(): string {
    return this.forumDefaultSort === 1 ? '最新' : '热门';
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 内容层：全屏沉浸滚动（参数同 Settings.ets /「我的」页范式）
      Scroll() {
        Column({ space: Spacing.sm }) {
          // 预留顶栏高度的初始间距
          Column()
            .width('100%')
            .height(90)
          // 仅推荐关注的吧
          Row({ space: Spacing.md }) {
            SymbolGlyph($r('sys.symbol.hand'))
              .fontColor([Theme.brand()])
              .fontSize(fs(22, this.fontScale))

            Column({ space: 2 }) {
              Text('仅推荐关注的吧')
                .fontSize(fs(16, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textPrimary(this.isDark))
              Text('首页推荐仅显示关注吧的帖子')
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Toggle({ type: ToggleType.Switch, isOn: this.onlyFollow })
              .selectedColor(BRAND_BLUE)
              .onChange((isOn: boolean) => {
                UsageHabitsManager.getInstance().setOnlyFollow(isOn);
              })
          }
          .width('100%')
          .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
          .backgroundColor(Theme.bgCard(this.isDark))
          .borderRadius(Radius.lg)
          .margin({ top: Spacing.sm })

          // 吧主页默认进入界面：点开二选一弹窗（热门 / 最新）
          Row({ space: Spacing.md }) {
            Text('⇅')
              .fontSize(fs(20, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Theme.brand())

            Column({ space: 2 }) {
              Text('吧主页默认进入界面')
                .fontSize(fs(16, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textPrimary(this.isDark))
              Text('选择进入吧主页时默认显示的排序')
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Text(this.forumSortLabel())
              .fontSize(fs(14, this.fontScale))
              .fontColor(Theme.textSecondary(this.isDark))

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontColor([Theme.textTertiary(this.isDark)])
              .fontSize(fs(16, this.fontScale))
          }
          .width('100%')
          .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
          .backgroundColor(Theme.bgCard(this.isDark))
          .borderRadius(Radius.lg)
          .onClick(() => { this.forumSortController.open(); })

          // 默认显示原图（2026-12-11）：只影响大图预览（帖子详情 / 楼中楼 / 首页直开），
          // 详情宫格与列表卡保持省流档（格子小，原图无收益且更占内存）
          Row({ space: Spacing.md }) {
            SymbolGlyph($r('sys.symbol.picture'))
              .fontColor([Theme.brand()])
              .fontSize(fs(22, this.fontScale))

            Column({ space: 2 }) {
              Text('默认显示原图')
                .fontSize(fs(16, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textPrimary(this.isDark))
              Text('打开大图时加载未压缩原图，更清晰但更耗流量')
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Toggle({ type: ToggleType.Switch, isOn: this.imageOriginal })
              .selectedColor(BRAND_BLUE)
              .onChange((isOn: boolean) => {
                UsageHabitsManager.getInstance().setImageOriginal(isOn);
              })
          }
          .width('100%')
          .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
          .backgroundColor(Theme.bgCard(this.isDark))
          .borderRadius(Radius.lg)

          // 仅 WiFi 下显示原图（子开关，主开关开启时才显示）：移动数据回落省流档
          if (this.imageOriginal) {
            Row({ space: Spacing.md }) {
              Text('↳')
                .fontSize(fs(20, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textTertiary(this.isDark))
                .margin({ left: 4 })

              Column({ space: 2 }) {
                Text('仅 WiFi 下显示原图')
                  .fontSize(fs(15, this.fontScale))
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Theme.textPrimary(this.isDark))
                Text('移动数据下自动回落省流档，避免流量消耗')
                  .fontSize(fs(13, this.fontScale))
                  .fontColor(Theme.textSecondary(this.isDark))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: this.imageOriginalWifi })
                .selectedColor(BRAND_BLUE)
                .onChange((isOn: boolean) => {
                  UsageHabitsManager.getInstance().setImageOriginalWifiOnly(isOn);
                })
            }
            .width('100%')
            .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
            .backgroundColor(Theme.bgCard(this.isDark))
            .borderRadius(Radius.lg)
          }

          // 回复风险提醒（P1 回复功能）：与回复须知弹窗「不再提示」勾选双向挂钩（同一把持久化键）
          Row({ space: Spacing.md }) {
            Text('⚠')
              .fontSize(fs(20, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Theme.brand())

            Column({ space: 2 }) {
              Text('回复风险提醒')
                .fontSize(fs(16, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textPrimary(this.isDark))
              Text('每次点「回复」时先弹第三方协议封号风险提醒')
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Toggle({ type: ToggleType.Switch, isOn: this.replyNoticeOn })
              .selectedColor(BRAND_BLUE)
              .onChange((isOn: boolean) => {
                this.setReplyNotice(isOn);
              })
          }
          .width('100%')
          .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
          .backgroundColor(Theme.bgCard(this.isDark))
          .borderRadius(Radius.lg)

          // 回复发送间隔（防封，2026-12-06）：连续回帖的最小间隔；点按循环 8 秒 → 15 秒 → 关闭
          Row({ space: Spacing.md }) {
            Text('⏱')
              .fontSize(fs(20, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Theme.brand())

            Column({ space: 2 }) {
              Text('回复发送间隔')
                .fontSize(fs(16, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textPrimary(this.isDark))
              Text('连续回帖的最小间隔，正常单条回复无感（防封建议）')
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Text(this.replyIntervalLabel())
              .fontSize(fs(14, this.fontScale))
              .fontColor(Theme.textSecondary(this.isDark))

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontColor([Theme.textTertiary(this.isDark)])
              .fontSize(fs(16, this.fontScale))
          }
          .width('100%')
          .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
          .backgroundColor(Theme.bgCard(this.isDark))
          .borderRadius(Radius.lg)
          .onClick(() => { this.cycleReplyInterval(); })

          // 关闭自动旋转（仅阔直屏直板显示：只有该形态由本应用主动解锁了自动旋转）
          if (isWideBarFlatDevice()) {
            Row({ space: Spacing.md }) {
              SymbolGlyph($r('sys.symbol.arrow_clockwise'))
                .fontColor([Theme.brand()])
                .fontSize(fs(22, this.fontScale))

              Column({ space: 2 }) {
                Text('关闭自动旋转')
                  .fontSize(fs(16, this.fontScale))
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Theme.textPrimary(this.isDark))
                Text('开启后固定竖屏，不再自动转为横屏')
                  .fontSize(fs(13, this.fontScale))
                  .fontColor(Theme.textSecondary(this.isDark))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: this.autoRotateOff })
                .selectedColor(BRAND_BLUE)
                .onChange((isOn: boolean) => {
                  UsageHabitsManager.getInstance().setAutoRotateOff(isOn);
                })
            }
            .width('100%')
            .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
            .backgroundColor(Theme.bgCard(this.isDark))
            .borderRadius(Radius.lg)
          }
        }
        .width('100%')
        .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.xl })
      }
      .scrollBar(BarState.Off)
      .scrollable(ScrollDirection.Vertical)
      .edgeEffect(EdgeEffect.Spring)
      .width('100%')
      .layoutWeight(1)
      .clip(false)
      .align(Alignment.TopStart)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      .overlay(this.BottomFadeOverlay())
      .blendMode(BlendMode.SRC_OVER, BlendApplyType.OFFSCREEN)

      // 悬浮沉浸顶栏（透明底，内容可穿过；参数同 Settings.ets）
      this.TopBar()
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.bg(this.isDark))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 悬浮沉浸顶栏（透明底，内容可穿过；参数同 Settings.ets） */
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
      .shadow(Theme.glassShadowStyle()).backgroundEffect(ImmBlur.control())
      .systemMaterial(ImmMaterial.control())
      .borderRadius(Radius.full)
      .accessibilityText('返回')
      .onClick(() => { this.getUIContext().getRouter().back(); })

      Text('使用习惯')
        .fontSize(fs(18, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
    }
    .width('100%')
    .padding({ left: Spacing.lg, right: Spacing.lg, top: 44, bottom: 10 })
    .backgroundColor(Color.Transparent)
    .zIndex(14)
  }

  /** 渐变沉浸遮罩：顶部渐显（同 Settings.ets / Index「我的」范式） */
  @Builder
  BottomFadeOverlay() {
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
