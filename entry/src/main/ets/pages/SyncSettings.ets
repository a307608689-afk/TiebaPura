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

import { display } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AuthManager } from '../service/AuthManager';
import { FavSyncManager } from '../service/FavSyncManager';
import { WebDavClient, DavError } from '../service/WebDavClient';
import { ToastUtil, ToastType } from '../common/ToastUtil';
import { CacheManager } from '../cache/CacheManager';
import { CACHE_KEY } from '../common/Constants';
import { Theme, Spacing, Radius, isDarkMode, ImmBlur, ImmMaterial, MaterialManager, fs } from '../common/Theme';

/** 官方标题栏（§6.10 模板 / 设计规范 §4.10 新页面统一走 C1 槽位）：返回钮 + 「数据同步」标题；
 *  槽位高度与内容让位（Scroll 首项占位 90）为成对常量，改一个忘一个会压首卡（§3.2 坑）。 */
const SYNC_TITLE_BAR_HEIGHT: number = 98;

/**
 * 同步配置弹窗宽度（§4.10 档位选择弹窗模板：max(200, min(400, 屏宽−48))）。
 * 在组件方法内调用（controller 创建处），px2vp 需 UI 上下文。
 */
function syncDialogWidth(): number {
  return Math.max(200, Math.min(400, px2vp(display.getDefaultDisplaySync().width) - 48));
}

/**
 * 同步配置通用输入弹窗（坚果云账号 / 应用密码 / 同步目录三处共用）。
 * 内容结构对齐设计规范 §4.10 档位选择弹窗模板：标题 17 Bold 居中 → 说明 12 tertiary 居中 →
 * 内容区（TextInput，bgSurface 底、圆角 12）→ 取消/保存按钮行（卡内 Button：材质 + 半透明底可共存，§3.7 唯一例外）。
 * 容器（底部 dy:-110 / 圆角 32 / 遮罩 #06000000 / customStyle:false + dialog 材质）在宿主 CustomDialogController options 配置。
 * 宿主每次 open 前重建 controller，保证初值总是最新（避免 builder 参数创建期快照陈旧）。
 */
@CustomDialog
struct SyncValueInputDialog {
  controller?: CustomDialogController;
  @Prop isDark: boolean = false;
  @Prop fontScale: number = 1.0;
  @State dialogTitle: string = '';
  @State desc: string = '';
  @State inputValue: string = '';
  @State placeholder: string = '';
  /** true = 密码掩码输入（InputType.Password） */
  @State isPassword: boolean = false;
  /** 保存回调（宿主落库 + 刷新显示；弹窗由宿主回调后自行 close） */
  onConfirm: (value: string) => void = (_v: string): void => {
  };

  private save(): void {
    this.onConfirm(this.inputValue);
  }

  build() {
    Column({ space: Spacing.md }) {
      Text(this.dialogTitle)
        .fontSize(fs(17, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
        .textAlign(TextAlign.Center)
        .width('100%')
      if (this.desc.length > 0) {
        Text(this.desc)
          .fontSize(fs(12, this.fontScale))
          .fontColor(Theme.textTertiary(this.isDark))
          .textAlign(TextAlign.Center)
          .width('100%')
      }
      TextInput({ text: this.inputValue, placeholder: this.placeholder })
        .type(this.isPassword ? InputType.Password : InputType.Normal)
        .height(44)
        .width('100%')
        .fontSize(fs(14, this.fontScale))
        .fontColor(Theme.textPrimary(this.isDark))
        .placeholderColor(Theme.textTertiary(this.isDark))
        .placeholderFont({ size: fs(13, this.fontScale) })
        .backgroundColor(Theme.bgSurface(this.isDark))
        .borderRadius(12)
        .caretColor(Theme.brand())
        .onChange((v: string) => {
          this.inputValue = v;
        })
      Row({ space: Spacing.md }) {
        Button() {
          Text('取消')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
        }
        .height(44)
        .layoutWeight(1)
        .backgroundColor(Theme.manualGlass(this.isDark))
        .border({ width: 0.5, color: Theme.manualGlassBorder() })
        .shadow(Theme.glassShadowStyle()).backgroundEffect(ImmBlur.control())
        .systemMaterial(ImmMaterial.control())
        .borderRadius(Radius.full)
        .onClick(() => {
          this.controller?.close();
        })

        Button() {
          Text('保存')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Color.White)
            .fontWeight(FontWeight.Medium)
        }
        .height(44)
        .layoutWeight(1)
        .systemMaterial(ImmMaterial.accent(this.isDark))
        .backgroundColor('#CC3173FF')
        .borderRadius(Radius.full)
        .onClick(() => {
          this.save();
        })
      }
      .width('100%')
    }
    .width('100%')
    .padding(Spacing.lg)
    .alignItems(HorizontalAlign.Center)
    // C4 弹窗容器材质（§3.4 dialog 档；容器节点不再叠加背景色/描边/阴影/模糊）
    .systemMaterial(ImmMaterial.dialog())
  }
}

/**
 * 「清除云端同步数据」二次确认弹窗（危险动作，§4.10 模板容器 + danger 主按钮）。
 * 语义：删除云端两个同步文件并以本机数据重新全量上传（双端不一致时的强制对齐兜底）。
 */
@CustomDialog
struct SyncClearConfirmDialog {
  controller?: CustomDialogController;
  @Prop isDark: boolean = false;
  @Prop fontScale: number = 1.0;
  /** 确认回调（宿主执行清除 + 重新上传；弹窗由宿主自行 close） */
  onConfirm: () => void = (): void => {
  };

