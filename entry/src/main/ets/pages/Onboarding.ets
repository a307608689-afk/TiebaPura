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

import { curves, display, window } from '@kit.ArkUI';
import { common, ConfigurationConstant, Want } from '@kit.AbilityKit';
import {
  Theme, Spacing, Radius, Breakpoint, Content, isWideFormDevice, isDarkMode, initDarkMode,
  setDarkMode as applyAppDarkMode, syncDarkFromConfig, resetConfigurationToFollowSystem,
  ImmBlur, ImmMaterial, MaterialManager, fs
} from '../common/Theme';
import { CACHE_KEY, PRIVACY_POLICY_VERSION, PRIVACY_POLICY_URL } from '../common/Constants';
import { CacheManager } from '../cache/CacheManager';
import { UsageHabitsManager } from '../service/UsageHabitsManager';
import { FontSizeManager } from '../service/FontSizeManager';

/** 步骤总数（隐私 / 产品介绍 / 个性化①外观与浏览 / 个性化②内容与阅读） */
const ONB_STEP_COUNT: number = 4;
/** F1 对向平移过场：收口定时（≈320ms × 1.3，规范 §6.1「过场收口」档） */
const ONB_SETTLE_MS: number = 420;
/** 收藏迷你卡「移入」胶囊呼吸触发延时（等分类卡弹出后开始） */
const ONB_BREATH_DELAY_MS: number = 700;
/** Navigation title 槽高度（大标题 108 档 = 44 状态栏 + 标题/副题行；各步标题进标题带） */
const ONB_TITLE_H: number = 108;
/** 底部操作行 C3 空壳 Tabs 的壳高（按钮 44 + 上下呼吸，官方悬浮岛几何档） */
const ONB_BAR_SHELL_H: number = 56;

/** @BuilderParam 缺省空内容 */
@Builder
function OnbEmptyContent(): void {
}

/**
 * 弹窗卡片宽度（vp）= max(200, min(400, 屏宽 − 48))，等价自绘浮层的 calc(100% − 48vp)。
 * 模块级 + densityPixels 换算（沉浸文档 §3.2 官方样例口径）：CustomDialogController 成员属性初始化
 * 发生在组件构造期，此时 UIContext 未就绪，不能用 getUIContext().px2vp()。
 */
function onbDialogCardWidth(): number {
  try {
    const d: display.Display = display.getDefaultDisplaySync();
    const density: number = d.densityPixels > 0 ? d.densityPixels : 3;
    return Math.max(200, Math.min(400, (d.width / density) - 48));
  } catch (e) {
    return 312;
  }
}

/**
 * 新手指引（2026-12-06 新建）：冷启动首启分流入口页。
 *
 * 3 步流程：①隐私政策（必须同意，无跳过）→ ②产品介绍（软件特点 + 收藏整理与云同步）
 * → ③个性化设置（映射写入既有键，
 * 选完停留不自动前进）→ ④收藏整理 + 云同步介绍 →「开始使用」。
 * 第 2~4 页右上角「跳过」= 跳过剩余全部（写 ONBOARDING_DONE 进主界面）。
 *
 * 路由关系：
 * - 冷启动 EntryAbility 同步读 ONBOARDING_DONE 未写 → loadContent 本页（replaceUrl 进 Index）；
 * - 设置-更多「新手指引」pushUrl 重放（router.getLength() > 1 → 完成后 back() 回设置页）。
 *
 * 设计规范对齐 docs/TiebaPura设计与动画规范.md v2.2 + docs/新API26沉浸光感经验汇总.md：
 * - 页间切换 = F1 对向平移（320ms 弹性(0.72,0.86) + 420ms 收口 + 过场锁），复刻 Index.switchTab 双槽；
 * - 页内错峰进场 = 浮层三件套（scale 0.92 + translateY 24 + opacity 0 → 220ms EaseOut，仅进场层播）；
 * - 材质：跳过 / 底部操作行走官方槽位（title 槽 + C3 空壳 Tabs 槽）吃真沉浸光感；
 *   主体大卡为页面 body 元素（文档判死无官方宿主）走 manualGlass 兜底配方 +
 *   底层品牌色光斑装饰垫出「可模糊的内容」，玻璃磨砂观感成立；
 * - 兜底配方保留官方材质槽位结构（低版本回退真模糊），双路径同构（规范 §3.5）；
 * - 令牌：语义色 / fs() / Spacing / Radius 单一真源，零裸 fontSize
 *   （例外字面量：品牌 10% 选中底 #1A3173FF/#333173FF、品牌底徽 #EAF1FE/#1A2B4A、
 *   accent 实底 #CC3173FF 与品牌投影 —— 均为规范既有令牌）。
 */
@Entry
@Component
struct Onboarding {
  /** 深浅档（darkTick 驱动实时翻档，跟随系统档切色也能联动） */
  @State isDark: boolean = isDarkMode();
  @StorageLink('darkTick') @Watch('onDarkTick') darkTick: number = 0;
  @StorageLink('fontScale') fontScale: number = 1.0;
  /** 页面可见时自增，强制组件重建使字号实时生效（SettingsMore 同款） */
  @State fontSizeTick: number = 0;

  /** 窗口尺寸（vp）：aboutToAppear 首帧 display 同步预置，onAreaChange 实时兜底（§7 首帧硬规则） */
  @State currentWidth: number = 360;
  @State currentHeight: number = 800;
  /** 底部安全区（vp）：三源取最大（手势 / 三键 / 混合导航），全屏布局下底栏避让用 */
  @State bottomSafe: number = 0;
  /** 大屏形态（平板 / 2in1 / 折叠 / 阔直屏）—— 形态闸门与宽度闸门双条件判横屏多列 */
  private wideForm: boolean = isWideFormDevice();
  /** 标题带高度（vp）：竖屏 108 原值；横屏矮窗压到 96 省高度 */
  @State titleH: number = ONB_TITLE_H;
  /** 隐私弹窗正文滚动区最大高度（vp）：随窗口尺寸实时更新（横屏矮窗防溢出屏幕顶部） */
  @State dialogScrollH: number = 420;
  /** 步骤内容滚动器（横竖切换时回顶，防停留在半截滚动位） */
  private bodyScroller: Scroller = new Scroller();

  // ===== F1 双槽过场态（Index.switchTab 同构）=====
  @State stepIndex: number = 0;
  @State prevStep: number = -1;
  /** 进场层位移（%）：起手 dir×100 → animateTo 归 0 */
  @State inOffset: number = 0;
  /** 退场层位移（%）：0 → animateTo -dir×100 */
  @State outOffset: number = 0;
  /** 过场锁：动画在途连点短路（规范 §6.3 F1 两道锁之一） */
  private animLock: boolean = false;
  /** 420ms 收口定时器（作废令牌：新过场开始即清旧定时器） */
  private settleTimer: number = -1;

  // ===== 页面内容态（口径 A：每步即时落盘既有键）=====
  /** 隐私是否已同意当前版本（老用户重放时按钮显示「已同意，继续」） */
  @State privacyAgreed: boolean = false;
  /** 深色选择：0 跟随系统 / 1 浅色 / 2 深色 */
  @State selDark: number = 0;
  /** 沉浸阅读开关（映射 UsageHabitsManager.setImmersiveReading） */
  @State selImmersive: boolean = false;
  /** 吧主页默认进入：0 热门 / 1 最新（映射 setForumDefaultSort） */
  @State selForumSort: number = 0;
  /** 仅推荐关注的吧（映射 UsageHabitsManager.setOnlyFollow；登录后生效） */
  @State selOnlyFollow: boolean = false;
  /** 字号档位 0~5（映射 FontSizeManager.setLevel；改档整页文字即时缩放） */
  @State fontLevel: number = 2;
  /** 收藏迷你卡「移入」胶囊呼吸 scale（1.0 → 1.05 无限往返） */
  @State favBreath: number = 1.0;
  private favBreathStarted: boolean = false;

  /** 收尾离场中（浮层三件套反向：scale 1→0.97 + opacity 1→0，220ms EaseOut）；防连点 */
  @State leaving: boolean = false;

  private context: common.UIAbilityContext | null = null;

  onPageShow(): void {
    this.fontSizeTick++;
  }

  private onDarkTick(): void {
    this.isDark = isDarkMode();
  }

  async aboutToAppear(): Promise<void> {
    MaterialManager.init();
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 首帧窗口尺寸（GoodCategoryPage 同款；onAreaChange 兜底）
    try {
      const d = display.getDefaultDisplaySync();
      this.currentWidth = this.getUIContext().px2vp(d.width);
      this.currentHeight = this.getUIContext().px2vp(d.height);
      this.titleH = this.computeTitleH();
      this.dialogScrollH = this.computeDialogScrollH();
    } catch (e) {
      // 窗口未 attach：onAreaChange 兜底
    }
    this.wideForm = isWideFormDevice();
    // Manager 前置 init（幂等）：引导页排在 Index 之前，必须自己恢复持久化值再读写，
    // 防「预填缺省值」与「写入被异步恢复覆盖」两个时序坑
    try {
      await UsageHabitsManager.getInstance().init(this.context);
    } catch (e) {
      // init 失败时下方 getter 走 AppStorage 缺省值，选项仍可用
    }
    const manager: UsageHabitsManager = UsageHabitsManager.getInstance();
    // 深色档解析（复刻 Index.aboutToAppear 顺序：先 init 再读 colorMode，防旧值被打回）
    const followSys: boolean = manager.isFollowSystemDark();
    const ctx = this.context;
    const sysDark: boolean = ctx !== null &&
      ctx.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    const resolvedDark: boolean = followSys ? sysDark : manager.isDarkModeManual();
    this.isDark = resolvedDark;
    initDarkMode(resolvedDark);
    this.selDark = followSys ? 0 : (resolvedDark ? 2 : 1);
    this.selImmersive = manager.isImmersiveReading();
    this.selForumSort = manager.getForumDefaultSort();
    this.selOnlyFollow = manager.isOnlyFollow();
    // 字号管理器同样需 init 才读得到已存档位、写入才落盘（幂等；缺了会读成默认档且选完重启丢失）
    try {
      await FontSizeManager.getInstance().init(this.context);
    } catch (e) {
      // init 失败时保持默认档，选档仍可即时预览（仅不落盘）
    }
    this.fontLevel = FontSizeManager.getInstance().getLevel();
    // 隐私同意态（老用户重放：按钮「已同意，继续」）
    try {
      this.privacyAgreed =
        (await CacheManager.getInstance().get(CACHE_KEY.PRIVACY_AGREED)) === PRIVACY_POLICY_VERSION;
    } catch (e) {
      this.privacyAgreed = false;
    }
    this.initBottomSafe();
  }

