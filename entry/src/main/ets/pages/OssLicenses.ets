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
import { common, Want } from '@kit.AbilityKit';

/**
 * 开源引用与致谢（2026-12-18 新建）。
 * 内容与 README「参考与致谢」表保持一致：本工程为独立重写实现，仅参考下列公开项目的
 * 接口路径、协议字段模型与交互设计，未复制其源代码、字节码、UI 资源或签名材料。
 * 后续增删项目只改 OSS_ITEMS 数组，不动布局。
 */
interface OssItem {
  name: string;
  /** 协议名；未声明协议的项目传「未声明」 */
  license: string;
  /** 是否声明了开源协议（false 时卡片附「仅作对照参考、未复制文件」说明） */
  licenseDeclared: boolean;
  /** 参考内容说明 */
  usage: string;
  /** 仓库地址（可点击，拉起浏览器） */
  repo: string;
}

const REPO_PURAPURA: string = 'https://github.com/a307608689-afk/TiebaPura';

/** 致谢清单：与 README「参考与致谢」表一致（另补 tieba-lite-harmony，代码注释中多次作为协议对照） */
const OSS_ITEMS: OssItem[] = [
  {
    name: 'TiebaLite',
    license: 'GPL-3.0',
    licenseDeclared: true,
    usage: '贴吧接口路径、Protobuf 字段模型、用户信息页交互范式',
    repo: 'https://github.com/HuanCheng65/TiebaLite'
  },
  {
    name: 'aiotieba',
    license: 'The Unlicense',
    licenseDeclared: true,
    usage: '接口公共参数、签名算法、请求 / 响应结构对照',
    repo: 'https://github.com/Starry-OvO/aiotieba'
  },
  {
    name: 'tbclient.protobuf',
    license: '未声明',
    licenseDeclared: false,
    usage: 'Protobuf 消息定义的结构性参照（仅供比对，未复制文件）',
    repo: 'https://github.com/n0099/tbclient.protobuf'
  },
  {
    name: 'tieba-lite-harmony',
    license: '未声明（声明仅供学习交流）',
    licenseDeclared: false,
    usage: '同代 HarmonyOS 客户端的字段语义与双协议兼容对照',
    repo: 'https://github.com/137458/tieba-lite-harmony'
  }
];

@Entry
@Component
struct OssLicensesPage {
  @State isDark: boolean = isDarkMode();
  @StorageLink('fontScale') fontScale: number = 1.0;
  /** 页面可见时自增，强制组件重建使字号实时生效 */
  @State fontSizeTick: number = 0;

  onPageShow(): void {
    this.fontSizeTick++;
  }

  aboutToAppear(): void {
    MaterialManager.init();
    this.isDark = isDarkMode();
  }