  build() {
    Column({ space: Spacing.md }) {
      Text('清除云端同步数据')
        .fontSize(fs(17, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
        .textAlign(TextAlign.Center)
        .width('100%')
      Text('将删除云端的同步数据，并以本机当前数据重新全量上传。用于双端数据不一致时强制对齐，云端旧数据不可恢复。')
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
        .textAlign(TextAlign.Center)
        .width('100%')
      Row({ space: Spacing.md }) {
        Button() {
          Text('取消')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
        }
        .height(44)
        .layoutWeight(1)
        .backgroundColor(Theme.manualGlass(this.isDark))
        .border({ width: 0.5, color: Theme.manualGlassBorder() })
        .shadow(Theme.glassShadowStyle()).backgroundEffect(ImmBlur.control())
        .systemMaterial(ImmMaterial.control())
        .borderRadius(Radius.full)
        .onClick(() => {
          this.controller?.close();
        })

        Button() {
          Text('清除并重新上传')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Color.White)
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
        }
        .height(44)
        .layoutWeight(1)
        .backgroundColor(Theme.danger())
        .borderRadius(Radius.full)
        .onClick(() => {
          this.onConfirm();
        })
      }
      .width('100%')
    }
    .width('100%')
    .padding(Spacing.lg)
    .alignItems(HorizontalAlign.Center)
    // C4 弹窗容器材质（§3.4 dialog 档）
    .systemMaterial(ImmMaterial.dialog())
  }
}

/**
 * 「云盘账户」合并输入弹窗（WebDAV 账号 + 密码一次填写保存；原两行两弹窗合并）。
 * 密码掩码输入且不回显明文（打开时账号回显、密码留空，重填即修改）。
 * 文案为通用 WebDAV 口径：坚果云用「应用密码」（官网生成，非登录密码），其它网盘按其说明填写。
 */
@CustomDialog
struct SyncAccountDialog {
  controller?: CustomDialogController;
  @Prop isDark: boolean = false;
  @Prop fontScale: number = 1.0;
  @State account: string = '';
  @State password: string = '';
  /** 保存回调（宿主校验 + 落库 + 刷新；弹窗由宿主自行 close） */
  onConfirm: (account: string, password: string) => void = (_a: string, _p: string): void => {
  };

  private save(): void {
    this.onConfirm(this.account, this.password);
  }

  /**
   * 应用侧粘贴：直接读系统剪贴板写入输入框。
   * 密码框触发的是系统安全键盘（天生禁粘贴，系统安全机制绕不过），
   * 走 pasteboard 应用通道即可在键盘之外完成粘贴。首次读取系统可能弹一次剪贴板读取提醒。
   */
  private pasteTo(target: string): void {
    pasteboard.getSystemPasteboard().getData().then((data: pasteboard.PasteData): void => {
      const txt: string = data.getPrimaryText() ?? '';
      if (txt.length === 0) {
        ToastUtil.show(this.getUIContext(), '剪贴板没有文本内容', ToastType.Info);
        return;
      }
      if (target === 'account') {
        this.account = txt;
      } else {
        this.password = txt;
      }
      ToastUtil.show(this.getUIContext(), '已粘贴', ToastType.Success);
    }).catch((): void => {
      ToastUtil.show(this.getUIContext(), '读取剪贴板失败', ToastType.Error);
    });
  }

  /** 粘贴小按钮（36 高胶囊，bgSurface 底与输入框同源） */
  @Builder
  pasteButton(target: string) {
    Button('粘贴')
      .height(36)
      .padding({ left: 12, right: 12 })
      .fontSize(fs(12, this.fontScale))
      .fontColor(Theme.textSecondary(this.isDark))
      .backgroundColor(Theme.bgSurface(this.isDark))
      .borderRadius(18)
      .onClick(() => {
        this.pasteTo(target);
      })
  }

