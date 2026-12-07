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

﻿import { common, ConfigurationConstant, Want } from '@kit.AbilityKit';
import { curves } from '@kit.ArkUI';
import { AuthManager } from '../service/AuthManager';
import { AccountSwitcher } from '../service/AccountSwitcher';
import { accountKey, cleanupLegacyAccountCaches } from '../service/AccountScope';
import { FontSizeManager } from '../service/FontSizeManager';
import { UsageHabitsManager } from '../service/UsageHabitsManager';
import { TiebaService } from '../service/TiebaService';
import { CacheManager } from '../cache/CacheManager';
import { CACHE_KEY, CACHE_TTL, PRIVACY_POLICY_URL, PRIVACY_POLICY_VERSION } from '../common/Constants';
import { FollowItem, UserInfo, UserStats } from '../model/DataModel';
import { Theme, fs, isDarkMode, initDarkMode, ImmBlur, ImmMaterial, MaterialManager, isLargeFoldDevice, isPuraXMaxDevice, Breakpoint } from '../common/Theme';
import { FrameRateBoost } from '../common/FrameRateBoost';
import { PerfTrace } from '../common/PerfTrace';
import {
  IMMERSIVE_EXTRA_HIDE_MS, IMMERSIVE_EXTRA_SHOW_MS,
  IMMERSIVE_EXTRA_SPRING_RESPONSE, IMMERSIVE_EXTRA_SPRING_DAMPING
} from '../common/ImmersiveReadSensor';
import { FavoriteTab } from './Favorite';
import { MessagesTab } from './MessagesTab';
import { MineTab } from './MineTab';
import { ForumsTab } from './ForumsTab';
import { HomeTab } from './HomeTab';
import { FeedImagePreviewHost, FeedImagePreviewController } from '../components/FeedImagePreviewHost';

enum TabIndex {
  Home = 0,
  Forums = 1,
  Favorite = 2,
  Messages = 3,
  Mine = 4,
}

// ===== 底栏几何微调参数（手机档收一档，宽屏维持原值不动）=====
// 调整口诀：BAR_H_PHONE 改 n，则 BAR_RADIUS_PHONE 同步改 n/2；
// ITEM_H_PHONE 改 m，则 ITEM_RADIUS_PHONE 同步改 m/2（Glow 高度自动跟随条目高）。
// 留白估算：上下留白 ≈ PAD_V_PHONE + (BAR_H_PHONE - ITEM_H_PHONE) / 2 + (ITEM_H_PHONE - 内容高) / 2
const BAR_H_PHONE = 66;          // 手机档底栏总高（原 74）
const BAR_RADIUS_PHONE = 33;     // 手机档胶囊圆角 = 栏高/2
const ITEM_H_PHONE = 54;         // 手机档单条目高（原 58）
const ITEM_RADIUS_PHONE = 27;    // 手机档条目圆角 = 条目高/2
const PAD_V_PHONE = 4;           // 手机档条目行上下内边距（原 6）
const BAR_H_WIDE = 74;           // 宽屏/平板**竖屏**档总高（维持现状，勿动）
const BAR_RADIUS_WIDE = 37;
const ITEM_H_WIDE = 58;
const ITEM_RADIUS_WIDE = 29;
const PAD_V_WIDE = 6;
// 宽屏/平板**横屏**档（2026-09-14 用户反馈：横屏底栏内部偏高、图标文字上下留空多 → 收一档；竖屏不动）。
// 同口诀：栏高改 n 则圆角改 n/2；条目高改 m 则条目圆角改 m/2。
const BAR_H_WIDE_LAND = 62;      // 横屏底栏总高（竖屏 74）
const BAR_RADIUS_WIDE_LAND = 31; // = 62/2
const ITEM_H_WIDE_LAND = 50;     // 横屏单条目高（竖屏 58）
const ITEM_RADIUS_WIDE_LAND = 25;// = 50/2
const PAD_V_WIDE_LAND = 4;       // 横屏条目行上下内边距（竖屏 6）
// 大折叠展开**竖屏**档（2026-09-15 用户反馈底栏内部偏高、图标文字上下留空偏多 → 收一档；
// 横屏维持横屏档不动、平板竖屏 74 不动）。取值 = 手机档 / 平板横屏档同款 66/54/4（上下留白 10）。
// 同口诀：栏高改 n 则圆角改 n/2；条目高改 m 则条目圆角改 m/2。
const BAR_H_LFOLD_PORTRAIT = 66;
const BAR_RADIUS_LFOLD_PORTRAIT = 33;  // = 66/2
const ITEM_H_LFOLD_PORTRAIT = 54;
const ITEM_RADIUS_LFOLD_PORTRAIT = 27; // = 54/2
const PAD_V_LFOLD_PORTRAIT = 4;

// ===== 「沉浸式阅读补全」宿主底栏错帧参数（DT-N 同源，2026-09-29）=====
// 官方悬浮玻璃由系统绘制（barFloatingStyle.systemMaterial），改参瞬时生效、插不进动画，
// 与槽内容（应用节点）不同步 → 玻璃侧的「撤 / 给」与内容侧错开：
// 藏起 = 内容先起步、玻璃晚撤 BAR_GLASS_LAG_MS；唤出 = 玻璃先给、内容延后 BAR_GLASS_LEAD_MS。
const BAR_GLASS_LAG_MS: number = 180;
const BAR_GLASS_LEAD_MS: number = 16;
/** 底栏内容隐藏位移（vp，向下收回）：= (栏高 + 底距 30) × 0.6，余下交给 opacity(0) */
const BAR_BOTTOM_MARGIN: number = 30;

@Entry
@Component
struct Index {
  @State selectedTab: number = TabIndex.Home;
  // Tab 滑入动画：prevTab 记录正在退场滑出的页面（-1 表示无）；inOffset/outOffset 为进场/退场页横向位移百分比
  @State prevTab: number = -1;
  @State inOffset: number = 0;
  @State outOffset: number = 0;
  private animLock: boolean = false;
  // 收藏页常驻：记录上次登录态 key（登录/登出/换号时变化），用于通知收藏页刷新账号数据
  private favLoginLastKey: string = '';
  // 关注吧快照（进吧页自管渲染）：供「我的」页关注吧统计与宿主回传使用
  @State follows: FollowItem[] = [];
  @StorageLink('darkTick') @Watch('onDarkTick') darkTick: number = 0;
  @State isDark: boolean = false;
  @State loggedIn: boolean = false;
  @State userName: string = '';
  @State userAvatar: string = '';
  @State userStats: UserStats = { postCount: -1, agreeCount: -1 };
  @State statsLoading: boolean = false;
  @State statsError: boolean = false;
  @State followUserCount: number = -1;
  @State followUserLoading: boolean = false;
  /** 当前用户头部昵称是否已用 profile 实时昵称校准（本会话仅校准一次，避免频繁请求） */
  userProfileVerified: boolean = false;
  @State isWideScreen: boolean = false;
  @State currentWidth: number = 360;
  /** 窗口高（vp）：与 currentWidth 配对做横竖屏判定（底栏三档几何）；onAreaChange 维护 */
  @State currentHeight: number = 800;
  @StorageLink('fontScale') fontScale: number = 1.0;
  @StorageLink('favEditing') @Watch('onFavEditingChanged') favEditing: boolean = false;
  @State materialSupported: boolean = true;
  // ===== 「沉浸式阅读补全」宿主底栏显隐（2026-09-29）=====
  // 驱动真源：HomeTab / FavoriteTab（仅当前 Tab）滚动判定后写 AppStorage 'mainBarImmersiveHidden'。
  // 两态分离（DT-N 错帧）：barContentHidden 驱动槽内容 translate/opacity 动画；
  // barSlotRemoved 驱动 barHeight→0 + barFloatingStyle→undefined + 内容摘除（favEditing 同款先例）。
  @StorageLink('mainBarImmersiveHidden') @Watch('onMainBarImmersiveChanged') mainBarImmersiveHidden: boolean = false;
  @State barContentHidden: boolean = false;
  @State barSlotRemoved: boolean = false;
  /** 玻璃撤除延时器（藏起路径）/ 内容滑回延时器（唤出路径）/ 看门狗句柄，-1 = 空闲 */
  private barGlassTimer: number = -1;
  private barShowTimer: number = -1;
  private barWatchTimer: number = -1;
  /**
   * 首启合规闸门阶段：0=正在读本地授权记录（不透明占位底，防闪主界面）1=待用户同意（隐私政策浮层）2=已通过（渲染主界面）
   * 未进入阶段 2 时主界面（Tabs / PagesStack / HomeTab）完全不参与构建，
   * 确保用户同意前不读取任何业务数据、不发起任何网络请求。
   */
  @State privacyPhase: number = 0;