  aboutToDisappear(): void {
    this.clearSettle();
  }

  /** 底部安全区：三源取最大（UserProfile.initSafeArea 同款，px→vp，防异常大值） */
  private async initBottomSafe(): Promise<void> {
    try {
      const ctx = this.context;
      if (ctx === null) {
        return;
      }
      const win = await window.getLastWindow(ctx);
      let hPx: number = 0;
      try {
        hPx = Math.max(hPx, win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR).bottomRect.height);
      } catch (e) {
      }
      try {
        hPx = Math.max(hPx, win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM_GESTURE).bottomRect.height);
      } catch (e) {
      }
      try {
        hPx = Math.max(hPx, win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).bottomRect.height);
      } catch (e) {
      }
      const hVp: number = this.getUIContext().px2vp(hPx);
      if (hVp > 0 && hVp <= 120) {
        this.bottomSafe = hVp;
      }
    } catch (e) {
      // 取不到保留默认兜底（底部 padding 已有 24 底值）
    }
  }

  // ===== 几何 =====

  // ===== 几何（平板 / 横屏适配：手机竖屏逐像素原值不变）=====

  /** 大屏横屏：形态闸门（isWideFormDevice）+ 窗口宽 ≥ sm(600) + 宽 > 高（不用宽度阈值，防手机横屏误判） */
  private isWideLandscape(): boolean {
    return this.wideForm && this.currentWidth >= Breakpoint.sm && this.currentWidth > this.currentHeight;
  }

  /** 横屏三栏档（≥ md 840）：个性化设置三卡并排 / 内容与阅读左右两栏 */
  private isWideThreeCol(): boolean {
    return this.isWideLandscape() && this.currentWidth >= Breakpoint.md;
  }

  /** 窄窗下限：防分屏 / 自由多窗时卡片超宽溢出窗口（最小 200） */
  private windowFloor(): number {
    return Math.max(200, this.currentWidth - 32);
  }

  /** 主体卡宽度：手机竖屏 / 平板竖屏原值（400 封顶居中或屏宽 − 32）；
   *  大屏横屏放宽到 Content.maxWidth(1000) 封顶居中（左右边距 ≈ (窗宽 − 内容宽)/2，≥ 32） */
  private cardW(): number {
    if (this.isWideLandscape()) {
      return Math.min(Content.maxWidth, Math.max(this.currentWidth - 64, 260));
    }
    return Math.min(400, this.windowFloor());
  }

  /** 底部按钮壳宽：多列横屏不跟内容拉成 1000（480 封顶，与宿主底栏 / 大折叠弹窗口径）；
   *  手机 / 竖屏 = cardW 原值 */
  private barW(): number {
    if (this.isWideLandscape()) {
      return Math.min(480, Math.max(this.currentWidth - 64, 260));
    }
    return Math.min(400, this.windowFloor());
  }

  /** 横屏光斑尺寸（按内容宽缩放，防偏左） */
  private blobMainSize(): number {
    return this.isWideLandscape() ? 420 : 300;
  }

  private blobSubSize(): number {
    return this.isWideLandscape() ? 320 : 240;
  }

  /** 横屏顶部标题带高度：矮窗压到 96 省出内容高度（仍容得下标题 20 + 副题 13 + 顶部 44）；竖屏 108 原值 */
  private computeTitleH(): number {
    return this.isWideLandscape() ? 96 : ONB_TITLE_H;
  }

  /** 隐私弹窗正文滚动区最大高度（vp）：竖屏 / 手机原值 420；横屏矮窗按可用高度收敛
   *  （底部距底 110 + 弹窗标题/日期/按钮/内边距约占 190），防溢出屏幕顶部 */
  private computeDialogScrollH(): number {
    if (this.currentWidth > this.currentHeight) {
      return Math.max(160, Math.min(420, this.currentHeight - 300));
    }
    return 420;
  }

  /** 滚动内容底部留白 = 底栏浮层高（圆点 6 + 间距 16 + 壳 56）+ 安全区避让 + 呼吸；
   *  底栏浮层叠在内容之上，内容滚到底时最后一段恰好停在按钮上方 */
  private chromePad(): number {
    return 6 + Spacing.lg + ONB_BAR_SHELL_H + Math.max(this.bottomSafe + 24, 32) + Spacing.md;
  }

  private inShiftX(): string {
    return `${this.inOffset}%`;
  }

  private outShiftX(): string {
    return `${this.outOffset}%`;
  }

  // ===== F1 对向平移过场 =====

  private clearSettle(): void {
    if (this.settleTimer !== -1) {
      clearTimeout(this.settleTimer);
      this.settleTimer = -1;
    }
  }

  /**
   * 步骤切换（F1 对向平移，Index.switchTab 同构）：
   * 起手无动画置双槽初位（进场 dir×100 / 退场 0）→ 320ms 弹性(0.72,0.86) 归位 → 420ms 收口。
   * 过场锁短路连点；收口定时器即作废令牌（新过场先清旧的）。
   */
  private goTo(target: number): void {
    if (this.animLock || target === this.stepIndex || target < 0 || target >= ONB_STEP_COUNT) {
      return;
    }
    this.clearSettle();
    const dir: number = target > this.stepIndex ? 1 : -1;
    this.animLock = true;
    this.prevStep = this.stepIndex;
    this.stepIndex = target;
    this.inOffset = dir * 100;
    this.outOffset = 0;
    this.getUIContext().animateTo(
      { duration: 320, curve: curves.springMotion(0.72, 0.86) },
      (): void => {
        this.inOffset = 0;
        this.outOffset = -dir * 100;
      }
    );
    this.settleTimer = setTimeout(() => {
      this.prevStep = -1;
      this.inOffset = 0;
      this.outOffset = 0;
      this.animLock = false;
    }, ONB_SETTLE_MS);
    // 收藏迷你卡：分类卡弹出后再启动「移入」胶囊呼吸（1.0 → 1.05 无限往返；收藏块在第 2 步合并页）
    if (target === 1 && !this.favBreathStarted) {
      this.favBreathStarted = true;
      setTimeout(() => {
        this.favBreath = 1.05;
      }, ONB_BREATH_DELAY_MS);
    }
  }

  /**
   * 页内错峰进场（规范 §5.1 浮层卡片三件套）：scale 0.92 + translateY 24 + opacity 0 →
   * 220ms EaseOut，delay 按内容层级递增（标题 0 → 正文 55 → 卡片 110 → 卡内行 165+）。
   * anim=false（退场层）恒返 IDENTITY：旧页内容已在上屏位，不再播进场动画。
   */
  private appearFx(delay: number, anim: boolean): TransitionEffect {
    if (!anim) {
      return TransitionEffect.IDENTITY;
    }
    return TransitionEffect.asymmetric(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: 24 }))
        .combine(TransitionEffect.scale({ x: 0.92, y: 0.92 }))
        .animation({ duration: 220, curve: Curve.EaseOut, delay: delay }),
      TransitionEffect.IDENTITY
    );
  }

  // ===== 数据写入（映射硬规则：只走 UsageHabitsManager / CacheManager 既有 setter，零新键）=====

  /** 深色三档（复刻 PersonalizedPage 两个开关行的组合语义） */
  private applyDarkChoice(sel: number): void {
    const manager: UsageHabitsManager = UsageHabitsManager.getInstance();
    if (sel === 0) {
      // 跟随系统：写 manual = 当前系统档 + resetConfigurationToFollowSystem（Configuration 回 NOT_SET）
      manager.setFollowSystemDark(true);
      const ctx = this.context;
      const sysDark: boolean = ctx !== null &&
        ctx.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      manager.setDarkModeManual(sysDark);
      resetConfigurationToFollowSystem();
      syncDarkFromConfig(sysDark);
      this.isDark = sysDark;
    } else {
      const dark: boolean = sel === 2;
      manager.setFollowSystemDark(false);
      manager.setDarkModeManual(dark);
      applyAppDarkMode(dark);
      this.isDark = dark;
    }
    this.selDark = sel;
    AppStorage.setOrCreate<number>('darkTick', (AppStorage.get<number>('darkTick') ?? 0) + 1);
  }

  private applyImmersiveChoice(on: boolean): void {
    UsageHabitsManager.getInstance().setImmersiveReading(on);
    this.selImmersive = on;
  }

  private applyForumSortChoice(mode: number): void {
    UsageHabitsManager.getInstance().setForumDefaultSort(mode);
    this.selForumSort = mode;
  }

  /** 仅推荐关注的吧（映射既有键 homeOnlyFollow；登录后首页才生效） */
  private applyOnlyFollowChoice(on: boolean): void {
    UsageHabitsManager.getInstance().setOnlyFollow(on);
    this.selOnlyFollow = on;
  }

  /** 字号档位（映射 FontSizeManager：写 AppStorage fontScale/fontLevel + 落盘；
   *  本页所有文字走 fs(…, this.fontScale)，改档整页即时缩放） */
  private applyFontLevel(level: number): void {
    this.fontLevel = level;
    FontSizeManager.getInstance().setLevel(level);
  }

  /** 第 1 页「同意并继续」：写 PRIVACY_AGREED 版本号（= Index 闸门单点接管）→ flushNow 保证冷启动可读 → 进第 2 页 */
  private async onAgreeAndContinue(): Promise<void> {
    this.privacyAgreed = true;
    try {
      const cache: CacheManager = CacheManager.getInstance();
      await cache.put(CACHE_KEY.PRIVACY_AGREED, PRIVACY_POLICY_VERSION);
      await cache.flushNow();
    } catch (e) {
      // 写盘失败仍放行（与 Index.onPrivacyAgree 同语义：不阻塞主流程）
    }
    this.goTo(1);
  }

  /** 第 1 页「不同意」：沿用 Index.onPrivacyReject 合规语义（不同意即退出应用） */
  private onPrivacyReject(): void {
    const ctx = this.context;
    if (ctx !== null) {
      ctx.terminateSelf().catch((): void => {
      });
    }
  }

  /** 打开完整隐私政策（Index.openPrivacyPolicy 同款 Want，弹窗「在线查看全文」用） */
  private openPrivacyPolicy(): void {
    try {
      const ctx = this.context;
      if (ctx === null) {
        return;
      }
      const want: Want = {
        uri: PRIVACY_POLICY_URL,
        action: 'ohos.want.action.viewData',
        type: 'text/plain'
      };
      ctx.startAbility(want).catch((): void => {
        this.getUIContext().getPromptAction().showToast({ message: '打开失败，请稍后重试' });
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '打开失败，请稍后重试' });
    }
  }

  /** 走完 / 跳过：先播离场（220ms）→ 写 ONBOARDING_DONE（flushNow）→ 按栈深决定去向 */
  private finishToMain(): void {
    if (this.leaving) {
      return; // 离场在途，连点短路
    }
    this.leaving = true;
    setTimeout((): void => {
      this.finishNavigate();
    }, 220);
  }

  private async finishNavigate(): Promise<void> {
    try {
      const cache: CacheManager = CacheManager.getInstance();
      await cache.put(CACHE_KEY.ONBOARDING_DONE, '1');
      await cache.flushNow();
    } catch (e) {
      // 写盘失败仍进主界面：Index 隐私闸门兜底，下次冷启动可能再进引导（可接受）
    }
    this.navigateToMain();
  }

  /** 冷启动根页（栈深 1）→ replaceUrl 进 Index（并点亮主界面一次性入场接力）；
   *  设置页重放（栈深 > 1）→ back 回设置页（不点入场接力） */
  private navigateToMain(): void {
    const router = this.getUIContext().getRouter();
    try {
      if (Number(router.getLength()) > 1) {
        router.back();
      } else {
        // 一次性标记：Index 挂载时消费并清零，播一次入场接力（浮层三件套 220ms EaseOut）
        AppStorage.setOrCreate<boolean>('onboardingJustDone', true);
        router.replaceUrl({ url: 'pages/Index' }).catch((): void => {
        });
      }
    } catch (e) {
      router.replaceUrl({ url: 'pages/Index' }).catch((): void => {
      });
    }
  }

  // ===== 完整隐私政策弹窗（C4 官方沉浸材质：系统 CustomDialog 槽位，模板同 JumpTiebaDialogCard）=====

  /**
   * 完整政策弹窗控制器：**必须成员属性初始化**（CustomDialogController 需在组件构造期绑定宿主）。
   * 2026-12-07 真机闪退修复：原「点击时惰性 new」写法在 open() 时因无宿主绑定崩溃。
   * @Link 传参用工程统一写法 $isDark / $fontScale（对齐 JumpTieba / ReplyNotice 三处已验弹窗）。
   * 宽度用模块级 onbDialogCardWidth()（densityPixels 换算，构造期无 UIContext）。
   */
  private privacyFullDialog: CustomDialogController = new CustomDialogController({
    builder: PrivacyFullDialog({
      isDark: $isDark,
      fontScale: $fontScale,
      maxScrollH: this.dialogScrollH,
      onOpenOnline: (): void => {
        this.openPrivacyPolicy();
      }
    }),
    autoCancel: true,
    alignment: DialogAlignment.Bottom,
    offset: { dx: 0, dy: -110 },
    maskColor: '#06000000',
    cornerRadius: 32,
    width: onbDialogCardWidth(),
    customStyle: false,
    systemMaterial: ImmMaterial.dialog(),
    openAnimation: { duration: 220, curve: Curve.EaseOut },
    closeAnimation: { duration: 200, curve: Curve.EaseInOut }
  });

  private openPrivacyFull(): void {
    this.privacyFullDialog.open();
  }

  // ===== 渲染 =====

  build() {
    // Navigation 壳：title 槽承载「跳过」官方材质（§1.5 B 档顶部槽位，首页三颗胶囊同款能力）
    Navigation() {
      // alignContent: Bottom —— 底栏浮层贴底（子级 .align 在此场景不生效，改由 Stack 统一对齐；
      // 光斑层与内容层均满高，不受对齐影响）
      Stack({ alignContent: Alignment.Bottom }) {
        // 装饰光斑层（页面 body 元素的 manualGlass 兜底玻璃需要「可模糊的内容」——
        // 两团品牌色径向光斑垫在底色上，主体卡与底部玻璃压在其上磨砂透光感成立）
        Column() {
          this.onbBlob(this.blobMainSize(),
            this.isWideLandscape() ? this.currentWidth - this.blobMainSize() - 40 : (this.currentWidth - 300) / 2,
            this.isWideLandscape() ? 70 : 110, this.isDark ? '#2E3173FF' : '#1F3173FF')
          this.onbBlob(this.blobSubSize(),
            this.isWideLandscape() ? 48 : -60,
            this.isWideLandscape() ? this.currentHeight - 340 : this.currentHeight - 430,
            this.isDark ? '#243173FF' : '#1A3173FF')
        }
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.None)

        // 内容层：滚动区铺满到底（含系统手势条）——内容从底栏玻璃下穿过，按钮材质实时模糊内容
        Stack() {
          if (this.prevStep >= 0) {
            Scroll() {
              Column() {
                this.stepContent(this.prevStep, false)
              }
                .width('100%')
                .padding({ top: this.titleH + 8, bottom: this.chromePad() })
            }
              .width('100%')
              .height('100%')
              .scrollBar(BarState.Off)
              .scrollable(ScrollDirection.Vertical)
              .edgeEffect(EdgeEffect.Spring)
              .align(Alignment.Top)
              .translate({ x: this.outShiftX() })
              .hitTestBehavior(HitTestMode.None)
              .zIndex(0)
          }
          Scroll(this.bodyScroller) {
            Column() {
              this.currentStepContent(true)
            }
              .width('100%')
              .padding({ top: this.titleH + 8, bottom: this.chromePad() })
          }
            .width('100%')
            .height('100%')
            .scrollBar(BarState.Off)
            .scrollable(ScrollDirection.Vertical)
            .edgeEffect(EdgeEffect.Spring)
            .align(Alignment.Top)
            .translate({ x: this.inShiftX() })
            .zIndex(1)
        }
          .width('100%')
          .height('100%')

        // 底栏浮层（不占布局，贴底）：圆点 + C3 壳操作行；安全区避让把手势条让给内容
        Column({ space: Spacing.lg }) {
          // 圆点指示器（无渐变垫底——用户拍板方案 A：去掉整条遮罩，内容干净穿过；
          // 按钮官方材质保留，其模糊只作用于按钮本体内）
          Row({ space: 6 }) {
            ForEach([0, 1, 2, 3], (i: number) => {
              Row()
                .width(this.stepIndex === i ? 18 : 6)
                .height(6)
                .borderRadius(3)
                .backgroundColor(this.stepIndex === i ? Theme.brand() : Theme.textTertiary(this.isDark))
                .animation({ duration: 220, curve: curves.springMotion(0.34, 1) })
            }, (i: number) => `onb_dot_${i}`)
          }
            .width('100%')
            .height(6)
            .justifyContent(FlexAlign.Center)

          // 全宽透明定位容器（Transparent：不拦内容竖滑，坑 16）+ C3 壳（壳宽收敛 cardW，坑 30/31）
          Row() {
            Tabs({ barPosition: BarPosition.End }) {
              TabContent() {
                Column()
                  .width('100%')
                  .height('100%')
              }
                .tabBar(this.bottomBarRow())
            }
              .barHeight(ONB_BAR_SHELL_H)
              .vertical(false)
              .scrollable(false)
              .barBackgroundColor(Color.Transparent)
              .barBackgroundBlurStyle(BlurStyle.NONE)
              .backgroundColor(Color.Transparent)
              .width(this.barW())
              .height(ONB_BAR_SHELL_H)
          }
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .hitTestBehavior(HitTestMode.Transparent)
        }
          .width('100%')
          .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Math.max(this.bottomSafe + 24, 32) })
          .align(Alignment.Bottom)
          .hitTestBehavior(HitTestMode.Transparent)
      }
        .width('100%')
        .height('100%')
        .backgroundColor(Theme.bg(this.isDark))
        .onAreaChange((_old: Area, nv: Area) => {
          // 窗口尺寸实时兜底（旋转 / 小窗拖拽）；Area.width/height 是 Length，取数值口径
          const nw: number = Number(nv.width);
          const nh: number = Number(nv.height);
          const wasWide: boolean = this.isWideLandscape();
          this.currentWidth = nw;
          this.currentHeight = nh;
          const nowTitleH: number = this.computeTitleH();
          if (nowTitleH !== this.titleH) {
            this.titleH = nowTitleH;
          }
          const nowDlgH: number = this.computeDialogScrollH();
          if (nowDlgH !== this.dialogScrollH) {
            this.dialogScrollH = nowDlgH;
          }
          // 旋转改变档位：滚动位置回顶（防停在半截滚动位）+ 底部安全区重算（横竖屏手势条位置不同）
          const nowWide: boolean = this.isWideLandscape();
          if (nowWide !== wasWide) {
            try {
              this.bodyScroller.scrollTo({ xOffset: 0, yOffset: 0, animation: false });
            } catch (e) {
              // 滚动器未就绪时忽略
            }
            this.initBottomSafe();
          }
        })
    }
      .title({ builder: (): void => {
        this.onbTitleBar()
      }, height: this.titleH }, { barStyle: BarStyle.STACK, backgroundColor: Color.Transparent })
      .mode(NavigationMode.Stack)
      .hideTitleBar(false)
      .hideBackButton(true)
      .width('100%')
      .height('100%')
      .backgroundColor(Color.Transparent)
      // 收尾离场：浮层三件套反向（scale 1→0.97 + opacity 1→0，220ms EaseOut），整页含标题带一起收走
      .scale({ x: this.leaving ? 0.97 : 1.0, y: this.leaving ? 0.97 : 1.0 })
      .opacity(this.leaving ? 0 : 1)
      .animation({ duration: 220, curve: Curve.EaseOut })
  }

  /** 品牌色径向光斑（装饰层；仅玻璃背后垫「可模糊的内容」，透明度压低不抢内容） */
  @Builder
  onbBlob(size: number, x: number, y: number, alphaColor: string) {
    Row()
      .width(size)
      .height(size)
      .borderRadius(size / 2)
      .radialGradient({
        center: [size / 2, size / 2],
        radius: size / 2,
        colors: [[alphaColor, 0], ['#003173FF', 1]]
      })
      .position({ x: x, y: y })
  }

  /** 步骤标题（Builder 体内读态，切步即时刷新） */
  private stepTitle(): string {
    if (this.stepIndex === 0) {
      return '欢迎使用 TiebaPura';
    } else if (this.stepIndex === 1) {
      return '认识 TiebaPura';
    } else if (this.stepIndex === 2) {
      return '个性化设置';
    } else {
      return '内容与阅读';
    }
  }

  private stepSubtitle(): string {
    if (this.stepIndex === 0) {
      return '开始前，请先阅读隐私政策';
    } else if (this.stepIndex === 1) {
      return '特点、收藏整理与多设备同步';
    } else {
      return '先定个默认，随时可改';
    }
  }

  /** Navigation title 槽：左侧步骤标题+副题，右上角「跳过」玻璃胶囊（第 2~4 页；第 1 页无跳过）。
   *  外层居中容器 + 内层与主体卡同宽（cardW）→ 标题左缘 / 跳过右缘与卡片左右缘对齐；
   *  手机竖屏 cardW = 屏宽 − 32，与改动前左右 16vp 内距逐像素等价 */
  @Builder
  onbTitleBar() {
    Row() {
      Row({ space: Spacing.md }) {
        Column({ space: 2 }) {
          Text(this.stepTitle())
            .fontSize(fs(20, this.fontScale))
            .fontWeight(FontWeight.Bold)
            .fontColor(Theme.textPrimary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.stepSubtitle())
            .fontSize(fs(13, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

        if (this.stepIndex >= 1) {
          OnbCapsuleBtn({
            label: '跳过',
            primary: false,
            dark: this.isDark,
            fontScale: this.fontScale,
            minW: 64,
            onAction: (): void => {
              this.finishToMain();
            }
          })
        }
      }
        .width(this.cardW())
        .height(this.titleH)
        .padding({ top: 44 })
    }
      .width('100%')
      .height(this.titleH)
      .justifyContent(FlexAlign.Center)
  }

  // ===== 步骤分发 =====

  /**
   * 当前层步骤分发：**必须在 Builder 体内读 this.stepIndex**——@Builder 按值参数不触发 UI 刷新
   * （曾因此五步全卡在隐私页）；体内状态读取在节点构建期注册依赖，切步即时刷新。
   */
  @Builder
  currentStepContent(anim: boolean) {
    if (this.stepIndex === 0) {
      this.privacyBody(anim)
    } else if (this.stepIndex === 1) {
      this.introBody(anim)
    } else if (this.stepIndex === 2) {
      this.settingsBody(anim)
    } else {
      this.readingBody(anim)
    }
  }

  /** 退场层步骤分发：按值传参即可——退场层只在过场 420ms 内存活、挂载后无需响应状态变化 */
  @Builder
  stepContent(step: number, anim: boolean) {
    if (step === 0) {
      this.privacyBody(anim)
    } else if (step === 1) {
      this.introBody(anim)
    } else if (step === 2) {
      this.settingsBody(anim)
    } else {
      this.readingBody(anim)
    }
  }

  // ===== 第 1 页 · 隐私政策 =====

  @Builder
  privacyBody(anim: boolean) {
    OnbCard({
      dark: this.isDark,
      cardWidth: this.cardW(),
      fx: this.appearFx(110, anim)
    }) {
      if (this.isWideLandscape()) {
        // 横屏双栏：左 = intro + 脚注说明（窄栏控行宽），右 = 隐私要点白卡（5 条 + 链接整行）
        Row({ space: 20 }) {
          Column() {
            this.privacyIntro(anim)
            this.privacyFootnotes(anim)
          }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

          Column() {
            this.privacyPoints(anim)
          }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
        }
          .width('100%')
          .alignItems(VerticalAlign.Top)
      } else {
        this.privacyIntro(anim)
        this.privacyPoints(anim)
        this.privacyFootnotes(anim)
      }
    }
  }

  /** 隐私页 intro 段（开发者声明） */
  @Builder
  privacyIntro(anim: boolean) {
    Text() {
      Span('本应用是第三方非官方百度贴吧客户端，由个人开发者 ')
      Span('a307608689-afk')
        .fontColor(Theme.textTertiary(this.isDark))
      Span(' 独立开发，与百度公司无任何关联。')
    }
      .fontSize(fs(14, this.fontScale))
      .fontColor(Theme.textSecondary(this.isDark))
      .lineHeight(fs(22, this.fontScale))
      .width('100%')
      .textAlign(TextAlign.Start)
      .transition(this.appearFx(55, anim))
  }

  /** 隐私页要点白卡（与 2/3/4 页区块同语言：bgCard + 圆角 16 + 0.5 描边提层次） */
  @Builder
  privacyPoints(anim: boolean) {
    Column({ space: 14 }) {
      Text('为向您提供服务，我们会：')
        .fontSize(fs(14, this.fontScale))
        .fontColor(Theme.textSecondary(this.isDark))
        .lineHeight(fs(22, this.fontScale))
        .width('100%')
        .textAlign(TextAlign.Start)

      this.bulletRow('仅在您的设备本地保存登录态、收藏、浏览历史等数据，不上传至我们控制的服务器；', 170, anim)
      this.bulletRow('为实现贴吧内容的浏览与检索，必要的请求参数会发送至百度贴吧官方接口；', 200, anim)
      this.bulletRow('不申请通讯录、位置、相册、麦克风等与功能无关的任何权限；', 230, anim)
      this.bulletRow('不含任何第三方广告、统计或推送 SDK；', 260, anim)
      this.bulletRow('不进行用户画像与个性化推荐。', 290, anim)

      Divider()
        .color(Theme.divider(this.isDark))
        .strokeWidth(0.5)
        .margin({ top: 2, bottom: 2 })

      // 链接整行入口（左文字 + 右箭头，整行可点；左对齐）
      Row({ space: Spacing.sm }) {
        Text('查看完整《隐私政策》')
          .fontSize(fs(14, this.fontScale))
          .fontColor(Theme.brand())
          .layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontColor([Theme.textTertiary(this.isDark)])
          .fontSize(fs(16, this.fontScale))
      }
        .width('100%')
        .padding({ top: 2, bottom: 2 })
        .onClick(() => {
          this.openPrivacyFull();
        })
    }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding(20)
      .backgroundColor(Theme.bgCard(this.isDark))
      .borderRadius(16)
      .border({ width: 0.5, color: Theme.divider(this.isDark) })
      .margin({ top: Spacing.md })
      .transition(this.appearFx(120, anim))
  }

  /** 隐私页脚注（同意语义说明 + 生效日期/版本） */
  @Builder
  privacyFootnotes(anim: boolean) {
    Text('点击「同意并继续」表示您已阅读并同意上述政策；若不同意，您将无法使用本应用。')
      .fontSize(fs(12, this.fontScale))
      .fontColor(Theme.textTertiary(this.isDark))
      .lineHeight(fs(20, this.fontScale))
      .width('100%')
      .textAlign(TextAlign.Start)
      .margin({ top: 14 })
      .transition(this.appearFx(170, anim))

    Text(`生效日期 / 最后更新：2026 年 9 月 11 日 · 政策版本 v${PRIVACY_POLICY_VERSION}`)
      .fontSize(fs(11, this.fontScale))
      .fontColor(Theme.textTertiary(this.isDark))
      .lineHeight(fs(18, this.fontScale))
      .width('100%')
      .textAlign(TextAlign.Start)
      .margin({ top: 6 })
      .transition(this.appearFx(210, anim))
  }

  /** 要点条目（品牌小圆点 + 独立段落：条距 14、行高 22，列表松散工整） */
  @Builder
  bulletRow(text: string, delay: number, anim: boolean) {
    Row({ space: Spacing.sm }) {
      Row()
        .width(6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(Theme.brand())
        .opacity(0.55)
        .margin({ top: 8 })
      Text(text)
        .fontSize(fs(14, this.fontScale))
        .fontColor(Theme.textSecondary(this.isDark))
        .lineHeight(fs(22, this.fontScale))
        .layoutWeight(1)
    }
      .width('100%')
      .alignItems(VerticalAlign.Top)
      .transition(this.appearFx(delay, anim))
  }

  // ===== 第 2 页 · 产品介绍（软件特点 + 收藏整理与云同步 合并页；内容超屏可滚动，全流程无留白页）=====

  @Builder
  introBody(anim: boolean) {
    OnbCard({
      dark: this.isDark,
      cardWidth: this.cardW(),
      fx: this.appearFx(110, anim)
    }) {
      if (this.isWideLandscape()) {
        // 横屏 2 列网格（2 + 2 + 1）：单卡宽度收敛 ~490，整块一屏放下
        Column({ space: Spacing.md }) {
          Row({ space: Spacing.md }) {
            Column() {
              this.featureRow($r('sys.symbol.sun_max_fill'), '沉浸光感界面', '官方级磨砂玻璃质感', 0, 100, anim)
            }
              .layoutWeight(1)
            Column() {
              this.featureRow($r('sys.symbol.paperplane'), '看帖更快', '预取与图片加速', 1, 140, anim)
            }
              .layoutWeight(1)
          }
            .width('100%')
            .alignItems(VerticalAlign.Top)

          Row({ space: Spacing.md }) {
            Column() {
              this.featureRow($r('sys.symbol.grid'), '全形态适配', '手机、平板、折叠屏', 2, 180, anim)
            }
              .layoutWeight(1)
            Column() {
              this.featureRow($r('sys.symbol.folder_fill'), '收藏分类', '像文件夹一样整理收藏', 4, 420, anim)
            }
              .layoutWeight(1)
          }
            .width('100%')
            .alignItems(VerticalAlign.Top)

          Row({ space: Spacing.md }) {
            Column() {
              this.featureRow($r('sys.symbol.arrow_clockwise'), '云同步', '多设备备份与同步', 3, 500, anim,
                '设置 → 数据同步中开启')
            }
              .layoutWeight(1)
          }
            .width('100%')
        }
          .width('100%')
      } else {
        Column({ space: Spacing.md }) {
          // 段一 · 软件特点
          this.featureRow($r('sys.symbol.sun_max_fill'), '沉浸光感界面', '官方级磨砂玻璃质感', 0, 100, anim)
          this.featureRow($r('sys.symbol.paperplane'), '看帖更快', '预取与图片加速', 1, 140, anim)
          this.featureRow($r('sys.symbol.grid'), '全形态适配', '手机、平板、折叠屏', 2, 180, anim)

          // 段二 · 收藏与云同步（方案甲：全部同构成标准特点卡——分类行演示缩进右侧示意）
          this.featureRow($r('sys.symbol.folder_fill'), '收藏分类', '像文件夹一样整理收藏', 4, 420, anim)

          // 云同步介绍（纯介绍，不做选择）：与上面三张特点卡完全同构；指路压成副题下一行三级灰
          this.featureRow($r('sys.symbol.arrow_clockwise'), '云同步', '多设备备份与同步', 3, 500, anim,
            '设置 → 数据同步中开启')
        }
          .width('100%')
      }
    }
  }

  /** 特点卡：左图标 + 标题/副题 + 右侧「小屏幕」示意
   *  （kind 0 玻璃胶囊 / 1 秒开宫格 / 2 三形态 / 3 多设备同步；hint 非空时在副题下补一行三级灰指路） */
  @Builder
  featureRow(icon: Resource, title: string, desc: string, kind: number, delay: number, anim: boolean,
    hint: string = '') {
    Row({ space: Spacing.md }) {
      Column() {
        SymbolGlyph(icon)
          .fontColor([Theme.brand()])
          .fontSize(fs(22, this.fontScale))
      }
        .width(44)
        .height(44)
        .borderRadius(14)
        .backgroundColor(this.isDark ? '#1A2B4A' : '#EAF1FE')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)

      Column({ space: 3 }) {
        Text(title)
          .fontSize(fs(16, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
        Text(desc)
          .fontSize(fs(13, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
        if (hint.length > 0) {
          Text(hint)
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

      if (kind === 0) {
        this.illusGlass()
      } else if (kind === 1) {
        this.illusFast()
      } else if (kind === 2) {
        this.illusForms()
      } else if (kind === 3) {
        this.illusSync()
      } else {
        this.illusCollect()
      }
    }
      .width('100%')
      .padding({ left: 14, right: 14, top: 14, bottom: 14 })
      .backgroundColor(Theme.bgElevated(this.isDark))
      .borderRadius(16)
      .border({ width: 0.5, color: Theme.divider(this.isDark) })
      .transition(this.appearFx(delay, anim))
  }

  /** 示意 0：两颗玻璃胶囊（选中 + 普通）+ 一条内容条 —— 演示分段胶囊的玻璃质感 */
  @Builder
  illusGlass() {
    Column({ space: 8 }) {
      Row({ space: 6 }) {
        Row()
          .width(38)
          .height(18)
          .borderRadius(9)
          .backgroundColor(this.isDark ? '#333173FF' : '#1A3173FF')
          .border({ width: 0.5, color: Theme.manualGlassBorder() })
        Row()
          .width(38)
          .height(18)
          .borderRadius(9)
          .backgroundColor(Theme.manualGlass(this.isDark))
          .border({ width: 0.5, color: Theme.manualGlassBorder() })
      }
      Row()
        .width(72)
        .height(4)
        .borderRadius(2)
        .backgroundColor(Theme.divider(this.isDark))
    }
      .width(96)
      .height(60)
      .borderRadius(12)
      .backgroundColor(Theme.bg(this.isDark))
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
  }

  /** 示意 1：三格宫格全部点亮 + 满进度线 —— 演示图片已加载完、秒开 */
  @Builder
  illusFast() {
    Column({ space: 6 }) {
      Row({ space: 4 }) {
        Row().width(24).height(24).borderRadius(6).backgroundColor(this.isDark ? '#1A2B4A' : '#EAF1FE')
        Row().width(24).height(24).borderRadius(6).backgroundColor(this.isDark ? '#1A2B4A' : '#EAF1FE')
        Row().width(24).height(24).borderRadius(6).backgroundColor(this.isDark ? '#1A2B4A' : '#EAF1FE')
      }
      Row() {
        Row()
          .width('100%')
          .height(4)
          .borderRadius(2)
          .backgroundColor(Theme.brand())
      }
        .width(72)
        .height(4)
        .borderRadius(2)
        .backgroundColor(Theme.divider(this.isDark))
    }
      .width(96)
      .height(60)
      .borderRadius(12)
      .backgroundColor(Theme.bg(this.isDark))
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
  }

  /** 示意 2：手机 / 平板 / 折叠三形态轮廓 —— 演示各形态都适配 */
  @Builder
  illusForms() {
    Row({ space: 6 }) {
      Column() {
        Row().width(8).height(3).borderRadius(1.5).backgroundColor(Theme.textTertiary(this.isDark))
      }
        .width(16)
        .height(30)
        .borderRadius(4)
        .border({ width: 1.5, color: Theme.textTertiary(this.isDark) })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)

      Column() {
        Row().width(16).height(3).borderRadius(1.5).backgroundColor(Theme.textTertiary(this.isDark))
      }
        .width(28)
        .height(22)
        .borderRadius(4)
        .border({ width: 1.5, color: Theme.textTertiary(this.isDark) })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)

      Column() {
        Row().width(18).height(3).borderRadius(1.5).backgroundColor(Theme.textTertiary(this.isDark))
      }
        .width(30)
        .height(26)
        .borderRadius(4)
        .border({ width: 1.5, color: Theme.textTertiary(this.isDark) })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
    }
      .width(96)
      .height(60)
      .borderRadius(12)
      .backgroundColor(Theme.bg(this.isDark))
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Bottom)
      .padding({ bottom: 8 })
  }

  /** 示意 3：两台设备 + 中间同步箭头 —— 演示多设备备份与同步 */
  @Builder
  illusSync() {
    Row({ space: 8 }) {
      Column() {
        Row().width(8).height(3).borderRadius(1.5).backgroundColor(Theme.textTertiary(this.isDark))
      }
        .width(16)
        .height(28)
        .borderRadius(4)
        .border({ width: 1.5, color: Theme.textTertiary(this.isDark) })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)

      SymbolGlyph($r('sys.symbol.arrow_clockwise'))
        .fontColor([Theme.brand()])
        .fontSize(fs(16, this.fontScale))

      Column() {
        Row().width(8).height(3).borderRadius(1.5).backgroundColor(Theme.textTertiary(this.isDark))
      }
        .width(16)
        .height(28)
        .borderRadius(4)
        .border({ width: 1.5, color: Theme.textTertiary(this.isDark) })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
    }
      .width(96)
      .height(60)
      .borderRadius(12)
      .backgroundColor(Theme.bg(this.isDark))
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
  }

  /** 示意 4：两条文件夹行 + 帖子条 + 呼吸「移入」小胶囊 —— 演示收藏分类整理 */
  @Builder
  illusCollect() {
    Column({ space: 5 }) {
      Row({ space: 5 }) {
        Row()
          .width(12)
          .height(10)
          .borderRadius(3)
          .backgroundColor(this.isDark ? '#1A2B4A' : '#EAF1FE')
        Row()
          .height(4)
          .width(34)
          .borderRadius(2)
          .backgroundColor(Theme.textTertiary(this.isDark))
      }
        .width('100%')

      Row({ space: 5 }) {
        Row()
          .width(12)
          .height(10)
          .borderRadius(3)
          .backgroundColor(this.isDark ? '#1A2B4A' : '#EAF1FE')
        Row()
          .height(4)
          .width(28)
          .borderRadius(2)
          .backgroundColor(Theme.textTertiary(this.isDark))
      }
        .width('100%')

      Row({ space: 4 }) {
        Row()
          .width(8)
          .height(8)
          .borderRadius(2)
          .backgroundColor(Theme.textTertiary(this.isDark))
          .opacity(0.5)
        Row()
          .height(4)
          .layoutWeight(1)
          .borderRadius(2)
          .backgroundColor(Theme.textTertiary(this.isDark))
        // 「移入」小胶囊：轻呼吸（1.0 → 1.05 无限往返，900ms EaseInOut）
        Row()
          .width(16)
          .height(8)
          .borderRadius(4)
          .backgroundColor(Theme.brand())
          .scale({ x: this.favBreath, y: this.favBreath })
          .animation({
            duration: 900, curve: Curve.EaseInOut, iterations: -1, playMode: PlayMode.Alternate
          })
      }
        .width('100%')
    }
      .width(96)
      .height(60)
      .padding(10)
      .borderRadius(12)
      .backgroundColor(Theme.bg(this.isDark))
      .justifyContent(FlexAlign.Center)
  }

  // ===== 第 3 页 · 个性化设置（映射写入，选完停留不自动前进）=====

  @Builder
  settingsBody(anim: boolean) {
    OnbCard({
      dark: this.isDark,
      cardWidth: this.cardW(),
      fx: this.appearFx(110, anim)
    }) {
      if (this.isWideThreeCol()) {
        // 横屏三栏（≥840）：三张设置卡并排，单卡约 315vp，整块一屏放下免滚
        Row({ space: Spacing.lg }) {
          Column() {
            this.darkModeCard(anim)
          }
            .layoutWeight(1)

          Column() {
            this.immersiveCard(anim)
          }
            .layoutWeight(1)

          Column() {
            this.forumSortCard(anim)
          }
            .layoutWeight(1)
        }
          .width('100%')
          .alignItems(VerticalAlign.Top)
      } else {
        this.darkModeCard(anim)
        this.immersiveCard(anim)
        this.forumSortCard(anim)
      }
    }
  }

  /** 深色模式卡（三档；选中即写入既有键，整页换肤演示） */
  @Builder
  darkModeCard(anim: boolean) {
    Column({ space: Spacing.xs }) {
      Row({ space: Spacing.sm }) {
        SymbolGlyph($r('sys.symbol.moon_fill'))
          .fontColor([Theme.brand()])
          .fontSize(fs(16, this.fontScale))
        Text('深色模式')
          .fontSize(fs(15, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
      }
        .width('100%')
        .padding({ top: Spacing.xs, bottom: 6 })

      this.optionRow('跟随系统', (): boolean => {
        return this.selDark === 0;
      }, (): void => {
        this.applyDarkChoice(0);
      }, 180, anim)
      this.optionRow('浅色', (): boolean => {
        return this.selDark === 1;
      }, (): void => {
        this.applyDarkChoice(1);
      }, 235, anim)
      this.optionRow('深色', (): boolean => {
        return this.selDark === 2;
      }, (): void => {
        this.applyDarkChoice(2);
      }, 290, anim)
    }
      .width('100%')
      .padding(Spacing.md)
      .backgroundColor(Theme.bgElevated(this.isDark))
      .borderRadius(Radius.md)
      .margin({ top: Spacing.md })
      .transition(this.appearFx(120, anim))
  }

  /** 沉浸阅读卡（布尔开关映射；有无 chrome 迷你对比示意） */
  @Builder
  immersiveCard(anim: boolean) {
    Column({ space: Spacing.xs }) {
      Row({ space: Spacing.sm }) {
        SymbolGlyph($r('sys.symbol.book_pages'))
          .fontColor([Theme.brand()])
          .fontSize(fs(16, this.fontScale))
        Text('沉浸阅读')
          .fontSize(fs(15, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
      }
        .width('100%')
        .padding({ top: Spacing.xs, bottom: 6 })

      Text('看帖时自动隐藏顶栏与底栏，专注内容')
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
        .width('100%')
        .textAlign(TextAlign.Start)

      // 迷你对比示意：左=开启后（纯内容）右=关闭（有顶栏/底栏）
      Row({ space: Spacing.md }) {
        Column({ space: 6 }) {
          Row() {
            this.childContentBars(false)
          }
            .height(46)
            .width('100%')
            .borderRadius(10)
            .backgroundColor(Theme.bg(this.isDark))
            .padding({ left: 10, right: 10 })
          Text('开启后')
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
        }
          .layoutWeight(1)

        Column({ space: 6 }) {
          Row() {
            this.childContentBars(true)
          }
            .height(46)
            .width('100%')
            .borderRadius(10)
            .backgroundColor(Theme.bg(this.isDark))
            .padding({ left: 10, right: 10 })
          Text('关闭时')
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
        }
          .layoutWeight(1)
      }
        .width('100%')
        .margin({ top: 4 })
        .transition(this.appearFx(180, anim))

      this.optionRow('开启', (): boolean => {
        return this.selImmersive;
      }, (): void => {
        this.applyImmersiveChoice(true);
      }, 235, anim)
      this.optionRow('关闭', (): boolean => {
        return !this.selImmersive;
      }, (): void => {
        this.applyImmersiveChoice(false);
      }, 290, anim)
    }
      .width('100%')
      .padding(Spacing.md)
      .backgroundColor(Theme.bgElevated(this.isDark))
      .borderRadius(Radius.md)
      .margin({ top: Spacing.md })
      .transition(this.appearFx(170, anim))
  }

  /** 吧主页默认进入卡 */
  @Builder
  forumSortCard(anim: boolean) {
    Column({ space: Spacing.xs }) {
      Row({ space: Spacing.sm }) {
        SymbolGlyph($r('sys.symbol.line_3_horizontal'))
          .fontColor([Theme.brand()])
          .fontSize(fs(16, this.fontScale))
        Text('吧主页默认进入')
          .fontSize(fs(15, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
      }
        .width('100%')
        .padding({ top: Spacing.xs, bottom: 6 })

      this.optionRow('热门', (): boolean => {
        return this.selForumSort === 0;
      }, (): void => {
        this.applyForumSortChoice(0);
      }, 235, anim)
      this.optionRow('最新', (): boolean => {
        return this.selForumSort === 1;
      }, (): void => {
        this.applyForumSortChoice(1);
      }, 290, anim)
    }
      .width('100%')
      .padding(Spacing.md)
      .backgroundColor(Theme.bgElevated(this.isDark))
      .borderRadius(Radius.md)
      .margin({ top: Spacing.md })
      .transition(this.appearFx(220, anim))
  }

  /** 迷你示意条（沉浸阅读对比）：showChrome = 右盒（带顶栏 / 底栏细条） */
  @Builder
  childContentBars(showChrome: boolean) {
    Column({ space: 5 }) {
      if (showChrome) {
        Row().height(3).width('100%').borderRadius(1.5).backgroundColor(Theme.divider(this.isDark))
      }
      Row().height(3).width('92%').borderRadius(1.5).backgroundColor(Theme.divider(this.isDark))
      Row().height(3).width('72%').borderRadius(1.5).backgroundColor(Theme.divider(this.isDark))
      Row().height(3).width('84%').borderRadius(1.5).backgroundColor(Theme.divider(this.isDark))
      if (showChrome) {
        Row().height(3).width('100%').borderRadius(1.5).backgroundColor(Theme.divider(this.isDark))
      }
    }
      .width('100%')
  }

  /**
   * 选项行（规范 §4.10 档位弹窗选中语言：品牌 10% 底 + 行尾勾 + 字重提升，不用彩色胶囊底表达选中）。
   * isSelected 用闭包读 this 状态（@Builder 按值参数不响应状态变化，闭包内状态读取在节点构建期
   * 注册依赖，选中态切换即时刷新）。
   */
  @Builder
  optionRow(label: string, isSelected: () => boolean, onPick: () => void, delay: number, anim: boolean) {
    Row({ space: Spacing.sm }) {
      Text(label)
        .fontSize(fs(14, this.fontScale))
        .fontWeight(isSelected() ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(Theme.textPrimary(this.isDark))
        .layoutWeight(1)
      if (isSelected()) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontColor([Theme.brand()])
          .fontSize(fs(16, this.fontScale))
      }
    }
      .width('100%')
      .height(40)
      .padding({ left: 12, right: 12 })
      .borderRadius(10)
      .backgroundColor(isSelected() ? (this.isDark ? '#333173FF' : '#1A3173FF') : Color.Transparent)
      .transition(this.appearFx(delay, anim))
      .onClick(() => {
        onPick();
      })
  }

  // ===== 第 4 页 · 内容与阅读（仅推荐关注的吧 + 字体大小；全部映射既有键）=====

  @Builder
  readingBody(anim: boolean) {
    OnbCard({
      dark: this.isDark,
      cardWidth: this.cardW(),
      fx: this.appearFx(110, anim)
    }) {
      if (this.isWideThreeCol()) {
        // 横屏 ≥840：两张卡左右并排，单卡约 490vp，整块一屏放下
        Row({ space: Spacing.lg }) {
          Column() {
            this.onlyFollowCard(anim)
          }
            .layoutWeight(1)

          Column() {
            this.fontSizeCard(anim)
          }
            .layoutWeight(1)
        }
          .width('100%')
          .alignItems(VerticalAlign.Top)
      } else {
        Column({ space: Spacing.md }) {
          this.onlyFollowCard(anim)
          this.fontSizeCard(anim)
        }
          .width('100%')
      }
    }
  }

  /** 仅推荐关注的吧卡（三层分组：标题行 / 说明 + 示意 / 控件组，层距 12、组内 4） */
  @Builder
  onlyFollowCard(anim: boolean) {
    Column({ space: 12 }) {
      Row({ space: Spacing.sm }) {
        SymbolGlyph($r('sys.symbol.hand'))
          .fontColor([Theme.brand()])
          .fontSize(fs(16, this.fontScale))
        Text('仅推荐关注的吧')
          .fontSize(fs(15, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
      }
        .width('100%')

      Text('首页推荐流只显示你关注的吧（需登录）')
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
        .width('100%')
        .textAlign(TextAlign.Start)

      // 迷你示意：两个「小屏幕」容器（左=全站推荐多色点，右=只看关注仅一颗点亮）
      Row({ space: Spacing.md }) {
        Column({ space: 8 }) {
          Row({ space: 6 }) {
            Row().width(10).height(10).borderRadius(5).backgroundColor(Theme.brand())
            Row().width(10).height(10).borderRadius(5).backgroundColor(Theme.textTertiary(this.isDark))
            Row().width(10).height(10).borderRadius(5).backgroundColor(Theme.divider(this.isDark))
          }
          Text('全站推荐')
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
        }
          .layoutWeight(1)
          .height(56)
          .borderRadius(10)
          .backgroundColor(Theme.bg(this.isDark))
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)

        Column({ space: 8 }) {
          Row({ space: 6 }) {
            Row().width(10).height(10).borderRadius(5).backgroundColor(Theme.brand())
            Row().width(10).height(10).borderRadius(5).backgroundColor(Theme.divider(this.isDark))
            Row().width(10).height(10).borderRadius(5).backgroundColor(Theme.divider(this.isDark))
          }
          Text('只看关注')
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
        }
          .layoutWeight(1)
          .height(56)
          .borderRadius(10)
          .backgroundColor(Theme.bg(this.isDark))
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
      }
        .width('100%')
        .transition(this.appearFx(180, anim))

      Column({ space: 4 }) {
        this.optionRow('开启', (): boolean => {
          return this.selOnlyFollow;
        }, (): void => {
          this.applyOnlyFollowChoice(true);
        }, 235, anim)
        this.optionRow('关闭', (): boolean => {
          return !this.selOnlyFollow;
        }, (): void => {
          this.applyOnlyFollowChoice(false);
        }, 290, anim)
      }
        .width('100%')
    }
      .width('100%')
      .padding(14)
      .backgroundColor(Theme.bgElevated(this.isDark))
      .borderRadius(16)
      .border({ width: 0.5, color: Theme.divider(this.isDark) })
      .transition(this.appearFx(120, anim))
  }

  /** 字体大小卡：胶囊轨道 6 档 + 档位标签胶囊 + 真预览区（改档整页与预览即时缩放） */
  @Builder
  fontSizeCard(anim: boolean) {
    Column({ space: 12 }) {
      Row({ space: Spacing.sm }) {
        SymbolGlyph($r('sys.symbol.textformat'))
          .fontColor([Theme.brand()])
          .fontSize(fs(16, this.fontScale))
        Text('字体大小')
          .fontSize(fs(15, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
        Blank()
        // 档位标签胶囊（品牌 10% 底 + 品牌字，与轨道呼应）
        Text(FontSizeManager.labelOf(this.fontLevel))
          .fontSize(fs(12, this.fontScale))
          .fontColor(Theme.brand())
          .padding({ left: 10, right: 10, top: 3, bottom: 3 })
          .backgroundColor(this.isDark ? '#333173FF' : '#1A3173FF')
          .borderRadius(999)
      }
        .width('100%')

      Column({ space: 8 }) {
        // 胶囊轨道：底线 + 6 刻度（选中点品牌色放大，弹性(0.34,1) 220 档——形变类）
        Stack() {
          Row()
            .width('100%')
            .height(2)
            .borderRadius(1)
            .backgroundColor(Theme.divider(this.isDark))
          Row() {
            ForEach([0, 1, 2, 3, 4, 5], (lv: number) => {
              Column() {
                Row()
                  .width(this.fontLevel === lv ? 16 : 8)
                  .height(this.fontLevel === lv ? 16 : 8)
                  .borderRadius(this.fontLevel === lv ? 8 : 4)
                  .backgroundColor(this.fontLevel === lv ? Theme.brand() : Theme.textTertiary(this.isDark))
                  .animation({ duration: 220, curve: curves.springMotion(0.34, 1) })
              }
                .layoutWeight(1)
                .height(32)
                .justifyContent(FlexAlign.Center)
                .onClick(() => {
                  this.applyFontLevel(lv);
                })
            }, (lv: number) => `onb_font_${lv}`)
          }
            .width('100%')
        }
          .width('100%')
          .height(32)

        Row() {
          Text('极小')
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
          Blank()
          Text('极大')
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
        }
          .width('100%')
      }
        .width('100%')

      // 真预览区：两行示例文字按当前字号渲染，改档时明显变大变小
      Column({ space: 6 }) {
        Text('帖子正文预览')
          .fontSize(fs(14, this.fontScale))
          .fontColor(Theme.textPrimary(this.isDark))
          .width('100%')
          .textAlign(TextAlign.Start)
        Text('吧名 · 楼主 · 3 分钟前')
          .fontSize(fs(12, this.fontScale))
          .fontColor(Theme.textTertiary(this.isDark))
          .width('100%')
          .textAlign(TextAlign.Start)
      }
        .width('100%')
        .padding(12)
        .borderRadius(10)
        .backgroundColor(Theme.bg(this.isDark))
    }
      .width('100%')
      .padding(14)
      .backgroundColor(Theme.bgElevated(this.isDark))
      .borderRadius(16)
      .border({ width: 0.5, color: Theme.divider(this.isDark) })
      .transition(this.appearFx(170, anim))
  }

  // ===== 底部操作行（C3 空壳 Tabs tabBar 槽位，官方沉浸光感）=====

  /** 底部操作行：步骤驱动的按钮行（体内读 this.stepIndex，切步即时刷新） */
  @Builder
  bottomBarRow() {
    Row({ space: Spacing.md }) {
      if (this.stepIndex === 0) {
        // 第 1 页：等宽双胶囊（Index PrivacyCard 同款排法）；不同意 = 合规退出；
        // 老用户重放主按钮显示「已同意，继续」
        OnbCapsuleBtn({
          label: '不同意',
          secondary: true,
          dark: this.isDark,
          fontScale: this.fontScale,
          fill: true,
          onAction: (): void => {
            this.onPrivacyReject();
          }
        })
          .layoutWeight(1)
        OnbCapsuleBtn({
          label: this.privacyAgreed ? '已同意，继续' : '同意并继续',
          primary: true,
          dark: this.isDark,
          fontScale: this.fontScale,
          fill: true,
          onAction: (): void => {
            this.onAgreeAndContinue();
          }
        })
          .layoutWeight(1)
      } else {
        if (this.stepIndex >= 1) {
          OnbCapsuleBtn({
            label: '上一步',
            primary: false,
            dark: this.isDark,
            fontScale: this.fontScale,
            onAction: (): void => {
              this.goTo(this.stepIndex - 1);
            }
          })
        }
        if (this.stepIndex === 3) {
          OnbCapsuleBtn({
            label: '开始使用',
            primary: true,
            dark: this.isDark,
            fontScale: this.fontScale,
            onAction: (): void => {
              this.finishToMain();
            }
          })
        } else {
          OnbCapsuleBtn({
            label: '下一步',
            primary: false,
            dark: this.isDark,
            fontScale: this.fontScale,
            onAction: (): void => {
              this.goTo(this.stepIndex + 1);
            }
          })
        }
      }
    }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
  }
}

/** 步骤内容容器（透明壳：标题已上提进标题带，区块直接铺在页面底色上——用户定稿样式） */
@Component
struct OnbCard {
  @Prop dark: boolean = false;
  @Prop cardWidth: number = 340;
  @BuilderParam content: () => void = OnbEmptyContent;
  /** 进场动效（调用点传入；退场层传 IDENTITY——自定义组件上 .transition 不可链挂，移入内部根节点） */
  fx: TransitionEffect = TransitionEffect.IDENTITY;

  build() {
    Column() {
      this.content()
    }
      .width(this.cardWidth)
      .alignItems(HorizontalAlign.Start)
      .transition(this.fx)
  }
}

/**
 * 玻璃胶囊操作钮：①backgroundBlurStyle 直挂 Button 会忽略 borderRadius（Search.ets 修复先例）
 * → 玻璃四件套在**内层包裹内容**的 Row 上（内层不用 width('100%')——自适应按钮语境下
 * 百分比会取到父容器最大宽，曾把按钮拉满整行）；②无官方材质无阴影（用户拍板），
 * 玻璃 = manualGlass + 0.5 白描边 + 真模糊；主按钮 = 品牌实底。按压 scale 0.93→1，无波纹。
 */
@Component
struct OnbCapsuleBtn {
  @Prop label: string = '';
  @Prop primary: boolean = false;
  /** 次级实底档（bgElevated 灰字，双胶囊排法的「不同意」用） */
  @Prop secondary: boolean = false;
  @Prop dark: boolean = false;
  @Prop fontScale: number = 1.0;
  /** 最小宽度（跳过等短标签传小值收窄） */
  @Prop minW: number = 108;
  /** 撑满外层按钮宽度（等宽双胶囊用；外层 Button 需有确定宽度，如 layoutWeight 场景） */
  @Prop fill: boolean = false;
  onAction: () => void = (): void => {
  };
  @State pressed: boolean = false;

  build() {
    Button() {
      Row() {
        Text(this.label)
          .fontSize(fs(15, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.primary
            ? Color.White
            : (this.secondary ? Theme.textSecondary(this.dark) : Theme.textPrimary(this.dark)))
      }
        .justifyContent(FlexAlign.Center)
        .height('100%')
        .padding({ left: 24, right: 24 })
        .constraintSize(this.fill ? { minWidth: '100%' } : { minWidth: 0 })
        .borderRadius(22)
        .backgroundColor(this.primary
          ? Theme.brand()
          : (this.secondary ? Theme.bgElevated(this.dark) : Theme.manualGlass(this.dark)))
        .border(!this.primary && !this.secondary
          ? { width: 0.5, color: Theme.manualGlassBorder() }
          : { width: 0, color: Color.Transparent })
        .backgroundBlurStyle(!this.primary && !this.secondary
          ? BlurStyle.Regular
          : BlurStyle.NONE, { scale: 0.85 })
        .backgroundEffect(ImmBlur.control())
        .systemMaterial(!this.primary && !this.secondary ? ImmMaterial.floatingBarFlat() : undefined)
    }
      .constraintSize({ minWidth: this.minW })
      .height(44)
      .borderRadius(22)
      .backgroundColor(Color.Transparent)
      .padding(0)
      .stateEffect(false)
      .scale({ x: this.pressed ? 0.93 : 1.0, y: this.pressed ? 0.93 : 1.0 })
      .animation({ duration: 100, curve: Curve.EaseOut })
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down) {
          this.pressed = true;
        } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
          this.pressed = false;
        }
      })
      .onClick(() => {
        this.onAction();
      })
  }
}

/**
 * 完整《隐私政策》弹窗（正文与 docs/PRIVACY.md 同源逐节收录；卡内不自绘玻璃——
 * 玻璃层全交 controller 的 systemMaterial(ImmMaterial.dialog())）。
 */
@CustomDialog
struct PrivacyFullDialog {
  controller?: CustomDialogController;
  @Link isDark: boolean;
  @Link fontScale: number;
  /** 正文滚动区最大高度（vp）：宿主构造期按横竖屏算好传入（默认 420 原口径） */
  @Prop maxScrollH: number = 420;
  onOpenOnline: () => void = (): void => {
  };

  @Builder
  secTitle(t: string) {
    Text(t)
      .fontSize(fs(15, this.fontScale))
      .fontWeight(FontWeight.Bold)
      .fontColor(Theme.textPrimary(this.isDark))
      .width('100%')
      .textAlign(TextAlign.Start)
      .margin({ top: 10 })
  }

  @Builder
  secBody(t: string) {
    Text(t)
      .fontSize(fs(13, this.fontScale))
      .fontColor(Theme.textSecondary(this.isDark))
      .lineHeight(fs(19, this.fontScale))
      .width('100%')
      .textAlign(TextAlign.Start)
  }

  build() {
    Column() {
      Text('隐私政策')
        .fontSize(fs(17, this.fontScale))
        .fontWeight(FontWeight.Medium)
        .fontColor(Theme.textPrimary(this.isDark))
        .width('100%')
        .textAlign(TextAlign.Center)

      Text('生效日期 / 最后更新：2026 年 9 月 11 日 · 适用版本：TiebaPura v1.0.0 及以上')
        .fontSize(fs(11, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
        .width('100%')
        .textAlign(TextAlign.Center)
        .margin({ top: 4 })

      Scroll() {
        Column({ space: 6 }) {
          this.secBody('TiebaPura（"本应用"）由个人开发者 a307608689-afk（"我们"）独立开发与维护，是第三方非官方百度贴吧客户端。本应用与百度公司及其关联企业无任何关系，未获得百度任何形式的背书；"百度""百度贴吧"及相关标识、数据、接口与服务的全部权利均归百度所有。')
          this.secBody('我们不会以「您使用本应用即视为同意」的方式取得您的授权：只有您主动点击「同意并继续」后，我们才开始处理相关信息；若点击「不同意」，应用将直接退出，不收集或处理您的任何信息。')

          this.secTitle('一、我们收集哪些信息')
          this.secBody('您主动提供：登录态 Cookie（BDUSS / STOKEN，网页登录流程由百度接口返回）；账号公开信息（用户名、头像 URL、UID、吧内等级）；发布内容（发帖时经官方接口提交）；搜索关键词（仅作请求参数，不在本地保存）。')
          this.secBody('使用中自动产生：网络请求公共参数（User-Agent / Referer / 客户端版本号）；本地缓存（帖子列表、详情、图片、头像，LRU 策略自动清理）；阅读历史（仅存本机）。')
          this.secBody('设备权限：仅申请网络访问（INTERNET）、震动反馈（VIBRATE）、后台运行（KEEP_BACKGROUND_RUNNING，仅用于主动发起的签到任务）三项。不申请通讯录、位置、相册、相机、麦克风、短信、电话、存储等其它权限。保存图片到相册通过 SaveButton 安全控件实现，不申请永久写相册权限。通知权限仅在你主动点按「一键签到 / 后台签到」时申请，可随时在系统设置中关闭。')

          this.secTitle('二、我们如何使用您的信息')
          this.secBody('仅用于：展示贴吧内容、维持登录态、保存本地数据；执行你主动发起的操作（点赞、收藏、签到、发帖、搜索等）；异常请求的必要提示与拦截。不会用于声明未载明的目的，不做用户画像、自动化决策或个性化广告，不集成任何第三方广告 / 统计 / 崩溃上报 / 推送 SDK。')

          this.secTitle('三、信息的存储与保护')
          this.secBody('所有用户数据均存储在设备本地应用沙箱，不上传到任何由我们控制的服务器。登录 Cookie 加密保存；网络请求统一 HTTPS；签到长时任务仅在任务执行期间保持进程活跃，结束后即停止。')

          this.secTitle('四、信息的共享与披露')
          this.secBody('除声明所列情形外，不向第三方共享、转让或出售任何个人信息。使用应用功能时，必要信息会经百度贴吧官方接口与百度服务器交互，相关处理请参阅《百度隐私权保护声明》（baidu.com/duty/yinsiquan.html）与贴吧用户协议（tieba.baidu.com/tb/eula.html）。法律要求情形（法律法规 / 司法程序 / 紧急情况）除外。')

          this.secTitle('五、您的权利')
          this.secBody('访问与查看：应用内可查看账号、收藏、签到记录、浏览历史、屏蔽列表。删除与清除：浏览历史（我的 → 浏览历史 → 管理）、收藏（收藏页编辑模式）、退出登录（清除登录态）、卸载应用（清除全部本地数据）。撤回授权：系统设置 → 应用 → TiebaPura → 权限。投诉与反馈：通过第九条渠道，15 个工作日内答复。')

          this.secTitle('六、第三方服务')
          this.secBody('本应用涉及的第三方服务仅为百度贴吧官方公开接口，不嵌入任何其它第三方 SDK。')

          this.secTitle('七、未成年人保护')
          this.secBody('本应用为通用型工具客户端，不针对未成年人专门设计；未成年人应在监护人指导下使用。')

          this.secTitle('八、本声明的变更')
          this.secBody('非重大变更随应用版本更新发布；重大变更（收集范围扩大、用途变更、第三方共享规则变化）将同步递增政策版本号，并在下次启动时重新展示同意弹窗。历史版本可在 GitHub 仓库查看。')

          this.secTitle('九、联系我们')
          this.secBody('电子邮箱：a307608689@gmail.com；GitHub Issue（推荐）与仓库：github.com/a307608689-afk/TiebaPura。')

          this.secTitle('十、法律适用与争议解决')
          this.secBody('本声明的解释、效力及争议解决均适用中华人民共和国法律。')

          this.secTitle('附录 · 个人信息收集清单')
          this.secBody('登录态 Cookie：本地沙箱存储，请求贴吧接口时发送；账号公开信息：缓存展示，发送至百度；收藏条目 / 分类 / 备注：本地持久化，不发送；签到状态：本地持久化，签到请求时发送；屏蔽列表：本地持久化，不发送；字号 / 暗色 / 沉浸光感偏好：本地持久化，不发送；阅读历史：本地持久化，不发送；搜索关键词：不留存，请求时发送；发帖内容：不留存原文，提交至百度接口。')
        }
          .width('100%')
      }
        .width('100%')
        .constraintSize({ maxHeight: this.maxScrollH })
        .scrollBar(BarState.Off)
        .margin({ top: 12 })

      Row({ space: 12 }) {
        Button('在线查看全文')
          .fontSize(fs(15, this.fontScale))
          .fontColor(Theme.textPrimary(this.isDark))
          .backgroundColor(this.isDark ? '#B31B1E24' : '#B3FFFFFF')
          .systemMaterial(ImmMaterial.cardAction())
          .layoutWeight(1)
          .height(44)
          .borderRadius(22)
          .shadow({ radius: 10, color: this.isDark ? '#40000000' : '#26000000', offsetY: 3 })
          .onClick(() => {
            this.onOpenOnline();
          })

        Button('关闭')
          .fontSize(fs(15, this.fontScale))
          .fontColor(Color.White)
          .backgroundColor('#CC3173FF')
          .systemMaterial(ImmMaterial.accent(this.isDark))
          .layoutWeight(1)
          .height(44)
          .borderRadius(22)
          .shadow({ radius: 14, color: this.isDark ? '#663173FF' : '#4D3173FF', offsetY: 4 })
          .onClick(() => {
            this.controller?.close();
          })
      }
        .width('100%')
        .margin({ top: 18 })
    }
      .width('100%')
      .padding({ left: 20, right: 20, top: 22, bottom: 20 })
  }
}