  /** 用浏览器打开仓库地址（写法同 Settings/Index 的隐私政策跳转） */
  private openRepo(url: string): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const want: Want = { uri: url, action: 'ohos.want.action.viewData', type: 'text/plain' };
    ctx.startAbility(want).catch((): void => {
      this.getUIContext().getPromptAction().showToast({ message: '浏览器打开失败，请手动访问该地址' });
    });
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 内容层：全屏沉浸滚动（参数同 SettingsMore 范式）
      Scroll() {
        Column({ space: Spacing.sm }) {
          // 预留顶栏高度的初始间距
          Column()
            .width('100%')
            .height(90)

          // ===== 总声明 =====
          Column({ space: Spacing.sm }) {
            Text('开源引用与致谢')
              .fontSize(fs(18, this.fontScale))
              .fontWeight(FontWeight.Bold)
              .fontColor(Theme.textPrimary(this.isDark))
              .width('100%')

            Text('本应用 TiebaPura 是非官方的第三方百度贴吧客户端，以 GNU GPL v3.0 协议开源发布。')
              .fontSize(fs(13, this.fontScale))
              .fontColor(Theme.textSecondary(this.isDark))
              .width('100%')

            Text('本工程为独立重写实现，仅参考下列公开项目的接口路径、协议字段模型与交互设计，未复制其源代码、字节码、UI 资源或签名材料。感谢原作者与社区的公开工作。')
              .fontSize(fs(13, this.fontScale))
              .fontColor(Theme.textSecondary(this.isDark))
              .width('100%')
          }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
            .backgroundColor(Theme.bgCard(this.isDark))
            .borderRadius(Radius.lg)

          // 本项目源码仓库入口
          Row({ space: Spacing.md }) {
            SymbolGlyph($r('sys.symbol.doc'))
              .fontColor([Theme.brand()])
              .fontSize(fs(22, this.fontScale))

            Column({ space: 2 }) {
              Text('TiebaPura · 本应用源码')
                .fontSize(fs(16, this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor(Theme.textPrimary(this.isDark))
              Text('GNU GPL v3.0 · github.com/a307608689-afk/TiebaPura')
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
            .accessibilityText('本应用源码仓库，点击在浏览器打开')
            .onClick((): void => {
              this.openRepo(REPO_PURAPURA);
            })

          // ===== 参考与致谢项目列表 =====
          Text('参考项目')
            .fontSize(fs(13, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
            .width('100%')
            .padding({ left: Spacing.sm, top: Spacing.sm })

          ForEach(OSS_ITEMS, (item: OssItem) => {
            Column({ space: Spacing.xs }) {
              Row({ space: Spacing.sm }) {
                Text(item.name)
                  .fontSize(fs(16, this.fontScale))
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Theme.textPrimary(this.isDark))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })

                Text(item.license)
                  .fontSize(fs(11, this.fontScale))
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Theme.brand())
                  .padding({ left: Spacing.sm, right: Spacing.sm, top: 3, bottom: 3 })
                  .backgroundColor(Theme.segGlass(this.isDark, false))
                  .borderRadius(Radius.full)
              }
                .width('100%')

              Text(item.usage)
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
                .width('100%')

              if (!item.licenseDeclared) {
                Text('该项目未声明开源协议：本工程仅作协议字段的结构性对照参考，未复制其文件或代码。')
                  .fontSize(fs(11, this.fontScale))
                  .fontColor(Theme.textTertiary(this.isDark))
                  .width('100%')
              }

              Row({ space: 4 }) {
                Text(item.repo.replace('https://', ''))
                  .fontSize(fs(12, this.fontScale))
                  .fontColor(Theme.brand())
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })

                SymbolGlyph($r('sys.symbol.chevron_right'))
                  .fontColor([Theme.brand()])
                  .fontSize(fs(14, this.fontScale))
              }
                .width('100%')
                .padding({ top: 4 })
                .accessibilityText(`${item.name} 仓库，点击在浏览器打开`)
                .onClick((): void => {
                  this.openRepo(item.repo);
                })
            }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
              .backgroundColor(Theme.bgCard(this.isDark))
              .borderRadius(Radius.lg)
          }, (item: OssItem) => item.name)

          // ===== 合规说明 =====
          Text('协议兼容性说明')
            .fontSize(fs(13, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
            .width('100%')
            .padding({ left: Spacing.sm, top: Spacing.sm })

          Column({ space: Spacing.sm }) {
            this.ComplianceRow('TiebaLite 与本应用同为 GPL-3.0：仅参考其公开设计与字段模型，并以 ArkTS 重新实现，授权链条完整、无歧义。')
            this.ComplianceRow('aiotieba 采用 The Unlicense（公有领域），与 GPL-3.0 完全兼容。')
            this.ComplianceRow('未声明协议的项目仅作结构性对照参考，不构成代码复制；如后续需要引入其代码，将先取得对应授权。')
            this.ComplianceRow('本应用与百度公司无关；贴吧接口属第三方服务，接口可用性与风控以百度实际规则为准。')
          }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.md, bottom: Spacing.md })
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

      // 悬浮沉浸顶栏（透明底，内容可穿过；参数同 SettingsMore）
      this.TopBar()
    }
      .width('100%')
      .height('100%')
      .backgroundColor(Theme.bg(this.isDark))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 合规说明行（小圆点 + 文本） */
  @Builder
  ComplianceRow(text: string) {
    Row({ space: Spacing.sm }) {
      Column()
        .width(5)
        .height(5)
        .borderRadius(Radius.full)
        .backgroundColor(Theme.brand())
        .margin({ top: 7 })

      Text(text)
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textSecondary(this.isDark))
        .layoutWeight(1)
    }
      .width('100%')
      .alignItems(VerticalAlign.Top)
  }

  /** 悬浮沉浸顶栏（透明底，内容可穿过；参数同 SettingsMore） */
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

      Text('开源致谢')
        .fontSize(fs(18, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
    }
      .width('100%')
      .padding({ left: Spacing.lg, right: Spacing.lg, top: 44, bottom: 10 })
      .backgroundColor(Color.Transparent)
      .zIndex(14)
  }

  /** 渐变沉浸遮罩：顶部渐显（同 SettingsMore / Settings 范式） */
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