  /**
   * 引导完成入场接力（一次性）：引导页写 AppStorage 'onboardingJustDone' → 本页 aboutToAppear
   * 消费并清零 → 根 Stack 挂载时播一次浮层三件套（scale 0.97→1 + opacity 0→1，220ms EaseOut），
   * 与引导页 220ms 离场衔接成「收走 → 展开」。平时冷启动不播，零回归。
   */
  @State introEnter: boolean = false;

  // 延迟初始化：aboutToAppear生命周期阶段UIContext就绪后赋值，避免类字段初始化期获取null
  private context?: common.UIAbilityContext;

  // 图片直开预览（2026-12-04）：宿主挂根 Stack 最后一位（整层盖过 Tabs 的 bar 层——
  // barOverlap 的系统级底部渐变背板在内容树内盖不住，唯一解法是抬高宿主层级）。
  // 首页经 AppStorage 'homePreviewCtl' 拿控制器调 openPreview；阻塞态经 'homePreviewBlocking'
  // 广播给 HomeTab（驱动顶栏行 + mainBarImmersiveHidden 底栏编排）。
  private feedPreviewCtl: FeedImagePreviewController = new FeedImagePreviewController();

  /**
   * 安全获取 UIAbilityContext：优先使用已缓存this.context；兜底现场获取
   */
  private getUIAbilityContext(): common.UIAbilityContext {
    if (this.context) {
      return this.context;
    }
    const liveCtx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (liveCtx) {
      this.context = liveCtx;
    }
    return liveCtx;
  }

  async aboutToAppear(): Promise<void> {
    // 引导完成入场接力：消费一次性标记（读后即清，防残留导致下次冷启动误播）
    if (AppStorage.get<boolean>('onboardingJustDone') === true) {
      AppStorage.setOrCreate<boolean>('onboardingJustDone', false);
      this.introEnter = true;
    }
    // 生命周期阶段UIContext已就绪，安全初始化context缓存
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 「沉浸式阅读补全」：初始化当前 Tab 真源与底栏显隐态（防残留 / 驱动页闸门失效）
    AppStorage.setOrCreate<number>('currentMainTab', TabIndex.Home);
    AppStorage.setOrCreate<boolean>('mainBarImmersiveHidden', false);
    // 图片直开预览（2026-12-04）：控制器注册给首页（HomeTab 点图时经 AppStorage 调 openPreview）
    AppStorage.setOrCreate<Object>('homePreviewCtl', this.feedPreviewCtl);
    // 闸门前置项：仅为「确定占位底配色 + 探测材质能力」的纯本地读取，不涉及个人信息、不发起网络请求。
    // 深色态必须先算：否则系统深色下占位底会先闪一帧浅色再切黑。
    MaterialManager.init();
    this.materialSupported = MaterialManager.isSupported();
    // 高刷拉档：常驻 displaySync 120 帧率请求，把窗口 vsync 抬到 120Hz 档，
    // 解决折叠屏展开/平板多列瀑布流被 RenderService 降档锁 60 的问题（沉浸光感零改动）
    FrameRateBoost.acquire('Index');
    // P0-2 归因打点：宿主壳把「当前页面 = Index、当前主 Tab」写入上下文，
    // 使 AGC 上报的 /ets/pages/Index 能按 Tab 拆开（默认首页，切 Tab 时更新）
    PerfTrace.setPage('Index', 'home');
    // 先初始化 UsageHabitsManager：恢复「跟随系统深色 / 手动深色」持久化值。
    // 必须在读 config.colorMode 之前完成，否则冷启动会按 v1.x 「永远跟随系统」语义兜底，
    // 旧用户启过深色模式再重启仍会被打回浅色。
    await UsageHabitsManager.getInstance().init(this.getUIAbilityContext());
    const followSys: boolean = UsageHabitsManager.getInstance().isFollowSystemDark();
    const sysDark: boolean = this.getUIAbilityContext().config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    // 跟随系统：取系统当前态；否则按用户手动设置（首次启动默认 false=浅色）
    const resolvedDark: boolean = followSys ? sysDark : UsageHabitsManager.getInstance().isDarkModeManual();
    this.isDark = resolvedDark;
    // 冷启动只同步应用内状态：此时必然与「用户最终选择态」一致，下发 setColorMode 是多余的重建
    initDarkMode(resolvedDark);
    // 合规闸门：用户同意当前版本隐私政策前，不初始化登录态、不读业务缓存、不发任何请求
    // （应用市场强制要求：征得同意前不得收集任何信息。未同意时直接 return，initApp 整体不执行）
    if (!await this.isPrivacyAgreed()) {
      this.privacyPhase = 1;
      return;
    }
    this.privacyPhase = 2;
    await this.initApp();
  }

  aboutToDisappear(): void {
    FrameRateBoost.release('Index');
    this.clearBarTimers();
  }

  // ===== 「沉浸式阅读补全」宿主底栏错帧编排（DT-N 同源，2026-09-29）=====

  /** 清理错帧延时器（离页 / favEditing / switchTab 复位路径共用） */
  private clearBarTimers(): void {
    if (this.barGlassTimer !== -1) {
      clearTimeout(this.barGlassTimer);
      this.barGlassTimer = -1;
    }
    if (this.barShowTimer !== -1) {
      clearTimeout(this.barShowTimer);
      this.barShowTimer = -1;
    }
    if (this.barWatchTimer !== -1) {
      clearTimeout(this.barWatchTimer);
      this.barWatchTimer = -1;
    }
  }

  /**
   * 驱动页写入「mainBarImmersiveHidden」→ 编排两态：
   * 藏 = 内容立即起步（180ms EaseIn 收回），玻璃晚撤 BAR_GLASS_LAG_MS —— 撤玻璃那一刻槽内已
   * opacity(0) + 位移到位 = 空槽，系统那一记「无过渡硬切」被藏住（ThreadDetail DT-N 同款）。
   */
  private onMainBarImmersiveChanged(): void {
    if (this.favEditing) {
      // 编辑态槽位本就整体摘除，不参与沉浸编排（退出编辑态时由 onFavEditingChanged 复位）
      return;
    }
    this.clearBarTimers();
    if (this.mainBarImmersiveHidden) {
      this.barContentHidden = true;
      this.barGlassTimer = setTimeout(() => {
        this.barGlassTimer = -1;
        this.barSlotRemoved = true;
      }, BAR_GLASS_LAG_MS);
      // 看门狗兜底（真机 2026-09-29 反馈「底部还会露出一部分」）：主定时器万一丢失，
      // 强制把槽位/玻璃摘干净（与 favEditing 摘除终态一致，幂等）
      this.barWatchTimer = setTimeout(() => {
        this.barWatchTimer = -1;
        this.barSlotRemoved = true;
      }, BAR_GLASS_LAG_MS + 420);
    } else {
      // 唤出：先给玻璃（槽位与背板恢复），下一帧再放内容滑回（260ms 轻回弹）。顺序不可反：
      // 内容先滑回时玻璃会在归位途中凭空出现。
      this.barSlotRemoved = false;
      if (this.barContentHidden) {
        this.barShowTimer = setTimeout(() => {
          this.barShowTimer = -1;
          this.barContentHidden = false;
        }, BAR_GLASS_LEAD_MS);
      }
    }
  }

