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

import { AuthManager } from '../service/AuthManager';
import { AccountSwitcher } from '../service/AccountSwitcher';
import { AccountRecord } from '../service/AccountStore';
import { Theme, Spacing, Radius, isDarkMode, ImmBlur, ImmMaterial, MaterialManager, fs, tabletTopFadeStop } from '../common/Theme';

/** 账号数量上限（每个账号有一份独立缓存，过多只增体积不增价值） */
const MAX_ACCOUNTS: number = 5;
/** 列表行最小高度：44 头像 + 上下 10 呼吸 */
const ROW_MIN_HEIGHT: number = 64;
/** 分隔线左缩进 = 卡内 16 + 头像 44 + 间距 12，与文字左缘对齐 */
const ROW_DIVIDER_INSET: number = 72;

/**
 * 账号管理页（软件设置 / 我的 → 账号管理）。
 *
 * 视觉与间距完全对齐设置类二级页（Settings / AutoSignSettings / UsageHabitsPage）：
 *   悬浮沉浸顶栏（返回钮 44 圆钮 + 标题）+ 全屏沉浸滚动 + 顶部渐隐遮罩
 *   + 设置型卡片（内边距 16 / 圆角 16 / 行上下 13 语义）+ 卡间距 12。
 *
 * 交互：
 *   点非当前账号 → 全屏遮罩「正在切换到 X」→ 成功后 router.clear() 回首页（软重启）；
 *   行尾「⋯」→ 重新登录 / 移除账号；
 *   底部「添加账号」→ 登录页（进入前会清 WebView 登录态，避免串回旧号）。
 */
@Entry
@Component
struct AccountManager {
  @State accounts: AccountRecord[] = [];
  @State activeUid: string = '';
  @State loggedIn: boolean = false;
  @State userName: string = '';
  @State userAvatar: string = '';
  @State switching: boolean = false;
  @State switchTarget: string = '';
  @State isDark: boolean = isDarkMode();
  @StorageLink('fontScale') fontScale: number = 1.0;
  /** 页面可见时自增，强制组件重建使字号实时生效（同 AutoSignSettings 范式） */
  @State fontSizeTick: number = 0;
  @StorageLink('darkTick') @Watch('onDarkTick') darkTick: number = 0;

  onPageShow(): void {
    this.fontSizeTick++;
    this.reload();
  }

  aboutToAppear(): void {
    MaterialManager.init();
    this.isDark = isDarkMode();
    this.reload();
  }

  private onDarkTick(): void {
    this.isDark = isDarkMode();
  }

  /** 重读账号清单与当前账号（从登录页返回 / 移除账号后调用） */
  private reload(): void {
    const auth: AuthManager = AuthManager.getInstance();
    this.accounts = auth.getAccounts();
    this.activeUid = auth.getActiveUid();
    this.loggedIn = auth.isLogin();
    const user = auth.getUser();
    this.userName = user?.name ?? '';
    this.userAvatar = user?.avatar ?? '';
  }

  private relativeTime(ts: number): string {
    if (ts <= 0) {
      return '';
    }
    const diff: number = Date.now() - ts;
    if (diff < 60000) {
      return '刚刚';
    }
    if (diff < 3600000) {
      return `${Math.floor(diff / 60000)} 分钟前`;
    }
    if (diff < 86400000) {
      return `${Math.floor(diff / 3600000)} 小时前`;
    }
    return `${Math.floor(diff / 86400000)} 天前`;
  }

  private async onSwitch(acc: AccountRecord): Promise<void> {
    if (this.switching || acc.uid === this.activeUid) {
      return;
    }
    this.switching = true;
    this.switchTarget = acc.name;
    const ok: boolean = await AccountSwitcher.getInstance().switchTo(acc.uid);
    if (!ok) {
      this.switching = false;
      this.getUIContext().getPromptAction().showToast({ message: '切换失败，请重试' });
      return;
    }
    this.getUIContext().getPromptAction().showToast({ message: `已切换到 ${acc.name}` });
    // 软重启：回到首页（销毁中间页面栈），首页触发 onPageShow → 登录态刷新 → 各常驻页复位
    // 用 back 定点回 Index 而不是 clear()（clear 只保留当前页，会把宿主页一起清掉）
    this.getUIContext().getRouter().back({ url: 'pages/Index' });
  }

