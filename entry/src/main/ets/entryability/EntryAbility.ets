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

import { AbilityConstant, UIAbility, Want, common, ConfigurationConstant, Configuration, errorManager } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { process } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Theme, setDarkMode as applyThemeDarkMode, initDarkMode, syncDarkFromConfig, isWideBarDevice, isLargeFoldDevice, isWideBarFlatDevice } from '../common/Theme';
import { UsageHabitsManager } from '../service/UsageHabitsManager';
import { CacheManager, STORE_NAME } from '../cache/CacheManager';
import { ImageCache } from '../cache/ImageCache';
import { FollowFeedStore } from '../service/FollowFeedStore';
import { FavSyncManager } from '../service/FavSyncManager';
import { LocalMemeStore } from '../service/LocalMemeStore';
import { CACHE_KEY } from '../common/Constants';
import { PerfTrace } from '../common/PerfTrace';
import { DiagBeacon } from '../common/diag/DiagBeacon';
import { DIAG_KEY_CRASH_PENDING } from '../common/diag/DiagTypes';

const TAG: string = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  /**
   * 上一次系统上报的 colorMode（undefined = 尚未收到过任何色模配置）。
   * 用途：「色模未变则早退」——横竖屏旋转同样是 Configuration 变化、同样会走进
   * onConfigurationUpdate，但 colorMode 根本没动，此时下游的系统栏重绘 / 窗口底色重绘 /
   * darkTick 全页广播（10+ 页 @StorageLink watch）纯属白做，是旋转期最贵的一笔开销。
   * ⚠️ 必须声明为 `number | undefined` 且初值 undefined：COLOR_MODE_DARK 的取值是 **0**，
   * 若写成 `= 0`，首次真实 DARK 回调会被误判成「与上次一致」而跳过首次色同步。
   */
  private lastColorMode: number | undefined = undefined;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'Ability onCreate');
    // §CRASHGUARD（2026-09-29 稳定性批次）：崩溃兜底——启动时核对上会话异常退出标记，
    // 并注册本会话的未捕获异常记录器（落盘日志 + 标记，下次启动可见）。纯诊断/护栏，不改任何业务行为。
    this.setupCrashGuard();
    // §DIAG（2026-12-11）：诊断日志初始化（默认关闭 → 零开销）。
    // 只读开关/级别、复位缓冲；**不注册 errorManager**（崩溃链路复用上面 §CRASHGUARD）。
    DiagBeacon.init(this.context).catch((): void => {
      // 初始化失败不影响启动
    });
    // 关键时序：在首帧渲染前 fire-and-forget 异步把 Application Configuration 同步到 manual 值。
    // 此前 onWindowStageCreate loadContent 回调里调 setColorMode 会有 setColorMode 异步窗口与
    // onConfigurationUpdate 竞态（回调里 Configuration.colorMode 仍是旧值，按旧值再 setColorMode
    // 会把档位反向拉回）——挪到 onCreate 阶段可避开 loadContent 期间的 onConfigurationUpdate 干扰。
    // 注：onCreate 是 sync 函数，cache.init/get 是 async，故 fire-and-forget；首帧可能仍按系统档
    // 渲染（极短一次"闪烁"），随后 Configuration 同步，UI 自动按新档翻档。
    try {
      const ctx: common.UIAbilityContext = this.context;
      Promise.resolve().then(async () => {
        try {
          const cache = CacheManager.getInstance();
          await cache.init(ctx);
          const savedFollowSys: string | undefined = await cache.get(CACHE_KEY.FOLLOW_SYSTEM_DARK);
          const followSys: boolean = savedFollowSys !== '0';
          if (followSys) {
            // 跟随系统：不动 Configuration，让它保持 COLOR_MODE_NOT_SET 让系统档驱动
            return;
          }
          const savedDark: string | undefined = await cache.get(CACHE_KEY.DARK_MODE);
          const manualDark: boolean = savedDark === '1';
          ctx.getApplicationContext().setColorMode(manualDark
            ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
            : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
          hilog.info(0x0000, TAG, 'Cold start manualColorMode=%{public}s', manualDark ? 'DARK' : 'LIGHT');
        } catch (innerError) {
          hilog.error(0x0000, TAG, 'Cold start setColorMode failed: %{public}s', JSON.stringify(innerError));
        }
      }).catch(() => {
      });
    } catch (syncError) {
      hilog.error(0x0000, TAG, 'Cold start setup failed: %{public}s', JSON.stringify(syncError));
    }
  }

  onDestroy(): void {
    hilog.info(0x0000, TAG, 'Ability onDestroy');
    // §FLUSHQ：销毁前把防抖窗口内未落盘的缓存写入强制刷盘
    CacheManager.getInstance().flushNow();
  }

  /**
   * §CRASHGUARD：未捕获异常兜底（2026-09-29）。
   * - 启动时读上会话崩溃标记（tieba_diag 偏好库），存在则 hilog 留痕并清除（用户无感知）；
   * - 注册 errorManager.on('error')：本会话未捕获异常时同步写标记 + 落盘崩溃日志
   *   （<filesDir>/crash_logs/crash_<ts>.log，保留最近 3 份），供后续 hilog/文件取证定位。
   * 刻意不做激进自愈（清缓存/重置数据）：崩溃原因未知时清数据既可能误伤，也可能掩盖问题。
   */
  private setupCrashGuard(): void {
    const DIAG_STORE: string = 'tieba_diag';
    try {
      const prefs: preferences.Preferences =
        preferences.getPreferencesSync(this.context, { name: DIAG_STORE });
      const lastCrash: string = prefs.getSync('crash_marker_ts', '') as string;
      if (lastCrash.length > 0) {
        hilog.warn(0x0000, TAG, '[CRASHGUARD] previous session exited abnormally, ts=%{public}s', lastCrash);
        // §DIAG（2026-12-11）：额外留一份「待提示」标记供设置页引导用户导出诊断日志，
        // 原 crash_marker_ts 的清除语义保持不变（用户导出后再清 DIAG_KEY_CRASH_PENDING）。
        try {
          prefs.putSync(DIAG_KEY_CRASH_PENDING, lastCrash);
        } catch (_) { /* 尽力而为 */ }
        try {
          prefs.deleteSync('crash_marker_ts');
          prefs.flush().catch((): void => {});
        } catch (_) { /* 清标记失败无碍 */ }
      }
    } catch (e) {
      hilog.error(0x0000, TAG, '[CRASHGUARD] marker check failed: %{public}s', JSON.stringify(e));
    }
    try {
      // globalErrorOccurred（API18+）：进程内任意线程的未捕获异常。注意官方语义——
      // 观察者捕获后应用不再自动退出，故记录完成后按官方建议同步退出，保持「崩溃即退出」语义
      // （否则异常被吞、页面可能卡死在残破状态）。
      errorManager.on('globalErrorOccurred', (reason: errorManager.GlobalError): void => {
        this.recordGlobalError(reason);
        process.exit(-1);
      });
      // globalUnhandledRejectionDetected：未捕获的 Promise 拒绝（非致命，只记录不退出）
      errorManager.on('globalUnhandledRejectionDetected', (reason: errorManager.GlobalError): void => {
        this.recordGlobalError(reason);
      });
    } catch (e) {
      hilog.error(0x0000, TAG, '[CRASHGUARD] errorManager.on failed: %{public}s', JSON.stringify(e));
    }
  }

  /** 崩溃记录：写下次启动可见的标记 + 落盘崩溃日志（同步 IO：崩溃时刻不能依赖异步调度） */
  private recordGlobalError(err: Error): void {
    // §DIAG（2026-12-11）：异常也写进诊断缓冲（关闭时首行短路），
    // 这样用户导出的 JSONL 里能看到异常栈，而不只存在于沙箱 crash_logs/
    DiagBeacon.error(err.message ?? '', err.stack ?? '');
    try {
      const prefs: preferences.Preferences =
        preferences.getPreferencesSync(this.context, { name: 'tieba_diag' });
      prefs.putSync('crash_marker_ts', `${Date.now()}`);
      prefs.flush().catch((): void => {});
    } catch (_) { /* 标记失败尽力而为 */ }
    this.writeCrashLogFile(err);
  }

  /** 崩溃日志落盘（同步 IO：崩溃时刻不能再依赖异步调度），保留最近 3 份 */
  private writeCrashLogFile(err: Error): void {
    try {
      const dir: string = `${this.context.filesDir}/crash_logs`;
      try {
        fileIo.mkdirSync(dir, true);
      } catch (_) { /* 已存在 */ }
      const path: string = `${dir}/crash_${Date.now()}.log`;
      const f: fileIo.File =
        fileIo.openSync(path, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd,
          `ts=${Date.now()}\nname=${err.name ?? ''}\nmessage=${err.message ?? ''}\nstack=${err.stack ?? ''}\n`);
        // §DIAG（2026-12-11）：追加重启前的最近事件快照（同步写，崩溃时刻不能依赖异步）。
        // 关闭诊断时 crashSnapshot() 返回空串，行为与改造前完全一致。
        const snap: string = DiagBeacon.crashSnapshot();
        if (snap.length > 0) {
          fileIo.writeSync(f.fd, `\n--- diag tail (${DiagBeacon.size()} events, dropped=${DiagBeacon.dropped()}) ---\n${snap}`);
        }
      } finally {
        fileIo.closeSync(f);
      }
      // 只保留最近 3 份
      const names: string[] = fileIo.listFileSync(dir).filter((n: string): boolean => n.startsWith('crash_')).sort();
      while (names.length > 3) {
        try {
          fileIo.unlinkSync(`${dir}/${names.shift()}`);
        } catch (_) {
          break;
        }
      }
    } catch (e) { /* 崩溃记录失败不影响退出流程 */ }
  }

  /**
   * 系统内存压力回调（2026-09-29 稳定性批次）：分发到图片内存缓存与关注流待展示池收缩。
   * 纯后台逻辑，降低后台驻留被杀概率，零 UI 影响。
   */
  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    const lv: number = level as number;
    ImageCache.onSystemMemoryLevel(lv);
    const feed: FollowFeedStore | undefined = AppStorage.get<FollowFeedStore>('followFeedStore');
    if (feed) {
      feed.onSystemMemoryLevel(lv);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // 缓存 UIAbilityContext：Theme.setDarkMode 切换深色时要用它调 applicationContext.setColorMode(...)，
    // 让 Configuration.colorMode 跟随变化，官方槽位（Navigation title 的 systemMaterial、
    // $r('sys.color.font_primary') / $r('sys.color.icon_primary') 等系统反色资源）才会自动翻档。
    // 必须写在 loadContent 之前——页面 aboutToAppear 里就可能读取它。
    AppStorage.setOrCreate<common.UIAbilityContext>('abilityContext', this.context);
    // 冷启动分流：未完成新手引导 → 首页改载 Onboarding（引导页走完/跳过写 ONBOARDING_DONE
    // 后 replaceUrl 进 Index；设置-更多「新手指引」重放走 pushUrl/back，不经本分流）。
    // CacheManager 全异步，冷启动等不了 → 直接 getPreferencesSync 同步读（启动遮罩深色同款先例）。
    // 读失败按「已引导」处理走 Index（fail-open）：Index 内 privacyPhase 闸门仍兜住隐私合规语义。
    let startPage: string = 'pages/Index';
    try {
      const bootPrefs: preferences.Preferences = preferences.getPreferencesSync(this.context, { name: STORE_NAME });
      if (bootPrefs.getSync(CACHE_KEY.ONBOARDING_DONE, '0') !== '1') {
        startPage = 'pages/Onboarding';
      }
    } catch (routeError) {
      hilog.error(0x0000, TAG, 'Onboarding route check failed: %{public}s', JSON.stringify(routeError));
    }
    // 生产入口：Index.ets（五 Tab 宿主壳，首页/进吧/收藏/消息/我的）；首启未引导 → Onboarding
    windowStage.loadContent(startPage, async (err) => {
      if (err.code) {
        hilog.error(0x0000, TAG, 'Failed to load content: %{public}s', JSON.stringify(err));
        return;
      }
      try {
        const mainWindow: window.Window = await windowStage.getMainWindow();
        // 启动遮罩深色兜底（方案 B）：startWindow 由系统在应用进程外绘制，只能靠 resources/dark
        // 资源限定符跟随系统档（方案 A）；「应用内手动深色 + 系统浅色」场景系统无从得知，个别
        // 系统版本启动窗也可能不翻档。这里在窗口就绪后第一时间按持久化深色设置同步设主窗底色
        // （Theme.bg 深色档 #101114 / 浅色档 #F2F4F7），压缩遮罩消失→页面首帧之间的色差闪。
        // 注意：官方约束 setWindowBackgroundColor 必须在 loadContent 生效后调用，且为同步 void
        // 签名（无 Promise），故放在回调内 try/catch 兜底。同进度同步读 preferences（getPreferencesSync）。
        // 「关闭自动旋转」（阔直屏直板专用）冷启动取值容器：必须声明在下方 splash 的 try 块**外**，
        // 因为方向下发发生在该 try 之后（prefs 是块级作用域，出了块不可见）。
        // 取值失败 / 抛异常时保持 false = 允许旋转（安全方向，零回归）。
        let bootAutoRotateOff: boolean = false;
        try {
          const prefs: preferences.Preferences = preferences.getPreferencesSync(this.context, { name: STORE_NAME });
          const splashFollowSys: boolean = prefs.getSync(CACHE_KEY.FOLLOW_SYSTEM_DARK, '1') !== '0';
          const splashManualDark: boolean = prefs.getSync(CACHE_KEY.DARK_MODE, '0') === '1';
          // 借同一次同步读把「关闭自动旋转」开关也取出来（'1' = 已关闭自动旋转），供下方方向下发使用
          bootAutoRotateOff = prefs.getSync(CACHE_KEY.AUTO_ROTATE, '0') === '1';
          const splashSysDark: boolean =
            this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
          mainWindow.setWindowBackgroundColor((splashFollowSys ? splashSysDark : splashManualDark)
            ? '#101114' : '#F2F4F7');
        } catch (splashError) {
          hilog.error(0x0000, TAG, 'Splash window bg setup failed: %{public}s', JSON.stringify(splashError));
        }
        await mainWindow.setWindowLayoutFullScreen(true);
        // 阔直屏 / 大折叠展开态：解锁自动旋转（docs/TiebaPura阔直屏适配.md §2.4、docs/TiebaPura大折叠适配.md §三）。
        // module.json5 未锁方向（默认 unspecified 跟随系统自动旋转开关），而用户系统开关多半
        // 是关的 → 大屏形态下永远竖屏、横屏列数不可达。AUTO_ROTATION = 跟随重力、
        // 不受系统开关限制；非大屏设备（含折叠态）不进此分支，回归默认 unspecified 行为。
        if (isWideBarDevice() || isLargeFoldDevice()) {
          // 阔直屏**直板**额外受「关闭自动旋转」开关约束（设置-使用习惯，仅该形态显示该开关）：
          // 开关打开 → 显式锁 PORTRAIT；未打开 → AUTO_ROTATION（原行为）。
          // Pura X / Pura X Max 展开、大折叠展开都不在 isWideBarFlatDevice() 内 → 恒走 AUTO_ROTATION，
          // 与本次改动前逐字节一致。
          // 开关值取自上方 splash 段的同步读（bootAutoRotateOff）：UsageHabitsManager.init 在下方
          // await 才执行，若等它则窗口已按横屏渲染一帧，关闭旋转的设备会先横后竖地闪一下。
          const lockPortrait: boolean = isWideBarFlatDevice() && bootAutoRotateOff;
          const targetOrientation: window.Orientation = lockPortrait
            ? window.Orientation.PORTRAIT
            : window.Orientation.AUTO_ROTATION;
          mainWindow.setPreferredOrientation(targetOrientation).catch((err: Error) => {
            hilog.error(0x0000, TAG, 'setPreferredOrientation(%{public}s) failed: %{public}s',
              lockPortrait ? 'PORTRAIT' : 'AUTO_ROTATION', JSON.stringify(err));
          });
        }
        // 缓存主窗口：Theme.setDarkMode 切换深色时要同步状态栏内容色，避免每次异步 getLastWindow
        AppStorage.setOrCreate<window.Window>('mainWindow', mainWindow);
        // 初始化持久化深色设置到 AppStorage + 同步模块变量 + 同步状态栏内容色。
        // 注意：Configuration 的 setColorMode 已在 onCreate fire-and-forget 里做了，
        // 这里不再调 setColorMode，避免 setColorMode 异步窗口与 onConfigurationUpdate 竞态。
        await UsageHabitsManager.getInstance().init(this.context);
        // 收藏与表情同步：冷启动恢复配置（写 AppStorage 供设置页 @StorageLink 绑定）+
        // 注册数据变更观察 + 启动延迟触发一轮（已启用时，15s 后、受门禁/冷却约束）
        await FavSyncManager.getInstance().init();
        // 本地表情库：启动即初始化（独立 preferences store）——否则用户从未打开表情面板/
        // 管理页就直接触发同步时抛「LocalMemeStore 未初始化」整轮失败
        await LocalMemeStore.getInstance().init(this.context);
        const followSys: boolean = UsageHabitsManager.getInstance().isFollowSystemDark();
        const sysDark: boolean =
          this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
        const manualDark: boolean = UsageHabitsManager.getInstance().isDarkModeManual();
        const resolvedDark: boolean = followSys ? sysDark : manualDark;
        // 跟随系统：冷启动时把手动「深色模式」开关值同步为系统当前态（覆盖 App 关闭期间
        // 系统切过色的场景，保证 PersonalizedPage 的手动 toggle 显示与系统档一致）
        if (followSys && manualDark !== sysDark) {
          UsageHabitsManager.getInstance().setDarkModeManual(sysDark);
        }
        // 同步模块变量：让 Theme 自绘 tokens 与 Configuration 一致
        initDarkMode(resolvedDark);
        // 同步状态栏/导航栏内容色：避免 Configuration 已切到目标档但状态栏文字色仍按冷启动默认浅色档
        mainWindow.setWindowSystemBarProperties({
          statusBarColor: '#00000000',
          navigationBarColor: '#00000000',
          statusBarContentColor: resolvedDark ? '#FFFFFF' : '#1A1A1A',
          navigationBarContentColor: resolvedDark ? '#FFFFFF' : '#1A1A1A',
        }).catch((err: Error) => {
          hilog.error(0x0000, TAG, 'setWindowSystemBarProperties failed: %{public}s', JSON.stringify(err));
        });
        hilog.info(0x0000, TAG,
          'Cold start resolvedDark=%{public}s followSys=%{public}s sysDark=%{public}s manualDark=%{public}s',
          resolvedDark ? '1' : '0',
          followSys ? '1' : '0',
          sysDark ? '1' : '0',
          manualDark ? '1' : '0');
        // 兜底：冷启动时 UI 渲染（各 Tab aboutToAppear）可能先于本回调里的 initDarkMode 执行，
        // 导致 HomeTab/MineTab 等读到的 isDarkMode() 是旧 _globalIsDark=false，this.isDark 卡在浅色档。
        // 这里递增一次 darkTick 让所有 @StorageLink('darkTick') @Watch 监听者触发 onDarkTick
        // 重读 isDarkMode() → 同步到正确档。darkTick 此时已是 0/1，自增必触发 watch。
        AppStorage.setOrCreate<number>('darkTick', (AppStorage.get<number>('darkTick') ?? 0) + 1);
        hilog.info(0x0000, TAG, 'Immersive window configured');
      } catch (windowError) {
        hilog.error(0x0000, TAG, 'Immersive window setup failed: %{public}s', JSON.stringify(windowError));
      }
      hilog.info(0x0000, TAG, 'Succeeded in loading content');
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(0x0000, TAG, 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(0x0000, TAG, 'Ability onForeground');
  }

  /**
   * 系统配置变化回调：用户在系统控制中心切换深色模式时触发。
   *
   * **只读不写**！绝不调 setColorMode —— 在此回调里调 setColorMode 是反向拉回 / 重入循环的最大来源：
   * - 用户主动切色触发 setColorMode(DARK) → 异步窗口内 onConfigurationUpdate 触发 → 回调里
   *   newConfig.colorMode 仍是旧值 LIGHT → 调 setColorMode(LIGHT) 把档位反向拉回
   * - 系统 Configuration 已变 LIGHT（onConfigurationUpdate 收到的就是新值），官方槽位自动按 LIGHT
   *   渲染——不需要再调 setColorMode
   *
   * 此回调只做两件事：
   * 1. 同步 _globalIsDark 模块变量（Theme.syncDarkFromConfig），让 Theme 自绘 tokens 跟档
   * 2. 递增 darkTick 触发所有监听 darkTick 的页面 @StorageLink('darkTick') watch 翻 @State isDark
   *
   * 不跟随系统分支：用户在 ForumsTab/我的/月亮钮切过色（已写 setFollowSystemDark(false)），
   * 直接 return —— App 已锁在手动态，不再响应系统切色（这也是 HarmonyOS setColorMode 写死后的正常行为）。
   */
  onConfigurationUpdate(newConfig: Configuration): void {
    try {
      const followSys: boolean = AppStorage.get<boolean>('appFollowSystemDark') ?? true;
      if (!followSys) {
        // 手动档对账自愈：系统上报的 colorMode 为明确的 LIGHT/DARK 且与持久化手动档矛盾时，
        // 说明系统侧把应用级 colorMode 冲回了系统档（概率性，某些配置事件触发——表现为手动深色下
        // $r('sys.color.font_primary') 等系统反色资源突然变浅色档黑字）。重新下发手动档纠正。
        // 目标值取持久化手动档（固定值、不从 newConfig 推导），不存在「反向拉回」；纠正触发的
        // 下一次回调里两者已一致，幂等收敛。_globalIsDark 不动（应用内状态本来就没变，darkTick 不发）。
        const rawCfg: number | undefined = newConfig.colorMode;
        const cfgDark: boolean | null =
          rawCfg === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ? true :
            (rawCfg === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT ? false : null);
        if (cfgDark !== null) {
          const manualDark: boolean = UsageHabitsManager.getInstance().isDarkModeManual();
          if (cfgDark !== manualDark) {
            this.context.getApplicationContext().setColorMode(manualDark
              ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
              : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
            hilog.info(0x0000, TAG, 'Reassert manual colorMode=%{public}s (system reverted it)',
              manualDark ? 'DARK' : 'LIGHT');
          }
        }
        hilog.info(0x0000, TAG, 'Configuration update ignored: followSys=OFF (locked to manual)');
        return;
      }
      // newConfig.colorMode 可能为 undefined（系统 Configuration 变化可能不是色模态），
      // undefined 一律按 LIGHT 处理
      const rawColorMode: number | undefined = newConfig.colorMode;
      const sysDark: boolean =
        rawColorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      // 色模未变早退（2026-09-18 旋转丝滑）：横竖屏旋转同样是 Configuration 变化、同样走进本回调，
      // 但 colorMode 根本没动——下游的系统栏重绘 / 窗口底色重绘 / darkTick 全页广播纯属白做。
      // 条件只说「有明确值且与上次一致」：undefined（非色模态的配置变化）仍走老路径，不存在漏切色。
      // ⚠️ 位置必须在上面 followSys=ON 已通过之后、且不能上移到那条 return 之前——!followSys 分支里
      // 是「手动档对账自愈」（系统把应用级 colorMode 冲回系统档时重新下发手动档），有独立修复职责，
      // 挡住它会让「应用内手动深色被系统拉回浅色」的 bug 复发。
      if (rawColorMode !== undefined && rawColorMode === this.lastColorMode) {
        hilog.info(0x0000, TAG, 'Configuration update skipped: colorMode unchanged (%{public}s)',
          String(rawColorMode));
        return;
      }
      hilog.info(0x0000, TAG,
        'Configuration update colorMode=%{public}s, followSys=ON, sysDark=%{public}s',
        String(rawColorMode), sysDark ? '1' : '0');
      // 1. 同步 _globalIsDark 模块变量（Theme 自绘 tokens 立即跟档）
      syncDarkFromConfig(sysDark);
      // 1.5 跟随系统期间，把手动「深色模式」开关值同步为系统当前态：
      //     系统进深色 → 自动打开「深色模式」开关；系统退深色 → 自动关闭。
      //     这样 PersonalizedPage 的「深色模式」toggle（@StorageLink('appDarkMode')）实时反映
      //     系统档位，且后续用户关掉「跟随系统」时手动档已等于当前系统态、不发生跳色。
      //     幂等短路：仅当 manual 值与系统态不一致时才写（setDarkModeManual 只写 AppStorage +
      //     持久化，不调 setColorMode，无重入风险）。
      if (UsageHabitsManager.getInstance().isDarkModeManual() !== sysDark) {
        UsageHabitsManager.getInstance().setDarkModeManual(sysDark);
      }
      // ⚠️ 不要在 onConfigurationUpdate 里调 setColorMode —— 这是「跟随系统档」架构的关键：
      //   跟随系统档要求 Application Configuration 永远保持 COLOR_MODE_NOT_SET（系统档驱动），
      //   系统切色时 Configuration 自动跟档，顶栏 systemMaterial / $r('sys.color.font_primary') 自动翻档。
      //   一旦在此调 setColorMode(DARK/LIGHT)，Configuration 被写死 + 「已锁死」标记让
      //   后续 onConfigurationUpdate 静默，系统切色不响应。
      // 2. 同步状态栏/导航栏内容色（冷启动时按 resolvedDark 设过色，后续系统切色时必须重设，
      //    否则状态栏文字色卡在冷启动档——黑字配深色背景几乎看不清）
      const mainWindow = AppStorage.get<window.Window>('mainWindow');
      if (mainWindow) {
        mainWindow.setWindowSystemBarProperties({
          statusBarColor: '#00000000',
          navigationBarColor: '#00000000',
          statusBarContentColor: sysDark ? '#FFFFFF' : '#1A1A1A',
          navigationBarContentColor: sysDark ? '#FFFFFF' : '#1A1A1A',
        }).catch((err: Error) => {
          hilog.error(0x0000, TAG, 'setWindowSystemBarProperties in onConfigurationUpdate failed: %{public}s',
            JSON.stringify(err));
        });
        // 窗口底色跟档：setWindowBackgroundColor 显式设过底色后不再自动跟随资源翻档，
        // 系统切色时这里按系统档重设（手动档切换由 Theme.setDarkMode 负责，不走此处）。
        // 同步 void 签名，异常由外层 try/catch 兜底
        mainWindow.setWindowBackgroundColor(sysDark ? '#101114' : '#F2F4F7');
      }
      // 3. 递增 darkTick 触发所有监听 darkTick 的页面 @StorageLink('darkTick') watch 翻 @State isDark
      AppStorage.setOrCreate<number>('darkTick', (AppStorage.get<number>('darkTick') ?? 0) + 1);
      // 色模记账放在全部工作完成之后（2026-09-18）：仅当系统给出明确色模时记录，undefined 不覆盖旧记录；
      // 若上面任一步抛异常（走 catch），此处不执行 → 下次同色模仍会完整重跑，不存在「记了账却没干成」。
      if (rawColorMode !== undefined) {
        this.lastColorMode = rawColorMode;
      }
    } catch (e) {
      hilog.error(0x0000, TAG, 'onConfigurationUpdate failed: %{public}s', JSON.stringify(e));
    }
  }

  onBackground(): void {
    hilog.info(0x0000, TAG, 'Ability onBackground');
    // §FLUSHQ：退后台时把防抖窗口内未落盘的缓存写入强制刷盘（300ms 内的写入不丢）
    CacheManager.getInstance().flushNow();
    // 收藏与表情同步：有待执行的变更防抖 → 立即同步一次（fire-and-forget，受门禁/冷却约束）
    FavSyncManager.getInstance().onBackground();
    // §P0-2：把 FSTAT 环形缓冲落盘（filesDir/perf_trace.log），解决 hilog 窗口期太短
    // 抓不全滚动期日志的问题；同时打印一次回捞命令，用户可直接 hdc file recv 取回。
    PerfTrace.logPullHint(this.context);
    PerfTrace.flush(this.context);
  }
}