  /** 收藏编辑态变化：槽位由 favEditing 独立接管，进入时清掉在途编排，退出后底栏正常显示 */
  private onFavEditingChanged(): void {
    if (this.favEditing) {
      this.clearBarTimers();
      this.barContentHidden = false;
      this.barSlotRemoved = false;
    }
  }

  /**
   * 底栏内容隐藏位移（vp，向下）——**整体平移出屏**（2026-09-29 真机修复）：
   * 原 0.6×高 + opacity 淡出方案在官方 tabBar 槽位上失效（槽位内容层 opacity 真机不可靠，
   * 沉 58vp 后仍露出 ~38vp 一截），改为「栏高 + 底距 + 24 余量」整体平移出屏幕底缘，
   * 不依赖 opacity 也能完全消失；opacity(0) 保留作双保险。ThreadDetail 评论岛是应用层
   * 节点不受此影响，维持 0.6×收回口径不动。
   */
  private barSinkY(): number {
    return this.barHeightVal() + BAR_BOTTOM_MARGIN + 24;
  }

  /** 底栏内容显隐动画（藏 / 唤不对称）：取值以目标态为准（barContentHidden 本帧渲染前已写入） */
  private barImmersiveAnim(): AnimateParam {
    if (this.barContentHidden) {
      return { duration: IMMERSIVE_EXTRA_HIDE_MS, curve: Curve.EaseIn };
    }
    return {
      duration: IMMERSIVE_EXTRA_SHOW_MS,
      curve: curves.springMotion(IMMERSIVE_EXTRA_SPRING_RESPONSE, IMMERSIVE_EXTRA_SPRING_DAMPING)
    };
  }

  /**
   * 是否已同意当前版本隐私政策。
   * 落盘的是「已同意的政策版本号」而非布尔值：政策实质变更时递增 PRIVACY_POLICY_VERSION，
   * 老用户无需清数据即可重新收到同意弹窗。读取异常一律按「未同意」处理（宁可多弹一次，不可漏弹）。
   */
  private async isPrivacyAgreed(): Promise<boolean> {
    try {
      const cache = CacheManager.getInstance();
      await cache.init(this.getUIAbilityContext());
      return (await cache.get(CACHE_KEY.PRIVACY_AGREED)) === PRIVACY_POLICY_VERSION;
    } catch (e) {
      return false;
    }
  }

  /** 用户同意：落盘版本号后放行全部业务初始化（写盘失败也放行，不因存储异常把用户卡在弹窗上） */
  private async onPrivacyAgree(): Promise<void> {
    try {
      const cache = CacheManager.getInstance();
      await cache.init(this.getUIAbilityContext());
      await cache.put(CACHE_KEY.PRIVACY_AGREED, PRIVACY_POLICY_VERSION);
    } catch (e) {
      // 写盘失败不阻断：本次会话正常放行，下次启动会再弹一次
    }
    this.privacyPhase = 2;
    await this.initApp();
  }

  /** 用户拒绝：直接退出应用（不进入任何功能） */
  private onPrivacyReject(): void {
    this.getUIAbilityContext().terminateSelf().catch(() => {});
  }

