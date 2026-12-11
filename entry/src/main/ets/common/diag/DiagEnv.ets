/*
 * TiebaPura - 诊断日志：环境信息采集
 *
 * 复用 `common/Theme.ets` 的形态判定（isWideBarDevice / isWideFormDevice / isLargeFoldDevice），
 * 不重复实现判定逻辑。窗口宽高由页面 onAreaChange 通过 `updateWindow` 回填（导出时取最新值）。
 */

import { deviceInfo } from '@kit.BasicServicesKit';
import { display } from '@kit.ArkUI';
import { bundleManager } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { isWideBarDevice, isWideFormDevice, isLargeFoldDevice } from '../Theme';
import { DiagEnvInfo, DIAG_TAG } from './DiagTypes';

export class DiagEnv {
  private static winW: number = 0;
  private static winH: number = 0;
  private static bootTs: number = Date.now();
  /** 屏宽 / 高 / 密度（vp），首次采集后缓存 */
  private static screenW: number = 0;
  private static screenH: number = 0;
  private static density: number = 0;
  private static appVer: string = '';

  /** 页面 onAreaChange 回填窗口尺寸（vp） */
  static updateWindow(w: number, h: number): void {
    if (w > 0 && h > 0) {
      DiagEnv.winW = w;
      DiagEnv.winH = h;
    }
  }

  static getWindowW(): number {
    return DiagEnv.winW;
  }

  static getWindowH(): number {
    return DiagEnv.winH;
  }

  private static ensureScreen(): void {
    if (DiagEnv.screenW > 0) {
      return;
    }
    try {
      const d: display.Display = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      DiagEnv.density = density;
      DiagEnv.screenW = d.width / density;
      DiagEnv.screenH = d.height / density;
    } catch (e) {
      hilog.warn(0x0000, DIAG_TAG, '[DIAG] screen probe failed: %{public}s', JSON.stringify(e));
    }
  }

  private static ensureAppVer(): void {
    if (DiagEnv.appVer.length > 0) {
      return;
    }
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      DiagEnv.appVer = info.versionName;
    } catch (e) {
      DiagEnv.appVer = 'unknown';
    }
  }

  /** 采集当前环境快照 */
  static collect(): DiagEnvInfo {
    DiagEnv.ensureScreen();
    DiagEnv.ensureAppVer();
    const info: DiagEnvInfo = {
      model: deviceInfo.marketName ?? '',
      productModel: deviceInfo.productModel ?? '',
      api: deviceInfo.sdkApiVersion,
      app: DiagEnv.appVer,
      w: Math.round(DiagEnv.screenW),
      h: Math.round(DiagEnv.screenH),
      density: Math.round(DiagEnv.density * 100) / 100,
      winW: Math.round(DiagEnv.winW),
      winH: Math.round(DiagEnv.winH),
      landscape: DiagEnv.winW > DiagEnv.winH,
      wideBar: isWideBarDevice(),
      wideForm: isWideFormDevice(),
      largeFold: isLargeFoldDevice(),
      bootTs: DiagEnv.bootTs
    };
    return info;
  }

  /** 文件首行（含 dropped 统计，便于判断是否被环形覆盖） */
  static headLine(dropped: number, level: number): string {
    const env: DiagEnvInfo = DiagEnv.collect();
    const head: string = JSON.stringify(env);
    // 在 env 行尾部补导出元信息（保持单行 JSON 合法）
    const extra: string = `"dropped":${dropped},"level":${level}`;
    return head.length > 2
      ? `${head.substring(0, head.length - 1)},"${'dropped'}":${dropped},"level":${level}}`
      : `{${extra}}`;
  }
}
