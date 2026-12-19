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

import { Theme, Spacing, Radius, isDarkMode, ImmBlur, ImmMaterial, MaterialManager, fs, tabletTopFadeStop } from '../common/Theme';
import { DiagBeacon } from '../common/diag/DiagBeacon';
import { DiagLevel } from '../common/diag/DiagTypes';
import { common, Want, bundleManager } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { picker, fileIo } from '@kit.CoreFileKit';

/**
 * 设置 - 更多（2026-09-20 新建）。
 * 原「帖子极速开启」开关已于 2026-12-06 随该功能整体移除（feed 预取链路一并删除）。
 * 2026-12-06：新增「新手指引」行——pushUrl 重放首次启动引导页（pages/Onboarding），
 * 走完/跳过由引导页 router.back() 返回本页；重放不重置隐私同意状态。
 * 2026-12-18：新增「开源致谢」行——pushUrl 打开 pages/OssLicenses（开源引用与致谢页）。
 * 2026-12-19：新增「问题反馈」行——浏览器打开 GitHub Issues 新建页（预填设备与版本模板），
 * 并用 Toast 提示报障三要素（版本/复现步骤/诊断日志），补回 12-18 之前缺失的反馈入口。
 */
@Entry
@Component
struct SettingsMorePage {
  @State isDark: boolean = isDarkMode();
  @StorageLink('fontScale') fontScale: number = 1.0;
  /** 页面可见时自增，强制组件重建使字号实时生效 */
  @State fontSizeTick: number = 0;

  // ===== 诊断日志（2026-12-11，方案见 docs/03-performance/诊断日志采集与导出方案.md）=====
  @State diagOn: boolean = false;
  /** 0 = 标准，1 = 详细 */
  @State diagLevel: number = 0;
  @State diagCount: number = 0;
  @State diagBytes: number = 0;
  /** 上次导出的提示（路径 / 错误） */
  @State diagMsg: string = '';
  /** 上次异常退出的时间戳（非空则提示导出） */
  @State crashPending: string = '';
  private diagTimer: number = -1;

  onPageShow(): void {
    this.fontSizeTick++;
    this.syncDiagState();
    this.startDiagTimer();
  }

  onPageHide(): void {
    this.stopDiagTimer();
  }

  aboutToAppear(): void {
    MaterialManager.init();
    this.isDark = isDarkMode();
    this.syncDiagState();
  }

  aboutToDisappear(): void {
    this.stopDiagTimer();
  }

  /** 同步诊断状态（开关 / 级别 / 条数 / 体积 / 崩溃待提示） */
  private syncDiagState(): void {
    this.diagOn = DiagBeacon.enabled;
    this.diagLevel = DiagBeacon.level === DiagLevel.Detailed ? 1 : 0;
    this.diagCount = DiagBeacon.size();
    this.diagBytes = DiagBeacon.byteSize();
    DiagBeacon.readCrashPending().then((ts: string): void => {
      this.crashPending = ts;
    }).catch((): void => {
    });
  }

  /** 页面可见时每秒刷新条数 / 体积（离开页面即停，避免无谓定时器） */
  private startDiagTimer(): void {
    this.stopDiagTimer();
    this.diagTimer = setInterval((): void => {
      this.diagCount = DiagBeacon.size();
      this.diagBytes = DiagBeacon.byteSize();
    }, 1000);
  }

  private stopDiagTimer(): void {
    if (this.diagTimer !== -1) {
      clearInterval(this.diagTimer);
      this.diagTimer = -1;
    }
  }

  private bytesText(n: number): string {
    if (n < 1024) {
      return `${n} B`;
    }
    if (n < 1024 * 1024) {
      return `${(n / 1024).toFixed(1)} KB`;
    }
    return `${(n / (1024 * 1024)).toFixed(2)} MB`;
  }