  /** 打开完整隐私政策（与仓库 docs/PRIVACY.md 同源的 GitHub 渲染页） */
  private openPrivacyPolicy(): void {
    const want: Want = { uri: PRIVACY_POLICY_URL, action: 'ohos.want.action.viewData', type: 'text/plain' };
    this.getUIAbilityContext().startAbility(want).catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: '打开失败，请稍后重试' });
    });
  }

  /** 业务初始化（登录态 / 字号 / 使用习惯 / 关注吧快照 / 首页冷启动）：仅在同意隐私政策后执行 */
  private async initApp(): Promise<void> {
    // 本地初始化并行执行
    await Promise.all([
      AuthManager.getInstance().init(this.getUIAbilityContext()),
      FontSizeManager.getInstance().init(this.getUIAbilityContext()),
      UsageHabitsManager.getInstance().init(this.getUIAbilityContext()),
    ]);
    this.refreshLoginState();
    // P2：一次性清理按账号隔离之前遗留的无后缀缓存键（幂等，升级首启后即无残留）
    cleanupLegacyAccountCaches().catch((_e: Error): void => {});
    // 进吧页已抽为自含组件（挂载即加载）：这里仅同步关注吧快照，供「我的」页关注吧统计使用
    this.loadFollowsForMine();
    if (this.loggedIn) {
      // 启动时拉一次统计（同时置位节流时间戳，60s 内切「我的」不重复请求）
      this.maybeRefreshUserStats();
    }
    // 头部昵称校准：onPageShow 可能早于登录态初始化完成而跳过，
    // 这里在 init 完成后兜底执行一次（userProfileVerified 保证本会话只校准一次）
    if (this.loggedIn && (!this.userProfileVerified || this.userName === '' || this.userName === '贴吧用户' || this.userAvatar === '')) {
      this.refreshUserProfile();
    }
    // 首页已抽为自含组件 HomeTab（约 AppStorage 初始化 + UsageHabits 开关恢复完成后）：
    // 自增 homeBootRequest 通知其冷启动加载（缓存直出，不做后台刷新；加载时机晚于 UsageHabits 恢复开关，
    // 使「仅推荐关注的吧」首次 Watch 不再被初始化阶段的开关恢复误触发）
    AppStorage.setOrCreate<number>('homeBootRequest', (AppStorage.get<number>('homeBootRequest') ?? 0) + 1);
  }

  /** 加载当前账号关注吧快照：缓存直出 + 网络覆盖写缓存，供 MineTab 关注吧统计与宿主快照使用 */
  private async loadFollowsForMine(): Promise<void> {
    if (!this.loggedIn) {
      this.follows = [];
      return;
    }
    try {
      const cached = await CacheManager.getInstance().getWithTtl<FollowItem[]>(accountKey(CACHE_KEY.FOLLOW_LIST));
      if (cached && cached.length > 0) {
        this.follows = cached;
      }
      const result = await TiebaService.getInstance().fetchFollowList(1);
      if (result.list.length > 0) {
        this.follows = result.list;
        await CacheManager.getInstance().putWithTtl(accountKey(CACHE_KEY.FOLLOW_LIST), result.list, CACHE_TTL.FOLLOW_LIST);
      }
    } catch (e) {
      // 快照加载失败不阻断启动
    }
  }

  onPageShow(): void {
    // 合规闸门未通过（首启同意弹窗仍在展示）时，不做任何登录态读取与刷新动作
    if (this.privacyPhase < 2) {
      return;
    }
    // P0-2 归因打点：从二级页（ThreadList/ThreadDetail/…）返回时，页面上下文仍是二级页名，
    // 若不在本钩子复位，回到宿主的帧统计会被错误归到二级页头上
    PerfTrace.setPage('Index', this.perfTabName(this.selectedTab));
    this.refreshLoginState();
    if (this.loggedIn) {
      // 2026-12-06（返回掉帧根治）：不再在每次回到首页时拉用户统计——回包与 loading 写宿主
      // @State 会触发 Index 整页 rebuild，真机 FSTAT 实测回包落地时刻与「返回后立刻滑」的
      // 45~115ms 大帧毫秒级重合（api-DONE 24.447 vs 大帧 24.356~24.448）。统计改由「我的」
      // Tab 可见时按节流刷新（switchTab / 此处返回我的页），首页返回路径零网络零宿主重建。
      if (this.selectedTab === TabIndex.Mine) {
        this.maybeRefreshUserStats();
      }
    } else {
      this.userStats = { postCount: -1, agreeCount: -1 };
      this.followUserCount = -1;
      this.statsError = false;
    }
    // 头部昵称与列表/详情保持一致：首次进入（或本地仍是占位名/旧用户名）时
    // 用 profile 实时昵称校准一次；成功后本会话不再重复请求
    if (this.loggedIn && (!this.userProfileVerified || this.userName === '' || this.userName === '贴吧用户' || this.userAvatar === '')) {
      this.refreshUserProfile();
    }
    // 转场保护窗（2026-12-06，与 ThreadList 同口径）：二级页 pop 返回宿主的退场转场（系统默认
    // ~606ms）finalize 帧固定掉 100~220ms。置时间戳供两处消费：ThreadCard 暂缓整卡预载
    //（CARD_PAGE_GUARD_MS）、HomeTab 冻结单列档窗口推进（armTransitionGuard）。首页无页面级
    // onPageShow 钩子，故在宿主这里补；仅当前选中首页时置位，避免干扰其它 Tab 的返回路径。
    if (this.selectedTab === TabIndex.Home) {
      PerfTrace.notePageTransition();
    }
    // 从详情页返回时：自增 homePageShownTick 通知自含组件 HomeTab 用详情页实时昵称回填列表（不触发网络）
    AppStorage.setOrCreate<number>('homePageShownTick', (AppStorage.get<number>('homePageShownTick') ?? 0) + 1);
    // 从其它页面返回（如 ThreadList/ThreadDetail 浏览后回退）时：自增 forumsRefreshRequest 通知进吧 Tab
    // 静默刷新「我的足迹」（本地缓存直出，不发关注列表网络，避免切换回来足迹空白后闪现）
    AppStorage.setOrCreate<number>('forumsRefreshRequest', (AppStorage.get<number>('forumsRefreshRequest') ?? 0) + 1);
    // 字号全局变更返回广播（2026-09-13）：从字号设置页返回时，常驻 Tab 页处于挂载态、离屏期间的
    // @StorageLink('fontScale') 同步不会触发重绘（工程已知"离屏缓存不刷新"问题）→ 自增 fontTick，
    // 各 Tab @Watch 响应后显式回写 fontScale 触发本页依赖刷新（与 darkTick 深色联动同款模式）
    AppStorage.setOrCreate<number>('fontTick', (AppStorage.get<number>('fontTick') ?? 0) + 1);
  }

  /** 统计请求节流窗口（ms）：我的 Tab 内频繁往返不重复拉 */
  private readonly STATS_MIN_INTERVAL_MS: number = 60_000;
  /** 用户统计/关注数最近一次发起请求的时刻（0 = 本会话尚未拉过） */
  private lastStatsFetchAt: number = 0;

  /**
   * 「我的」页统计按需刷新（2026-12-06 返回掉帧治理）：
   * 只在我的 Tab 可见时调用（进 Tab / 从二级页返回我的页），60s 内不重复请求。
   * 严禁挂到 onPageShow 的通用返回路径——首页返回时回包写宿主 @State，会与滚动帧撞车。
   */
  private maybeRefreshUserStats(): void {
    if (!this.loggedIn) {
      return;
    }
    const now: number = Date.now();
    if (this.lastStatsFetchAt > 0 && now - this.lastStatsFetchAt < this.STATS_MIN_INTERVAL_MS) {
      return;
    }
    this.lastStatsFetchAt = now;
    this.loadUserStats();
    this.loadFollowUserCount();
  }

  private async loadUserStats(): Promise<void> {
    if (this.statsLoading || !this.loggedIn) {
      return;
    }
    const user = AuthManager.getInstance().getUser();
    const userId: string = user?.userId ?? '';
    if (userId.trim().length === 0) {
      this.userStats = { postCount: -1, agreeCount: -1 };
      this.statsError = true;
      return;
    }
    this.statsLoading = true;
    this.statsError = false;
    try {
      this.userStats = await TiebaService.getInstance().fetchUserStats(userId);
    } catch (e) {
      this.statsError = true;
      // A+ 口径：已有旧值就保留（弱网/接口失败不再把数字打成 '--'），只有从未取到过才回落哨兵
      if (this.userStats.postCount < 0) {
        this.userStats = { postCount: -1, agreeCount: -1 };
      }
      // 失败不锁满 60s 节流：15s 后允许重试（避免弱网下每次返回「我的」都连打两个请求）
      this.lastStatsFetchAt = Date.now() - (this.STATS_MIN_INTERVAL_MS - 15_000);
    } finally {
      this.statsLoading = false;
    }
  }

  /** 加载当前登录用户的关注用户总数（follow_list 接口 total 字段；失败降级 '--'） */
  private async loadFollowUserCount(): Promise<void> {
    if (this.followUserLoading || !this.loggedIn) {
      return;
    }
    this.followUserLoading = true;
    try {
      const result = await TiebaService.getInstance().fetchFollowUserList(0, 1);
      this.followUserCount = result.total > 0 ? result.total : result.list.length;
    } catch (e) {
      // A+ 口径：保留上一次拿到的关注数（不清成 -1）；失败同样 15s 后可重试
      this.lastStatsFetchAt = Date.now() - (this.STATS_MIN_INTERVAL_MS - 15_000);
    } finally {
      this.followUserLoading = false;
    }
  }

  private async refreshUserProfile(): Promise<void> {
    try {
      const profile = await TiebaService.getInstance().fetchUserInfo();
      const current = AuthManager.getInstance().getUser();
      const uid: string = profile?.userId || current?.userId || '';
      let name: string = profile?.name || current?.name || '贴吧用户';
      if (uid.length > 0) {
        // 用 profile 实时昵称校准头部显示名（与列表页/详情页完全一致），失败时保留接口名
        const nick: string = await TiebaService.getInstance().fetchUserNickname(uid);
        if (nick.length > 0) {
          name = nick;
        }
      }
      await AuthManager.getInstance().setUserInfo({
        userId: uid,
        name,
        avatar: profile?.avatar || current?.avatar || '',
        isLogin: true,
      });
      this.userProfileVerified = true;
      this.refreshLoginState();
      // 校准后强刷一次统计，同步节流时间戳（避免紧接着切「我的」Tab 又发一轮）
      this.lastStatsFetchAt = Date.now();
      await this.loadUserStats();
      await this.loadFollowUserCount();
    } catch (e) {
      // 保留本地登录态和首字母头像兜底。
    }
  }

  private refreshLoginState(): void {
    this.loggedIn = AuthManager.getInstance().isLogin();
    const user: UserInfo | null = AuthManager.getInstance().getUser();
    this.userName = user?.name ?? '';
    this.userAvatar = user?.avatar ?? '';
    if (!this.loggedIn) {
      this.userStats = { postCount: -1, agreeCount: -1 };
      this.followUserCount = -1;
      this.statsError = false;
    }
    // 收藏页常驻（不随 Tab 切换重建）：登录/登出/换号时递增 favLoginRefresh，通知收藏页重载账号数据
    const loginKey: string = `${this.loggedIn ? '1' : '0'}|${user?.userId ?? ''}`;
    if (loginKey !== this.favLoginLastKey) {
      this.favLoginLastKey = loginKey;
      // 登录态/账号变化：旧统计立即作废（A+ 后刷新不再闪 '…'，若不主动清，
      // 换号会一直显示上一账号的数字直到新请求回包）→ 回落哨兵，新账号首发不被节流挡
      this.userStats = { postCount: -1, agreeCount: -1 };
      this.followUserCount = -1;
      this.statsError = false;
      this.lastStatsFetchAt = 0;
      AppStorage.setOrCreate<number>('favLoginRefresh', (AppStorage.get<number>('favLoginRefresh') ?? 0) + 1);
      // 通用登录事件（各子 Tab 页常驻组件订阅：登录/登出/换号时重同步账号数据并失效账号级缓存）
      AppStorage.setOrCreate<number>('tabLoginRefresh', (AppStorage.get<number>('tabLoginRefresh') ?? 0) + 1);
    }
  }

  /** darkTick 递增（本页或子 Tab 页切换深色）→ 重读全局深色状态，保证各常驻页面/组件同步 */
  private onDarkTick(): void {
    this.isDark = isDarkMode();
  }

  /** 我的页退出登录（由 MineTab 回调触发）：登出→全局登录态刷新→清统计；进吧页已自管，无需再清 forumState */
  private handleMineLogout(): void {
    AuthManager.getInstance().logout().then(async () => {
      // 登出也属于账号态变化：清掉无账号维度的跨账号缓存，避免游客态复用上一账号的首页流
      await AccountSwitcher.getInstance().notifyAccountChanged();
      this.refreshLoginState();
      this.userStats = { postCount: -1, agreeCount: -1 };
      this.followUserCount = -1;
      this.statsError = false;
    }).catch(() => {
    });
  }

  /**
   * 统一 Tab 切换入口：方向感知滑入动画。
   * 目标页在当前页右侧（index 更大）→ 新页从右侧滑入、旧页向左滑出；
   * 目标页在当前页左侧（index 更小）→ 新页从左侧滑入、旧页向右滑出。
   * 动画期间锁定（animLock），快速连点直接忽略，避免动画错乱。
   */
  private switchTab(index: number): void {
    // 重复点击当前已激活的 tab：首页 tab 触发整页刷新（按当前所在 feed），收藏 tab 触发无感刷新，其余 tab 保持原行为
    if (index === this.selectedTab && !this.animLock && index === TabIndex.Home) {
      // 首页已抽为自含组件：自增 homeRetapRequest 通知 HomeTab 回顶并整页刷新（按当前 feed）
      AppStorage.setOrCreate<number>('homeRetapRequest', (AppStorage.get<number>('homeRetapRequest') ?? 0) + 1);
      return;
    }
    if (index === this.selectedTab && !this.animLock && index === TabIndex.Favorite) {
      // 收藏页常驻：重复点收藏 tab 通知其静默刷新内容（不显示加载态、不回顶）
      this.notifyFavoriteEnter();
      return;
    }
    if (index === this.selectedTab || this.animLock) {
      return;
    }
    const dir: number = index > this.selectedTab ? 1 : -1;
    this.animLock = true;
    this.prevTab = this.selectedTab;
    this.selectedTab = index;
    // 「沉浸式阅读补全」（2026-09-29）：换 Tab 时底栏必回显 + 同步当前 Tab 真源
    // （HomeTab / FavoriteTab 仅在自己为当前 Tab 时才允许驱动底栏显隐，防双常驻 Tab 互相污染）
    this.clearBarTimers();
    AppStorage.setOrCreate<number>('currentMainTab', index);
    // P0-2 归因打点：切 Tab 是 Index 页丢帧的头号嫌疑（离屏页首次挂载的整页构建
    // 与 320ms 平移动画同帧重叠），故既登记新 Tab 上下文，也计一次 tabSwitch 事件
    PerfTrace.setPage('Index', this.perfTabName(index));
    PerfTrace.mark('tabSwitch');
    if (this.mainBarImmersiveHidden) {
      AppStorage.setOrCreate<boolean>('mainBarImmersiveHidden', false);
      this.barSlotRemoved = false;
      this.barContentHidden = false;
    }
    if (index === TabIndex.Favorite) {
      // 切到收藏页：通知常驻的 FavoriteTab 无感刷新（本地回流 + 云端首页增量）
      this.notifyFavoriteEnter();
    }
    if (index === TabIndex.Forums) {
      // 切到进吧页：广播刷新（足迹本地直出 + 关注吧列表节流静默对账，2026-09-22）。
      // 切 Tab 不触发 onPageShow，此前进吧页关注列表整个会话只在挂载时拉一次，
      // 应用内/外部（官网、官方 App）的关注变更都不刷新
      console.info(`[FORUMS-FOLLOW] index switchTab forums tickWillSet`);
      AppStorage.setOrCreate<number>('forumsRefreshRequest', (AppStorage.get<number>('forumsRefreshRequest') ?? 0) + 1);
    }
    if (index === TabIndex.Mine) {
      // 切到我的页：统计与关注数在此刷新（60s 节流）——首页返回路径不再请求，见 onPageShow 注释
      this.maybeRefreshUserStats();
    }
    // 初始位置（无动画赋值）：新页从 dir 方向侧外进入，旧页原位准备退场
    this.inOffset = dir * 100;
    this.outOffset = 0;
    this.getUIContext().animateTo(
      { duration: 320, curve: curves.springMotion(0.72, 0.86) },
      () => {
        this.outOffset = -dir * 100;
        this.inOffset = 0;
      }
    );
    // 复位：SDK 的 animateTo 无 onFinish 回调，用定时器在动画结束后卸载退场页并释放切换锁
    // 时长取动画时长的约 1.3 倍，确保退场页不提前卸载（弹簧曲线可能略有回弹超时）
    setTimeout(() => {
      this.prevTab = -1;
      this.outOffset = 0;
      this.animLock = false;
    }, 420);
  }

  /**
   * 通知收藏页进入（2026-09-17）：自增 favEnterTick，常驻的 FavoriteTab 据此做无感刷新
   * （本地缓存回流 + 云端首页增量，不显示加载态/同步提示）。切 Tab 与重复点收藏 Tab 共用。
   */
  private notifyFavoriteEnter(): void {
    AppStorage.setOrCreate<number>('favEnterTick', (AppStorage.get<number>('favEnterTick') ?? 0) + 1);
  }

  /** 页面横向位移（百分比）：进场页用 inOffset，退场页用 outOffset */
  private tabOffset(index: number): string {
    if (index === this.selectedTab) {
      return `${this.inOffset}%`;
    }
    return `${this.outOffset}%`;
  }

  /** 层级：进场页盖在退场页之上 */
  private tabLayer(index: number): number {
    return index === this.selectedTab ? 1 : 0;
  }

  /** P0-2 归因打点用 Tab 名（仅进日志，与 TabIndex 一一对应） */
  private perfTabName(index: number): string {
    if (index === TabIndex.Forums) {
      return 'forums';
    }
    if (index === TabIndex.Favorite) {
      return 'favorite';
    }
    if (index === TabIndex.Messages) {
      return 'messages';
    }
    if (index === TabIndex.Mine) {
      return 'mine';
    }
    return 'home';
  }

  /**
   * 系统返回拦截（BUG-01）：收藏 Tab 子视图为 FavoriteTab 组件内状态切换（非路由栈），系统返回事件默认无法回退。
   * 收藏页处于可回退层级（favCanGoBack=true）时自增 favBackRequest 通知 FavoriteTab 逐级回退并拦截；
   * 根视图（favCanGoBack=false）放行系统默认（退出 App）。
   */
  onBackPress(): boolean {
    // 合规闸门未通过：返回键不生效，不允许绕过隐私政策弹窗进入应用（必须显式选择同意或不同意）
    if (this.privacyPhase < 2) {
      return true;
    }
    if (this.selectedTab === TabIndex.Favorite && AppStorage.get<boolean>('favCanGoBack') === true) {
      const req: number = (AppStorage.get<number>('favBackRequest') ?? 0) + 1;
      AppStorage.setOrCreate<number>('favBackRequest', req);
      return true;
    }
    // 图片直开预览（2026-12-04）：首页 Tab 的预览已打开/飞行中，返回键关闭预览
    // （控制器归 Index 持有，首页经 AppStorage 调 openPreview，返回键走本地控制器）
    if (this.selectedTab === TabIndex.Home && this.feedPreviewCtl.isBlocking()) {
      this.feedPreviewCtl.requestClose();
      return true;
    }
    return false;
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      if (this.privacyPhase >= 2) {
        // API26+ 沉浸材质生效范围仅限 Navigation 标题栏 / Tabs TabBar 槽位：
        // 支持时走真实 Tabs（底栏挂 tabBar，官方沉浸材质才渲染），其余走原手写叠放路径（与定稿一致，BottomBar 贴底悬浮）。
        if (this.materialSupported && MaterialManager.getApiLevel() >= 26) {
          this.FloatingTabsShell()
        } else {
          this.PagesStack()
          if (!this.favEditing) {
            this.BottomBar()
          }
        }
      } else {
        // 合规闸门未通过：主界面（含各 Tab 自含组件）不参与构建，只渲染占位/同意浮层
        this.PrivacyGate()
      }

      // 图片直开预览宿主（2026-12-04，根 Stack 最后一位）：整层盖过 Tabs（含 bar 层与
      // barOverlap 的系统级底部渐变背板）与手写底栏——内容树内的层盖不住它们，唯一解法是抬层级。
      // 空闲时纯透传（hitTestBehavior None），预览/飞行层挂载时子节点照常命中。
      if (this.privacyPhase >= 2) {
        FeedImagePreviewHost({
          controller: this.feedPreviewCtl,
          onBlockingChanged: (blocking: boolean): void => {
            AppStorage.setOrCreate<boolean>('homePreviewBlocking', blocking);
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.bg(this.isDark))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    // 引导完成入场接力（一次性）：仅 introEnter 为真时挂载播一次；用 transition 而非 .animation，
    // 不波及深色切换 / 旋转等其它属性变化
    .transition(this.introEnter
      ? TransitionEffect.OPACITY
        .combine(TransitionEffect.scale({ x: 0.97, y: 0.97 }))
        .animation({ duration: 220, curve: Curve.EaseOut })
      : TransitionEffect.IDENTITY)
    .onAreaChange((oldValue: Area, newValue: Area) => {
      const width = newValue.width as number;
      const height = newValue.height as number;
      // 尺寸同值短路（2026-09-18 旋转丝滑）：旋转期本回调逐帧触发，无条件写 @State 会让宿主壳
      // 整树重渲染（底栏几何 + 五个 Tab 容器 + PagesStack 全跟着 build）。
      // ⚠️ isWideScreen 的重算必须留在短路**之外**：它依赖 isLargeFoldDevice()/isPuraXMaxDevice()
      // 的运行时折叠状态（display.getFoldStatus()），折叠态变化时尺寸可能完全不变
      // （Theme.ets 注释明确「展开↔折叠切换由各页 onAreaChange 触发重渲染自动翻档」），
      // 若一并提前 return 会把真档位一起吞掉。
      if (width !== this.currentWidth || height !== this.currentHeight) {
        this.currentWidth = width;
        this.currentHeight = height;
      }
      // 大折叠展开态（2026-09-15 用户拍板「底栏限宽不拉伸」）：并入平板档，底栏 480 居中 + 平板档几何；
      // 折叠态 isLargeFoldDevice 为 false，回落手机档不受影响。
      // Pura X Max（阔折叠展开 ~860vp）同口径并入：底栏 400 不拉伸（2026-09-17 立项）
      // 小窗 / 分屏窄窗（2026-09-17）：窗口宽 <600 时不吃大折叠 / Pura X Max 设备恒值档，回落手机底栏
      this.isWideScreen = width >= 840
        || ((isLargeFoldDevice() || isPuraXMaxDevice()) && width >= Breakpoint.sm);
    })
  }

  /**
   * 合规闸门浮层（不透明全屏，覆盖启动首帧）：
   * phase=0 读本地授权记录期间显示品牌占位（毫秒级，避免「先闪主界面再弹窗」）；
   * phase=1 显示隐私政策同意卡片。
   * 拒绝 → terminateSelf 退出应用；同意 → 落盘版本号并放行 initApp。
   */
  @Builder
  PrivacyGate() {
    Column() {
      if (this.privacyPhase === 1) {
        this.PrivacyCard()
      } else {
        Text('TiebaPura')
          .fontSize(fs(26, this.fontScale))
          .fontWeight(FontWeight.Bold)
          .fontColor(Theme.textPrimary(this.isDark))
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(Theme.bg(this.isDark))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 隐私政策同意卡片：必须显式表态（不同意即退出），无倒计时自动同意、无默认勾选、点遮罩不消失 */
  @Builder
  PrivacyCard() {
    Column() {
      Text('隐私政策')
        .fontSize(fs(19, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
        .width('100%')
        .textAlign(TextAlign.Start)

      Scroll() {
        Column({ space: 10 }) {
          Text('欢迎使用 TiebaPura。本应用是第三方非官方百度贴吧客户端，由个人开发者 a307608689-afk 独立开发，与百度公司无任何关联。')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
            .lineHeight(fs(21, this.fontScale))
            .width('100%')
            .textAlign(TextAlign.Start)

          Text('为向您提供服务，我们会：')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
            .lineHeight(fs(21, this.fontScale))
            .width('100%')
            .textAlign(TextAlign.Start)

          Text('· 仅在您的设备本地保存登录态、收藏、浏览历史等数据，不上传至我们控制的服务器；\n'
            + '· 为实现贴吧内容的浏览与检索，必要的请求参数会发送至百度贴吧官方接口；\n'
            + '· 不申请通讯录、位置、相册、麦克风等与功能无关的任何权限；\n'
            + '· 不含任何第三方广告、统计或推送 SDK；\n'
            + '· 不进行用户画像与个性化推荐。')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
            .lineHeight(fs(21, this.fontScale))
            .width('100%')
            .textAlign(TextAlign.Start)
        }
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxHeight: fs(236, this.fontScale) })
      .scrollBar(BarState.Off)
      .margin({ top: 12 })

      Text('查看完整《隐私政策》')
        .fontSize(fs(14, this.fontScale))
        .fontColor(Theme.brand())
        .decoration({ type: TextDecorationType.Underline, color: Theme.brand() })
        .margin({ top: 14 })
        .onClick(() => { this.openPrivacyPolicy(); })

      Text('点击「同意并继续」表示您已阅读并同意上述政策；若不同意，您将无法使用本应用。')
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
        .lineHeight(fs(18, this.fontScale))
        .width('100%')
        .textAlign(TextAlign.Start)
        .margin({ top: 14 })

      Row({ space: 12 }) {
        Button('不同意')
          .fontSize(fs(15, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
          .backgroundColor(Theme.bgElevated(this.isDark))
          .layoutWeight(1)
          .height(44)
          .borderRadius(22)
          .onClick(() => { this.onPrivacyReject(); })

        Button('同意并继续')
          .fontSize(fs(15, this.fontScale))
          .fontColor(Color.White)
          .backgroundColor(Theme.brand())
          .layoutWeight(1)
          .height(44)
          .borderRadius(22)
          .onClick(() => { this.onPrivacyAgree(); })
      }
      .width('100%')
      .margin({ top: 18 })
    }
    .width(this.currentWidth >= 600 ? 440 : Math.max(this.currentWidth - 56, 260))
    .padding({ left: 20, right: 20, top: 22, bottom: 20 })
    .borderRadius(20)
    .backgroundColor(Theme.bgCard(this.isDark))
    .border({ width: 0.5, color: Theme.divider(this.isDark) })
    .shadow({ radius: 24, color: '#40000000', offsetY: 8 })
  }

  /** API26+ 悬浮玻璃路径：真实 Tabs 单内容承载页叠层，底栏胶囊放入 .tabBar() 槽位（引擎认可其属于 TabBar 生效范围） */
  @Builder
  FloatingTabsShell() {
    Tabs({ barPosition: BarPosition.End }) {
      TabContent() {
        this.PagesStack()
      }
      .tabBar(this.FloatingBarSlot())
    }
    .width('100%')
    .height('100%')
    .vertical(false)
    .scrollable(false)
    .barOverlap(true)
    // favEditing（收藏编辑态）时把栏高收为 0：真实 Tabs 槽位即便 tabBar 内容为空，悬浮磨砂背板
    // （barFloatingStyle + systemMaterial）仍会按 barHeightVal() 渲染；收为 0 后整条背板随栏一起消失。
    // ⚠️ 沉浸隐藏态**不走 barHeight 收 0**（2026-09-29 真机二次反馈：收 0 后系统在小白条区域仍钳制
    // 渲染一条最小高度残条+默认磨砂遮挡内容；收藏编辑态没暴露是因为 EditBar 恰好盖住）——
    // 改走 ThreadDetail DT-N 已验证方案：barHeight 不动，玻璃用 barWidth→0 + material empty 隐去。
    .barHeight(this.favEditing ? 0 : this.barHeightVal())
    .barBackgroundColor(Color.Transparent)
    // 收藏编辑态：barHeight 收 0 后官方悬浮背板仍会残留一条磨砂，故编辑态整体不传 floating style
    // （Optional 传 undefined，既有已验证行为不动）；沉浸隐藏态传「零面积样式」（见 floatingBarStyle）
    .barFloatingStyle(this.favEditing ? undefined : this.floatingBarStyle())
    .backgroundColor(Color.Transparent)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .clip(false)
  }

  /** 悬浮胶囊宽度：与手写定稿一致（宽屏 480，窄屏 屏宽-48，下限 240 防极端异常） */
  /**
   * 官方悬浮底栏样式。沉浸隐藏态（barSlotRemoved）传「零面积样式」：barWidth→0 + material empty——
   * ThreadDetail 评论岛 DT-N 同款（真机已验证：barWidth 收 0 会被系统钳成 ~56px 空壳，
   * 但空壳无材质可画 = 彻底不可见）。**不走 barHeight 收 0**（会留小白条区残条）也**不传 undefined**
   * （槽位样式缺席会触发 barOverlap 的默认磨砂背板，坑 26）。编辑态仍由 favEditing 传 undefined。
   */
  private floatingBarStyle(): FloatingTabBarStyle {
    if (this.barSlotRemoved) {
      return {
        barWidth: {
          smallBarWidth: 0,
          mediumBarWidth: 0,
          largeBarWidth: 0
        },
        barBottomMargin: 30,
        systemMaterial: ImmMaterial.empty()
      };
    }
    return {
      barWidth: {
        smallBarWidth: this.pillWidth(),
        mediumBarWidth: this.pillWidth(),
        largeBarWidth: this.pillWidth()
      },
      barBottomMargin: 30,
      systemMaterial: ImmMaterial.floatingBar()
    };
  }

  private pillWidth(): number {
    if (this.isWideScreen) {
      // 宽屏（平板 + 大折叠展开）统一定稿（2026-09-16 用户拍板）：与置顶弹窗（dialogCardWidth 400 封顶）同宽，
      // 横竖屏同值
      return 400;
    }
    const w: number = this.currentWidth > 0 ? this.currentWidth - 48 : 312;
    return w > 240 ? w : 240;
  }

  /** 平板横屏（2026-09-14 用户反馈：横屏底栏内部偏高一档；竖屏维持 74 不动） */
  private isWideLandscape(): boolean {
    return this.isWideScreen && this.currentWidth > this.currentHeight;
  }

  /** 底栏几何取值：手机档 / 平板竖屏档 / 平板横屏档 / 大折叠竖屏档（isWideScreen 冷启动首帧可能短暂按手机档渲染，onAreaChange 后纠正） */
  /** 大折叠展开竖屏档（2026-09-15 用户反馈底栏内部偏高）：仅大折叠竖屏命中；横屏与平板竖屏不进 */
  private isLargeFoldPortrait(): boolean {
    return isLargeFoldDevice() && !this.isWideLandscape();
  }

  private barHeightVal(): number {
    if (!this.isWideScreen) {
      return BAR_H_PHONE;
    }
    if (this.isLargeFoldPortrait()) {
      return BAR_H_LFOLD_PORTRAIT;
    }
    return this.isWideLandscape() ? BAR_H_WIDE_LAND : BAR_H_WIDE;
  }

  private barRadiusVal(): number {
    if (!this.isWideScreen) {
      return BAR_RADIUS_PHONE;
    }
    if (this.isLargeFoldPortrait()) {
      return BAR_RADIUS_LFOLD_PORTRAIT;
    }
    return this.isWideLandscape() ? BAR_RADIUS_WIDE_LAND : BAR_RADIUS_WIDE;
  }

  private itemHeightVal(): number {
    if (!this.isWideScreen) {
      return ITEM_H_PHONE;
    }
    if (this.isLargeFoldPortrait()) {
      return ITEM_H_LFOLD_PORTRAIT;
    }
    return this.isWideLandscape() ? ITEM_H_WIDE_LAND : ITEM_H_WIDE;
  }

  private itemRadiusVal(): number {
    if (!this.isWideScreen) {
      return ITEM_RADIUS_PHONE;
    }
    if (this.isLargeFoldPortrait()) {
      return ITEM_RADIUS_LFOLD_PORTRAIT;
    }
    return this.isWideLandscape() ? ITEM_RADIUS_WIDE_LAND : ITEM_RADIUS_WIDE;
  }

  private padVVal(): number {
    if (!this.isWideScreen) {
      return PAD_V_PHONE;
    }
    if (this.isLargeFoldPortrait()) {
      return PAD_V_LFOLD_PORTRAIT;
    }
    return this.isWideLandscape() ? PAD_V_WIDE_LAND : PAD_V_WIDE;
  }

  @Builder
  FloatingBarSlot() {
    // 沉浸隐藏态内容**保持挂载**（仅整体平移出屏 + 淡出 + 禁用命中，见下方属性链）：
    // 不摘除重建，玻璃隐去由 floatingBarStyle 的零面积样式承担（barSlotRemoved 驱动）
    if (!this.favEditing) {
      Stack() {
        Row() {
          this.BottomGlow(TabIndex.Home)
          this.BottomGlow(TabIndex.Forums)
          this.BottomGlow(TabIndex.Favorite)
          this.BottomGlow(TabIndex.Messages)
          this.BottomGlow(TabIndex.Mine)
        }
        .width('100%')
        .height('100%')
        .padding({ left: 8, right: 8, top: this.padVVal(), bottom: this.padVVal() })

        Row() {
          this.BottomItem('⌂', '首页', TabIndex.Home)
          this.BottomItem('▦', '进吧', TabIndex.Forums)
          this.BottomItem('★', '收藏', TabIndex.Favorite)
          this.BottomItem('✉', '消息', TabIndex.Messages)
          this.BottomItem('♙', '我的', TabIndex.Mine)
        }
        .width('100%')
        .height('100%')
        .padding({ left: 8, right: 8, top: this.padVVal(), bottom: this.padVVal() })
      }
      .width('100%')
      .height('100%')
      // 沉浸阅读补全（2026-09-29）：内容下沉 + 淡出 + 禁用命中（玻璃侧错帧由 onMainBarImmersiveChanged 编排）
      .translate({ y: this.barContentHidden ? this.barSinkY() : 0 })
      .opacity(this.barContentHidden ? 0 : 1)
      .enabled(!this.barContentHidden)
      .animation(this.barImmersiveAnim())
    }
  }

  @Builder
  PagesStack() {
    Stack() {
      // 每页外层包一层全屏容器：组件调用点不能链式挂属性（编译器按 void 处理），translate/zIndex 挂在容器上
      // 首页常驻组件树：避免切走后组件销毁导致滚动位置丢失（滚动偏移/feed 状态在 HomeTab 内部保留）。
      // 非当前页/非动画期间用 visibility 隐藏（Hidden 不绘制、不重建）。
      Stack() {
        HomeTab()
      }
      .width('100%')
      .height('100%')
      .translate({ x: this.tabOffset(TabIndex.Home) })
      .zIndex(this.tabLayer(TabIndex.Home))
      .visibility(this.selectedTab === TabIndex.Home || this.prevTab === TabIndex.Home
        ? Visibility.Visible : Visibility.Hidden)
      if (this.prevTab === TabIndex.Forums || this.selectedTab === TabIndex.Forums) {
        Stack() {
          ForumsTab({
            onFollowsSync: (list: FollowItem[]): void => { this.follows = list; }
          })
        }
        .width('100%')
        .height('100%')
        .translate({ x: this.tabOffset(TabIndex.Forums) })
        .zIndex(this.tabLayer(TabIndex.Forums))
      }
      // 收藏页常驻组件树：避免切走后组件销毁导致数据重载（重进收藏页重现加载态）。
      // 非当前页/非动画期间用 visibility 隐藏（Hidden 不绘制、不重建，状态与滚动位置保留）。
      Stack() {
        FavoriteTab()
      }
      .width('100%')
      .height('100%')
      .translate({ x: this.tabOffset(TabIndex.Favorite) })
      .zIndex(this.tabLayer(TabIndex.Favorite))
      .visibility(this.selectedTab === TabIndex.Favorite || this.prevTab === TabIndex.Favorite
        ? Visibility.Visible : Visibility.Hidden)
      if (this.prevTab === TabIndex.Messages || this.selectedTab === TabIndex.Messages) {
        Stack() {
          MessagesTab()
        }
        .width('100%')
        .height('100%')
        .translate({ x: this.tabOffset(TabIndex.Messages) })
        .zIndex(this.tabLayer(TabIndex.Messages))
      }
      if (this.prevTab === TabIndex.Mine || this.selectedTab === TabIndex.Mine) {
        Stack() {
          MineTab({
            loggedIn: $loggedIn,
            userName: $userName,
            userAvatar: $userAvatar,
            userStats: $userStats,
            statsLoading: $statsLoading,
            statsError: $statsError,
            followUserCount: $followUserCount,
            followUserLoading: $followUserLoading,
            follows: $follows,
            openFavorite: (): void => { this.switchTab(TabIndex.Favorite); },
            onLogout: (): void => { this.handleMineLogout(); }
          })
        }
        .width('100%')
        .height('100%')
        .translate({ x: this.tabOffset(TabIndex.Mine) })
        .zIndex(this.tabLayer(TabIndex.Mine))
      }
    }
    .width('100%')
    .height('100%')
    .zIndex(0)
    .backgroundColor(Color.Transparent)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .clip(false)
  }

  @Builder
  BottomBar() {
    Stack() {
      Row() {
        this.BottomGlow(TabIndex.Home)
        this.BottomGlow(TabIndex.Forums)
        this.BottomGlow(TabIndex.Favorite)
        this.BottomGlow(TabIndex.Messages)
        this.BottomGlow(TabIndex.Mine)
      }
      .width('100%')
      .height('100%')
      .padding({ left: 8, right: 8, top: this.padVVal(), bottom: this.padVVal() })

      Row() {
        this.BottomItem('⌂', '首页', TabIndex.Home)
        this.BottomItem('▦', '进吧', TabIndex.Forums)
        this.BottomItem('★', '收藏', TabIndex.Favorite)
        this.BottomItem('✉', '消息', TabIndex.Messages)
        this.BottomItem('♙', '我的', TabIndex.Mine)
      }
      .width('100%')
      .height('100%')
      .padding({ left: 8, right: 8, top: this.padVVal(), bottom: this.padVVal() })
    }
    .width(this.isWideScreen ? 400 : 'calc(100% - 48vp)')
    .height(this.barHeightVal())
    // 本分支仅 API<26 执行（26+ 走 FloatingTabsShell 槽位材质），此时 manualGlass 即兜底视觉
    .backgroundColor(MaterialManager.isSupported() ? Color.Transparent : Theme.manualGlass(this.isDark))
    .border({ width: 0.5, color: Theme.manualGlassBorder() })
    .shadow(Theme.glassShadowStyle()).backgroundEffect(ImmBlur.bar())
    .systemMaterial(ImmMaterial.bar())
    .borderRadius(this.barRadiusVal())
    .shadow({
      radius: 24,
      color: this.isDark ? '#55000000' : '#30101824',
      offsetY: 8
    })
    .margin({ bottom: 30 })
    .zIndex(20)
    // 沉浸阅读补全（2026-09-29）：兜底路径（API<26）无官方玻璃，直接下沉 + 淡出 + 禁用命中
    .translate({ y: this.barContentHidden ? this.barSinkY() : 0 })
    .opacity(this.barContentHidden ? 0 : 1)
    .enabled(!this.barContentHidden)
    .animation(this.barImmersiveAnim())
  }

  @Builder
  BottomGlow(index: number) {
    if (this.selectedTab === index) {
      Blank()
        .layoutWeight(1)
        .height(this.itemHeightVal())
        .margin({ left: 2, right: 2 })
    } else {
      Blank().layoutWeight(1)
    }
  }

  @Builder
  BottomItem(icon: string, label: string, index: number) {
    Column({ space: 3 }) {
      SymbolGlyph(this.symbolFor(index))
        .fontSize(fs(22, this.fontScale))
        .fontWeight(this.selectedTab === index ? FontWeight.Bold : FontWeight.Medium)
        .fontColor([this.selectedTab === index
          ? $r('sys.color.icon_emphasize')
          : $r('sys.color.icon_primary')])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      Text(label)
        .fontSize(fs(11, this.fontScale))
        .fontWeight(this.selectedTab === index ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.selectedTab === index
          ? $r('sys.color.font_emphasize')
          : $r('sys.color.font_primary'))
    }
    .layoutWeight(1)
    .height(this.itemHeightVal())
    .justifyContent(FlexAlign.Center)
    .borderRadius(this.itemRadiusVal())
    .backgroundColor(Color.Transparent)
    .scale({ x: this.selectedTab === index ? 1.05 : 1, y: this.selectedTab === index ? 1.05 : 1 })
    .animation({ duration: 360, curve: curves.springMotion(0.72, 0.86) })
    .accessibilityText(label)
    .onClick(() => {
      this.switchTab(index);
    })
  }

  private symbolFor(index: number): Resource {
    if (index === TabIndex.Forums) {
      return $r('sys.symbol.grid');
    }
    if (index === TabIndex.Favorite) {
      return $r('sys.symbol.star');
    }
    if (index === TabIndex.Messages) {
      return $r('sys.symbol.envelope');
    }
    if (index === TabIndex.Mine) {
      return $r('sys.symbol.person');
    }
    return $r('sys.symbol.house_fill');
  }
}