  private async onRelogin(acc: AccountRecord): Promise<void> {
    if (acc.uid !== this.activeUid) {
      const ok: boolean = await AccountSwitcher.getInstance().switchTo(acc.uid);
      if (!ok) {
        this.getUIContext().getPromptAction().showToast({ message: '切换失败，请重试' });
        return;
      }
      this.reload();
    }
    this.openLoginPage();
  }

  private async onRemove(acc: AccountRecord): Promise<void> {
    const wasActive: boolean = acc.uid === this.activeUid;
    const ok: boolean = await AuthManager.getInstance().removeAccount(acc.uid);
    if (!ok) {
      this.getUIContext().getPromptAction().showToast({ message: '移除失败，请重试' });
      return;
    }
    if (wasActive) {
      // 当前账号被移除后可能回落到另一个账号：缓存/STOKEN 需要同步失效
      await AccountSwitcher.getInstance().notifyAccountChanged();
    }
    this.reload();
    this.getUIContext().getPromptAction().showToast({ message: `已移除「${acc.name}」，可重新登录恢复` });
  }

  private openLoginPage(): void {
    this.getUIContext().getRouter().pushUrl({ url: 'pages/Login' }).catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: '登录页打开失败，请稍后重试' });
    });
  }

  private onAddAccount(): void {
    if (this.accounts.length >= MAX_ACCOUNTS) {
      this.getUIContext().getPromptAction().showToast({ message: `最多保存 ${MAX_ACCOUNTS} 个账号，请先移除一个` });
      return;
    }
    this.openLoginPage();
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 内容层：全屏沉浸滚动（参数同 Settings / AutoSignSettings 范式）
      Scroll() {
        Column({ space: Spacing.md }) {
          // 预留顶栏高度的初始间距
          Column()
            .width('100%')
            .height(90)

          this.CurrentAccountCard()
          this.AccountListCard()

          Text('登录凭证只保存在本机应用沙箱内，不会上传或同步到其它设备。')
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
            .width('100%')
            .textAlign(TextAlign.Center)
            .padding({ left: Spacing.lg, right: Spacing.lg })
        }
        .width('100%')
        .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.xl + 24 })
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

      // 悬浮沉浸顶栏（透明底，内容可穿过）
      this.TopBar()

      // 切换账号遮罩（页内浮层，遮罩色与规范一致）
      if (this.switching) {
        Column({ space: Spacing.md }) {
          LoadingProgress()
            .width(36)
            .height(36)
            .color(Theme.brand())
          Text(`正在切换到 ${this.switchTarget}`)
            .fontSize(fs(13, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor('#06000000')
        .zIndex(30)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.bg(this.isDark))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 悬浮沉浸顶栏（与本工程其它设置二级页逐项一致） */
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

      Text('账号管理')
        .fontSize(fs(18, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
    }
    .width('100%')
    .padding({ left: Spacing.lg, right: Spacing.lg, top: 44, bottom: 10 })
    .backgroundColor(Color.Transparent)
    .zIndex(14)
  }

  /** 顶部渐显遮罩（同 Settings / AutoSignSettings 范式） */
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

  /** 头像：有图用图，无图走品牌底 + 首字母（同设置页账号卡口径） */
  @Builder
  Avatar(url: string, name: string, size: number) {
    if (url.length > 0) {
      Image(url)
        .width(size)
        .height(size)
        .borderRadius(size / 2)
        .objectFit(ImageFit.Cover)
        .clip(true)
    } else {
      Stack() {
        Text(name.length > 0 ? name.charAt(0) : '?')
          .fontSize(fs(Math.max(11, Math.floor(size * 0.44)), this.fontScale))
          .fontWeight(FontWeight.Bold)
          .fontColor(Theme.brand())
      }
      .width(size)
      .height(size)
      .borderRadius(size / 2)
      .backgroundColor(Theme.brandBg(this.isDark))
      .alignContent(Alignment.Center)
    }
  }

  /** 当前账号卡 */
  @Builder
  CurrentAccountCard() {
    Row({ space: Spacing.md }) {
      this.Avatar(this.userAvatar, this.userName, 56)
      Column({ space: 4 }) {
        Text(this.loggedIn ? (this.userName.length > 0 ? this.userName : '贴吧用户') : '未登录')
          .fontSize(fs(18, this.fontScale))
          .fontWeight(FontWeight.Bold)
          .fontColor(Theme.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.loggedIn && this.activeUid.length > 0
          ? `uid ${this.activeUid} · 当前使用中`
          : '从下方选择一个账号，或添加新账号')
          .fontSize(fs(12, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding(Spacing.lg)
    .backgroundColor(Theme.bgCard(this.isDark))
    .borderRadius(Radius.lg)
  }

  /** 账号列表卡：行高 ≥64、头像 44、分隔线左缩进 72 */
  @Builder
  AccountListCard() {
    Column() {
      if (this.accounts.length === 0) {
        Column({ space: Spacing.sm }) {
          SymbolGlyph($r('sys.symbol.person'))
            .fontSize(fs(30, this.fontScale))
            .fontColor([Theme.textTertiary(this.isDark)])
          Text('还没有保存的账号')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
          Text('添加账号后可在此快速切换')
            .fontSize(fs(12, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
        }
        .width('100%')
        .padding({ top: Spacing.xl, bottom: Spacing.xl })
        .alignItems(HorizontalAlign.Center)
      } else {
        ForEach(this.accounts, (acc: AccountRecord, index: number) => {
          Column() {
            Row({ space: Spacing.md }) {
              this.Avatar(acc.avatar, acc.name, 44)

              Column({ space: 4 }) {
                Text(acc.name.length > 0 ? acc.name : '贴吧用户')
                  .fontSize(fs(16, this.fontScale))
                  .fontWeight(acc.uid === this.activeUid ? FontWeight.Medium : FontWeight.Regular)
                  .fontColor(Theme.textPrimary(this.isDark))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(acc.uid === this.activeUid
                  ? `uid ${acc.uid} · 当前使用中`
                  : `uid ${acc.uid} · 上次使用 ${this.relativeTime(acc.lastActiveAt)}`)
                  .fontSize(fs(12, this.fontScale))
                  .fontColor(Theme.textSecondary(this.isDark))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              if (acc.uid === this.activeUid) {
                Text('当前')
                  .fontSize(fs(11, this.fontScale))
                  .fontColor(Theme.brand())
                  .padding({ left: Spacing.sm, right: Spacing.sm, top: 3, bottom: 3 })
                  .backgroundColor(Theme.brandBg(this.isDark))
                  .borderRadius(Radius.full)
              }

              // 行尾更多：重新登录 / 移除（点击区 44×44，独立于整行切换）
              // 自绘横向三点（同 ThreadList 顶栏「更多」口径，避免符号语义误解）
              Row() {
                Row({ space: 3 }) {
                  Column().width(4).height(4).borderRadius(2).backgroundColor(Theme.textTertiary(this.isDark))
                  Column().width(4).height(4).borderRadius(2).backgroundColor(Theme.textTertiary(this.isDark))
                  Column().width(4).height(4).borderRadius(2).backgroundColor(Theme.textTertiary(this.isDark))
                }
                .alignItems(VerticalAlign.Center)
                .justifyContent(FlexAlign.Center)
              }
              .width(44)
              .height(44)
              .justifyContent(FlexAlign.Center)
              .borderRadius(Radius.full)
              .bindMenu([
                {
                  value: '重新登录',
                  action: () => { this.onRelogin(acc); }
                },
                {
                  value: '移除账号',
                  action: () => { this.onRemove(acc); }
                }
              ])
            }
            .width('100%')
            .constraintSize({ minHeight: ROW_MIN_HEIGHT })
            .padding({ left: Spacing.lg, right: Spacing.sm, top: 10, bottom: 10 })
            .onClick(() => { this.onSwitch(acc); })

            if (index < this.accounts.length - 1) {
              Divider()
                .strokeWidth(0.5)
                .color(Theme.divider(this.isDark))
                .margin({ left: ROW_DIVIDER_INSET, right: Spacing.lg })
            }
          }
          .width('100%')
        }, (acc: AccountRecord): string => acc.uid)
      }

      // 添加账号行：与列表之间用间距分隔，不叠分隔线
      Row({ space: Spacing.sm }) {
        SymbolGlyph($r('sys.symbol.plus'))
          .fontSize(fs(18, this.fontScale))
          .fontColor([Theme.brand()])
        Text('添加账号')
          .fontSize(fs(15, this.fontScale))
          .fontColor(Theme.brand())
      }
      .width('100%')
      .height(52)
      .justifyContent(FlexAlign.Center)
      .margin({ top: this.accounts.length > 0 ? Spacing.sm : 0 })
      .onClick(() => { this.onAddAccount(); })
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .backgroundColor(Theme.bgCard(this.isDark))
    .borderRadius(Radius.lg)
  }
}