  build() {
    Column({ space: Spacing.md }) {
      Text('云盘账户')
        .fontSize(fs(17, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
        .textAlign(TextAlign.Center)
        .width('100%')
      Text('WebDAV 登录账号与密码。坚果云请使用「应用密码」（官网「账户信息 → 安全选项」生成，非登录密码）；其它 WebDAV 网盘按其说明填写。')
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
        .textAlign(TextAlign.Center)
        .width('100%')
      Row({ space: Spacing.sm }) {
        TextInput({ text: this.account, placeholder: '请输入账号（邮箱 / 手机号）' })
          .layoutWeight(1)
          .height(44)
          .fontSize(fs(14, this.fontScale))
          .fontColor(Theme.textPrimary(this.isDark))
          .placeholderColor(Theme.textTertiary(this.isDark))
          .placeholderFont({ size: fs(13, this.fontScale) })
          .backgroundColor(Theme.bgSurface(this.isDark))
          .borderRadius(12)
          .caretColor(Theme.brand())
          .onChange((v: string) => {
            this.account = v;
          })
        this.pasteButton('account')
      }
      .width('100%')
      Row({ space: Spacing.sm }) {
        TextInput({ text: this.password, placeholder: '请输入 WebDAV 密码' })
          .type(InputType.Password)
          .layoutWeight(1)
          .height(44)
          .fontSize(fs(14, this.fontScale))
          .fontColor(Theme.textPrimary(this.isDark))
          .placeholderColor(Theme.textTertiary(this.isDark))
          .placeholderFont({ size: fs(13, this.fontScale) })
          .backgroundColor(Theme.bgSurface(this.isDark))
          .borderRadius(12)
          .caretColor(Theme.brand())
          .onChange((v: string) => {
            this.password = v;
          })
        this.pasteButton('password')
      }
      .width('100%')
      Row({ space: Spacing.md }) {
        Button() {
          Text('取消')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
        }
        .height(44)
        .layoutWeight(1)
        .backgroundColor(Theme.manualGlass(this.isDark))
        .border({ width: 0.5, color: Theme.manualGlassBorder() })
        .shadow(Theme.glassShadowStyle()).backgroundEffect(ImmBlur.control())
        .systemMaterial(ImmMaterial.control())
        .borderRadius(Radius.full)
        .onClick(() => {
          this.controller?.close();
        })

        Button() {
          Text('保存')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Color.White)
            .fontWeight(FontWeight.Medium)
        }
        .height(44)
        .layoutWeight(1)
        .systemMaterial(ImmMaterial.accent(this.isDark))
        .backgroundColor('#CC3173FF')
        .borderRadius(Radius.full)
        .onClick(() => {
          this.save();
        })
      }
      .width('100%')
    }
    .width('100%')
    .padding(Spacing.lg)
    .alignItems(HorizontalAlign.Center)
    // C4 弹窗容器材质（§3.4 dialog 档）
    .systemMaterial(ImmMaterial.dialog())
  }
}

/**
 * 数据同步二级设置页（收藏分类 + 本地表情 → WebDAV 云盘双向同步，缺省坚果云）。
 * 页面骨架按设计规范 §4.10 新页面口径走 C1 title 槽位（附录 A24：新页面不再走自绘兜底 TopBar，
 * 低版本仍回退自绘玻璃，与主设置页 Settings 同判据）。
 * 业务逻辑与一级页时期逐字一致（方案 docs/收藏分类坚果云同步方案.md §5）。
 */
@Entry
@Component
struct SyncSettings {
  @State isDark: boolean = isDarkMode();
  @StorageLink('fontScale') fontScale: number = 1.0;
  /** 页面可见时自增，强制组件重建使字号实时生效 */
  @State fontSizeTick: number = 0;
  /** API26+ 沉浸光感能力：true 时顶栏走官方 title 槽位，否则回退自绘玻璃 TopBar（与 Settings 同判据） */
  @State materialSupported: boolean = false;
  /** darkTick 自增（个性化页 / 其它 Tab 切换深色 / 系统 onConfigurationUpdate）→ 翻 this.isDark */
  @StorageLink('darkTick') @Watch('onDarkTick') darkTick: number = 0;

  // ===== 数据同步区块状态（方案 §5；AppStorage 键由 FavSyncManager 冷启动恢复 = 第二写入方，
  // Toggle 严格走 §5.7「纯显示 + 外层 Row.onClick」，绝不写 onChange）=====
  /** 同步总开关（FavSyncManager.init 恢复写入 AppStorage，@StorageLink 自动跟新） */
  @StorageLink('favSyncEnabled') favSyncEnabled: boolean = false;
  /** 仅 WiFi 门禁（缺省开） */
  @StorageLink('favSyncWifiOnly') favSyncWifiOnly: boolean = true;
  /** 同步完成广播（FavSyncStore.syncOnce 收尾 tick++ → 重读上次同步状态） */
  @StorageLink('favSyncTick') @Watch('onSyncTick') favSyncTick: number = 0;
  /** WebDAV 服务器地址（'' = 用缺省坚果云端点） */
  @State syncServer: string = WebDavClient.DEFAULT_SERVER;
  /** WebDAV 账号（'' = 未设置） */
  @State syncAccount: string = '';
  /** 应用密码是否已设置（只显状态不回显明文） */
  @State syncPasswordSet: boolean = false;
  /** 同步目录（缺省 /TiebaPura/） */
  @State syncDir: string = '/TiebaPura/';
  /** 测试连接状态（'' = 未测试） */
  @State testState: string = '';
  /** 测试连接进行中（防重入） */
  @State testing: boolean = false;
  /** 手动同步进行中（防重入） */
  @State syncing: boolean = false;
  /** 清除云端进行中（防重入） */
  @State clearing: boolean = false;
  /** 上次同步结果（at=0 表示从未同步） */
  @State lastSyncOk: boolean = false;
  @State lastSyncAt: number = 0;
  @State lastSyncMsg: string = '';
  /** 弹窗控制器（每次 open 前按需重建，保证 builder 参数为最新值） */
  private accountDialogCtrl: CustomDialogController | null = null;
  private serverDialogCtrl: CustomDialogController | null = null;
  private dirDialogCtrl: CustomDialogController | null = null;
  private clearDialogCtrl: CustomDialogController | null = null;

  onPageShow(): void {
    this.fontSizeTick++;
    // 每次可见重读配置与上次同步状态（配置弹窗保存后 / 从一级页进入都会刷新）
    this.refreshSyncState();
  }

  aboutToAppear(): void {
    MaterialManager.init();
    this.materialSupported = MaterialManager.isSupported() && MaterialManager.getApiLevel() >= 26;
    this.isDark = isDarkMode();
  }

  /** darkTick 递增 → 重读 isDarkMode() 翻 this.isDark（与 Settings / MineTab 同链路） */
  private onDarkTick(): void {
    this.isDark = isDarkMode();
  }

  /** 同步完成广播（FavSyncStore tick++）→ 重读状态刷新「立即同步」行 */
  private onSyncTick(): void {
    this.refreshSyncState();
  }