  /**
   * 导出诊断日志：生成 JSONL → 系统文件选择器（DocumentViewPicker）让用户存到「下载」。
   * 沙箱路径用户拿不到，所以**必须**走 Picker（方案 §8）。
   * Picker 取消/失败时不抛错、不清空缓冲（下次还能导）。
   */
  private exportDiag(): void {
    // 先取内容但**不清空**（用户可能在 Picker 里取消，取消后数据必须还在）
    const content: string = DiagBeacon.peekJsonl();
    if (content.length === 0) {
      this.getUIContext().getPromptAction().showToast({
        message: '暂无日志：请确认开关已开启，操作复现问题后再导出'
      });
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const docPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
    const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    options.newFileNames = [DiagBeacon.suggestFileName()];
    docPicker.save(options).then((uris: string[]): void => {
      if (!uris || uris.length === 0) {
        // 用户取消：不清空缓冲，数据保留
        this.getUIContext().getPromptAction().showToast({ message: '已取消导出，日志仍保留' });
        this.syncDiagState();
        return;
      }
      try {
        const f: fileIo.File = fileIo.openSync(uris[0],
          fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
        try {
          fileIo.writeSync(f.fd, content);
        } finally {
          fileIo.closeSync(f);
        }
        // 写盘成功后才清空缓冲
        DiagBeacon.consume();
        this.diagMsg = `已导出（缓冲已清空）：${uris[0]}`;
        this.syncDiagState();
        this.getUIContext().getPromptAction().showToast({ message: '日志已保存，可直接发送给开发者' });
      } catch (e) {
        this.diagMsg = `写入失败（数据已保留）：${(e as Error).message ?? ''}`;
        this.getUIContext().getPromptAction().showToast({ message: '写入失败，请换个位置重试' });
      }
    }).catch((e: Error): void => {
      this.diagMsg = `导出取消/失败（数据已保留）：${e.message ?? ''}`;
      this.syncDiagState();
    });
  }

  /**
   * 打开问题反馈：跳 GitHub Issues 新建页，URL 预填设备/版本模板（用户不用手打环境信息），
   * 标题约束为「[Bug] 」开头提示用户补一句现象；正文预置复现步骤/期望/实际占位。
   * 打开前 Toast 提示报障三要素（版本 / 复现步骤 / 诊断日志），引导先开诊断日志复现再导出。
   * 不能直传系统信息给服务端——只把用户可公开的系统版本拼进 URL（不含账号/设备序列号）。
   */
  private openFeedback(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (!ctx) {
      this.getUIContext().getPromptAction().showToast({ message: '打开失败，请稍后重试' });
      return;
    }
    let ver: string = '';
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      ver = `${info.versionName}（${info.versionCode}）`;
    } catch (e) {
      ver = '未知';
    }
    const model: string = `${deviceInfo.marketName ?? deviceInfo.productModel ?? ''}`.trim() || '未知';
    const api: string = `${deviceInfo.sdkApiVersion ?? ''}`;
    const where: string = 'HarmonyOS';
    const title: string = '【请简述问题】';
    const body: string = [
      '### 问题描述',
      '（发生了什么？哪一步出的问题？）',
      '',
      '### 复现步骤',
      '1. ',
      '2. ',
      '3. ',
      '',
      '### 期望结果 / 实际结果',
      '期望：',
      '实际：',
      '',
      '### 环境信息（自动填充，无需修改）',
      `- 版本：v${ver}`,
      `- 设备：${model}（${where}，API ${api}）`,
      '',
      '### 诊断日志',
      '建议先在「设置 → 更多 → 诊断日志」开启采集，复现问题后导出 JSONL，拖入本 Issue 附件。'
    ].join('\n');
    const url: string = 'https://github.com/a307608689-afk/TiebaPura/issues/new'
      + '?title=' + encodeURIComponent(title)
      + '&body=' + encodeURIComponent(body);
    const want: Want = { uri: url, action: 'ohos.want.action.viewData', type: 'text/plain' };
    this.getUIContext().getPromptAction().showToast({
      message: '报障请附：①应用版本 ②复现步骤 ③诊断日志（设置→更多→诊断日志导出）'
    });
    ctx.startAbility(want).catch((): void => {
      this.getUIContext().getPromptAction().showToast({ message: '浏览器打开失败，请手动访问 GitHub Issues' });
    });
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 内容层：全屏沉浸滚动（参数同 UsageHabitsPage / Settings 范式）
      Scroll() {
        Column({ space: Spacing.sm }) {
          // 预留顶栏高度的初始间距
          Column()
            .width('100%')
            .height(90)

          // 「新手指引」：立即重放引导页（冷启动分流只认 ONBOARDING_DONE，重放不经分流）
          Row({ space: Spacing.md }) {
            SymbolGlyph($r('sys.symbol.book_pages'))
              .fontColor([Theme.brand()])
              .fontSize(fs(22, this.fontScale))

            Column({ space: 2 }) {
              Text('新手指引')
                .fontSize(fs(16, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textPrimary(this.isDark))
              Text('重新播放首次启动的新手指引（含隐私须知与个性化设置）')
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              .margin({ left: Spacing.xs })

            Text('重看')
              .fontSize(fs(14, this.fontScale))
              .fontColor(Theme.textSecondary(this.isDark))

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontColor([$r('sys.color.icon_secondary')])
              .fontSize(fs(18, this.fontScale))
          }
            .width('100%')
            .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
            .backgroundColor(Theme.bgCard(this.isDark))
            .borderRadius(Radius.lg)
            .accessibilityText('新手指引，重看')
            .onClick(() => {
              this.getUIContext().getRouter().pushUrl({ url: 'pages/Onboarding' }).catch(() => {
                this.getUIContext().getPromptAction().showToast({ message: '新手指引打开失败，请稍后重试' });
              });
            })

          // 「开源致谢」：打开开源引用与致谢页（项目清单 + 协议兼容性说明，2026-12-18）
          Row({ space: Spacing.md }) {
            SymbolGlyph($r('sys.symbol.doc'))
              .fontColor([Theme.brand()])
              .fontSize(fs(22, this.fontScale))

            Column({ space: 2 }) {
              Text('开源致谢')
                .fontSize(fs(16, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textPrimary(this.isDark))
              Text('本应用的开源协议与所参考的开源项目清单，点击项目卡片可在浏览器打开仓库')
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              .margin({ left: Spacing.xs })

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontColor([$r('sys.color.icon_secondary')])
              .fontSize(fs(18, this.fontScale))
          }
            .width('100%')
            .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
            .backgroundColor(Theme.bgCard(this.isDark))
            .borderRadius(Radius.lg)
            .accessibilityText('开源致谢，查看开源引用与致谢页')
            .onClick(() => {
              this.getUIContext().getRouter().pushUrl({ url: 'pages/OssLicenses' }).catch(() => {
                this.getUIContext().getPromptAction().showToast({ message: '开源致谢页打开失败，请稍后重试' });
              });
            })

          // 「问题反馈」：GitHub Issues 新建页（预填设备/版本模板，2026-12-19）
          Row({ space: Spacing.md }) {
            SymbolGlyph($r('sys.symbol.paperplane'))
              .fontColor([Theme.brand()])
              .fontSize(fs(22, this.fontScale))

            Column({ space: 2 }) {
              Text('问题反馈')
                .fontSize(fs(16, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textPrimary(this.isDark))
              Text('遇到问题或有建议，到 GitHub Issues 提交（自动填入版本与设备信息，可附诊断日志）')
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              .margin({ left: Spacing.xs })

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontColor([$r('sys.color.icon_secondary')])
              .fontSize(fs(18, this.fontScale))
          }
            .width('100%')
            .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
            .backgroundColor(Theme.bgCard(this.isDark))
            .borderRadius(Radius.lg)
            .accessibilityText('问题反馈，到 GitHub Issues 提交问题')
            .onClick(() => {
              this.openFeedback();
            })

          // ===== 诊断（2026-12-11）=====
          Text('诊断')
            .fontSize(fs(13, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
            .width('100%')
            .padding({ left: Spacing.sm, top: Spacing.sm })

          // 开关行 + 级别 + 状态 + 操作
          Column({ space: Spacing.sm }) {
            Row({ space: Spacing.md }) {
              SymbolGlyph($r('sys.symbol.ellipsis_circle'))
                .fontColor([Theme.brand()])
                .fontSize(fs(22, this.fontScale))

              Column({ space: 2 }) {
                Text('诊断日志')
                  .fontSize(fs(16, this.fontScale))
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Theme.textPrimary(this.isDark))
                Text('开启后记录性能与异常数据，复现问题后导出给开发者；30 分钟自动关闭')
                  .fontSize(fs(12, this.fontScale))
                  .fontColor(Theme.textSecondary(this.isDark))
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                .margin({ left: Spacing.xs })

              Toggle({ type: ToggleType.Switch, isOn: this.diagOn })
                .selectedColor(Theme.brand())
                .onChange((on: boolean): void => {
                  this.diagOn = on;
                  DiagBeacon.setEnabled(on).then((): void => {
                    this.syncDiagState();
                  }).catch((): void => {
                  });
                })
            }
            .width('100%')
            .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.sm })

            // 采集级别：标准 / 详细（保留已有数据，只改后续上限）
            Row({ space: Spacing.sm }) {
              Text('采集级别')
                .fontSize(fs(14, this.fontScale))
                .fontColor(Theme.textPrimary(this.isDark))
                .layoutWeight(1)
              Text('标准')
                .fontSize(fs(13, this.fontScale))
                .fontWeight(this.diagLevel === 0 ? FontWeight.Bold : FontWeight.Normal)
                .fontColor(this.diagLevel === 0 ? Theme.brand() : Theme.textSecondary(this.isDark))
                .padding({ left: Spacing.sm, right: Spacing.sm, top: 4, bottom: 4 })
                .onClick((): void => {
                  this.diagLevel = 0;
                  DiagBeacon.setLevel(DiagLevel.Standard).then((): void => {
                    this.syncDiagState();
                  }).catch((): void => {
                  });
                })
              Text('详细')
                .fontSize(fs(13, this.fontScale))
                .fontWeight(this.diagLevel === 1 ? FontWeight.Bold : FontWeight.Normal)
                .fontColor(this.diagLevel === 1 ? Theme.brand() : Theme.textSecondary(this.isDark))
                .padding({ left: Spacing.sm, right: Spacing.sm, top: 4, bottom: 4 })
                .onClick((): void => {
                  this.diagLevel = 1;
                  DiagBeacon.setLevel(DiagLevel.Detailed).then((): void => {
                    this.syncDiagState();
                  }).catch((): void => {
                  });
                })
            }
            .width('100%')
            .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.sm })

            // 状态行
            Row() {
              Text(`已记录 ${this.diagCount} 条 · ${this.bytesText(this.diagBytes)}${this.diagOn ? '' : ' · 未开启'}`)
                .fontSize(fs(12, this.fontScale))
                .fontColor(Theme.textTertiary(this.isDark))
                .layoutWeight(1)
            }
            .width('100%')
            .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.xs })

            // 上次异常退出提示
            if (this.crashPending.length > 0) {
              Text(`⚠ 检测到上次异常退出（${this.crashPending}），建议导出日志后反馈`)
                .fontSize(fs(12, this.fontScale))
                .fontColor(Theme.brand())
                .width('100%')
                .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.xs })
            }

            // 操作：导出 / 清除
            Row({ space: Spacing.sm }) {
              Button('导出日志')
                .fontSize(fs(14, this.fontScale))
                .layoutWeight(1)
                .backgroundColor(Theme.brand())
                .fontColor(Color.White)
                .onClick((): void => {
                  this.exportDiag();
                })
              Button('清除')
                .fontSize(fs(14, this.fontScale))
                .layoutWeight(1)
                .backgroundColor(Theme.segGlass(this.isDark, false))
                .fontColor(Theme.textSecondary(this.isDark))
                .onClick((): void => {
                  DiagBeacon.clear();
                  this.syncDiagState();
                })
            }
            .width('100%')
            .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.md })

            if (this.diagMsg.length > 0) {
              Text(this.diagMsg)
                .fontSize(fs(11, this.fontScale))
                .fontColor(Theme.textTertiary(this.isDark))
                .width('100%')
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.sm })
            }
          }
          .width('100%')
          .backgroundColor(Theme.bgCard(this.isDark))
          .borderRadius(Radius.lg)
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

      // 悬浮沉浸顶栏（透明底，内容可穿过；参数同 UsageHabitsPage）
      this.TopBar()
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.bg(this.isDark))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 悬浮沉浸顶栏（透明底，内容可穿过；参数同 UsageHabitsPage / Settings） */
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

      Text('更多')
        .fontSize(fs(18, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
    }
    .width('100%')
    .padding({ left: Spacing.lg, right: Spacing.lg, top: 44, bottom: 10 })
    .backgroundColor(Color.Transparent)
    .zIndex(14)
  }

  /** 渐变沉浸遮罩：顶部渐显（同 UsageHabitsPage / Settings 范式） */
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