  build() {
    if (this.materialSupported) {
      // 官方槽位路径（§6.10）：返回钮 + 标题搬进 Navigation title 槽位吃官方材质
      Navigation() {
        this.SyncContent()
      }
      .title({ builder: this.SyncTitleBar(), height: SYNC_TITLE_BAR_HEIGHT },
        { barStyle: BarStyle.STACK, backgroundColor: Color.Transparent })
      .mode(NavigationMode.Stack)
      .hideTitleBar(false)
      .hideBackButton(true)
      .width('100%')
      .height('100%')
      .backgroundColor(Theme.bg(this.isDark))
      .clip(false)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    } else {
      // 兜底路径（低版本）：页面主体悬浮自绘玻璃顶栏
      this.SyncContent()
    }
  }

  /** 页面内容层（槽位 / 兜底两条路径共用，同 Settings.SettingsContent 范式） */
  @Builder
  SyncContent() {
    Stack({ alignContent: Alignment.TopStart }) {
      Scroll() {
        Column() {
          // 顶栏让位占位：槽高 98（44 状态栏 + 44 行 + 10 呼吸）+ 8 视觉呼吸，
          // 否则首行卡片顶进返回钮下缘（占位 90 < 槽下缘 98 会贴住）
          Column()
            .width('100%')
            .height(106)

          // 数据同步区块本体
          this.SyncSection()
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

      // 顶部渐隐带载体（Top 对齐；整层 hitTestBehavior None，触摸穿透滚动）
      Stack({ alignContent: Alignment.Top }) {
        this.TopFadeBand()
      }
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.None)

      // 底部渐隐带载体（Bottom 对齐；同穿透）
      Stack({ alignContent: Alignment.Bottom }) {
        this.BottomFadeBand()
      }
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.None)

      // 兜底路径专用：页面主体悬浮自绘玻璃顶栏（透明底，内容可穿过）
      if (!this.materialSupported) {
        this.FallbackTopBar()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.bg(this.isDark))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 官方槽位标题栏：返回 44 圆钮（seg(false)）+「数据同步」标题（同 Settings.SettingsTitleBar 样式） */
  @Builder
  SyncTitleBar() {
    Row({ space: Spacing.sm }) {
      Button() {
        SymbolGlyph($r('sys.symbol.chevron_left'))
          .fontColor([$r('sys.color.icon_primary')])
          .fontSize(fs(22, this.fontScale))
      }
      .width(44)
      .height(44)
      .backgroundColor(Color.Transparent)
      .systemMaterial(ImmMaterial.seg(false))
      .borderRadius(Radius.full)
      .accessibilityText('返回')
      .onClick(() => {
        this.getUIContext().getRouter().back();
      })

      Text('数据同步')
        .fontSize(fs(18, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
    }
    .width('100%')
    .padding({ left: Spacing.lg, right: Spacing.lg, top: 44, bottom: 10 })
  }

  /** 兜底路径专用（低版本才挂载）：页面主体悬浮自绘玻璃顶栏（同 Settings.TopBar 样式） */
  @Builder
  FallbackTopBar() {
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
      .onClick(() => {
        this.getUIContext().getRouter().back();
      })

      Text('数据同步')
        .fontSize(fs(18, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
    }
    .width('100%')
    .padding({ left: Spacing.lg, right: Spacing.lg, top: 44, bottom: 10 })
    .backgroundColor(Color.Transparent)
    .zIndex(14)
  }

  /**
   * 顶部渐隐带（106vp，与顶栏让位占位等高）：页面底色不透明→透明，alpha 叠加。
   * 内容静止时不进带区（占位 106），滚动滚入顶栏区时渐隐，不生硬穿过返回钮。
   */
  @Builder
  TopFadeBand() {
    Stack()
      .width('100%')
      .height(106)
      .linearGradient({
        direction: GradientDirection.Bottom,
        colors: [[this.bandColor('FF'), 0.0], [this.bandColor('00'), 1.0]]
      })
      .hitTestBehavior(HitTestMode.None)
  }

  /** 底部渐隐带（80vp，对齐 ThreadList BUG-09 后口径）：透明→页面底色，内容滚出底缘时淡出，不再硬切 */
  @Builder
  BottomFadeBand() {
    Stack()
      .width('100%')
      .height(80)
      .linearGradient({
        direction: GradientDirection.Bottom,
        colors: [[this.bandColor('00'), 0.0], [this.bandColor('FF'), 1.0]]
      })
      .hitTestBehavior(HitTestMode.None)
  }

  /** 页面底色 8 位 ARGB（#AARRGGBB，alpha 前缀） */
  private bandColor(alpha: string): string {
    const bg: string = Theme.bg(this.isDark);
    return `#${alpha}${bg.substring(1)}`;
  }

  /**
   * 「数据同步」区块：一张设置型卡（开关行×2 + 值行×5，卡内行间 divider）+
   * 危险动作整行（仅已启用且已配置时显示，§4.10 退出登录样式）。
   * 几何对齐 §4.10：卡 radius 16 / bgCard / 行左右 padding 16 上下 12 / 开关行图标 brand / 值行右值 14 tertiary。
   */
  @Builder
  SyncSection() {
    Column() {
      Column() {
        // 主开关（§5.7：Toggle 纯显示 + 外层 Row.onClick；FavSyncManager 恢复 = 第二写入方）
        this.syncToggleRow({
          icon: $r('sys.symbol.folder_fill'),
          title: '收藏与表情同步',
          subtitle: '同步收藏分类与本地表情到坚果云',
          isOn: this.favSyncEnabled,
          onToggle: (): void => this.onToggleEnabled()
        })
        Divider()
          .color(Theme.divider(this.isDark))
          .strokeWidth(1)
          .margin({ left: Spacing.lg })
        // 仅 WiFi（仅主开关开启时显示）
        if (this.favSyncEnabled) {
          this.syncToggleRow({
            icon: $r('sys.symbol.circle'),
            title: '仅 WiFi 启用',
            subtitle: '移动数据下自动同步跳过',
            isOn: this.favSyncWifiOnly,
            onToggle: (): void => this.onToggleWifi()
          })
          Divider()
            .color(Theme.divider(this.isDark))
            .strokeWidth(1)
            .margin({ left: Spacing.lg })
        }
        this.syncValueRow({
          icon: $r('sys.symbol.circle'),
          title: '服务器地址',
          subtitle: 'WebDAV 端点，默认坚果云',
          value: this.syncServer,
          action: (): void => this.openServerDialog()
        })
        Divider()
          .color(Theme.divider(this.isDark))
          .strokeWidth(1)
          .margin({ left: Spacing.lg })
        this.syncValueRow({
          icon: $r('sys.symbol.ellipsis_circle'),
          title: '云盘账户',
          subtitle: 'WebDAV 账号与密码',
          value: this.accountState(),
          action: (): void => this.openAccountDialog()
        })
        Divider()
          .color(Theme.divider(this.isDark))
          .strokeWidth(1)
          .margin({ left: Spacing.lg })
        this.syncValueRow({
          icon: $r('sys.symbol.folder'),
          title: '同步目录',
          subtitle: '云端存储目录',
          value: this.syncDir,
          action: (): void => this.openDirDialog()
        })
        Divider()
          .color(Theme.divider(this.isDark))
          .strokeWidth(1)
          .margin({ left: Spacing.lg })
        this.syncValueRow({
          icon: $r('sys.symbol.magnifyingglass'),
          title: '测试连接',
          subtitle: '验证账号与应用密码是否可用',
          value: this.testState.length > 0 ? this.testState : '未测试',
          action: (): void => {
            this.onTestConnection();
          }
        })
        Divider()
          .color(Theme.divider(this.isDark))
          .strokeWidth(1)
          .margin({ left: Spacing.lg })
        this.syncValueRow({
          icon: $r('sys.symbol.arrow_clockwise'),
          title: '立即同步',
          subtitle: '手动触发一次完整同步',
          value: this.lastSyncAt > 0 ? (this.lastSyncOk ? this.fmtTime(this.lastSyncAt) : '上次失败') : '未同步',
          action: (): void => {
            this.onSyncNow();
          }
        })
      }
      .width('100%')
      .backgroundColor(Theme.bgCard(this.isDark))
      .borderRadius(Radius.lg)

      // 危险动作整行（§4.10 退出登录样式：高 50 / danger 红字 / bgCard / 圆角 16 / 上距 16）
      if (this.favSyncEnabled && this.syncAccount.length > 0 && this.syncPasswordSet) {
        Button('清除云端同步数据')
          .width('100%')
          .height(50)
          .fontSize(fs(16, this.fontScale))
          .fontColor(Theme.danger())
          .fontWeight(FontWeight.Medium)
          .backgroundColor(Theme.bgCard(this.isDark))
          .borderRadius(Radius.lg)
          .margin({ top: Spacing.lg })
          .onClick(() => {
            this.openClearDialog();
          })
      }
    }
    .width('100%')
  }

  /**
   * 开关行（§4.10：图标 22 brand + 标题 16 Medium + 副标题 13 secondary + Toggle.Switch 品牌蓝纯显示）。
   * 参数走**对象字面量引用传递**：@Builder 值传参是快照、状态变化不联动（实测 testState/lastSync/isOn
   * 均不刷新），引用传递后字面量内的状态变化实时联动到行内 UI。
   */
  @Builder
  syncToggleRow(args: SyncToggleRowArgs) {
    Row({ space: Spacing.md }) {
      SymbolGlyph(args.icon)
        .fontColor([Theme.brand()])
        .fontSize(fs(22, this.fontScale))
      Column({ space: 2 }) {
        Text(args.title)
          .fontSize(fs(16, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
        Text(args.subtitle)
          .fontSize(fs(13, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      // §5.7：纯显示 Toggle（isOn 有第二写入方），交互在外层 Row.onClick，绝不写 onChange
      Toggle({ type: ToggleType.Switch, isOn: args.isOn })
        .selectedColor(Theme.brand())
        .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
    .onClick(() => args.onToggle())
  }

  /** 值行（§4.10：图标 22 + 标题 16 + 副标题 13 + 当前值 14 tertiary + chevron 16）；引用传递同上 */
  @Builder
  syncValueRow(args: SyncValueRowArgs) {
    Row({ space: Spacing.md }) {
      SymbolGlyph(args.icon)
        .fontColor([$r('sys.color.icon_primary')])
        .fontSize(fs(22, this.fontScale))
      Column({ space: 2 }) {
        Text(args.title)
          .fontSize(fs(16, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
        Text(args.subtitle)
          .fontSize(fs(13, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Text(args.value)
        .fontSize(fs(14, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: '40%' })
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontColor([$r('sys.color.icon_secondary')])
        .fontSize(fs(16, this.fontScale))
    }
    .width('100%')
    .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
    .onClick(() => args.action())
  }

  /** 重读同步配置与上次同步状态（onPageShow / favSyncTick / 配置保存后） */
  private refreshSyncState(): void {
    const cm: CacheManager = CacheManager.getInstance();
    Promise.resolve().then(async () => {
      const rawServer: string = (await cm.get(CACHE_KEY.SYNC_SERVER)) ?? '';
      this.syncServer = rawServer.length > 0 ? rawServer : WebDavClient.DEFAULT_SERVER;
      this.syncAccount = (await cm.get(CACHE_KEY.SYNC_ACCOUNT)) ?? '';
      this.syncPasswordSet = ((await cm.get(CACHE_KEY.SYNC_APP_PASSWORD)) ?? '').length > 0;
      this.syncDir = await FavSyncManager.getInstance().getConfigDir();
      const raw = await cm.get(CACHE_KEY.SYNC_LAST_STATE);
      if (raw) {
        try {
          const s = JSON.parse(raw) as SyncStateShape;
          this.lastSyncOk = s.ok;
          this.lastSyncAt = s.at;
          this.lastSyncMsg = s.msg;
        } catch (e) {
          this.lastSyncAt = 0;
        }
      } else {
        this.lastSyncAt = 0;
      }
      // 诊断：值行「未设置」与存储实际值对照抓因（只打长度与是否设置，不打明文）
      hilog.info(0x0000, 'SyncPage', 'refreshState server=[%{public}s] accountLen=%{public}d pwdSet=%{public}s dir=[%{public}s]',
        this.syncServer, this.syncAccount.length, this.syncPasswordSet ? '1' : '0', this.syncDir);
    }).catch((e: Error): void => {
      hilog.error(0x0000, 'SyncPage', 'refreshState chain error: %{public}s', e.message ?? '');
    });
  }

  private onToggleEnabled(): void {
    const next: boolean = !this.favSyncEnabled;
    FavSyncManager.getInstance().setEnabled(next); // 内部写 AppStorage → @StorageLink 跟新
    if (next) {
      Promise.resolve().then(async () => {
        const has: boolean = await FavSyncManager.getInstance().hasConfig();
        if (!has) {
          ToastUtil.show(this.getUIContext(), '已开启同步，请先配置坚果云账号与应用密码', ToastType.Info);
        }
      }).catch((): void => {
      });
    } else {
      ToastUtil.show(this.getUIContext(), '已关闭同步', ToastType.Info);
    }
  }

  private onToggleWifi(): void {
    FavSyncManager.getInstance().setWifiOnly(!this.favSyncWifiOnly);
  }

  // ---- 弹窗（每次 open 前重建 controller，保证 builder 参数为最新值）----

  private openAccountDialog(): void {
    this.accountDialogCtrl = new CustomDialogController({
      builder: SyncAccountDialog({
        isDark: this.isDark,
        fontScale: this.fontScale,
        account: this.syncAccount,
        password: '',
        onConfirm: (a: string, p: string): void => {
          this.saveSyncAccount(a, p);
          this.accountDialogCtrl?.close();
        },
      }),
      autoCancel: true,
      customStyle: false,
      alignment: DialogAlignment.Bottom,
      offset: { dx: 0, dy: -110 },
      maskColor: '#06000000',
      cornerRadius: 32,
      width: syncDialogWidth(),
    });
    this.accountDialogCtrl.open();
  }

  private openServerDialog(): void {
    this.serverDialogCtrl = new CustomDialogController({
      builder: SyncValueInputDialog({
        isDark: this.isDark,
        fontScale: this.fontScale,
        dialogTitle: '服务器地址',
        desc: 'WebDAV 端点，留空使用默认坚果云；其它网盘（群晖 / Alist / NextCloud 等）填其 WebDAV 地址',
        inputValue: this.syncServer,
        placeholder: WebDavClient.DEFAULT_SERVER,
        isPassword: false,
        onConfirm: (v: string): void => {
          this.saveSyncText(CACHE_KEY.SYNC_SERVER, v.trim(), '服务器地址', true);
          this.serverDialogCtrl?.close();
        },
      }),
      autoCancel: true,
      customStyle: false,
      alignment: DialogAlignment.Bottom,
      offset: { dx: 0, dy: -110 },
      maskColor: '#06000000',
      cornerRadius: 32,
      width: syncDialogWidth(),
    });
    this.serverDialogCtrl.open();
  }

  private openDirDialog(): void {
    this.dirDialogCtrl = new CustomDialogController({
      builder: SyncValueInputDialog({
        isDark: this.isDark,
        fontScale: this.fontScale,
        dialogTitle: '同步目录',
        desc: '云端存储目录，留空使用默认 /TiebaPura/',
        inputValue: this.syncDir,
        placeholder: '/TiebaPura/',
        isPassword: false,
        onConfirm: (v: string): void => {
          this.saveSyncText(CACHE_KEY.SYNC_DIR, v.trim(), '同步目录', true);
          this.dirDialogCtrl?.close();
        },
      }),
      autoCancel: true,
      customStyle: false,
      alignment: DialogAlignment.Bottom,
      offset: { dx: 0, dy: -110 },
      maskColor: '#06000000',
      cornerRadius: 32,
      width: syncDialogWidth(),
    });
    this.dirDialogCtrl.open();
  }

  /**
   * 保存单项配置（直接写 CacheManager；SYNC_* 键不在数据变更观察前缀内，不触发同步）。
   * UI 采取「同步赋值立即生效 + 异步落盘兜底重读」双保险：
   * 原实现等异步链（put → 重读）回填 @State，弹窗关闭后值行可能仍显示旧态（用户实测「保存后仍未设置」）。
   */
  private saveSyncText(key: string, value: string, label: string, allowEmpty: boolean = false): void {
    const v: string = value.trim();
    if (!allowEmpty && v.length === 0) {
      ToastUtil.show(this.getUIContext(), `${label}不能为空`, ToastType.Error);
      return;
    }
    // 1) 同步赋值：值行立即刷新（不依赖任何异步时序）
    if (key === CACHE_KEY.SYNC_SERVER) {
      this.syncServer = v.length > 0 ? v : WebDavClient.DEFAULT_SERVER;
    } else if (key === CACHE_KEY.SYNC_ACCOUNT) {
      this.syncAccount = v;
    } else if (key === CACHE_KEY.SYNC_APP_PASSWORD) {
      this.syncPasswordSet = true;
    } else if (key === CACHE_KEY.SYNC_DIR) {
      this.syncDir = v.length > 0 ? v : '/TiebaPura/';
    }
    ToastUtil.show(this.getUIContext(), '已保存', ToastType.Success);
    // 2) 异步落盘 + 全量重读兜底（覆盖上一次同步状态等其余字段）
    const cm: CacheManager = CacheManager.getInstance();
    Promise.resolve().then(async () => {
      await cm.put(key, v);
      this.refreshSyncState();
    }).catch((): void => {
      ToastUtil.show(this.getUIContext(), '保存失败，请稍后重试', ToastType.Error);
    });
  }

  /** 云盘账户状态文案：两项齐 → 已设置；只有一项 → 未完成；都无 → 未设置 */
  private accountState(): string {
    const hasAccount: boolean = this.syncAccount.length > 0;
    const hasPassword: boolean = this.syncPasswordSet;
    if (hasAccount && hasPassword) {
      return '已设置';
    }
    if (hasAccount || hasPassword) {
      return '未完成';
    }
    return '未设置';
  }

  /** 保存云盘账户（账号 + WebDAV 密码一次写入；同步赋值立即生效，落盘异步兜底） */
  private saveSyncAccount(account: string, password: string): void {
    const a: string = account.trim();
    const p: string = password.trim();
    if (a.length === 0 || p.length === 0) {
      ToastUtil.show(this.getUIContext(), '账号与密码都需要填写', ToastType.Error);
      return;
    }
    this.syncAccount = a;
    this.syncPasswordSet = true;
    ToastUtil.show(this.getUIContext(), '已保存', ToastType.Success);
    const cm: CacheManager = CacheManager.getInstance();
    Promise.resolve().then(async () => {
      await cm.put(CACHE_KEY.SYNC_ACCOUNT, a);
      await cm.put(CACHE_KEY.SYNC_APP_PASSWORD, p);
      this.refreshSyncState();
    }).catch((): void => {
      ToastUtil.show(this.getUIContext(), '保存失败，请稍后重试', ToastType.Error);
    });
  }

  /**
   * 测试连接三步（诊断动作，跳过仅 WiFi 门禁）：
   * ① PROPFIND 服务器根目录——WebDAV 先认证后找资源，207 即账号密码正确且服务器可达；
   * ② PROPFIND 同步目录——存在则通过；
   * ③ 404 → 逐层 MKCOL 自动创建（自定义多层目录也覆盖）→ 再确认一次，提示「已创建」。
   * 此前只探同步目录：未同步过的账号必然 404，提示「目录不存在」误导用户以为配置有误。
   */
  private async onTestConnection(): Promise<void> {
    if (this.testing) {
      return;
    }
    const cm: CacheManager = CacheManager.getInstance();
    const account: string = (await cm.get(CACHE_KEY.SYNC_ACCOUNT)) ?? '';
    const password: string = (await cm.get(CACHE_KEY.SYNC_APP_PASSWORD)) ?? '';
    // 诊断：值行显示「未设置」却过了前置检查的矛盾抓因（只打长度，不打明文）
    hilog.info(0x0000, 'SyncPage', 'testConn accountLen=%{public}d passwordLen=%{public}d uiAccountLen=%{public}d uiPwdSet=%{public}s',
      account.length, password.length, this.syncAccount.length, this.syncPasswordSet ? '1' : '0');
    if (account.length === 0 || password.length === 0) {
      ToastUtil.show(this.getUIContext(), '请先配置坚果云账号与应用密码', ToastType.Info);
      return;
    }
    this.testing = true;
    this.testState = '测试中…';
    try {
      const auth: string = WebDavClient.basicAuth(account, password);
      const server: string = this.syncServer;
      const dir: string = await FavSyncManager.getInstance().getConfigDir();
      hilog.info(0x0000, 'SyncPage', 'testConn root=%{public}s dir=%{public}s', WebDavClient.dirUrl(server, '/'), WebDavClient.dirUrl(server, dir));
      // ① 根目录探针：验密码 + 服务器可达
      await WebDavClient.propfind(WebDavClient.dirUrl(server, '/'), auth);
      // ② 同步目录：存在 → 通过；404 → 走 ③
      let created: boolean = false;
      try {
        await WebDavClient.propfind(WebDavClient.dirUrl(server, dir), auth);
      } catch (e) {
        if (!(e instanceof DavError) || e.kind !== 'notfound') {
          throw e as Error;
        }
        // ③ 逐层 MKCOL 创建同步目录（幂等：已存在 405 静默），随后再确认一次
        const segs: string[] = dir.split('/').filter((s: string): boolean => s.length > 0);
        let acc: string = '';
        for (const s of segs) {
          acc += `/${s}`;
          await WebDavClient.mkcol(WebDavClient.dirUrl(server, acc), auth);
        }
        await WebDavClient.propfind(WebDavClient.dirUrl(server, dir), auth);
        created = true;
      }
      this.testState = '已连接';
      ToastUtil.show(this.getUIContext(),
        created ? '连接成功（同步目录已创建）' : '连接成功', ToastType.Success);
    } catch (e) {
      this.testState = this.davErrText(e);
      ToastUtil.show(this.getUIContext(),
        e instanceof DavError && e.kind === 'auth' ? '应用密码错误，请检查' : `连接失败：${this.testState}`,
        ToastType.Error);
    } finally {
      this.testing = false;
    }
  }

  /** 立即同步（manual：跳过失败冷却；仅 WiFi 门禁不跳） */
  private async onSyncNow(): Promise<void> {
    if (this.syncing) {
      return;
    }
    this.syncing = true;
    try {
      const state = await FavSyncManager.getInstance().triggerSync(true);
      if (state.msg === 'no-config') {
        ToastUtil.show(this.getUIContext(), '请先配置坚果云账号与应用密码', ToastType.Info);
      } else if (state.msg === 'wifi-gate') {
        ToastUtil.show(this.getUIContext(), '当前非 WiFi，同步已跳过（可关闭「仅 WiFi」后重试）', ToastType.Info);
      } else if (state.msg === 'sync-running') {
        ToastUtil.show(this.getUIContext(), '同步进行中，请稍候', ToastType.Info);
      } else if (state.ok) {
        ToastUtil.show(this.getUIContext(), '已同步', ToastType.Success);
      } else {
        ToastUtil.show(this.getUIContext(), `同步失败：${state.msg}`, ToastType.Error);
      }
      this.refreshSyncState();
    } finally {
      this.syncing = false;
    }
  }

  private openClearDialog(): void {
    this.clearDialogCtrl = new CustomDialogController({
      builder: SyncClearConfirmDialog({
        isDark: this.isDark,
        fontScale: this.fontScale,
        onConfirm: (): void => {
          this.clearDialogCtrl?.close();
          this.doClearCloud();
        },
      }),
      autoCancel: true,
      customStyle: false,
      alignment: DialogAlignment.Bottom,
      offset: { dx: 0, dy: -110 },
      maskColor: '#06000000',
      cornerRadius: 32,
      width: syncDialogWidth(),
    });
    this.clearDialogCtrl.open();
  }

  /** 清除云端两个同步文件 → 立即重新全量上传（manual 跳冷却；D1 删除语义兜底） */
  private async doClearCloud(): Promise<void> {
    if (this.clearing) {
      return;
    }
    const cm: CacheManager = CacheManager.getInstance();
    const account: string = (await cm.get(CACHE_KEY.SYNC_ACCOUNT)) ?? '';
    const password: string = (await cm.get(CACHE_KEY.SYNC_APP_PASSWORD)) ?? '';
    if (account.length === 0 || password.length === 0) {
      ToastUtil.show(this.getUIContext(), '请先配置坚果云账号与应用密码', ToastType.Info);
      return;
    }
    this.clearing = true;
    try {
      const auth: string = WebDavClient.basicAuth(account, password);
      const dir: string = await FavSyncManager.getInstance().getConfigDir();
      const user = AuthManager.getInstance().getUser();
      const accountId: string = `${user?.userId ?? ''}`.trim();
      // DELETE（404 幂等成功）；单文件失败不阻塞另一文件与重新上传
      try {
        await WebDavClient.del(WebDavClient.fileUrl(this.syncServer, dir, ['memes.json']), auth);
      } catch (e) {
        if (!(e instanceof DavError)) {
          throw e as Error; // arkts-limited-throw
        }
      }
      if (accountId.length > 0) {
        try {
          await WebDavClient.del(WebDavClient.fileUrl(this.syncServer, dir, ['favorites', `${accountId}.json`]), auth);
        } catch (e) {
          if (!(e instanceof DavError)) {
            throw e as Error; // arkts-limited-throw
          }
        }
      }
      const state = await FavSyncManager.getInstance().triggerSync(true);
      if (state.ok) {
        ToastUtil.show(this.getUIContext(), '已清除云端数据并重新上传', ToastType.Success);
      } else if (state.msg === 'wifi-gate') {
        ToastUtil.show(this.getUIContext(), '云端已清除；当前非 WiFi，重新上传已跳过', ToastType.Info);
      } else {
        ToastUtil.show(this.getUIContext(), `云端已清除；重新上传失败：${state.msg}`, ToastType.Error);
      }
    } catch (e) {
      ToastUtil.show(this.getUIContext(), `清除失败：${this.davErrText(e)}`, ToastType.Error);
    } finally {
      this.clearing = false;
      this.refreshSyncState();
    }
  }

  /** DavError → 人话（Toast / 状态值共用） */
  private davErrText(e: Object): string {
    if (e instanceof DavError) {
      if (e.kind === 'auth') {
        return '应用密码错误';
      }
      if (e.kind === 'network') {
        return '网络异常';
      }
      if (e.kind === 'notfound') {
        return '目录不存在';
      }
      return `服务异常（HTTP ${e.status}）`;
    }
    return (e as Error).message ?? '未知错误';
  }

  private fmtTime(at: number): string {
    const d: Date = new Date(at);
    const p = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    return `${p(d.getHours())}:${p(d.getMinutes())}`;
  }
}

/** 上次同步结果 JSON 形状（SYNC_LAST_STATE） */
interface SyncStateShape {
  ok: boolean;
  at: number;
  msg: string;
}

/**
 * 行模板参数（对象字面量引用传递）：@Builder 值传参是快照、状态变化不联动，
 * 引用传递后字面量内引用的状态变化实时联动到行内 UI。
 */
interface SyncToggleRowArgs {
  icon: Resource;
  title: string;
  subtitle: string;
  isOn: boolean;
  onToggle: () => void;
}

interface SyncValueRowArgs {
  icon: Resource;
  title: string;
  subtitle: string;
  value: string;
  action: () => void;
}
