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

import { curves, display, componentUtils, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { bundleManager, common, Want } from '@kit.AbilityKit';
import { pasteboard, BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { TiebaService } from '../service/TiebaService';
import { AuthManager } from '../service/AuthManager';
import { WriteGuard, WriteKind } from '../service/WriteGuard';
import { CacheManager } from '../cache/CacheManager';
import { LocalMemeStore, LocalMemeItem } from '../service/LocalMemeStore';
import { CACHE_KEY } from '../common/Constants';
import { FavoriteStore, CATEGORY_DEFAULT_ID } from '../service/FavoriteStore';
import { HistoryStore } from '../service/HistoryStore';
import { ThreadDetail as ThreadDetailModel, FloorItem, CommentItem, SubPostDetail, PersonalContentItem, ContentFragment, ContentFragmentType, FavCategory, CategoryMapping } from '../model/DataModel';
import { ThreadDetailResult } from '../service/TiebaService';
import { Theme, Spacing, Radius, isDarkMode, ImmBlur, ImmMaterial, MaterialManager, fs, Breakpoint, isWideBarDevice, isLargeFoldDevice, isPuraXMaxDevice, overlayCardWidth, isWideFormDevice as detectWideFormDevice } from '../common/Theme';
import { ErrorView, ThreadSharePayload, acquireImagePreloadSlot, releaseImagePreloadSlot } from '../components/CommonComponents';
import { ThreadDetailSkeleton } from '../components/Skeleton';
import { FavCategoryPicker } from '../components/FavCategoryPicker';
import { ReplySheet, ReplyAnchor, MentionCandidate } from '../components/ReplySheet';
import { EmojiLoader } from '../network/EmojiLoader';
import { ImageCache, cancelPendingImagePrefetch } from '../cache/ImageCache';
// 一镜到底（2026-09-27 v2 自绘飞行层方案）：预览模态组件 + 开/关方向弹簧参数
import { PreviewView, previewMorphOpenAnim, previewMorphCloseAnim } from './ImagePreview';
import { Haptic } from '../common/Haptic';
import { PerfTrace } from '../common/PerfTrace';
import { DiagBeacon } from '../common/diag/DiagBeacon';
// 图片落地分批泵（2026-12-07）：与列表卡 ThreadCard 共用同一队列
import { queueImgLand, canLandDirectly } from '../common/ImgLandPump';
import image from '@ohos.multimedia.image';
// 分栏左栏「保存全部」：系统安全控件授权 + 图库建资源 / 本地字节写入
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo } from '@kit.CoreFileKit';
import { HttpClient } from '../network/HttpClient';

enum LoadState {
  Loading, Success, Error,
}

/**
 * 顶部满宽渐显带高度（vp）：顶栏「状态栏让位 44」+「吧名胶囊高 44」= 88，
 * 即渐显终点正好落在吧名胶囊下沿——胶囊及以上区域内容逐级隐去，胶囊下方立即完全清晰。
 * 若后续调整顶栏 padding/胶囊高度，此处必须同步。
 */
const TOP_FADE_BAND_HEIGHT: number = 88;

/**
 * 顶部官方标题栏开关（2026-09-10，与 HomeTab / ForumsTab 同机制）：
 * true  = 「返回钮 / 吧名胶囊 / 分享钮」整行搬进 Navigation 的 title 槽位，玻璃交给官方沉浸材质 systemMaterial
 *         （官方口径：systemMaterial 生效区域仅 Navigation/NavDestination 标题栏、横向 Tabs(barPosition=End) 底部 TabBar；
 *          页面 body 内自绘浮层必判 Material inactive: out of scope）；
 *         与下方官方 Tabs 悬浮条（ImmersiveDockShell）合用后，本页即「上下两端官方槽位」齐备（§9.3 #6 目标形态）。
 * false = 回退改造前的页面主体悬浮顶栏（segGlass + backgroundBlurStyle 真磨砂兜底）。
 * ⚠️ 本页是二级路由页：搬槽位后系统侧滑返回 / 返回键需真机回归（§9.3 注记）。
 */
const THREAD_DETAIL_OFFICIAL_TITLE_BAR: boolean = true;
/**
 * 官方标题栏高度：与改造前悬浮顶栏几何逐项一致 —— 44(状态栏让位) + 44(胶囊/钮行高) + 10(底部呼吸) = 98。
 * 顶部渐显带 TOP_FADE_BAND_HEIGHT(88) 与之独立，保持原值不变。
 */
const THREAD_DETAIL_TITLE_BAR_HEIGHT: number = 98;

/** 2026-09-20（A+C 加载过渡打磨）：骨架屏最短停留时长——早到的数据等骨架站稳再交接，避免"骨架一闪而过"的廉价感 */
const SKELETON_MIN_DISPLAY_MS: number = 180;
/** 2026-09-20（A+C）：内容进场初始上浮量（vp），随淡入归零形成"落定"运动感，消除纯透明度开关的"闪现"感 */
const CONTENT_RISE_VP: number = 14;
/** 2026-09-20（分区上屏）：数据落地后楼主卡先独立绘制的等待时长，之后构建楼层区 */
const FLOORS_REVEAL_DELAY_MS: number = 50;
/** 2026-09-20（分区上屏）：楼层区进场淡入时长 */
const FLOORS_FADE_IN_MS: number = 200;
/** 2026-09-20（分区上屏）：楼层区淡入的启动延迟——楼主卡先落定，回复流随后进场 */
const FLOORS_FADE_DELAY_MS: number = 120;

/**
 * 排序胶囊（正序 / 只看全部）官方槽位开关（2026-09-10）：
 * true  = 两枚胶囊放进「真实 Tabs 的空 tabBar 槽位」承载。原因：官方 A 档「按钮与选择类」只有
 *         Slider / Toggle / Select，Button/Chip/SegmentButton 全属 B 档，**仅在 Navigation 标题栏与
 *         `Tabs(barPosition: End)` 底部 TabBar 内生效**（官方文档 §4.1/§4.2）；这两枚胶囊悬浮在页面中部，
 *         原写法必判 `Material inactive: out of scope`。搭壳后位置/大小/间距一行未改，只有玻璃来源
 *         从自绘换成官方沉浸材质。
 * false = 回退改造前的 SortRowOverlay 自绘玻璃浮层（segGlass + backgroundBlurStyle 真磨砂）。
 * ⚠️ 待真机验证：「底部 TabBar 槽位**子树**内挂 systemMaterial 是否生效」。此前只有
 *    Navigation 标题栏子树（§1.5）与 CustomDialog 子树（§1.4）被真机验证过；若 hilog 报
 *    `Material inactive: out of scope`，把本开关置 false 即整行回退到旧浮层。
 */
const THREAD_DETAIL_SORT_OFFICIAL_SLOT: boolean = true;
/**
 * 排序行高度（vp）= padding top 4 + 胶囊 34 + bottom 8 = 46 ——
 * 与改造前 SortRowOverlay 内 ReplyControls 的实际占高逐项一致，用作 Tabs 壳高与 barHeight。
 */
const THREAD_DETAIL_SORT_ROW_HEIGHT: number = 46;

/**
 * 平板适配 §4.9 DT-I：横屏分栏时的**左栏固定宽度**（vp）= 用户说的「帖子本身宽度」。
 * 420 为推荐值（备选 368 = 宫格自然宽 336 + 卡片内边距 32；480 让正文行长更舒适）。
 * 只在 splitMode() 为 true（大屏横屏）时生效，手机与平板竖屏不走该分支。
 */
const DETAIL_MAIN_WIDTH: number = 420;
/**
 * 平板适配 §4.9 DT-J：宫格图宽度上限（vp）= 3 × 108 + 2 × 6，使每格 ≈ 108vp（手机档 94.7vp 的邻近量级）。
 * 宽屏下 Grid 若继续 width('100%')，三列会被均分到 1000+vp（每格 ≈ 320vp）而格高恒 120 → 图片被横向拉伸。
 * 手机档宫格可用宽 ≈ 296vp < 上限 → 不生效（逐像素不变，无需形态闸门）。
 */
const DETAIL_IMAGE_GRID_MAX_WIDTH: number = 336;
/**
 * 分栏左栏「本帖图片 / 本帖数据」侧卡（2026-12-05）：
 * 主楼内容少时左栏下半屏大面积留白，补两张本地数据卡填充（只在 isSplit 分栏档渲染）。
 * - 相册卡最多展示 6 张缩略（3 列 × 2 行），不随图片总数无限变高；
 * - 格高 88vp：左栏卡内容宽 ≈ 336 → 3 列每格 ≈ 108 × 88（≈0.81 比例，与主楼宫格 94.7/120 同档）；
 * - 格间隙 6vp 与主楼/楼层宫格逐项一致。
 */
const DETAIL_SIDE_ALBUM_MAX: number = 6;
const DETAIL_SIDE_ALBUM_CELL_H: number = 88;
const DETAIL_SIDE_ALBUM_GAP: number = 6;
/** 时段分布柱状：柱区总高（vp）与零值底痕高（vp）——保证 24 根柱等宽等高、零值不塌成空白 */
const DETAIL_SIDE_BAR_AREA_H: number = 44;
const DETAIL_SIDE_BAR_BASE_H: number = 3;
/** 最热楼层条数 */
const DETAIL_SIDE_TOP_FLOORS: number = 3;
/**
 * 全部图片墙（2026-12-05，按 docs/TiebaPura设计与动画规范.md）：
 * - 顶栏标准档 98（44 状态栏让位 + 44 钮行 + 10 呼吸），Grid 首行用同高透明占位撑开，
 *   图片滚动时从占位下穿过 → 「沉浸 + 顶部黑色渐显带」才有意义（§4.2 chrome 占位纪律）；
 * - 格间隙 6（§2.3 宫格 gap）、圆角 Radius.grid 18（§2.4）、黑底与图片预览同色；
 * - 底部呼吸 30（与底栏 bottomMargin 同口径）+ 系统底部安全区。
 */
const GALLERY_TOP_INSET: number = 98;
const GALLERY_BOTTOM_BREATH: number = 30;
const GALLERY_CELL_GAP: number = 6;
/** 图片墙格子定位 id 前缀（与 dtgu_ 帖子宫格 / dtal_ 分栏相册卡分开，互不撞车） */
const GALLERY_CELL_ID_PREFIX: string = 'dtwl_';
/**
 * 底部悬浮栏（评论输入条）平板档宽度（vp）= **400**（2026-09-16 用户拍板「底栏 = 跳转官方弹窗宽度」，
 * 横竖屏同值；原 592「现有基础宽一倍」作废；与首页 / 他人信息页底栏 400 统一口径）。
 * ⚠️ 教训：不可把这个量级的值当成「所有手机的屏宽基线」对手机封顶 —— 393vp 等机型手机档
 * 「屏宽 − 64」= 329，若误用平板档封顶会把手机底栏实实在在收窄（用户真机已驳回一次）；
 * 手机档必须保持原「屏宽 − 64」公式（见 `dockPillWidth()` 分档）。
 * 跳转框（原回复框）在岛内为 `layoutWeight(1)`，随岛宽自动拉伸，无需单独处理。
 * 排序壳左缘公式引用 dockPillWidth() 自动跟随（-40 微调值可能需真机复核）。
 */
const DETAIL_DOCK_TABLET_WIDTH: number = 400;
/**
 * 回复区多列「列均衡」阈值（vp，方案 B 滞回，2026-09-14）：
 * 轮转目标列与最短列的估算高差超过该值时，本卡改投最短列（补位）；否则照常轮转（保序）。
 * 取 240 ≈ 一张短卡高：小波动不乱序（横向看楼层基本递增），只有连续长卡压弯一列才插空。
 */
const DETAIL_COL_BALANCE_THRESHOLD: number = 240;

/**
 * P4 楼层渐进挂载（2026-09-26 丢帧治理）：
 * Scroll + Column 楼层「全量渲染」在长帖下首帧构建成本高、滚动期每帧布局/绘制树大（历史
 * floor-vanish 修复的代价）。渐进挂载 = 只渲染 floors 前缀（非虚拟容器，不触碰历史视口剔除 bug）：
 * 首屏挂 INITIAL 批，滚动距已挂载末尾不足 AHEAD 时按 BATCH 追加；跳楼/消息定位在定位前
 * 先把目标层扩进挂载前缀（scrollToTargetFloor 内处理）。
 */
/**
 * 首屏一次性挂载层数（2026-12-06 开页掉帧治理：12 → 6）。
 * 真机 FSTAT：proto 返回后同帧构建 12 张楼层卡 + 转场动画叠加 = 259ms 巨帧。
 * 视口只装得下 4~5 层，首屏 6 层足够铺满；其余层由 resetFloorMount 末尾的分帧泵
 * （每帧 2 张）补到 12，单帧成本降到 30ms 内，用户无感。
 */
/**
 * 单列楼层渲染模式开关（2026-12-07 A 方案：List + LazyForEach 系统虚拟化）。
 * true = List 虚拟化（系统只创建可见项，滚动不再全量绘制，灰块/每帧重建从根上消失）；
 * false = 回退到 Scroll + ForEach + 手写窗口化（B 方案留档：
 *   backup/detail_scroll_conservative_20261207）。
 */
const USE_LIST_MODE: boolean = true;
const DETAIL_FLOOR_INITIAL_MOUNT: number = 6;
const DETAIL_FLOOR_MOUNT_BATCH: number = 12;
const DETAIL_FLOOR_MOUNT_AHEAD_VP: number = 1800;
/**
 * 加载更多"分帧挂载"步长（张/帧，2026-12-05）：一次插入整页楼层（30~50 层）若一帧全挂，
 * 真机实测单帧 264~352ms（FSTAT，与 decode 事件同窗）。
 * 首版试过 8 张/帧：长卡死降到 ≤100ms，但 50~100ms 的顿从 10 次涨到 24 次 —— 单张楼层卡
 * （富文本 + 图片 + 楼中楼预览）成本约 10~20ms，8 张仍是一帧 80~150ms。
 * 现取 2 张/帧：一页 30 张约 240ms 挂完（"长出来"的观感从 480ms 减半），
 * 单帧约 20~40ms，仍在 50ms 门槛内。
 */
const DETAIL_FLOOR_MOUNT_CHUNK: number = 2;
/**
 * 楼中楼点赞批量落地窗口（ms，2026-12-05）：原先每补回一个楼层就整表替换 floors（间隔 120ms），
 * 真机日志显示长帧时 AceForEach 一帧遍历 544 次 key、滚动中反复重建可见楼层卡。
 * 改为滚动期间只收集，停稳该窗口后一次性合并写回（12 次整表替换 → 1 次）。
 */
const SUBPOST_LIKES_SETTLE_MS: number = 320;
/**
 * 单列楼层「分块渲染」块大小（2026-12-05）：整表 `ForEach(this.mountedFloors())` 在 floors
 * 整体替换时要遍历全部楼层 key（真机长帧日志 AceForEach×571），几百条全部走一遍 diff。
 * 改为「外层按块 ForEach + 内层按块内楼层 ForEach」：外层块数只有十几个，且未变化的块
 * 复用同一数组引用（ForEach 直接跳过），加载更多只碰新块 —— 遍历量从几百降到几十。
 */
const DETAIL_FLOOR_RENDER_CHUNK: number = 30;
// ===== 2026-12-06 楼层窗口化（退帖掉帧根治）：=====
// 帖内挂载楼层「只增不减」→ 退出时整页销毁成本 ∝ 帖内滑动量（RS 渲染进程节点树实测随滑动涨到 160+）。
// 改为双端窗口：窗口内真卡，窗口下界以上换实测高度占位——退出销毁量恒定且小。
const FLOOR_WIN_BUFFER_LAYERS: number = 2;     // 回挂单步层数：每帧回退 2 层、实时渐进挂载（ThreadList 同款节奏）
const FLOOR_WIN_CATCHUP_VP: number = 2200;     // 回挂触发：窗口首层顶边进入视口顶上方该 vp 内即回挂（约 2.8 屏提前量）
const FLOOR_WIN_KEEP_VP: number = 2500;        // 卸载触发：窗口首层底边滚出视口顶超过该 vp（约 3 屏）才开始卸
const FLOOR_WIN_MIN_KEEP_LAYERS: number = 6;   // 窗口保底真卡层数：卸载目标钳制，正在看的楼层绝不被卸成占位
const FLOOR_WIN_COOLDOWN_MS: number = 600;     // 卸载冷却：避免连续卸载帧叠加成持续顿挫
const FLOOR_WIN_PUMP_INTERVAL_MS: number = 16; // 卸载泵步进间隔：与挂载泵（每 16ms 挂 2 层）同节奏
/** 窗口最大真卡层数（2026-12-06 上界窗口化）：回滑时窗口超过该值即从下方（end 侧）渐进卸载，
 *  避免「滑到底再回顶」把 mounted 前缀全部复挂（退出销毁量重新随滑动量增长）。 */
const FLOOR_WIN_MAX_LAYERS: number = 6;
/** 下滑扩 end 的提前量（vp）：窗口末层底边进入「视口底 + 该值」内即向下挂 2 层（约 1.5 屏缓冲） */
const FLOOR_WIN_END_AHEAD_VP: number = 1200;
// KEEP(2800) 与 CATCHUP(2200) 之间留 600vp 滞回带：边界附近来回滑不会在「卸载/回挂」间乒乓翻转。
// 2026-12-06 二次调整：上版 KEEP=4000 把占位骨架暴露区拉到 10+ 层（长楼层单层可 1500vp），
// 且回挂三重限速（100ms 降频+16ms 泵+步长 2）跟不上回滑速度 → 回滑见大片骨架；改为实时回挂+收紧距离。

/**
 * 「帖子沉浸式阅读」（设置 → 个性化，AppStorage `immersiveReading`，2026-09-18）：
 * 向下滑累计 24vp → 藏起顶栏三钮 / 排序胶囊 / 评论底栏；向上滑累计 12vp → 恢复显示。
 * 阈值不对称（24 / 12，用户拍板）：上滑更容易唤出，符合「要操作就先给我 UI」的预期。
 */
const IMMERSIVE_READ_HIDE_DIST: number = 24;
const IMMERSIVE_READ_REVEAL_DIST: number = 12;
/**
 * 置顶保护阈值（vp）：滚动位置 ≤ 该值视为「在顶部」，恒显示不隐藏（用户 2026-09-18 明确要求）。
 * 含回弹负值；没有这条保护，滑到底后再回顶会看不到返回钮（本页唯一返回入口）。
 */
const IMMERSIVE_READ_TOP_KEEP: number = 8;
/**
 * 跳变保护阈值（vp）：单次回调位移超过该值视为命令式滚动（消息楼层定位 scrollTo）或形态切换
 * （旋转 / 分栏切换 / 小窗翻档）造成的跳变，丢弃本次方向判定，避免误藏 / 误露。
 */
const IMMERSIVE_READ_JUMP_LIMIT: number = 240;
/**
 * 沉浸阅读显隐动画（2026-09-18 三轮 / DT-N，用户拍板）：藏起 / 唤出**不对称** ——
 * 向下滚是「把 UI 收起来」，要利落：180ms EaseIn（起步快、收尾缓）；
 * 向上滑是「把 UI 要回来」，可以稍长且带一点过冲：260ms + springMotion 轻回弹。
 */
const IMMERSIVE_HIDE_MS: number = 180;
const IMMERSIVE_SHOW_MS: number = 260;
/** 唤出弹簧（curves.springMotion）：response 越小越快；dampingFraction < 1 才回弹（0.86 ≈ 轻微过冲） */
const IMMERSIVE_SHOW_SPRING_RESPONSE: number = 0.28;
const IMMERSIVE_SHOW_SPRING_DAMPING: number = 0.86;
/**
 * 沉浸位移比例（2026-09-18 三轮）：位移不再「飞出屏」，改为约 **0.6 倍自身高**，
 * 余下部分交给 `opacity(0)` 淡掉 —— 观感从「嗖地飞走」变成「收回去」；
 * 顺带把位移量与各形态档几何解耦（原来一个 +200 余量把所有档都拉到同一个出屏量）。
 */
const IMMERSIVE_FLY_SCALE: number = 0.6;
/**
 * 沉浸阅读「玻璃侧」错帧编排（DT-N，2026-09-18 三轮，2026-09-19 回退 P-B′ 后恢复）：
 * 官方悬浮岛的玻璃由**系统**绘制（`barFloatingStyle.systemMaterial`），改参瞬时生效、应用层插不进动画，
 * 与槽内容（应用节点，180ms / 260ms）**不同步**。故把玻璃侧的「撤 / 给」与内容侧错开：
 * 藏起 = 内容先起步、玻璃晚撤 `IMMERSIVE_GLASS_LAG_MS`（撤玻璃那一刻槽内已不可见 ⇒ 空槽，硬切被藏住）；
 * 唤出 = 玻璃先给、内容延后 `IMMERSIVE_GLASS_LEAD_MS`（顺序不可反：内容先滑回时玻璃会在归位途中凭空出现）。
 */
const IMMERSIVE_GLASS_LAG_MS: number = 180;
const IMMERSIVE_GLASS_LEAD_MS: number = 16;

/**
 * 楼中楼预览点赞补齐（§Z4a，2026-09-19）：
 * 首屏补齐延后起跑，让首屏渲染与下一页预取先占住连接池；补齐锁被占时按重试间隔轮询，
 * 保证被 loadMore 抢先的首页楼层最终仍会被补齐（预览点赞不会永久停在 0）。
 */
const SUBPOST_ENRICH_DELAY_MS: number = 400;
const SUBPOST_ENRICH_RETRY_MS: number = 400;

/**
 * 帖子详情「滚动预取」（2026-09-19，无感翻页）：滚动位置距底部不足该值（vp）时提前消费/触发下一页，
 * 让「触底」这一刻数据已在列表里 —— 用户滑到底看到的是内容直接续上，而不是等加载。
 * 取 1600 > 列表页 1200：详情楼层卡更高、单页请求更重，需要更长的提前量。
 */
const DETAIL_PREFETCH_DISTANCE: number = 1600;
/**
 * 楼层落地触发距离（2026-12-05「备料不上菜」）：下一页数据的网络预取仍由上一页落地成功后的
 * prefetchThreadNextPage 提前拉好（约 2 屏，DETAIL_PREFETCH_DISTANCE 仅保留作语义锚点），
 * 但**落地上屏**推迟到剩余距离不足本值（约 0.7 屏）——落地时尾部哨兵转圈出现 → 分帧挂载 →
 * 内容从上方接上；滑动全程 floors 零变动，「顿」从滑动途中挪到触底转圈处。
 */
const DETAIL_FLOOR_MOUNT_DISTANCE: number = 560;
/** 滚动预取节流步长（vp）：偏移变化超过该值才允许再次触发，避免同一轮滚动连续请求（口径同 ThreadList） */
const DETAIL_PREFETCH_THROTTLE: number = 120;
/**
 * 尾部加载提示延迟（ms，折中口径）：后台预取路径先静默（不显形、不转圈），超过该时长仍未返回才浮出
 * loading 文案 —— 绝大多数请求 300~600ms 返回，用户永远看不到"正在加载"。
 */
const DETAIL_LOAD_HINT_DELAY: number = 1200;
/** 尾部哨兵固定高度（vp）：三态（静默占位 / loading / 失败重试）等高，追加内容时视口不位移 */
const DETAIL_FOOTER_SENTINEL_H: number = 56;

// 官方贴吧（鸿蒙版）包名与帖子页 URL 模板：跳转仅携带 tid，不含任何登录态参数
const TIEBA_OFFICIAL_BUNDLE: string = 'com.baidu.tiebaapp';
const TIEBA_MARKET_URL: string = 'https://appgallery.huawei.com/app/detail?id=com.baidu.tiebaapp';

// 贴吧图片缩略图 URL 归一：实现自 v1.26 起移至 ImageCache.toThumbUrl ——
// 服务层「点击即预热」（TiebaService.warmDetailPreviewImages）必须与页面显示侧对同一 URL 形态做缓存，
// 否则预热下载的文件在这里永远命不中。此处保留同名薄壳，本文件调用点零改动。
function resolveThumbUrl(url: string): string {
  return ImageCache.toThumbUrl(url);
}

// 楼层数据源（原 LazyForEach 数据提供器）。楼层现改为 Scroll + ForEach 全量渲染，
// 该实例仅随 floors 冗余同步（setData/append/updateItem），无 UI 监听，保留以最小化改动面。
class FloorDataSource implements IDataSource {
  private data: FloorItem[] = [];
  private listeners: DataChangeListener[] = [];

  setData(items: FloorItem[]): void {
    this.data = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  updateItem(index: number, item: FloorItem): void {
    if (index < 0 || index >= this.data.length) {
      return;
    }
    this.data[index] = item;
    for (const l of this.listeners) {
      l.onDataChange(index);
    }
  }

  append(items: FloorItem[]): void {
    if (!items || items.length === 0) {
      return;
    }
    const start: number = this.data.length;
    this.data = [...this.data, ...items];
    for (const l of this.listeners) {
      l.onDataAdd(start);
    }
  }

  totalCount(): number {
    return this.data.length;
  }

  getData(index: number): FloorItem {
    return this.data[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }
}

/**
 * 全部图片墙的数据源（2026-12-05）：`Grid + LazyForEach` 必须有 IDataSource。
 * 用虚拟容器而不是 ForEach 全量创建：图墙可能有上百张图，全量创建会让所有图片同时进加载链
 * （本项目已多次踩过「一次上屏几十张图 = CDN 限制 + 大片空白」的坑）。
 * append 走 onDataAdd 增量通知，补页追加新图时**不重置滚动位置**。
 */
class UrlDataSource implements IDataSource {
  private data: string[] = [];
  private listeners: DataChangeListener[] = [];

  setData(items: string[]): void {
    this.data = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  append(items: string[]): void {
    if (!items || items.length === 0) {
      return;
    }
    const start: number = this.data.length;
    this.data = [...this.data, ...items];
    for (const l of this.listeners) {
      l.onDataAdd(start);
    }
  }

  totalCount(): number {
    return this.data.length;
  }

  getData(index: number): string {
    return this.data[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }
}

/**
 * 多列分桶单元（2026-12-13 甲方案）：floor + 全局楼层序号。
 * idx 用于窗口 [floorWinStart, floorWinEnd) 判定 —— 所以窗口过滤必须比对全局序号，
 * 不能比对桶内下标（桶内下标是每列重置的）。
 */
interface ColCell {
  floor: FloorItem;
  idx: number;
}

// 底部安全区读取（兼容不同 SDK 版本 AvoidArea 字段结构，口径同 UserProfile）
interface SafeAreaRectCompat {
  height?: number;
}

interface SafeAreaBottomCompat {
  rect?: SafeAreaRectCompat;
}

interface AvoidAreaCompatLike {
  bottom?: SafeAreaBottomCompat;
  bottomRect?: SafeAreaRectCompat;
}

// 楼层/九宫格缩略图组件：网格用 200 宽缩略图。
// 显示优先级：① 本地真图（ImageCache 缓存 / resolve 落地）→ ② 直连缩略图（挂载即发，快速上屏）→ ③ 灰底占位。
// v1.20：新增阶梯延迟重试（2s + 8s）。新帖子 pic/item 路径 CDN 同步延迟可达 10~30s，
// 首次直连被防盗链拦截 + ImageCache 候选镜像全返回 4262 占位时，
// 不立即锁死降级，等镜像同步后再次 resolve 多数能命中。
// v1.25（2026-09-19）：直连结果先过「占位遮罩」（见 build）——保住直连的速度，同时绝不让贴吧 logo 上屏。
// v1.24：resolve（落地缓存 / 自愈）改为**进入视口才发起**；直连不受此门控（见 aboutToAppear）。

/**
 * v1.24（2026-09-19）详情页「按需 resolve」安全网探针：
 * 任一处 onVisibleAreaChange 回调触发即置 true。若挂载 1.5s 后仍为 false —— 说明可见性回调在本页
 * 环境（全量渲染 + expandSafeArea + clip(false)）里没生效 —— 则所有尚未发起 resolve 的图片退回
 * 「挂载即发起」的旧行为，保证缓存不会因为门控失效而永不落地。
 * 回调只要生效就必定由首屏那几张先置位，故正常路径下这个兜底永不触发。
 */
let GRID_VISIBILITY_PROBE_FIRED: boolean = false;
const GRID_VISIBILITY_FALLBACK_MS: number = 1500;

/**
 * 图片落地泵（2026-12-07 全场景掉帧根治）：resolve 完成后的换源会触发组件重渲染 +
 * 主线程解码（真机 FSTAT：同窗 img9 → 82~93ms、img11 → 58ms，均在打开帖子/首页静止时）。
 * 结果先进队列，每 16ms 落地最多 2 张 —— 一批图拆成多帧小成本，图片约晚 80ms 出现（不可辨）。
 */
// 2026-12-07：图片落地泵已迁至 common/ImgLandPump（列表卡 ThreadCard 共用同一队列，
// 避免「详情页分批、列表卡整卡一次性写入」两套口径）。

@Component
struct ThreadGridImage {
  @Prop src: string = '';
  @Prop isDark: boolean = false;
  /**
   * 原图宽高比上报（2026-09-27 v2.5）：onComplete 事件自带图源原始宽高——
   * 一镜到底第一次点开（图片尚无本地缓存文件）时，宿主据此计算 Contain 矩形，
   * 让第一次也有完整 morph（此前无本地文件只能兜底直开、丢动画）。
   */
  onAspect: (aspect: number) => void = (_a: number): void => {};
  /** 本地真图（file://）—— 显示优先级最高 */
  @State current: string = '';
  /** 直连图已确认为真图（未被贴吧占位模板命中）→ 撤除遮罩 */
  @State directOk: boolean = false;
  // 注：`decodeWidth` 按格解码参数已移除（2026-12-05 真机证伪：sourceSize 被判 Invalid、零收益）。
  /**
   * 是否已进入过视口（2026-12-05 直连门控）：
   * 此前直连是「挂载即发起」——加载更多时 30 层 × 最多 9 图 = 上百个 Image 同时向 CDN 发起请求，
   * 真机长帧日志 DownloadManager×118 / PreloadNative×114 / 解码 50~68 次全挤在几帧里。
   * 现直连也等进入视口再发（首屏可见图延后一帧，肉眼不可辨），滚动中只有真正可见的图在下载。
   * 可见性回调失效时由 1.5s 安全网把 inView 置位，退回改造前行为。
   */
  @State inView: boolean = false;
  /** 直连用的 CDN URL（挂载即取，快速上屏；空表示不走直连） */
  private directUrl: string = '';
  private retryScheduled: boolean = false;
  /** 已落地本地真图：终态，重试链就此收工 */
  private resolvedLocal: boolean = false;
  /** 解析在途：重试链不得重复占闸门槽位（否则同一张图在队列里排两次） */
  private resolving: boolean = false;
  /** v1.24：resolve 是否已发起（视口门控：见 startResolve 与 build 内 onVisibleAreaChange） */
  private started: boolean = false;

  /** 返回是否已拿到本地真图。priority=1（视口内插队）时闸门优先发放槽位（2026-09-20 P2） */
  private async attemptResolve(thumb: string, priority: number = 0): Promise<boolean> {
    if (this.resolvedLocal) {
      return true;
    }
    if (this.resolving) {
      return false;
    }
    this.resolving = true;
    // §IMGQ：楼层宫格是全量渲染出来的（Scroll + ForEach 一次建出上百个本组件），
    // 此前只有列表卡片走全局闸门、详情页完全裸奔 → 进帖瞬间上百个下载同时涌出，
    // 与接口请求抢同一条会话（实测接口 0.9s → 3.5~5.0s）。
    // 现接入列表同款全局闸门（8 并发，FIFO 发放），即楼层从上到下依次到图。
    let local: string = '';
    try {
      const granted: boolean = await acquireImagePreloadSlot(priority);
      if (granted) {
        try {
          // 2026-12-06 图片档位收敛：详情宫格与列表卡共用 g_ 空间 360 档——列表看过的图进帖秒出
          local = await ImageCache.resolve(thumb, false, 'g_');
        } finally {
          releaseImagePreloadSlot();
        }
      }
      // granted=false：排队期间被取消（如退页）——按「解析未命中」处理，走灰底/重试链兜底
    } catch (e) {
      local = '';
    } finally {
      this.resolving = false;
    }
    // v1.22 修复（首次进帖宫格图不显示、返回重进才正常）：
    // 这里原先是 `if (this.fallbackTriggered) return;`。直连失败 / 200×200 防盗链占位是在
    // Image 组件侧百毫秒内就置位的，而闸门后的 resolve 要排队数秒才返回 —— 于是解析出来的
    // 本地真图被这行闸刀丢弃，current 停在灰色占位图上；重试链又被同一个标记短路成空转
    // （tick → attemptResolve 首行即 return），首次进帖永不恢复。
    // 返回重进时 aboutToAppear 走 getCachedPath 命中，才「正常」。
    // 现在只认「拿到本地文件」为终态，直连失败不再阻断解析结果落地。
    if (local.length > 0 && local !== thumb) {
      this.resolvedLocal = true;
      // 2026-12-07：分批落地——同一批 9 张图不再挤进同一帧（FSTAT img9 → 82~93ms）
      queueImgLand((): void => {
        if (!this.disposed) {
          this.current = local;
        }
      });
      return true;
    }
    // v1.23（2026-09-19）：解析未拿到本地真图时**不再回退到 CDN 直连原图** ——
    // 直连 URL 交给 Image 的后果是贴吧图床返回 200×200 logo 占位图（HTTP 200、被当作加载成功），
    // 表现为宫格「先显示贴吧 logo、随后才被真图替换」。现统一保持灰底，只等 ImageCache 真图。
    return false;
  }

  /**
   * v1.24：进入视口（或安全网兜底）后发起 resolve；同一实例只发起一次。
   * 2026-09-20（P2）：视口回调路径 priority=1（插队，用户刚滚到的格子最先落地）；
   * 1.5s 安全网兜底路径 priority=0（与后台预取同档）。
   */
  private startResolve(priority: number = 1): void {
    if (this.started || this.resolvedLocal) {
      return;
    }
    this.started = true;
    this.attemptResolve(resolveThumbUrl(this.src), priority).catch(() => { /* 失败由阶梯重试兜底 */ });
  }

  private scheduleStaggeredRetry(url: string): void {
    if (this.retryScheduled || this.resolvedLocal) {
      return;
    }
    this.retryScheduled = true;
    const delays: number[] = [2000, 8000];
    let idx: number = 0;
    const tick = (): void => {
      // 退页守卫：组件销毁后不再续链（无句柄延时链的回调不能落到已销毁组件上）
      if (this.disposed || this.resolvedLocal) {
        return;
      }
      this.attemptResolve(url).then((ok: boolean) => {
        // 拿到本地真图即成功（Image 已可加载 file://）
        if (this.disposed || ok || this.resolvedLocal) {
          return;
        }
        idx++;
        if (idx < delays.length) {
          setTimeout(tick, delays[idx] - delays[idx - 1]);
        }
      }).catch(() => { /* 静默失败,占位已被 onError 兜底 */ });
    };
    setTimeout(tick, delays[0]);
  }

  /** 退页守卫：2s/8s 重试链与 1.5s 安全网均为无句柄匿名延时，销毁后统一短路 */
  private disposed: boolean = false;

  aboutToDisappear(): void {
    this.disposed = true;
  }

  aboutToAppear(): void {
    const thumb: string = resolveThumbUrl(this.src);
    if (!thumb.startsWith('http://') && !thumb.startsWith('https://')) {
      // 非 http（理论上的本地路径）：原样渲染并视为终态
      if (thumb.length > 0) {
        this.resolvedLocal = true;
        this.current = thumb;
      }
      return;
    }
    // Z1 同步命中（比 getCachedPath 多一道「文件大小已达灰阶校验豁免档」判定，语义是 resolve 的子集）
    // → 直接渲染本地真图，零等待
    // 2026-12-06 图片档位收敛：详情宫格与列表卡共用 g_ 空间 360 档（同步命中秒出）
    const cached: string | null = ImageCache.getVerifiedCachedPath(thumb, 'g_');
    if (cached !== null) {
      this.resolvedLocal = true;
      // 2026-12-08（滑到才出图根治）：命中缓存的图片优先**首帧直出**（不排队、不白块），
      // 每帧最多 4 张（canLandDirectly 配额）；超出部分排队落地——
      // 全量直出会让首屏 6 层 × 9 图同帧写入（实测 img33 → 75ms），
      // 全量排队又会让图片晚 16ms×N 上屏，用户体感是「滑到了才从白块变成图片」。
      if (canLandDirectly()) {
        this.current = cached;
      } else {
        queueImgLand((): void => {
          if (!this.disposed) {
            this.current = cached;
          }
        });
      }
      return;
    }
    // v1.25（2026-09-19）「宫格图秒加载」修复：**直连挂载即发起**，不等可见性回调。
    // 直连（系统 Image 自己抓缩略图）就是原版「进门就出图」的那条路，保留它最快；
    // 直连若拿到贴吧 logo 占位图，会被 build 里的遮罩挡住、不上屏（v1.23 目标不变）。
    // resolve（落地缓存 + 防盗链自愈）仍按视口门控发起 —— 它才是与接口争抢 rcp 会话的那部分，
    // 上百张同时发起会把接口拖慢（§IMGQ 要压的洪峰）；可见性回调失效时由 1.5s 安全网兜底。
    this.directUrl = thumb;
    setTimeout(() => {
      if (this.disposed) {
        return;
      }
      if (!GRID_VISIBILITY_PROBE_FIRED) {
        // 安全网兜底：可见性回调失效 → 放行直连（退回"挂载即发起"）并按非视口档解析
        this.inView = true;
        this.startResolve(0);
      }
    }, GRID_VISIBILITY_FALLBACK_MS);
  }

  build() {
    if (this.current.length > 0) {
      // ① 本地真图（缓存命中 / resolve 成功）：优先级最高
      // 注（2026-12-05）：曾加 `.sourceSize({width:160,height:0})` 做按格解码，真机日志
      // `AceImage: Invalid SourceSize, using image size.` 出现 494 次 —— 引擎判无效、仍按全尺寸
      // 解码（与 CommonComponents 里 2026-09-29 的历史结论一致）。优化零收益且多出告警，已撤销。
      Image(this.current)
        .width('100%')
        .height('100%')
        .objectFit(ImageFit.Cover)
        // 图片网格圆角 18：卡片为 26，网格单格仅约屏宽 1/3，26 显得过圆，故单独收一档；
        // 不借用全局 Radius.md（=12）；本组件仅供本文件 ImageGrid 使用（楼主卡、楼层卡、楼中楼三处共用）
        .borderRadius(18)
        .alt(this.isDark ? '#2A2A2E' : '#E9E9EB')
        .onComplete((event) => {
          if (event && event.loadingStatus === 1 && event.width > 0 && event.height > 0) {
            this.onAspect(event.width / event.height);
          }
        })
        .onError(() => {
          // 本地文件损坏（读不出）→ 退回「直连 + 遮罩」态并解除终态，交给阶梯重试重新解析；
          // 重试链本身封顶两档（2s/8s），不会因此兜圈。
          this.resolvedLocal = false;
          this.current = '';
          this.directUrl = resolveThumbUrl(this.src);
          this.scheduleStaggeredRetry(this.src);
        })
    } else {
      // ② 直连（快速上屏）+ ③ 灰底遮罩：直连结果只有「确认为真图」才撤遮罩
      Stack() {
        // 2026-12-05 直连门控：进入视口才把 CDN 请求发出去（全量挂载时上百个 Image 同帧请求是长帧主因）
        if (this.directUrl.length > 0 && this.inView) {
          Image(this.directUrl)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Cover)
            .borderRadius(18)
            .onComplete((event) => {
              if (!event || event.loadingStatus !== 1) {
                return;
              }
              // 贴吧图床对无 Referer/UA 的直连请求返回 200×200 / 238×238 logo 占位图（HTTP 200，
              // 不是错误码）→ 命中即**保持遮罩**，绝不把 logo 画上屏；真图则撤遮罩（这一帧即见）。
              // 直连因此既保住「秒出图」的速度，又不会闪 logo（v1.23 目标不变）。
              const ph: boolean = (event.width === 200 && event.height === 200)
                || (event.width === 238 && event.height === 238);
              if (!ph) {
                this.directOk = true;
                // 真图上屏：上报原图宽高比（第一次点开无本地文件时的 morph 依据）
                if (event.width > 0 && event.height > 0) {
                  this.onAspect(event.width / event.height);
                }
              }
            })
            .onError(() => { /* 直连失败：保持遮罩，等 resolve */ })
        }
        if (!this.directOk) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(this.isDark ? '#2A2A2E' : '#E9E9EB')
            .borderRadius(18)
        }
      }
      .width('100%')
      .height('100%')
      .onVisibleAreaChange([0.0, 1.0], (isVisible: boolean, ratio: number) => {
        // v1.24：resolve 的视口门控挂在**始终存在**的 Stack 上 —— 不能挂在遮罩上，
        // 否则「撤遮罩」会把门控节点一并摘掉，导致缓存永不落地
        GRID_VISIBILITY_PROBE_FIRED = true;
        if (isVisible) {
          // 2026-12-05：直连也随视口放行（此前挂载即向 CDN 发请求，加载更多时上百个并发）
          this.inView = true;
          this.startResolve();
        }
      })
    }
  }
}

// 头像组件：接入 ImageCache，命中本地缓存直接渲染；未命中显示外层首字母占位，等 ImageCache 取回真图
@Component
struct AvatarImage {
  @Prop url: string = '';
  @Prop avatarSize: number = 36;
  @State current: string = '';
  /** v1.23：本地文件损坏后只允许重解析一次，避免与图片刷新互相兜圈 */
  private retried: boolean = false;
  /** v1.24：resolve 是否已发起（视口门控，见 startResolve 与 build 内 onVisibleAreaChange） */
  private started: boolean = false;
  /** v1.25：直连图已确认为真图 → 撤除首字母遮罩 */
  @State directOk: boolean = false;
  /** v1.25：直连用的 CDN URL（挂载即取，快速上屏） */
  private directUrl: string = '';

  /** 退页守卫：1.5s 安全网为无句柄匿名延时，销毁后不再写 @State / 发请求 */
  private disposed: boolean = false;

  aboutToDisappear(): void {
    this.disposed = true;
  }

  aboutToAppear(): void {
    if (this.url.startsWith('http://') || this.url.startsWith('https://')) {
      // Z1 同步命中 → 直接渲染本地真图，零等待
      const cached: string | null = ImageCache.getVerifiedCachedPath(this.url);
      if (cached !== null) {
        // 2026-12-07（头像闪烁根治）：命中缓存必须**首帧直出**，不能走落地泵——
        // 排队会让头像先显示直连/占位，16ms 后才换成本地路径，Image 换源 = 闪一下；
        // List 回收重建时还会再闪一次。头像仅 36×36、解码约 0.3ms，不需要分批
        //（分批只对「首次下载完成后集中落地」有意义，那条异步路径仍走泵）。
        this.current = cached;
        return;
      }
      // v1.25：直连**挂载即发起**（原版时序，最快上屏）；直连若拿到贴吧 logo 占位图，
      // 会被 build 里那层「首字母遮罩」挡住、不上屏。
      this.directUrl = this.url;
      // resolve（落地缓存）仍按视口门控发起 —— 头像数量与楼层同级，全量挂载时同样是几十上百个
      // 并发占住闸门槽位、把首屏宫格挤到队尾；可见性回调失效时由 1.5s 安全网兜底。
      setTimeout(() => {
        if (this.disposed) {
          return;
        }
        if (!GRID_VISIBILITY_PROBE_FIRED) {
          this.startResolve();
        }
      }, GRID_VISIBILITY_FALLBACK_MS);
    } else if (this.url.length > 0) {
      // 非 http（理论上的本地路径）：原样渲染
      this.current = this.url;
    }
  }

  /** v1.24：进入视口（或安全网兜底）后发起 resolve；同一实例只发起一次 */
  private startResolve(): void {
    if (this.started || this.current.length > 0) {
      return;
    }
    this.started = true;
    this.resolveGated().catch(() => { /* 失败保持首字母占位 */ });
  }

  /** §IMGQ：头像同样并入全局图片闸门 —— 楼层与楼中楼各有头像，29 楼一次性就是几十个并发 */
  private async resolveGated(): Promise<void> {
    const granted: boolean = await acquireImagePreloadSlot();
    if (!granted) {
      return; // 排队期间被取消（如退页）：放弃解析，保持外层首字母占位
    }
    let local: string = '';
    try {
      local = await ImageCache.resolve(this.url);
    } finally {
      releaseImagePreloadSlot();
    }
    if (local === '') {
      // 2026-12-07：头像同样分批落地（几十个头像同帧换源 = 一次成片长帧）
      queueImgLand((): void => {
        if (!this.disposed) {
          this.current = '';
        }
      });
    } else if (local.length > 0 && local !== this.url) {
      queueImgLand((): void => {
        if (!this.disposed) {
          this.current = local;
        }
      });
    }
  }

  build() {
    // 2026-12-08（头像闪烁根治）：统一节点结构 —— 始终是「一个 Stack + 同一个 Image 节点」，
    // 换源只改 src，不再 if/else 切换整棵子树。旧实现 current 由空变有值时，
    // 直连子树全部销毁、新建本地 Image，视觉上就是闪一下（滑动中补齐/重建时反复发生）。
    Stack() {
      // 唯一的 Image 节点：优先本地缓存（current），其次直连（directUrl）
      if (this.current.length > 0 || this.directUrl.length > 0) {
        Image(this.current.length > 0 ? this.current : this.directUrl)
          .width(this.avatarSize)
          .height(this.avatarSize)
          .borderRadius(Radius.full)
          .objectFit(ImageFit.Cover)
          // 只有本地缓存图才同步加载（36×36 解码约 0.3ms，避免节点新建到上屏之间的白帧）；
          // 直连 URL 必须保持异步——同步加载会阻塞主线程等网络。
          .syncLoad(this.current.length > 0)
          // 本地图始终显示；直连图需确认不是贴吧占位模板才显示
          .opacity(this.current.length > 0 || this.directOk ? 1 : 0)
          .onComplete((event) => {
            if (this.current.length > 0) {
              return; // 本地图无需判定占位
            }
            if (!event || event.loadingStatus !== 1) {
              return;
            }
            // 贴吧占位模板（200×200 / 238×238）→ 保持首字母遮罩，不上屏
            const ph: boolean = (event.width === 200 && event.height === 200)
              || (event.width === 238 && event.height === 238);
            if (!ph) {
              this.directOk = true;
            }
          })
          .onError(() => {
            if (this.current.length > 0) {
              // 本地文件损坏 → 退回「直连 + 首字母遮罩」态，并允许重解析一次（有界不兜圈）
              this.current = '';
              this.directUrl = this.url;
              if (!this.retried) {
                this.retried = true;
                this.resolveGated().catch(() => { /* 失败保持首字母 */ });
              }
            }
            // 直连失败：保持首字母遮罩，等 resolve
          })
      }
      // 首字母占位层（透明）：直连图未确认前充当遮罩；本地图显示时它被完全盖住
      if (this.current.length === 0 && !this.directOk) {
        Column().width(this.avatarSize).height(this.avatarSize).borderRadius(Radius.full)
      }
    }
    .width(this.avatarSize)
    .height(this.avatarSize)
    .onVisibleAreaChange([0.0, 1.0], (isVisible: boolean, ratio: number) => {
      // v1.24：门控挂在始终存在的 Stack 上（撤遮罩不会摘掉门控节点）
      GRID_VISIBILITY_PROBE_FIRED = true;
      if (isVisible) {
        this.startResolve();
      }
    })
  }
}

/**
 * 跳转官方贴吧确认弹窗（系统 CustomDialog + API 26 沉浸光感）。
 *
 * 原为「页面 body 顶层 Stack 自绘浮层」（宿主 @Builder JumpConfirmDialog）→ 换成系统 CustomDialog。
 * 依据（工程文档 §1.2 / §8）：官方沉浸材质生效范围只有**系统弹窗（CustomDialog）/ 半模态 / Navigation
 * 标题栏 / 底部 Tabs 槽位**，页面 body 内的自绘浮层挂 systemMaterial 必然判
 * `Material inactive: out of scope` —— 改造前卡上那行 `.systemMaterial(ImmMaterial.control())` 一直在空转，
 * 真正起作用的只有自绘 `backgroundEffect` 真模糊（比官方材质低一档的观感）。
 *
 * 几何与内容对齐（§4.3 对齐表，逐项与改造前一致）：
 * - 宽度 `calc(100% - 48vp)` → `options.width` 数值 vp（宿主 dialogCardWidth()）；
 *   圆角 32vp、遮罩 #06000000、居中锚点（改造前本就是屏幕居中卡片）；
 *   标题 / 说明 / 链接预览 / 两枚按钮的字号、尺寸、间距全部原样保留（按钮仍是竖排全宽）。
 * - 卡内不再自绘 backgroundColor / backgroundEffect / border / shadow / systemMaterial 五项（材质会接管）。
 * - 两枚按钮挂材质 + 半透明底 + 轻投影，与收藏页确认弹窗、进吧页一键签到弹窗同源（文档 §6.2）；
 *   底色必须带透明度，不透明底会完全盖掉材质滤镜（坑 11）。
 *
 * 数据传递：链接预览走 @Link 快照 —— `threadWebUrl()` 是宿主方法，弹窗内取不到。
 */
@CustomDialog
struct JumpTiebaDialogCard {
  /** 系统弹窗必须声明 CustomDialogController 类型属性（ArkTS 编译期强校验，§3.3） */
  controller?: CustomDialogController;
  @Link isDark: boolean;
  @Link fontScale: number;
  /** 目标链接预览（宿主在打开前算好并写入） */
  @Link targetUrl: string;
  /** 确定：拉起官方贴吧（业务全在宿主 confirmJump，弹窗只负责回调） */
  onConfirm: () => void = () => {};
  /** 取消 / 点遮罩 / 返回键（同源，宿主 onWillDismiss 与取消钮共用） */
  onDismiss: () => void = () => {};

  build() {
    Column() {
      // 标题 + 说明 + 目标链接预览
      Column({ space: 6 }) {
        Text('跳转到官方贴吧')
          .fontSize(fs(17, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
          .textAlign(TextAlign.Center)
        Text('将在官方贴吧中打开本帖（仅携带帖子 ID，不含登录信息）')
          .fontSize(fs(13, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
          .lineHeight(fs(18, this.fontScale))
          .textAlign(TextAlign.Center)
        Text(this.targetUrl)
          .fontSize(fs(12, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
          .textAlign(TextAlign.Center)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.lg, bottom: Spacing.md })

      // 确定 / 取消（竖排全宽，与改造前逐项一致）
      Column({ space: Spacing.sm }) {
        Button() {
          Text('确定')
            .fontSize(fs(15, this.fontScale))
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
        }
        .width('100%')
        .height(44)
        // 品牌蓝主按钮：材质 + 半透明底 + 同色浮起阴影（与收藏页确认弹窗主按钮同源）
        .systemMaterial(ImmMaterial.accent(this.isDark))
        .backgroundColor('#CC3173FF')
        .borderRadius(Radius.full)
        .shadow({
          radius: 14,
          color: this.isDark ? '#663173FF' : '#4D3173FF',
          offsetY: 4
        })
        .accessibilityText('确认跳转官方贴吧')
        .onClick(() => { this.onConfirm(); })

        Button() {
          Text('取消')
            .fontSize(fs(15, this.fontScale))
            .fontWeight(FontWeight.Medium)
            .fontColor(Theme.textPrimary(this.isDark))
        }
        .width('100%')
        .height(44)
        // 次按钮：材质 + 半透明底 + 中性轻投影（底色不透明会盖掉材质）
        .systemMaterial(ImmMaterial.cardAction())
        .backgroundColor(this.isDark ? '#B31B1E24' : '#B3FFFFFF')
        .borderRadius(Radius.full)
        .shadow({ radius: 10, color: this.isDark ? '#4D000000' : '#1F101824', offsetY: 3 })
        .accessibilityText('取消跳转')
        .onClick(() => { this.onDismiss(); })
      }
      .width('100%')
      .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.lg })
    }
    .width('100%')
    .padding({ top: Spacing.md })
  }
}

/**
 * 收藏表情确认弹窗（P4.6，2026-12-05）：长按帖子里的表情包 → 询问是否收藏。
 * 系统 CustomDialog + ImmMaterial 沉浸材质槽位，结构复刻 JumpTiebaDialogCard。
 */
@CustomDialog
struct CollectMemeDialogCard {
  controller?: CustomDialogController;
  @Link isDark: boolean;
  @Link fontScale: number;
  /** 目标表情缩略图（宿主长按时写入快照） */
  @Link thumb: string;
  onConfirm: () => void = () => {};
  onDismiss: () => void = () => {};

  build() {
    Column() {
      Column({ space: 10 }) {
        if (this.thumb.length > 0) {
          Image(this.thumb)
            .width(96)
            .height(96)
            .borderRadius(12)
            .objectFit(ImageFit.Cover)
        }
        Text('收藏该表情？')
          .fontSize(fs(17, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
          .textAlign(TextAlign.Center)
        Text('收藏后可在回复面板「表情包」里找到并使用')
          .fontSize(fs(13, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
          .lineHeight(fs(18, this.fontScale))
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.lg, bottom: Spacing.md })

      Column({ space: Spacing.sm }) {
        Button() {
          Text('收藏')
            .fontSize(fs(15, this.fontScale))
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
        }
        .width('100%')
        .height(44)
        .systemMaterial(ImmMaterial.accent(this.isDark))
        .backgroundColor('#CC3173FF')
        .borderRadius(Radius.full)
        .shadow({ radius: 14, color: this.isDark ? '#663173FF' : '#4D3173FF', offsetY: 4 })
        .accessibilityText('确认收藏')
        .onClick(() => { this.onConfirm(); })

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
        .accessibilityText('取消收藏')
        .onClick(() => { this.onDismiss(); })
      }
      .width('100%')
      .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.lg })
    }
    .width('100%')
    .padding({ top: Spacing.md })
  }
}

/**
 * 回复须知弹窗（P1 回复功能，2026-12-04）：封号警告 + 跳转官方合并确认卡。
 * 用户拍板：每次点回复入口都弹（除非勾选「不再提示」，勾选写入 CACHE_KEY.REPLY_NOTICE_OFF，
 * 与设置-使用习惯「回复风险提醒」开关双向挂钩）；「跳转到官方贴吧」入口从底栏搬进本弹窗。
 * 结构复刻 JumpTiebaDialogCard（系统 CustomDialog + ImmMaterial 沉浸材质槽位）。
 */
@CustomDialog
struct ReplyNoticeDialogCard {
  controller?: CustomDialogController;
  @Link isDark: boolean;
  @Link fontScale: number;
  /** 勾选「不再提示」（弹窗内部状态；确认时经回调上抛） */
  @State dontShowAgain: boolean = false;
  /** 仍要回复：dontShowAgain=true 时宿主落盘后打开回复面板 */
  onConfirmReply: (dontShowAgain: boolean) => void = () => {};
  /** 跳转到官方贴吧（沿用宿主 confirmJump，含原弹窗全部语义） */
  onJump: () => void = () => {};
  /** 取消 / 遮罩 / 返回键 */
  onDismiss: () => void = () => {};

  build() {
    Column() {
      Column({ space: 6 }) {
        Text('回复须知')
          .fontSize(fs(17, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
          .textAlign(TextAlign.Center)
        Text('本客户端通过第三方协议发送回复，存在封号风险；也可前往官方贴吧回复。')
          .fontSize(fs(13, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
          .lineHeight(fs(18, this.fontScale))
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.lg, bottom: Spacing.md })

      // 不再提示勾选（与设置-使用习惯「回复风险提醒」同一把持久化键）
      Row({ space: 8 }) {
        Checkbox({ name: 'reply_notice_off' })
          .select(this.dontShowAgain)
          .selectedColor(Theme.brand())
          .width(18)
          .height(18)
          .onChange((selected: boolean) => { this.dontShowAgain = selected; })
          .hitTestBehavior(HitTestMode.Transparent)
        Text('不再提示（可在 设置-使用习惯 中重新打开）')
          .fontSize(fs(12, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
          .layoutWeight(1)
          .onClick(() => { this.dontShowAgain = !this.dontShowAgain; })
      }
      .width('100%')
      .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.md })
      .alignItems(VerticalAlign.Center)

      Column({ space: Spacing.sm }) {
        Button() {
          Text('仍要回复')
            .fontSize(fs(15, this.fontScale))
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
        }
        .width('100%')
        .height(44)
        .systemMaterial(ImmMaterial.accent(this.isDark))
        .backgroundColor('#CC3173FF')
        .borderRadius(Radius.full)
        .shadow({ radius: 14, color: this.isDark ? '#663173FF' : '#4D3173FF', offsetY: 4 })
        .accessibilityText('仍要回复')
        .onClick(() => { this.onConfirmReply(this.dontShowAgain); })

        Button() {
          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.paperplane'))
              .fontSize(fs(15, this.fontScale))
              .fontColor([Theme.textPrimary(this.isDark)])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            Text('跳转到官方贴吧')
              .fontSize(fs(15, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Theme.textPrimary(this.isDark))
          }
        }
        .width('100%')
        .height(44)
        .systemMaterial(ImmMaterial.cardAction())
        .backgroundColor(this.isDark ? '#B31B1E24' : '#B3FFFFFF')
        .borderRadius(Radius.full)
        .shadow({ radius: 10, color: this.isDark ? '#4D000000' : '#1F101824', offsetY: 3 })
        .accessibilityText('跳转到官方贴吧')
        .onClick(() => { this.onJump(); })
      }
      .width('100%')
      .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.lg })
    }
    .width('100%')
    .padding({ top: Spacing.md })
  }
}

@Entry
@Component
struct ThreadDetail {
  @State tid: string = '';
  @State detail: ThreadDetailModel | null = null;
  @State @Watch('onFloorsChanged') floors: FloorItem[] = [];
  /**
   * 楼层分块镜像（2026-12-05，单列渲染用）：floors 变化时重建，**未变化的块复用同一数组引用**。
   * 外层 ForEach 只比较十几个块引用，加载更多只碰新块 —— 替代整表几百条 key 的遍历。
   */
  @State floorChunks: FloorItem[][] = [];
  /**
   * 楼层整表纪元（2026-12-06「切排序/只看楼主内容不变」根治）：
   * 单列渲染的外层 ForEach key 是 `fc_${ci}`（2026-12-05 顿挫修复故意去掉内容），
   * ArkUI 对同 key 节点复用且**不重跑 item builder** —— 整表换血但块数不变时（切正序/倒序、
   * 只看楼主恰好块数相同），块内容换了界面却一张不重画（真机实测：数据已变、画面冻结）。
   * 本纪元只在「整表替换」（applyDetailResult）时 +1，并参与外层 key：
   * 换表 → 块重建、顺序当帧正确；加载更多（追加）纪元不变 → 尾块依然稳定，顿挫修复效果不丢。
   */
  @State floorEpoch: number = 0;
  /**
   * 多列分桶的「局部脏版本」（2026-12-07）：平板/横屏两列档的列 key 里带它。
   * 手机单列已改为 List + LazyForEach（见 FloorList），局部更新走 floorDataSource 通知，
   * 不需要块级 key 版本 —— 上一轮那套 chunkRev 在 List 路径上是死代码，已移除。
   */
  @State localRev: number = 0;
  // @State floors：楼层数据实体，Scroll + ForEach 全量渲染直接读取，赋值即驱动 UI 刷新
  private floorDataSource: FloorDataSource = new FloorDataSource();
  @State loadState: LoadState = LoadState.Loading;
  @State errorMsg: string = '';
  @State isDark: boolean = isDarkMode();
  @State commentText: string = '';
  @State replyTarget: string = '';   // 回复目标（楼层作者）
  @State sending: boolean = false;
  @State pendingReply: boolean = false;
  @State readyEmojiUrls: string[] = []; // EmojiLoader 下载转 PixelMap 成功的 URL（有这个就有 PixelMap 可 ImageSpan 渲染）
  @State failedEmojiUrls: string[] = []; // EmojiLoader 下载失败的 URL → 兜底显示中文文本
  // ===== 回复功能（P1，2026-12-04）：底栏回复入口 → 回复须知弹窗 → ReplySheet morph 面板 =====
  @State replyShow: boolean = false;
  /** 关闭请求令牌（onBackPress 通道）：自增 → 面板反向 morph 收起，返回手势不退页 */
  @State replyCloseTick: number = 0;
  /** 底栏回复胶囊实测矩形（vp）：ReplySheet morph 起点（接力盖住） */
  @State replyAnchor: ReplyAnchor = { x: 0, y: 0, width: 296, height: 46 };
  /** 回复卡终态宽（vp）：手机 屏宽−48 / 宽屏 dockPillWidth 封顶不变宽 */
  @State replyPanelWidth: number = 296;
  /** 楼层回复预填文本与 floor_num（底栏入口两值皆空 = 主楼回复） */
  @State replyPrefill: string = '';
  @State replyFloorNum: string = '';
  /** 楼中楼回复（P3 阶段一）：目标楼层 pid 与作者；pid 空 = 主楼回复 */
  @State replyPid: string = '';
  @State replyAuthor: string = '';
  /** 被回复评论作者 uid（A2：点楼中楼评论回复时携带；空 = 回复楼层本身） */
  @State replyUid: string = '';
  /** 被回复楼中楼评论 pid（A2：映射 proto sub_post_id；空 = 回复楼层本身） */
  @State replySubPid: string = '';
  /** 回复模式：'post' = 主楼 / 'comment' = 楼中楼（由 pid 是否为空决定） */
  @State replyMode: string = 'post';
  /** 回复须知「不再提示」标记（弹窗勾选与设置-使用习惯开关共用 CACHE_KEY.REPLY_NOTICE_OFF） */
  @State replyNoticeOff: boolean = false;
  /**
   * 长按复制（docs/帖子详细页长按复制文字功能补全.md）：各正文 Text 的「复制重建纪元」。
   * 复制完成后自增对应 key → RichTextContent 内单元素 ForEach 的 key 变化 → Text 节点整体重建
   * → 选中态随节点销毁清除。用 per-region key 而非共享 selection(start,end) 绑定：
   * selection 属性绑共享 @State 会把同一段选中范围套到所有绑定 Text 上（跨楼层串扰）；
   * 纪元重建只重建被复制的那一个节点。Record 更新须整体赋新对象触发重渲染（同 gridThumbFallbacks 口径）。
   */
  @State copyEpochs: Record<string, number> = {};

  /** 读取某正文区域的复制重建纪元（缺省 0；ForEach key 生成用） */
  private copyEpochOf(regionKey: string): number {
    return this.copyEpochs[regionKey] ?? 0;
  }

  /** 复制成功回调：toast 提示 + 自增纪元清除该 Text 的选中态 */
  private onTextCopied(regionKey: string): void {
    this.getUIContext().getPromptAction().showToast({ message: '复制成功' });
    // ArkTS 禁止对象展开（arkts-no-spread），Record 拷贝走 Object.keys 逐键赋值；
    // 其余 key 保留原值（纪元不变 → 对应 Text 节点不重建），只有被复制的区域自增
    const next: Record<string, number> = {};
    Object.keys(this.copyEpochs).forEach((k: string) => {
      next[k] = this.copyEpochs[k];
    });
    next[regionKey] = (this.copyEpochs[regionKey] ?? 0) + 1;
    this.copyEpochs = next;
  }

  private hasReadyEmoji(url: string): boolean {
    return EmojiLoader.has(url) || (this.readyEmojiUrls.indexOf(url) !== -1);
  }
  private hasFailedEmoji(url: string): boolean {
    return this.failedEmojiUrls.indexOf(url) !== -1;
  }
  // 通过 EmojiLoader + Referer 预取表情，成功后 readyEmojiUrls 加条目触发重绘
  private prefetchEmojisWithLoader(urls: string[]): void {
    for (const u of urls ?? []) {
      if (!u || u.length === 0) continue;
      if (EmojiLoader.has(u)) {
        if (this.readyEmojiUrls.indexOf(u) === -1) {
          this.readyEmojiUrls = [...this.readyEmojiUrls, u];
        }
        continue;
      }
      if (this.failedEmojiUrls.indexOf(u) !== -1) continue;
      EmojiLoader.ensure(u).then(() => {
        if (this.readyEmojiUrls.indexOf(u) === -1) {
          this.readyEmojiUrls = [...this.readyEmojiUrls, u];
        }
      }).catch(() => {
        if (this.failedEmojiUrls.indexOf(u) === -1) {
          this.failedEmojiUrls = [...this.failedEmojiUrls, u];
        }
      });
    }
  }

  // 兼容：隐藏预取器的 onComplete/onError 回调也会把结果写入 readyEmojiUrls/failedEmojiUrls（双保险）
  private markEmojiLoaded(url: string) {
    if (this.readyEmojiUrls.indexOf(url) === -1) {
      this.readyEmojiUrls = [...this.readyEmojiUrls, url];
    }
  }
  private markEmojiFailed(url: string) {
    if (this.failedEmojiUrls.indexOf(url) === -1) {
      this.failedEmojiUrls = [...this.failedEmojiUrls, url];
    }
  }
  @State pendingLinkUrl: string = '';
  @State showLinkDialog: boolean = false;
  /**
   * 跳转官方贴吧确认弹窗显隐（系统 CustomDialog + API 26 沉浸光感）。
   * 宿主已由「页面 body 内自绘 Stack 浮层」换成系统 CustomDialog —— 官方材质只认系统弹窗类宿主，
   * 自绘浮层挂 systemMaterial 必然判 out of scope（工程文档 §1.2 / §8）。
   * 保留单一布尔状态，真正 open/close 由 @Watch 驱动，既有 `this.showJumpDialog = x` 调用点零改动。
   */
  @State @Watch('onShowJumpChanged') showJumpDialog: boolean = false;
  /** 弹窗内的链接预览快照（`threadWebUrl()` 是宿主方法，不能进 @CustomDialog，§6.3） */
  @State jumpUrlPreview: string = '';
  /** 收藏表情确认弹窗：目标表情 pckId/picId/缩略图/原图 url 快照（P4.6） */
  @State collectMemePckId: number = 0;
  @State collectMemePicId: number = 0;
  @State collectMemeThumb: string = '';
  @State collectMemeUrl: string = '';
  @State focusInput: boolean = false;
  @State forumName: string = '';
  @State forumId: string = '';
  @State sortType: number = 0;
  @State seeLz: boolean = false;
  @State liked: boolean = false;
  @State collected: boolean = false;
  /**
   * 长按收藏钮 → 分类面板（复用 components/FavCategoryPicker，§6.8 系统半模态）。
   * 副作用边界（用户拍板方案 A）：面板内只做勾选 / 新建分类，**不写库**；只有「完成」回调
   * （applyPickCategory）才执行「收藏 + 归类」——下滑 / 点遮罩关闭 = 零副作用（误触无痕）。
   */
  @State pickerShow: boolean = false;
  /** 面板内分类列表 / 帖↔分类映射：打开面板时按账号现读（组件 @Link 双向绑定，新建分类会整体回写） */
  @State pickerCategories: FavCategory[] = [];
  @State pickerMappings: CategoryMapping[] = [];
  /** 面板勾选集合（分类 id；CATEGORY_DEFAULT_ID = 未分类，与具体分类互斥） */
  @State pickerChecked: string[] = [];
  /** 面板内新建分类输入态（置 true 时输入行展开，收起不关面板） */
  @State pickerCreating: boolean = false;
  /** 面板参与操作的帖子快照（本页恒为当前帖，@Prop 传给组件用于计数） */
  @State pickerTargets: string[] = [];
  /** 面板落库账号（打开面板时取自 AuthManager，@Prop 传给组件供新建分类写入） */
  @State pickerAccountId: string = '';
  @State commentRn: number = 3;
  @State openingSubPost: boolean = false;
  /** 楼中楼「查看更多」文字链按压态：记录正在被按住的 parentPid（空串=无按压） */
  @State subPostPressPid: string = '';
  // ===== 一镜到底图片预览（2026-09-27 v2 自绘飞行层方案）=====
  // 预览为全屏模态（bindContentCover，瞬开瞬收）；morph 由本页自绘飞行层完成——
  // 单一图片节点装在「格子矩形 → Contain 矩形」插值的 Cover 容器里，两端与真实内容
  // 逐像素吻合、全程只有一张图（geometryTransition 的两端内容交叉淡化是双影/闪现根源，弃用）。
  @State @Watch('clearPreviewShield') previewShow: boolean = false;
  /** 打开方向触摸屏障（2026-12-06）：openImagePreview 点击 → 解码空窗/飞行层期间下层页面
   *  完全可交互（飞行层 hitTest None 纯视觉），快速连点第二击落到楼层/评论卡会误开回复框。
   *  全屏透明屏障 hitTest Default 拦截（命中与透明度无关）；previewShow=true 即撤——
   *  PreviewView 根黑底自身命中接管。关闭飞回方向不挂屏障（保留滚动跟随特性），
   *  该方向穿透由 openReplyPanel 的阻塞态门控兜底。 */
  @State previewShieldShow: boolean = false;
  /** 关闭请求（onWillDismiss 路径）：PreviewView @Watch 复位缩放后回调 finishClosePreview */
  @State previewClosing: boolean = false;
  /** 模态挂载 PreviewView 的透传参数（urls/index/流式补页上下文） */
  @State previewParams: Record<string, Object> = {};
  /**
   * 预览打开代次（2026-12-05）：每次打开自增，作为 PreviewView 的 `.id()`。
   * 根因背景：PreviewView 的 `previewParams` 是普通成员（只在创建时读一次），而关闭时
   * `previewShow=false` 要等异步解码回来才落——「刚关完马上再开（如点『查看全部』）」会命中
   * 尚未销毁的旧实例 → 新参数被吞，仍按上一次的 urls/index 显示（表现为「打开上次看的那张」）。
   * 代次变化强制重建实例（等价于给组件换 key），参数/内部 currentIndex 一律重新初始化。
   */
  @State previewOpenEpoch: number = 0;
  // ===== 全部图片墙（2026-12-05）：预览页「九宫格」钮 / 分栏相册卡「查看全部」的落地页 =====
  /** 图墙可见（页内全屏层，与预览层同一棵树；黑底、沉浸、一镜到底） */
  @State galleryShow: boolean = false;
  /** 底部安全区高度（vp）：图墙底距 = 该值 + GALLERY_BOTTOM_BREATH，首帧兜底 0 */
  @State galleryBottomInset: number = 0;
  // ----- 图墙多选 / 长按（2026-12-05）-----
  /** 多选模式（长按任一格进入；顶栏切「取消 / 已选 N 张 / 全选」，底部出保存条） */
  @State gallerySelecting: boolean = false;
  /** 已选图片 URL（顺序即勾选顺序；用整体赋值触发重渲染） */
  @State gallerySelected: string[] = [];
  /** 图墙保存进行中与进度（批量保存期间底栏显示 x/y） */
  @State gallerySaving: boolean = false;
  @State gallerySaveDone: number = 0;
  @State gallerySaveTotal: number = 0;
  // ----- 图墙入场/退场动画（2026-12-05）-----
  // 入场：「黑块接力膨胀」——只有纯色块做形变（起点=触发件实时矩形），网格/顶栏只做错帧淡入，
  // 布局零重排 → 上百张图也不掉帧；退场整层 180ms 淡出（不反向收缩，逆动画比进场长会显拖）。
  @State galleryBackdropX: number = 0;
  @State galleryBackdropY: number = 0;
  @State galleryBackdropW: number = 0;
  @State galleryBackdropH: number = 0;
  @State galleryBackdropR: number = 0;
  /** 内容层（网格 + 顶栏）透明度与上浮：延迟 40ms、180ms EaseOut 进场 */
  @State galleryContentOpacity: number = 0;
  @State galleryContentDy: number = 8;
  /** 整层透明度：退场淡出用（进场恒 1） */
  @State galleryFade: number = 1;
  /** 入场进行中：内容层禁用命中（避免淡入期间误触格子） */
  @State galleryEntering: boolean = false;
  /** 退场进行中（收回来源）：同样吃住点击，避免点到正在露出的帖子页 */
  @State galleryExiting: boolean = false;
  /**
   * 系统标题栏是否隐藏（驱动 Navigation.hideTitleBar）。
   * 与 galleryShow 刻意解耦：galleryShow 要到退场动画结束才落 false，若同一个状态同时驱动
   * 标题栏显隐，回切瞬间标题内容会按旧值重建 → 顶栏永久透明（吧名胶囊消失）。
   * 现在：打开 → true；**退场一开始**就恢复 false（此刻黑块仍盖着顶部，看不见切换）。
   */
  @State galleryTitleHidden: boolean = false;
  /** 打开时的来源（节点 id + 矩形快照）：退场「收回来源」的目标 */
  private galleryOriginNodeId: string = '';
  private galleryOriginRect: number[] | null = null;
  private galleryEpoch: number = 0;
  private galleryAnimTimer: number = -1;
  private galleryContentTimer: number = -1;
  private galleryExitTimer: number = -1;
  private galleryScroller: Scroller = new Scroller();
  private galleryDataSource: UrlDataSource = new UrlDataSource();
  /**
   * 本次飞行的来源容器：'detail'（帖子宫格 / 分栏相册卡）/ 'wall'（图片墙）。
   * 关闭/打断飞回时要跟随**各自的**滚动位置做补偿（详情页 scroll ≠ 图墙 grid scroll）。
   */
  private morphScrollScope: string = 'detail';
  // ----- 飞行层 -----
  @State morphOverlayShow: boolean = false;
  @State morphBgOpacity: number = 0;
  @State morphX: number = 0;
  @State morphY: number = 0;
  @State morphW: number = 0;
  @State morphH: number = 0;
  /** 飞行容器圆角：起点=宫格圆角 18，落点全屏 0 */
  @State morphRadius: number = 0;
  @State morphSrc: string = '';
  /**
   * 交接位图（2026-09-27 v2.1）：打开 morph 前把本地文件解码为 PixelMap，飞行层与
   * 模态首帧共用同一张已解码位图——新 Image 节点不再各自二次解码，消除「打开后闪一下」
   * （解码空窗）与关闭交接空窗。
   */
  @State morphPixelMap: image.PixelMap | null = null;
  /** morph 代次：异步宽高解码回来时校验，防连点/重复开关的过期回调污染状态 */
  private morphEpoch: number = 0;
  // ----- 打开 morph 打断（2026-09-27 v2.3）-----
  /** 打开 morph 进行中（点击后解码/飞行期间，预览未挂载）：返回键打断反向飞回 */
  private openingMorph: boolean = false;
  /** 打开起点：打断反向时要飞回的宫格（打断期间页面可滚动，反向时重查实时矩形） */
  private openCellNodeId: string = '';
  private openStartRect: number[] | null = null;
  /**
   * 宫格图宽高比登记（2026-09-27 v2.5）：ThreadGridImage onComplete 上报（URL → w/h）。
   * 第一次点开（图片无本地缓存文件）时据此计算 Contain 矩形，第一次也有完整 morph。
   */
  private gridAspectByUrl: Map<string, number> = new Map();
  // ----- 关闭/打断 morph 的滚动跟随（2026-09-27 v2.3）-----
  /** 飞行容器滚动补偿量（vp）：内容滚动 delta 的反向值，让飞行图贴住目标格子 */
  @State morphFollowY: number = 0;
  /** morph 起点的滚动位置：关闭/打断时捕获，跟随量 = -(当前 - 起点) */
  private morphStartScrollY: number = 0;
  // ----- 分栏左栏侧卡「保存全部」状态（2026-12-05）-----
  /** 批量保存进行中：按钮置灰防重入 + 卡片内显示进度 */
  @State sideSaving: boolean = false;
  /** 已处理张数（成功 + 失败）/ 总张数，仅进行中显示 */
  @State sideSavedCount: number = 0;
  @State sideSaveTotal: number = 0;
  // 楼中楼预览点赞补齐：本会话已通过 pb/floor 校正过点赞的楼层集合（避免重复请求）
  private subPostLikesFetched: Set<string> = new Set<string>();
  private enrichingSubPostLikes: boolean = false;
  // §Z4a：首屏缺赞补齐的延后调度器（-1 表示空闲）
  private enrichTimer: number = -1;
  // 分页加载楼层：currentPage 追踪当前已加载到第几页，loadingMore 防止重复请求
  @State currentPage: number = 1;
  @State loadingMore: boolean = false;
  @State hasMoreFloors: boolean = true;
  @State totalFloorPage: number = 1;
  // ===== 无感翻页（2026-09-19）：滚动预取 + 尾部哨兵折中 =====
  /** 尾部加载提示是否浮出：后台预取路径超时（DETAIL_LOAD_HINT_DELAY）才置 true，用户显式触发/已触底立即置 true */
  @State loadingHintVisible: boolean = false;
  /** 尾部加载失败态：仅用户显式路径置位（后台预取失败保持静默，由触底兜底重试） */
  @State loadMoreFailed: boolean = false;
  /** 尾部提示延时器句柄（setTimeout 返回值，-1 = 空闲）：退页时必须清理，防回调落到已销毁组件 */
  private loadingHintTimer: number = -1;
  /** 内容高 / 视口高（vp）：滚动预取剩余距离 = 内容高 - 视口高 - 当前偏移，口径同 HomeTab / ThreadList */
  private detailContentH: number = 0;
  private detailViewportH: number = 0;
  /** 上次触发预取的滚动偏移（-1 = 未触发过）：节流用 */
  private lastPrefetchY: number = -1;
  // ===== [LMD] 多列加载更多诊断（临时，验收后整段删除）=====
  /** onReachEnd 打点节流时间戳 */
  private lmdReachAt: number = 0;
  /** 滚动预取几何打点节流时间戳 */
  private lmdPrefetchAt: number = 0;
  /** 多列渲染快照去重键（floors+窗口），相同则不重复输出 */
  private lmdColKey: string = '';
  /** 窗口推进打点节流时间戳 */
  private lmdWinAt: number = 0;
  /** 上次窗口计算时的列数：列数变化（形态/窗口切换）需要收紧窗口，否则单列攒下的大窗口会瞬间全量真卡化 */
  private lastWinCols: number = 0;
  // ===== 多列窗口补齐泵（2026-12-13 甲方案二轮：灰块根治）=====
  /** 泵定时器句柄（-1 = 空闲） */
  private winPumpTimer: number = -1;
  /** 泵目标 end（只增不减，达到后清 0） */
  private winPumpTarget: number = 0;
  @StorageLink('fontScale') fontScale: number = 1.0;
  /** 页面可见时自增，强制组件重建使字号实时生效 */
  @State fontSizeTick: number = 0;
  // 骨架屏→内容过渡（2026-09-20 A+C 接力式）：内容初始透明 + 上浮，骨架退场后落定进场
  @State contentOpacity: number = 0.0;
  @State skeletonOpacity: number = 1.0;
  /** 内容进场初始上浮量（vp）：随淡入归零形成"落定"运动感；缓存直出路径直接置 0 */
  @State contentTranslateY: number = CONTENT_RISE_VP;
  /** 骨架屏实际可见时刻（C：最短停留计算用） */
  private skeletonShownAt: number = 0;
  /** 接力过渡进行中标记（防重入：fadeInContent 可能被结果路径与缓存回落路径先后触发） */
  private fadeRelayRunning: boolean = false;
  /** 接力动画代次：loadDetail（切排序/只看楼主/刷新）递增作废在途定时器，防止旧过渡打断新一轮 */
  private fadeGeneration: number = 0;
  /** 详情加载代次（2026-12-06）：排序胶囊常驻可点后，快速反向切会并发两轮请求，代次小的响应整体丢弃 */
  private detailLoadGen: number = 0;
  /** 2026-09-20（分区上屏）：楼层区构建闸门——false 时楼层/回复头/尾哨兵不进组件树，楼主卡先独立绘制 */
  @State floorsReady: boolean = false;
  /** 2026-09-20（分区上屏）：楼层区进场淡入透明度（随楼主卡落定后 120ms 启动） */
  @State floorsOpacity: number = 0;
  /** P3（2026-09-28 流畅度）：楼层淡入动画进行中标记 —— renderGroup 离屏合成开关。
   *  动画期间整组子树烘焙成一张纹理，opacity 逐帧只做纹理级透明度合成，不再逐帧重绘
   *  整棵楼层子树；动画收束/被打断时关闭，避免常驻离屏纹理占内存。 */
  @State floorsRevealing: boolean = false;
  private floorsRevealTimer: number = -1;
  /** 迟滞骨架定时器（2026-12-05）：切排序 / 只看楼主时旧内容先原地保留，慢网 300ms 才落骨架 */
  private skeletonDelayTimer: number = -1;
  /**
   * P4 楼层渐进挂载（2026-09-26 丢帧治理）：FloorColumnsBlock 只渲染 floors 的前缀
   * mountedFloorCount 层（@State 驱动重渲染），滚动接近末尾按批追加、定位前按需扩到目标层。
   * 非虚拟容器：已挂载卡片 key 稳定复用，与历史 floor-vanish 修复不冲突。
   */
  @State mountedFloorCount: number = 0;
  /**
   * 2026-12-06 楼层窗口化：窗口下界（含）。楼层 idx < floorWinStart 渲染为实测高度占位，
   * 楼层卡组件真卸载——退出页面时销毁量 = 窗口内楼层数（恒定 ~10 层），不再随帖内滑动量增长。
   * 滚动中限速卸载（冷却 600ms / 每次≤4 层），停歇（onScrollStop）一次卸到位。
   */
  @State floorWinStart: number = 0;
  /**
   * 窗口上界（不含，2026-12-06 上界窗口化）：窗口 = [floorWinStart, floorWinEnd)。
   * mountedFloorCount 只增不减，回滑时仅下移 start 会让窗口无限变长（滑到底再回顶 = 整个前缀复挂），
   * 故回滑时 end 也随之下移（渐进 2 层/帧，下限 start + MIN_KEEP），把远端楼层换回实测高度占位；
   * 下滑时末层接近视口底则 end 向下扩（渐进 2 层/帧，上限 mountedFloorCount）。
   */
  @State floorWinEnd: number = 0;
  /** 楼层实测高度表（floorId → vp）：占位高度来源，回滑零跳变的保证 */
  private floorHeightMap: Map<string, number> = new Map<string, number>();
  /** 卸载冷却时间戳 */
  private floorWinLastAt: number = 0;
  /** 窗口诊断打点限流（2026-12-06 改造期临时日志，验证后删） */
  private fwDiagAt: number = 0;
  /** 上一帧滚动偏移（窗口方向判定用；-1 = 重置，下一帧 dy 视为 0） */
  private lastWinOffset: number = -1;
  /** 停手收紧限流时间戳（防止慢滑被误判停手后每帧反复收放导致闪烁） */
  private lastIdleSlimAt: number = 0;
  /** 停手收紧保险定时器：最后一次滚动后 500ms 一定补一次 floorWinCheck（不依赖 onScrollStop 是否触发） */
  private idleSlimTimer: number = -1;
  /** 退场瘦身泵定时器（2026-12-06 退出动画掉帧治理） */
  private exitSlimTimer: number = -1;
  /**
   * 2026-12-06 卸载泵：渐进卸载（每 16ms 卸 1 层）到目标下界。
   * 一次卸多层的单帧销毁成本（富文本/宫格组件销毁）是帖内滑动「闪烁」的来源——
   * 泵化后与挂载泵（每 16ms 挂 2 层）同节奏，帧成本同量级。
   */
  private floorWinPumpTarget: number = 0;
  private floorWinPumpTimer: number = -1;
  /** 分帧挂载泵（2026-12-05）：目标挂载层数（0 = 无在途）与定时器句柄（-1 = 空闲） */
  private floorMountTarget: number = 0;
  private floorMountPumpTimer: number = -1;
  /** 待合并的楼中楼点赞（floorId → pb/floor 返回的完整评论列表）：滚动中只收集不落地（2026-12-05） */
  private pendingSubPostLikes: Map<string, CommentItem[]> = new Map<string, CommentItem[]>();
  private subPostLikesFlushTimer: number = -1;
  /** 最近一次详情页滚动时刻（ms）：批量落地的"滚动中不写"判定 */
  private lastDetailScrollAt: number = 0;
  /**
   * 骨架屏是否已获准出现（§P0-4 首屏免骨架屏）：
   * 首屏 open 时先按住 120ms —— 这段窗口内命中缓存（预取/内存/磁盘）就直接出内容，
   * 全程不出现骨架屏，也就没有"骨架屏一闪 → 内容"的白等；超时未出内容才放行骨架屏。
   * 已有内容后的重新加载（切排序 / 只看楼主 / 强制刷新）立即置 true，骨架屏表现与改造前一致。
   */
  @State skeletonVisible: boolean = false;
  /**
   * 形态切换平滑化（2026-09-13）：缓存 `splitMode()` 的**结果**，只在真正跨形态（横↔竖）时
   * 写一次 —— 避免旋转过程中 `currentWidth` / `pageHeight` 每帧变化导致布局分支反复求值、
   * 触发多次全量重建（楼层卡全部重建是「切换卡一下」的主要成本）。
   * 分支渲染统一读本状态（不再直接调 splitMode()），保证一次旋转只切一次。
   */
  @State isSplit: boolean = false;
  // API26+ 真机沉浸光感：materialSupported 为 true 时 build 走官方 Tabs 悬浮条壳（底部 Dock 整体入
  // .tabBar() 槽位，材质由 barFloatingStyle.systemMaterial 悬浮条本体渲染）；其余走原手写叠放路径。
  @State materialSupported: boolean = false;
  /**
   * 官方悬浮条首帧重排触发（2026-09-13；P-B′ 期间随 barFloatingStyle 一并移除，2026-09-19 回退恢复）：
   * 官方悬浮条存在首帧时序问题 —— 首次进入时槽内内容不随岛视觉居中（点赞/收藏/跳转/发送整体偏上、
   * 参差），**旋转一下触发系统重排后才正常**（用户真机复现）。修复 = 进页后对 `barBottomMargin`
   * 施加一次 0.5vp 微变（视觉不可察），模拟旋转的「布局参数变化 → 系统重排悬浮条」。
   * 手机同样会 nudge 一次，0.5vp 无感；若 300ms 不够（数据慢）可再调时机。
   */
  @State dockNudge: number = 0;
  // ===== 「帖子沉浸式阅读」（设置 → 个性化，2026-09-18）=====
  /** 设置项真源：AppStorage `immersiveReading`（UsageHabitsManager 冷启动恢复 / 设置页写入），默认关 */
  @StorageLink('immersiveReading') @Watch('onImmersiveReadingChanged') immersiveReading: boolean = false;
  /**
   * 沉浸态：true = 顶栏三钮 / 排序胶囊 / 评论底栏已藏起。
   * **只存页面局部 @State，绝不写 AppStorage** —— 写全局会让切页 / 换帖残留隐藏态（文档 §6.1 D1 类风险）。
   * 由 onDetailScroll 的方向阈值翻转；关闭开关 / 返回本页 / 触底时立即复位。
   */
  @State immersiveHidden: boolean = false;
  /** 同方向滚动累计量（vp，私有，不参与渲染 —— 逐帧写 @State 会在高刷档掉帧） */
  private immersiveAccum: number = 0;
  /** 上一次滚动位置（vp）：本工程 onScroll 第二参按「累计滚动位置」使用，增量须自算 */
  private immersiveLastY: number = 0;
  /** 滚动位置是否已初始化（首帧只记录不判定，避免拿别处残留值算增量） */
  private immersiveLastReady: boolean = false;
  /**
   * 玻璃侧独立状态位（DT-N）：与内容侧 `immersiveHidden` **不同步**，只驱动 `barFloatingStyle` 的
   * `barWidth`（隐藏态收 0 ⇒ 胶囊无面积 ⇒ 系统不渲染玻璃）。错帧时机见 hideImmersive / showImmersive。
   */
  @State immersiveGlassHidden: boolean = false;
  /** 玻璃侧延时器句柄（setTimeout 返回值，-1 = 空闲）：重排前与退页时清理 */
  private immersiveGlassTimer: number = -1;
  /** 唤出幂等位：置顶保护分支每帧都会调 showImmersive，防止把内容无限顺延（回顶后要等弹跳结束才回来） */
  private immersiveShowPending: boolean = false;
  // 壳分支悬浮岛宽度依赖的屏宽（onAreaChange 实时更新）
  @State currentWidth: number = 360;
  // ===== 平板适配（docs/TiebaPura平板适配.md §4.9）=====
  /** 大屏形态设备（平板 / 2in1 / 折叠屏）：静态判定一次。折叠屏 deviceType 为 'phone'，必须单独用 isFoldable 识别 */
  private readonly isWideFormDevice: boolean = detectWideFormDevice();
  /** 窗口高（vp）：与 currentWidth 配对做横竖屏判定；aboutToAppear 取首帧初值，onAreaChange 兜底 */
  @State pageHeight: number = 800;
  // 从消息页带过来的目标楼层 pid，加载后自动滚动并高亮
  @State targetFloorId: string = '';
  @State highlightFloorId: string = '';
  // 消息定位上下文：isFloor=0（楼中楼回复）时，楼层就位后自动拉起楼中楼详情定位
  @State notifyIsFloor: string = '';
  @State notifyReplyerId: string = '';
  @State notifyReplyerName: string = '';
  @State notifyContent: string = '';
  /** 消息携带的引用评论/楼层 pid（quote_pid）：postId 非楼层 pid 时，以它探测父楼层 */
  @State notifyQuotePid: string = '';
  /** 通知消息原始 post_id（多数场景是楼中楼评论 pid），进楼中楼页后按评论 pid 精确高亮 */
  @State notifyMsgPostId: string = '';
  /** 楼中楼自动定位已触发标志（避免返回本页时重复拉起） */
  private notifySubPostHandled: boolean = false;
  /** 浏览历史本页只写一次（applyDetailResult 会被缓存 / 网络 / 身份补齐多次调用） */
  private historyRecorded: boolean = false;
  /** 楼中楼目标解析已尝试标志（一次性，避免重复探测） */
  private notifyResolveHandled: boolean = false;
  /** 楼层自动定位到底未命中的提示是否已弹出（只提示一次） */
  private locateNoticeShown: boolean = false;
  private scroller: Scroller = new Scroller();
  /** 横屏分栏·左栏独立滚动控制器（§4.9 DT-I）：主楼不参与分页与定位，故不挂 onReachEnd / id */
  private scrollerLeft: Scroller = new Scroller();

  aboutToAppear(): void {
    // §DIAG（P3）：详情页进出（与首页/吧主页同款，便于长帧按页面归因）
    DiagBeacon.scene('enter', 'page=ThreadDetail');
    // P0-2 归因打点：详情页是本期报告的第三页，进入即登记页面上下文
    PerfTrace.setPage('ThreadDetail');
    MaterialManager.init();
    // 首帧形态初值（§4.9 DT-A）：onAreaChange 只在尺寸变化后触发，横屏冷启动若不预置会先按竖屏判定再跳分栏；
    // 顺带把 currentWidth 从写死的 360 换成真实窗口宽（口径与 §4.8 T-B 同源）。
    try {
      const d = display.getDefaultDisplaySync();
      const ui = this.getUIContext();
      const w: number = ui.px2vp(d.width);
      const h: number = ui.px2vp(d.height);
      if (w > 0 && h > 0) {
        this.currentWidth = w;
        this.pageHeight = h;
      }
    } catch (e) {
      // 忽略：窗口未 attach 时取宽高会失败，onAreaChange 会兜底
    }
    // 形态切换平滑化：首帧就固化分栏结果（横屏冷启动直接走分栏，不会先竖后跳）
    this.isSplit = this.splitMode();
    this.materialSupported = MaterialManager.isSupported() && MaterialManager.getApiLevel() >= 26;
    // §P0-4 首屏免骨架屏：120ms 内拿到内容（预取合流 / 内存 / 磁盘缓存命中）则本次打开全程不挂骨架屏；
    // 超时仍无内容才放行。已有内容后的重新加载走 loadDetail 内的立即置位，不进这条延时。
    setTimeout(() => {
      if (this.loadState === LoadState.Loading) {
        this.skeletonVisible = true;
        // C：记录骨架可见时刻，供 fadeInContent 计算最短停留
        this.skeletonShownAt = Date.now();
      }
    }, 120);
    // 首帧重排触发（2026-09-13，回退 P-B′ 后恢复）：300ms = 首帧布局已稳定、且早于用户读完内容。
    setTimeout(() => {
      this.dockNudge = 1;
    }, 300);
    const params = this.getUIContext().getRouter().getParams() as Record<string, string>;
    if (params && params.tid) {
      this.tid = `${params.tid}`;
    }
    if (params && params.forum) {
      this.forumName = `${params.forum}`;
    }
    if (params && params.fid) {
      this.forumId = `${params.fid}`;
    }
    if (params && params.postId) {
      this.targetFloorId = `${params.postId}`;
      this.notifyMsgPostId = `${params.postId}`;
    }
    if (params && params.quotePid) {
      this.notifyQuotePid = `${params.quotePid}`;
    }
    if (params && params.notifyIsFloor) {
      this.notifyIsFloor = `${params.notifyIsFloor}`;
    }
    if (params && params.notifyReplyerId) {
      this.notifyReplyerId = `${params.notifyReplyerId}`;
    }
    if (params && params.notifyReplyerName) {
      this.notifyReplyerName = `${params.notifyReplyerName}`;
    }
    if (params && params.notifyContent) {
      this.notifyContent = `${params.notifyContent}`;
    }
    this.isDark = isDarkMode();
    // 回复须知「不再提示」标记（弹窗勾选与设置-使用习惯开关共用同一把键）
    CacheManager.getInstance().get(CACHE_KEY.REPLY_NOTICE_OFF).then((v: string | undefined) => {
      this.replyNoticeOff = v === '1';
    }).catch(() => { /* 缺省每次弹 */ });
    if (this.tid.length === 0) {
      this.loadState = LoadState.Error;
      this.errorMsg = '缺少帖子 ID，无法打开帖子';
      return;
    }
    this.loadDetail();
  }

  /**
   * 切换 正序 / 倒序（排序胶囊唯一入口：官方槽位版与旧叠放版两套 UI 共用）。
   * 先改状态（触发外壳 ForEach key 变化 → 标签当帧正确），再发起加载。
   */
  private toggleSortType(): void {
    this.sortType = this.sortType === 0 ? 1 : 0;
    console.info(`[TD] switch sort=${this.sortType} seeLz=${this.seeLz ? 1 : 0} tid=${this.tid}`);
    this.loadDetail();
  }

  /** 切换 只看楼主 / 只看全部（同上，两套 UI 共用单一入口） */
  private toggleSeeLz(): void {
    this.seeLz = !this.seeLz;
    console.info(`[TD] switch seeLz=${this.seeLz ? 1 : 0} sort=${this.sortType} tid=${this.tid}`);
    this.loadDetail();
  }

  // 详情缓存 key：区分排序方式与"只看楼主"，避免串数据
  private threadDetailCacheKey(): string {
    return `${this.tid}_${this.sortType}_${this.seeLz ? 1 : 0}`;
  }

  // 是否有可读正文内容（正文纯文本 / 富文本片段 / 图片 / 楼层任一非空）。
  // 用于识别"空壳结果"：帖子的标题元数据能解析出来，但正文与楼层全部缺失。
  private hasVisibleDetailContent(detail: ThreadDetailModel | null, floors: FloorItem[]): boolean {
    if (!detail) {
      return false;
    }
    return `${detail.contentText ?? ''}`.trim().length > 0
      || (detail.images ?? []).length > 0
      || (detail.fragments ?? []).length > 0
      || floors.length > 0;
  }

  // 将详情结果应用到页面状态（缓存秒开 / 网络刷新 / 身份补齐回调共用，行为一致）
  private applyDetailResult(result: ThreadDetailResult): void {
    // 防劣化：pb/page 偶发返回"有标题但正文/楼层全空"的残缺响应时，
    // 若当前页面已展示可读内容（正文/图片/楼层任一非空），保留现状不被空壳清空，
    // 避免"秒开正常 → 后台刷新被空结果覆盖"的二次变白。
    if (this.hasVisibleDetailContent(this.detail, this.floors) && !this.hasVisibleDetailContent(result.detail, result.floors)) {
      return;
    }
    this.detail = result.detail;
    // 元数据先写（轻量，不触发大重建）
    this.totalFloorPage = result.detail.totalPage ?? 1;
    this.hasMoreFloors = this.currentPage < this.totalFloorPage;
    this.liked = result.detail.isLiked === true;
    if (result.detail.forumName.length > 0) {
      this.forumName = result.detail.forumName;
    }
    if ((result.detail.forumId ?? '').length > 0) {
      this.forumId = result.detail.forumId ?? '';
    }
    if (this.forumName.trim().length === 0 && result.detail.forumName.trim().length > 0) {
      this.forumName = result.detail.forumName.trim();
    }
    // 浏览历史：数据一落地就记录（内存缓存秒开 / 磁盘缓存秒开 / 网络返回三条路径共用）。
    // 旧实现只在网络成功分支里记录 → 命中缓存且网络异常时该帖不进历史、浏览历史列表看不到。
    this.recordHistoryOnce();
    // 2026-12-07（打开掉帧根治）：楼层下一帧写入——首帧只构主楼，避免「主楼 + 首屏楼层
    // + 分块重建」同帧（真机 FSTAT：TD proto 落地那一帧 196ms，主楼占大头）。
    const floorsToApply: FloorItem[] = result.floors;
    const tidSnapshot: string = this.tid;
    setTimeout((): void => {
      if (!this.pageAlive || this.tid !== tidSnapshot) {
        return;
      }
      this.floors = floorsToApply;
      // 整表换血：推进纪元 → 单列分块外层 key 变化 → 块重建（切排序/只看楼主/刷新/缓存直出/身份补齐全覆盖）。
      // 追加路径（loadMoreFloors）**不得**推进纪元，否则尾块会整块销毁重建（2026-12-05 顿挫回归）。
      this.floorEpoch += 1;
      // P4：floors 整体替换同步重排挂载前缀（首装取 INITIAL 批；补水/刷新保留已增长量）
      this.resetFloorMount();
      this.floorDataSource.setData(floorsToApply);
      // 图墙开着时整表重同步（刷新/换排序后图片集合可能整体变化，不能只追加）
      if (this.galleryShow) {
        this.galleryDataSource.setData(this.collectAllImages());
      }
      // 若从消息页带入了目标楼层，内容就位后延迟重试滚动高亮（首帧几何信息可能未就绪）
      this.scheduleScrollToTargetFloor();
    }, 16);
  }

  /**
   * 写一次浏览历史（页面实例内只写一次：applyDetailResult 会被内存缓存 / 磁盘缓存 /
   * 网络结果 / 身份补齐回调多次调用，重复写没必要且增加磁盘 IO）。
   */
  private recordHistoryOnce(): void {
    if (this.historyRecorded) {
      return;
    }
    const detail: ThreadDetailModel | null = this.detail;
    if (detail === null) {
      return;
    }
    const tid: string = `${detail.tid ?? ''}`.trim().length > 0 ? `${detail.tid}`.trim() : this.tid.trim();
    if (tid.length === 0) {
      return;
    }
    this.historyRecorded = true;
    this.recordThreadHistory(detail, tid).catch((): void => {
    });
  }

  // v68: 详情接口未解析 isCollected，改用本地收藏缓存判断（缓存与云端同步，收藏/取消时都会更新）
  private async applyCollectedState(result: ThreadDetailResult): Promise<void> {
    this.collected = result.detail.isCollected === true || await this.isCollectedLocally(this.tid);
  }

  /** 目标楼层是否已加载到当前 floors */
  private targetFloorLoaded(): boolean {
    return this.targetFloorId.length > 0
      && this.floors.some((floor: FloorItem): boolean => floor.floorId === this.targetFloorId);
  }

  // ===== P4 楼层渐进挂载（2026-09-26 丢帧治理）=====

  /** 当前应渲染的楼层前缀（多列分桶读这里；单列走 floorChunks 分块） */
  private mountedFloors(): FloorItem[] {
    if (this.mountedFloorCount >= this.floors.length) {
      return this.floors;
    }
    return this.floors.slice(0, this.mountedFloorCount);
  }

  /**
   * floors 变化（整表替换 / 加载追加 / 点赞回写）→ 重建分块镜像。
   * 块内逐项引用比较，全部未变的块直接复用旧数组引用（ForEach 会跳过该块子树）。
   * 成本：一次 O(楼层数) 的引用比较（几百次，亚毫秒），远低于 ForEach 全量 diff。
   */
  private onFloorsChanged(): void {
    const total: number = this.floors.length;
    const size: number = DETAIL_FLOOR_RENDER_CHUNK;
    const chunks: FloorItem[][] = [];
    for (let i: number = 0; i < total; i += size) {
      const end: number = Math.min(total, i + size);
      const count: number = end - i;
      const prev: FloorItem[] | undefined = this.floorChunks[i / size];
      let same: boolean = prev !== undefined && prev.length === count;
      if (same && prev !== undefined) {
        for (let k: number = 0; k < count; k++) {
          if (prev[k] !== this.floors[i + k]) {
            same = false;
            break;
          }
        }
      }
      chunks.push((same && prev !== undefined) ? prev : this.floors.slice(i, end));
    }
    // 引用全同（如点赞回写只换了块内对象但块引用未变的情况不会走到这里）→ 不写回，避免无意义重建
    let identical: boolean = chunks.length === this.floorChunks.length;
    if (identical) {
      for (let i: number = 0; i < chunks.length; i++) {
        if (chunks[i] !== this.floorChunks[i]) {
          identical = false;
          break;
        }
      }
    }
    if (!identical) {
      this.floorChunks = chunks;
    }
  }

  /** 多列档的局部脏标记（整列重建，仅平板/横屏两列使用；手机上该值不参与任何 key） */
  private bumpLocalRev(): void {
    this.localRev += 1;
  }

  /** 第 ci 块当前应渲染的楼层：整块已挂满返回原引用，尾块按挂载前缀截断 */
  private floorChunkItems(ci: number, chunk: FloorItem[]): FloorItem[] {
    const start: number = ci * DETAIL_FLOOR_RENDER_CHUNK;
    if (this.mountedFloorCount >= start + chunk.length) {
      return chunk;
    }
    const visible: number = Math.max(0, this.mountedFloorCount - start);
    if (visible >= chunk.length) {
      return chunk;
    }
    return chunk.slice(0, visible);
  }

  // ===== 2026-12-06 楼层窗口化：高度表 / 占位高度 / 卸载与回挂 =====

  /**
   * 楼层实测高度记录：楼层卡 onAreaChange 回填（楼层高度由数据唯一决定，持续更新安全无跳变）。
   * 2026-12-13 甲方案：高度表按「列数」分键 —— 同一楼层在 1/2/3 列下列宽不同、卡高不同，
   * 混用会让「宽度变化后占位高度错 → 滚动位置跳变」。
   */
  private recordFloorHeight(floorId: string, h: number): void {
    if (h <= 0) {
      return;
    }
    const key: string = `${this.replyColumns()}_${floorId}`;
    const prev: number | undefined = this.floorHeightMap.get(key);
    if (prev === undefined || Math.abs(h - prev) > 0.5) {
      this.floorHeightMap.set(key, h);
    }
  }

  /** 多列列宽（估算正文换行用，与 floorColumnsData 同式） */
  private multiColWidth(cols: number): number {
    const c: number = Math.max(1, cols);
    return Math.max(80, (this.currentWidth - Spacing.lg * 2 - Spacing.md * (c - 1)) / c);
  }

  /** 占位/卸载计算用楼层高度：实测优先，未实测（多列窗口外从未挂载过）用结构估算兜底 */
  private floorHeightOf(floor: FloorItem): number {
    const cols: number = this.replyColumns();
    const hit: number | undefined = this.floorHeightMap.get(`${cols}_${floor.floorId}`);
    if (hit !== undefined) {
      return hit;
    }
    return this.estimateFloorCardHeight(floor, this.multiColWidth(cols));
  }

  /** 楼层 [from, to) 的渲染高度和（含层间 space.sm）：卸载量与占位块计算用（低频调用，不缓存） */
  private floorRangeHeight(from: number, to: number): number {
    let sum: number = 0;
    const upper: number = Math.min(to, this.floors.length);
    for (let i: number = from; i < upper; i++) {
      sum += this.floorHeightOf(this.floors[i]);
      if (i > from) {
        sum += Spacing.sm;
      }
    }
    return sum;
  }

  /**
   * 窗口检查（挂 onDetailScroll 每帧实时）：用窗口首层几何（getRectangleById）判定卸载/回挂。
   * 卸载（向下滑）：首层底边滚出视口顶 KEEP_VP 之外 → 收紧下界（冷却 600ms / 每次≤4 层）；
   * 回挂（向上回滑）：首层顶边回到视口顶上方 CATCHUP_VP 内 → **当帧立即**回退 2 层——
   *   2026-12-06 二次修正：原「100ms 降频 + 16ms 泵 + 步长 2」三重限速跟不上回滑速度，
   *   占位骨架区长时间暴露（用户截图实锤），改为 ThreadList 同款实时节奏（每帧检查立即切）。
   */
  /**
   * 窗口上界（不含）。
   * 单列：挂载前缀（List/B 方案的数据上限）；多列（甲方案 2026-12-13）：数据全量 ——
   * 多列没有系统虚拟化，窗口本身就是渲染范围，若仍以 mounted 前缀为上界，就会出现
   * 「前缀没推进 → 窗口推不动 → 新内容不上屏」这一类问题（本 bug 的第二个来源）。
   */
  private winUpperBound(): number {
    return this.replyColumns() > 1 ? this.floors.length : this.mountedFloorCount;
  }

  /** 窗口保底真卡层数：多列一帧可见楼层更多（2 列 × 视口/卡高），保底要比单列大，否则最小窗口装不满一屏 */
  private winMinKeep(): number {
    return this.replyColumns() > 1 ? 10 : FLOOR_WIN_MIN_KEEP_LAYERS;
  }

  /** 取消窗口补齐泵（回滑 / 换表 / 退页：避免继续把 end 往后推） */
  private cancelWinPump(): void {
    if (this.winPumpTimer !== -1) {
      clearTimeout(this.winPumpTimer);
      this.winPumpTimer = -1;
    }
    this.winPumpTarget = 0;
  }

  /**
   * 从当前 end 往后累加「实测优先、估算兜底」的楼层高度，算出覆盖 bufVp 需要的楼层序号。
   * 估算偏矮时会多算几层 —— 偏保守，宁可多挂两三张也不让视口下方露灰。
   */
  private winTargetEndByBuffer(bufVp: number): number {
    let acc: number = 0;
    let i: number = this.floorWinEnd;
    const n: number = this.floors.length;
    while (i < n && acc < bufVp) {
      acc += this.floorHeightOf(this.floors[i]);
      i++;
    }
    return Math.min(n, i + 2);
  }

  /**
   * 窗口跳跃对齐（2026-12-13 甲方案三轮 · 空白根治）：
   * 用滚动偏移占总内容高的比例反推视口所在的楼层序号，把窗口直接设为 [idx−4, idx+16)。
   * 必须存在的原因：回挂限速 2 层/帧、且停手不继续回挂，一旦发生「一键回顶 / 跳楼 / 滚动条拖拽」
   * 这类程序化大跳，窗口 start 会停在原处（实测 start=12~16），视口上方全成占位 → 整片空白。
   * 对齐后窗口恒定约 20 层（覆盖视口上下各数屏），既不空白也不会膨胀成 40 层。
   */
  private alignWinToOffset(y: number): void {
    const n: number = this.floors.length;
    if (n <= 0 || this.detailContentH <= 0) {
      return;
    }
    const ratio: number = Math.max(0, Math.min(1, y / this.detailContentH));
    const idx: number = Math.floor(ratio * n);
    const curLen: number = this.floorWinEnd - this.floorWinStart;
    // 已覆盖视口且窗口不膨胀 → 保持不动（避免原地停手也整片重建，产生一次长帧）
    if (this.floorWinStart <= idx && this.floorWinEnd >= Math.min(n, idx + 10) && curLen <= 24) {
      return;
    }
    const start: number = Math.max(0, idx - 4);
    const end: number = Math.min(n, idx + 16);
    const normEnd: number = Math.max(end, start + this.winMinKeep());
    if (start === this.floorWinStart && normEnd === this.floorWinEnd) {
      return;
    }
    this.floorWinStart = start;
    this.floorWinEnd = normEnd;
    this.lastWinOffset = -1; // 程序化对齐：下一帧 dy=0，避免被当成用户滑动
    this.cancelWinPump();    // 对齐以视口为准，取消旧补齐目标
    this.lmdWinAt = 0;       // 让对齐本身打一条 win 日志，便于验收
  }

  /**
   * 多列窗口补齐泵（2026-12-13 甲方案二轮）：每帧 2 层把 end 推到 target。
   * 为什么必须泵：每层都是真实建卡（10~20ms），一次扩 10 层就是 100~200ms 长帧；
   * 泵把成本摊到帧上（2 层 ≈ 20~40ms），停手后 ~100ms 补齐，用户基本看不到灰块。
   */
  private pumpWinExtend(target: number): void {
    if (this.replyColumns() <= 1) {
      return; // 单列走 List 虚拟化，不存在窗口
    }
    const t: number = Math.min(Math.max(target, this.floorWinEnd), this.winUpperBound());
    if (t <= this.floorWinEnd) {
      return;
    }
    this.winPumpTarget = Math.max(this.winPumpTarget, t);
    if (this.winPumpTimer !== -1) {
      return;
    }
    const step = (): void => {
      this.winPumpTimer = -1;
      if (!this.pageAlive || this.pageHiding) {
        this.winPumpTarget = 0;
        return;
      }
      const goal: number = Math.min(this.winPumpTarget, this.winUpperBound());
      if (this.floorWinEnd >= goal) {
        this.winPumpTarget = 0;
        return;
      }
      this.floorWinEnd = Math.min(goal, this.floorWinEnd + 2);
      if (this.floorWinEnd < goal) {
        this.winPumpTimer = setTimeout(step, 16);
      } else {
        this.winPumpTarget = 0;
      }
    };
    this.winPumpTimer = setTimeout(step, 16);
  }

  private floorWinCheck(): void {
    // 2026-12-07（A 方案）：单列走 List 虚拟化，由系统管理可见项 → 手写窗口停用。
    // 2026-12-13（甲方案）：多列无系统虚拟化，必须自己管窗口 —— 因而从「全局停用」改为「仅单列停用」。
    if (USE_LIST_MODE && this.replyColumns() <= 1) {
      return;
    }
    // 2026-12-07（退场掉帧）：pop 开始后不再做窗口对齐——真机日志实锤：exit 日志前 150ms
    // 仍有 [FWIN] idle 在改 floorWinEnd（29→80），退场页持续重渲染。退场瘦身由 beginExitSlim 专管。
    if (this.pageHiding) {
      return;
    }
    // 窗口自愈：end 越界 / 窗口为空时钳回合法区间（上界见 winUpperBound）
    const upper: number = this.winUpperBound();
    const colsNow: number = this.replyColumns();
    if (colsNow !== this.lastWinCols) {
      // 列数变化（2↔3 列、单列↔多列）：列宽与卡高全变，且单列攒下的大窗口不能带进多列
      //（否则新形态首帧就是几十张真卡）。窗口收紧到当前首层附近，几何缓存随之作废。
      this.lastWinCols = colsNow;
      const cap: number = this.floorWinStart + this.winMinKeep() * 2;
      if (this.floorWinEnd > cap) {
        this.floorWinEnd = Math.min(upper, cap);
      }
      this.lastWinOffset = -1;
    }
    if (this.floorWinEnd > upper) {
      this.floorWinEnd = upper;
    }
    if (this.floorWinEnd <= this.floorWinStart) {
      this.floorWinEnd = Math.min(upper, this.floorWinStart + this.winMinKeep());
    }
    // 2026-12-06 上界窗口化修正：不再因分帧挂载泵在途整体让位——挂载泵改的是 mounted（数据上限），
    // 窗口改的是 [start, end)（渲染范围），互不冲突；旧逻辑让位导致连续加载时窗口永不推进
    //（真机实测滑 18 次后 start 仍为 0，窗口 = 全部已挂载楼层）。
    const n: number = this.floors.length;
    if (n === 0 || upper === 0 || this.floorWinStart >= upper) {
      return;
    }
    // 2026-12-06 四次修正（A+B：滚动只扩不收 + 停手几何收窄 + 速度预测扩容）：
    // 快速 fling 每帧滚 2~3 层，若滚动中仍卸载 start，就必然出现「已卸楼层滑进视口」的成片灰块。
    // 现在滚动中 start 只回挂不卸载（视口内永远有真卡），end 按滚动速度预测扩 2~6 层；
    // 停手 250ms 后再用几何校验双向收窄，把退出销毁量压回可见层数。
    let off: number = 0;
    try {
      off = this.scroller.currentOffset().yOffset;
    } catch (e) {
      return;
    }
    const dy: number = this.lastWinOffset < 0 ? 0 : off - this.lastWinOffset;
    this.lastWinOffset = off;
    const H: number = this.pageHeight > 0 ? this.pageHeight : 800;
    // 2026-12-13（三轮 · 空白根治）：程序化大跳（一键回顶 / 跳楼 / 滚动条拖拽）一帧位移 > 3 屏，
    // 常规「2 层/帧」的回挂必然跟不上 → 直接按比例对齐窗口，避免顶部/底部出现成片空白。
    if (Math.abs(dy) > H * 3) {
      // 只有「窗口确实不覆盖视口」时才对齐：间隔较大的正常滚动也会累积出大 dy，
      // 若无条件对齐，每次都要销毁/新建约 20 张卡（反而制造卡顿）。
      const jumpRatio: number = this.detailContentH > 0 && this.floors.length > 0
        ? Math.max(0, Math.min(1, off / this.detailContentH))
        : 0;
      const jumpIdx: number = Math.floor(jumpRatio * this.floors.length);
      if (jumpIdx < this.floorWinStart || jumpIdx >= this.floorWinEnd - 4) {
        this.alignWinToOffset(off);
        return;
      }
    }
    // 回顶（滚动位置回到首屏内而窗口 start 还在深处）：立即对齐。
    // 动画式 scrollTo 每帧位移不大、不会命中上面的「大跳」，若不单独处理，
    // 回顶动画期间视口上方会一直是占位（整片空白），直到动画停下才补上。
    if (off < H && this.floorWinStart > this.winMinKeep()) {
      this.alignWinToOffset(off);
      return;
    }
    // 2026-12-07（长滑闪烁根治）：慢滑时 onScroll 事件间隔可达 250ms+，旧阈值 250 会把
    // 「正在慢滑」误判成「停手」→ 收紧窗口，下一次 onScroll 又扩回 → 窗口边界楼层在
    // 真卡/占位间反复切换（真机 FWIN：roll 36..54 → idle 38..52 → roll 42..51 → idle 44..50）。
    // 提高到 600ms 并配合下面的收紧限流。
    const idle: boolean = Date.now() - this.lastDetailScrollAt > 600;
    try {
      const utils = this.getUIContext().getComponentUtils();
      const s0: number = this.floorWinStart;
      const e0: number = this.floorWinEnd;
      let up: number = 0;
      if (!idle) {
        // ===== 滚动中：只扩不收 =====
        // 上方回挂（2026-12-07 八次修正）：回滑时按「真实几何」回挂到「首层位于视口上方 2 屏外」，
        // 不再盲目 -2/-4/-6 层——盲目回挂只扩了逻辑窗口，真卡下一帧才上屏，
        // 「快下再快回」时连续几帧视口都落在占位区（用户实锤：偶尔连续灰块）。
        // 几何取不到（新首层尚未上屏）时继续盲挂——回挂永远安全（多挂真卡无副作用）。
        if (dy < -0.5) {
          // 回滑：取消在途补齐泵（否则一边回挂一边继续往末尾补，窗口会白撑大）
          this.cancelWinPump();
          // 2026-12-07（回滑持续掉帧根治）：旧逻辑「首层回到视口上方 2 屏内就开始回挂」——
          // 回滑时视口一直在移动，条件持续成立 → 每帧挂 1~2 层 → 每帧重渲染 18~24 层楼层区
          //（真机 FWIN：start 50→49→46→45→44→43 每帧都变，FSTAT 持续 50~80ms、d33 累计 36+）。
          // 改为「攒到 0.5 屏内才一次挂够 8 层」：重建次数从每帧一次降到整段回滑 2~3 次。
          const hangBuf: number = H * 0.5;
          // 2026-12-13（甲方案·多列）：回挂一层 = 真新建一张卡，多列单帧最多 2 层（单列保持 8）
          const hangStep: number = this.replyColumns() > 1 ? 2 : 8;
          while (up < hangStep && this.floorWinStart > 0) {
            const r = utils.getRectangleById('floor_' + this.floors[this.floorWinStart].floorId);
            if (r && r.size.height > 0 && r.windowOffset.y + r.size.height < -hangBuf) {
              break; // 首层仍在视口上方 0.5 屏外：继续攒，不重建
            }
            this.floorWinStart -= 1;
            up++;
          }
        }
        // 2026-12-13（甲方案二轮 · 灰块根治）：下方扩容改为「目标驱动 + 逐帧补齐泵」。
        // 旧逻辑用末层几何判断（视口下方 1.5 屏内才扩、几何取不到就一次性 +2），两处硬伤：
        //   1) 停手不补 —— 末层停在视口内时条件不成立，灰块永久留在下方（用户实测）；
        //   2) 快滑/几何缺失时一步 +2 追不上，视口下方持续露灰。
        // 新口径：目标 =「视口底 + 3 屏」对应的楼层序号（按实测/估算高度累加），由泵每帧 +2 层推进，
        // 单帧新建卡数因此有上界（2 张 ≈ 20~40ms），不会一帧建十几张。
        if (dy > 0.5) {
          this.pumpWinExtend(this.winTargetEndByBuffer(H * 2));
        }
        // 2026-12-07（反向长滑保护）：窗口末层远离视口下方（>4 屏）时从 end 侧收 4 层。
        // 真机 FWIN 实测：首层就在视口上方（长滑保护不能卸），end 却一路扩到视口下方 29 层，
        // 窗口积到 31 层（start=70 end=101），每帧白付 31 层真卡的构建成本。
        if (this.floorWinEnd - this.floorWinStart > 20 && this.winPumpTimer === -1) {
          const lastIdx: number = this.floorWinEnd - 1;
          const rEnd = utils.getRectangleById('floor_' + this.floors[lastIdx].floorId);
          // 2026-12-07（end 侧闪烁根治）：收线必须显著远离扩线——扩容在末层进入视口下方
          // 3 屏时一次扩 4~6 层（约 +1600~2400vp），若收线还在 4 屏就会「扩完立刻被收」。
          // 真机 FWIN 实测：end 190→194→195→193→197 反复横跳。现收线 6 屏。
          // 2026-12-13（甲方案三轮）：补齐泵在途不收（上面的 winPumpTimer 判定）；
          // 且几何取不到时不收（末层刚被泵推进、尚未布局就收会造成 end 每帧 ±2 抖动）。
          const farBelow: boolean = rEnd !== undefined && rEnd.size.height > 0
            && rEnd.windowOffset.y > H * 6;
          if (farBelow) {
            // 2026-12-13（甲方案·多列）：end 侧收线同样按列数减半，避免每帧销毁 4 张真卡
            const stepDown: number = this.replyColumns() > 1 ? 2 : 4;
            const targetEnd: number = Math.max(this.floorWinStart + 12, this.floorWinEnd - stepDown);
            if (targetEnd < this.floorWinEnd) {
              this.floorWinEnd = targetEnd;
            }
          }
        }
        // 极端长滑保护（2026-12-07 九次修正）：卸首层前必须确认「首层确实已滚到视口上方很远」，
        // 否则「快下滑 → 快回滑 → 又快下滑」时会把视口所在楼层一起卸掉（连续灰块的第二个来源）。
        // 判定用首层真实几何；几何不可用时保守不动（退页有严格瘦身泵兜底）。
        // 2026-12-07（详情页闪烁根治）：保护触发线必须比回挂停止线（2 屏）更远，否则
        // 「下滑推 4 层 → 回滑挂回 → 再下滑又推」会让同一批楼层反复卸载/重挂（真机：滑动中闪烁）。
        // 现改为「首层在视口上方 4 屏外」才推，与回挂的 2 屏形成 2~4 屏滞回带。
        // 2026-12-07（千楼帖 70~80ms 帧根治）：窗口上限 32 → 20。真机 FWIN 实测千楼帖深滑时
        // 窗口会到 start=32 end=64（32 层真卡同屏构建，每层约 20ms）；20 层足够覆盖
        // 「快滑一屏 + 上下各两屏缓冲」，再长只是白付渲染成本。
        if (dy > 0 && this.floorWinEnd - this.floorWinStart > 20) {
          const r0 = utils.getRectangleById('floor_' + this.floors[this.floorWinStart].floorId);
          const geoValid: boolean = r0 !== undefined && r0.size.height > 0;
          // 2026-12-07（退场 344ms 根治）：几何取不到（首层离屏太远被回收）本身就是「已远离」的
          // 最强证据——旧实现要求「几何有效且 4 屏外」才推，深滑后几何恒无效 → 窗口一路撑到 86 层，
          // 退场 finalize 销毁 86 层 = 344ms（真机 FWIN exit start=88 end=174）。
          const farAbove: boolean = !geoValid
            || r0.windowOffset.y + r0.size.height < -H * 4;
          if (farAbove) {
            // 2026-12-07：卸载步长 8 层/帧，且只要不把窗口压到 16 层以内就允许推进。
            // 旧值 end-24 在「窗口 20 层」时恒小于 start → 卸载永远不动，窗口只能靠
            // end 侧扩来消化，滚动中 end 每帧 +1 → 每帧重建（真机 FWIN：end 189→197 逐帧变）。
            // 2026-12-13（甲方案·多列）：多列卸载一层就是真销毁一张卡，步长收到 2、保底 12 层。
            const stepUp: number = this.replyColumns() > 1 ? 2 : 8;
            const keepLayers: number = this.replyColumns() > 1 ? 12 : 16;
            const targetStart: number = Math.min(this.floorWinStart + stepUp, this.floorWinEnd - keepLayers);
            if (targetStart > this.floorWinStart) {
              this.floorWinStart = targetStart;
            }
          }
        }
      } else {
        // 2026-12-13（三轮 · 停手收敛）：停手后直接按滚动位置对齐窗口（恒定约 20 层）。
        // 旧的「停手只收不放、首层压在视口内时不扩」有用户实测的两个硬伤：
        //   ① 下方灰块永久留存；② 回滑/回顶后 start 停在原处 → 顶部整片空白。
        // 对齐是幂等的（start/end 不变时直接返回），原地不动不会反复重建。
        this.alignWinToOffset(off);
        return;
      }
      // 停手分支已改为「按视口比例对齐窗口」（见上），此处的旧收窄/续帧逻辑整段删除。
      const moved: boolean = this.floorWinStart !== s0 || this.floorWinEnd !== e0;
      // [LMD] 诊断（临时）：窗口推进快照（500ms 节流）—— 验收看真卡范围是否随滚动推进
      if (moved && Date.now() - this.lmdWinAt > 500) {
        this.lmdWinAt = Date.now();
        hilog.info(0x0000, 'LMD', 'win start=%{public}d end=%{public}d upper=%{public}d cols=%{public}d',
          this.floorWinStart, this.floorWinEnd, upper, this.replyColumns());
      }
    } catch (e) {
      // 几何查询失败（页面切换/楼层未布局）跳过本帧
    }
  }

  /**
   * 停手收紧（2026-12-06 零掉帧优化）：停手 300ms 后把窗口收到「可见首层上方 2 层 ~ 下方 6 层」。
   * 目的：退出销毁量逼近当前屏真实层数（4~6 层），把 pop finalize 帧成本压到最低；
   * 视口外只换成等高占位，静止态观感零变化。
   */
  private idleSlimWindow(): void {
    if (Date.now() - this.lastDetailScrollAt < 250) {
      return; // 刚停手：给回滑/续滑留缓冲
    }
    if (this.floorWinStart >= this.floorWinEnd || this.floors.length === 0) {
      return;
    }
    if (this.floorWinEnd - this.floorWinStart <= FLOOR_WIN_MIN_KEEP_LAYERS) {
      return;
    }
    try {
      const utils = this.getUIContext().getComponentUtils();
      // 2026-12-06 二次修正（灰块回归修复）：不再按高度表累加估算可见首层——
      // 图片/楼中楼/字体让「表值」与「真实布局」出现偏差时会把可见楼层误判成「已滚出」，
      // 停手那一瞬视口内三层变灰块（用户截图实锤）。改为逐层真实几何校验：
      // 只有该层底边确实在视口上方一屏以外，才允许把它推出窗口；下方同理。
      // 占位与真卡等高，推出后布局零位移，可连续校验多格（同一帧几何仍有效）。
      let step: number = 0;
      while (step < 4 && this.floorWinEnd - this.floorWinStart > FLOOR_WIN_MIN_KEEP_LAYERS) {
        const r = utils.getRectangleById('floor_' + this.floors[this.floorWinStart].floorId);
        if (!r || r.size.height <= 0) {
          break;
        }
        const bottom: number = r.windowOffset.y + r.size.height;
        if (bottom >= -this.pageHeight) {
          break; // 首层底边还在视口上方一屏内：不许再推（保留回滑缓冲）
        }
        this.floorWinStart += 1;
        step++;
      }
      let stepEnd: number = 0;
      while (stepEnd < 4 && this.floorWinEnd - this.floorWinStart > FLOOR_WIN_MIN_KEEP_LAYERS) {
        const endIdx: number = this.floorWinEnd - 1;
        if (endIdx <= this.floorWinStart) {
          break;
        }
        const r = utils.getRectangleById('floor_' + this.floors[endIdx].floorId);
        if (!r || r.size.height <= 0) {
          break;
        }
        if (r.windowOffset.y <= this.pageHeight * 1.5) {
          break; // 末层顶边还在视口下方一屏半内：不许收（保留下滑缓冲）
        }
        this.floorWinEnd -= 1;
        stepEnd++;
      }
      // 仍未收完：下一帧继续（每帧最多 4 格，避免一次性批量销毁）
      if (step + stepEnd > 0
        && this.floorWinEnd - this.floorWinStart > FLOOR_WIN_MIN_KEEP_LAYERS + 1) {
        setTimeout(() => {
          if (this.pageAlive) {
            this.floorWinCheck();
          }
        }, 16);
      }
    } catch (e) {
      // 几何不可用：跳过本帧
    }
  }

  /**
   * 退场瘦身（2026-12-06 退出动画掉帧治理）：onBackPress 触发，转场动画的 ~606ms 期间
   * 每 16ms 从窗口下方收 1 层。finalize 帧到来时页面已剩 1~2 层真卡，
   * 销毁成本从 92~201ms 降到 20~40ms；动画期间用户视线在新页，下方占位不可辨。
   *
   * 2026-12-07（List 模式适配）：List 下 `floorCachedCount = 0` 只能阻止新增缓存项，
   * 退场前 cachedCount=8 已创建出「可见 5 + 缓存 8」约 13 张楼层卡，finalize 要全部销毁
   *（真机：退场帧 119ms，与返回页首帧同帧）。这里改为：确认退场后延迟 2 帧把数据源
   * 截断到可见区 8 项 —— 动画期间视口内楼层仍在（用户看不到变化），销毁量从 ~13 降到 8。
   */
  private beginExitSlim(): void {
    if (this.exitSlimTimer !== -1) {
      return;
    }
    if (USE_LIST_MODE) {
      this.exitSlimTimer = setTimeout(() => {
        this.exitSlimTimer = -1;
        if (!this.pageAlive) {
          return;
        }
        const keep: number = 8;
        if (this.floors.length > keep) {
          this.floorDataSource.setData(this.floors.slice(0, keep));
        }
      }, 32);
      return;
    }
    const step = (): void => {
      this.exitSlimTimer = -1;
      if (!this.pageAlive) {
        return;
      }
      if (this.floorWinEnd - this.floorWinStart <= 2) {
        return;
      }
      this.floorWinEnd -= 1;
      this.exitSlimTimer = setTimeout(step, 16);
    };
    this.exitSlimTimer = setTimeout(step, 16);
  }

  /** 停手收紧保险：最后一次滚动后 500ms 补一次窗口检查（不依赖 onScrollStop 是否触发） */
  private scheduleIdleSlim(): void {
    if (this.idleSlimTimer !== -1) {
      clearTimeout(this.idleSlimTimer);
    }
    this.idleSlimTimer = setTimeout(() => {
      this.idleSlimTimer = -1;
      if (this.pageAlive) {
        this.floorWinCheck();
      }
    }, 500);
  }

  /** 从窗口下方（end 侧）渐进收紧到 MAX：滑到底再回顶/停顶时保证退出销毁量恒定 */
  private shrinkFloorWinEnd(): void {
    if (this.floorWinEnd - this.floorWinStart <= FLOOR_WIN_MAX_LAYERS) {
      return;
    }
    const excess: number = this.floorWinEnd - this.floorWinStart - FLOOR_WIN_MAX_LAYERS;
    const step: number = Math.min(FLOOR_WIN_BUFFER_LAYERS * 2, excess);
    if (step > 0) {
      this.floorWinEnd = Math.max(this.floorWinStart + FLOOR_WIN_MIN_KEEP_LAYERS,
        this.floorWinEnd - step);
    }
  }

  /** 启动卸载泵：渐进把窗口下界收紧到「覆盖 overshootVp」的目标层（每 16ms 卸 1 层） */
  private queueFloorWinCollapse(overshootVp: number): void {
    let acc: number = 0;
    let idx: number = this.floorWinStart;
    while (idx < this.floorWinEnd && acc < overshootVp) {
      acc += this.floorHeightOf(this.floors[idx]) + Spacing.sm;
      idx++;
    }
    // 2026-12-06 修复「全骨架页」Bug1：目标下界钳制——快滑时首层可超出视口顶 3000vp+，
    // overshoot 高达 6000vp+，无钳制时目标会越过可见区（正在看的楼层直接变骨架）。
    // 无论滚出多远，窗口永远保底 FLOOR_WIN_MIN_KEEP_LAYERS 层真卡（上界按窗口 end 钳制）。
    const target: number = Math.min(idx, this.floorWinEnd - FLOOR_WIN_MIN_KEEP_LAYERS);
    if (target <= this.floorWinStart) {
      return;
    }
    this.floorWinPumpTarget = target;
    if (this.floorWinPumpTimer === -1) {
      this.floorWinPumpTimer = setTimeout(() => this.floorWinPumpStep(), FLOOR_WIN_PUMP_INTERVAL_MS);
    }
  }

  /** 卸载泵步进：每 16ms 卸 1 层（单帧销毁成本与挂载泵同量级，帖内滑动渐进无感） */
  private floorWinPumpStep(): void {
    this.floorWinPumpTimer = -1;
    if (!this.pageAlive) {
      this.floorWinPumpTarget = 0;
      return;
    }
    if (this.floorWinPumpTarget <= this.floorWinStart) {
      this.floorWinPumpTarget = 0;
      return;
    }
    this.floorWinStart = Math.min(this.floorWinStart + 1, this.floorWinPumpTarget);
    if (this.floorWinStart < this.floorWinPumpTarget) {
      this.floorWinPumpTimer = setTimeout(() => this.floorWinPumpStep(), FLOOR_WIN_PUMP_INTERVAL_MS);
    } else {
      this.floorWinPumpTarget = 0;
    }
  }

  /** 取消卸载泵（换帖 / 退页：旧目标不能再拉新窗口） */
  private cancelFloorWinPump(): void {
    if (this.floorWinPumpTimer !== -1) {
      clearTimeout(this.floorWinPumpTimer);
      this.floorWinPumpTimer = -1;
    }
    this.floorWinPumpTarget = 0;
  }

  /** 回退窗口下界：每帧回退 2 层实时渐进挂载（floorWinCheck 每帧调用，条件消失即停）；
   *  上界窗口化同步：窗口长度超过 MAX 时从 end 侧渐进卸载（与回挂同帧成本量级）。 */
  private expandFloorWinBack(): void {
    const step: number = Math.min(FLOOR_WIN_BUFFER_LAYERS, this.floorWinStart);
    this.floorWinStart -= step;
    if (this.floorWinEnd - this.floorWinStart > FLOOR_WIN_MAX_LAYERS) {
      const excess: number = this.floorWinEnd - this.floorWinStart - FLOOR_WIN_MAX_LAYERS;
      // 步长必须大于 start 的回退量（BUFFER_LAYERS），否则窗口长度不收敛
      const endStep: number = Math.min(FLOOR_WIN_BUFFER_LAYERS * 2, excess);
      if (endStep > 0) {
        this.floorWinEnd = Math.max(this.floorWinStart + FLOOR_WIN_MIN_KEEP_LAYERS,
          this.floorWinEnd - endStep);
      }
    }
  }

  /**
   * floors 整体替换（applyDetailResult：缓存秒开 / 网络刷新 / 身份补水 / 切排序·只看楼主重载）
   * 时重置挂载前缀：首装取 INITIAL 批；已有挂载量取「max(旧挂载量, INITIAL)」——
   * 身份补水/后台刷新会整体重赋 floors，若重置回小值会让已滚到深处的视图塌掉跳屏；
   * 切排序保留挂载量只是多渲染若干卡片，安全。
   */
  private resetFloorMount(): void {
    // 数据整体换血：先掐掉上一轮的分帧泵（旧目标会把新列表拉满）
    this.cancelFloorMountPump();
    // 2026-12-06 楼层窗口化：换血后楼层集合全新 → 窗口下界归零、高度表清空（floorId 语义随数据重建）
    this.cancelFloorWinPump();
    // 2026-12-13（甲方案二轮）：换表也要掐掉窗口补齐泵（旧目标指向旧列表）
    this.cancelWinPump();
    this.floorWinStart = 0;
    this.floorHeightMap.clear();
    // 待落地的楼中楼点赞属于上一份 floors，一并作废
    this.cancelSubPostLikesFlush();
    const target: number = Math.min(this.floors.length,
      Math.max(this.mountedFloorCount, DETAIL_FLOOR_INITIAL_MOUNT));
    if (target !== this.mountedFloorCount) {
      this.mountedFloorCount = target;
    }
    // 上界窗口化：换表后窗口上界与挂载前缀对齐（否则新表首屏渲染不出来）。
    // 2026-12-13（甲方案三轮）：多列初始窗口 = winMinKeep（10 层 ≈ 覆盖首屏 + 半屏缓冲）。
    // 二轮曾取 +4（14 层）导致进帖首帧构建 14 张卡、模拟器都能感觉到卡；10 层足够首屏，
    // 其余下方缓冲由补齐泵在滚动/停手时逐帧补（每帧 2 层，不会一次性长帧）。
    this.floorWinEnd = this.replyColumns() > 1
      ? Math.min(this.floors.length, this.winMinKeep())
      : this.mountedFloorCount;
    this.lastWinOffset = -1;
    // 2026-12-07（开页 367ms 根治）：不再预补 12 层。真机探针实锤：
    // 「mounted=6 → 101ms」「mounted=18 → 367ms」（每层约 20ms 同帧构建）。
    // 首屏只挂 6 层（覆盖一屏可见区），其余楼层由滚动时 maybeMountMoreFloors
    // 按「距末尾不足 AHEAD_VP」分帧补挂——用户滑到之前就补上，不会露占位。
  }

  /** 把挂载前缀扩到至少 count 层（不超过 floors 实长；只增不减） */
  private mountFloorsUpTo(count: number): void {
    const target: number = Math.min(this.floors.length, count);
    if (target > this.mountedFloorCount) {
      this.mountedFloorCount = target;
      // 上界窗口化：数据上限前移时窗口上界跟随（新楼层才能上屏）
      if (this.floorWinEnd < target) {
        this.floorWinEnd = target;
      }
    }
  }

  /** 取消在途的分帧挂载泵（换帖 / 切排序 / 只看楼主 / 退页：旧目标不能再拉满新列表） */
  private cancelFloorMountPump(): void {
    if (this.floorMountPumpTimer !== -1) {
      clearTimeout(this.floorMountPumpTimer);
      this.floorMountPumpTimer = -1;
    }
    this.floorMountTarget = 0;
  }

  /** 分帧挂载泵：把 mountedFloorCount 逐帧推到目标层数（每帧 DETAIL_FLOOR_MOUNT_CHUNK 张） */
  private pumpFloorMount(): void {
    if (this.floorMountPumpTimer !== -1) {
      return;
    }
    const step = (): void => {
      this.floorMountPumpTimer = -1;
      if (!this.pageAlive) {
        this.floorMountTarget = 0;
        return;
      }
      const target: number = Math.min(this.floorMountTarget, this.floors.length);
      if (this.mountedFloorCount >= target) {
        this.floorMountTarget = 0;
        return;
      }
      const next: number = Math.min(target, this.mountedFloorCount + DETAIL_FLOOR_MOUNT_CHUNK);
      this.mountedFloorCount = next;
      // 上界窗口化：分帧挂载推进时窗口上界跟随
      if (this.floorWinEnd < next) {
        this.floorWinEnd = next;
      }
      if (next < target) {
        this.floorMountPumpTimer = setTimeout(step, 16);
      } else {
        this.floorMountTarget = 0;
        // [LMD] 诊断（临时）：一次分帧挂载结束（mounted 是否推进到 floors 长度）
        hilog.info(0x0000, 'LMD', 'mountDone mounted=%{public}d floors=%{public}d',
          this.mountedFloorCount, this.floors.length);
        // 挂完这一页后补一次"是否仍贴近底部"的检查：触底那一刻若被分帧挡住（pending 拒绝），
        // 用户停在底部不再滚动时就收不到新的 onReachEnd —— 这里主动补一次静默预取。
        if (this.pageAlive) {
          this.lastPrefetchY = -1;
          this.onDetailScrollPrefetch();
          // 新楼层挂载完成：补一次「视口内楼中楼点赞」（滚到哪补哪，2026-12-05）
          this.enrichVisibleSubPostLikes();
        }
      }
    };
    this.floorMountPumpTimer = setTimeout(step, 16);
  }

  /**
   * 排队把挂载前缀分帧扩到 target 层（只增不减；在途时目标取 max）。
   * 用于"加载更多"这一页整页楼层的上屏：一次挂 30~50 张会卡 200~350ms，
   * 拆成每帧 8 张后掉帧从"一次长卡死"变为几帧短顿。
   */
  private queueMountFloors(target: number): void {
    // 甲方案（2026-12-13）：多列不需要挂载前缀（窗口即渲染范围），直接跳过 ——
    // 否则每帧 +2 层写 @State，会触发整页重组却没任何渲染收益。
    if (this.replyColumns() > 1) {
      return;
    }
    const t: number = Math.min(target, this.floors.length);
    if (t <= this.mountedFloorCount) {
      return;
    }
    this.floorMountTarget = Math.max(this.floorMountTarget, t);
    this.pumpFloorMount();
  }

  /** 分帧挂载是否有在途任务（新楼层未挂完） */
  private floorMountPending(): boolean {
    return this.floorMountPumpTimer !== -1 || this.floorMountTarget > this.mountedFloorCount;
  }

  /**
   * 滚动期挂载推进（挂在两条 onScroll 链上）：距已挂载内容末尾不足 AHEAD_VP 时追加一批。
   * detailContentH / detailViewportH 由内容层 onAreaChange 采集（分栏/竖屏两路径同源）。
   * 分帧泵在途时直接让位（避免两条路径同时改 mountedFloorCount）。
   */
  private maybeMountMoreFloors(yOffset: number): void {
    // 甲方案（2026-12-13）：多列渲染以窗口为范围、数据取全量 floors，不再依赖挂载前缀；
    // 此处直接让位，避免每帧写 mounted（每次写都触发整页重组，白白吃掉滚动帧）。
    if (this.replyColumns() > 1) {
      return;
    }
    if (this.floorMountPending()) {
      return;
    }
    if (this.mountedFloorCount >= this.floors.length
      || this.detailViewportH <= 0 || this.detailContentH <= 0) {
      return;
    }
    if (yOffset + this.detailViewportH + DETAIL_FLOOR_MOUNT_AHEAD_VP >= this.detailContentH) {
      // 2026-12-05 分帧（滚动掉帧主因）：此前一次挂 12 张楼层卡在同一帧完成，
      // 真机 XCollie 实测主线程单条消息 903ms（富文本段落销毁重建 + 宫格 + 楼中楼同帧）。
      // 改走分帧泵（每帧 2 张）：12 张拆成 6 帧、单帧 30~40ms，不再出现整秒定住。
      this.queueMountFloors(this.mountedFloorCount + DETAIL_FLOOR_MOUNT_BATCH);
    }
  }

  /**
   * 滚动并高亮目标楼层（消息点击跳转）。
   * 返回是否完成几何定位：目标楼层尚未加载或首帧几何信息未就绪时返回 false，
   * 由 scheduleScrollToTargetFloor 延时重试兜底。
   */
  private scrollToTargetFloor(): boolean {
    if (this.targetFloorId.length === 0 || !this.targetFloorLoaded()) {
      return false;
    }
    if (this.highlightFloorId === this.targetFloorId) {
      // 已定位过；若还需触发楼中楼定位（首次楼层高亮后超时中断的情形），在此兜底补发
      return true;
    }
    // P4：目标楼层在数据里但尚未进挂载前缀 → 先扩到目标层（多留一批余量），
    // 本轮返回 false，由 scheduleScrollToTargetFloor 的帧后重试在渲染完成后取几何定位
    const targetIdx: number = this.floors.findIndex((f: FloorItem): boolean => f.floorId === this.targetFloorId);
    if (targetIdx >= this.mountedFloorCount) {
      this.mountFloorsUpTo(targetIdx + 1 + DETAIL_FLOOR_MOUNT_BATCH);
      return false;
    }
    // 2026-12-06 楼层窗口化：目标楼层已被卸载（窗口下界之上）→ 先回退窗口再定位（本轮返回 false，
    // 由 scheduleScrollToTargetFloor 的帧后重试在渲染完成后取几何定位）
    if (targetIdx < this.floorWinStart || targetIdx >= this.floorWinEnd) {
      this.floorWinStart = Math.max(0, targetIdx - DETAIL_FLOOR_MOUNT_BATCH);
      // 上界窗口化：目标在窗口上方/下方时同步展开窗口，几何就绪后由重试完成定位
      this.floorWinEnd = Math.min(this.floors.length, targetIdx + DETAIL_FLOOR_MOUNT_BATCH);
      // 程序化跳转不算用户滑动：重置方向判定，避免下一帧 dy 巨大被误判成下滑
      this.lastWinOffset = -1;
      return false;
    }
    const floorId: string = this.targetFloorId;
    const targetId: string = `floor_${floorId}`;
    const scrollId: string = 'thread_scroll_content';
    try {
      const uiUtils = this.getUIContext().getComponentUtils();
      const targetRect = uiUtils.getRectangleById(targetId);
      const scrollRect = uiUtils.getRectangleById(scrollId);
      if (!targetRect || !scrollRect) {
        return false;
      }
      const currentY = this.scroller.currentOffset().yOffset;
      const targetY = targetRect.windowOffset.y - scrollRect.windowOffset.y + currentY;
      this.highlightFloorId = floorId;
      this.scroller.scrollTo({ xOffset: 0, yOffset: Math.max(0, targetY), animation: true });
      setTimeout(() => {
        if (!this.pageAlive) {
          return;
        }
        if (this.highlightFloorId === floorId) {
          this.highlightFloorId = '';
        }
      }, 2200);
      // 楼中楼回复消息：楼层预览只展示少量评论，等滚动稳定后自动进入楼中楼详情精准定位。
      // 例外：消息 post_id 本身就是该楼层 pid（正常楼层回复正文内 @ 我，postId 命中楼层）时，
      // 目标就是楼层本身，只需停在楼层高亮，不应再拉起该楼层的楼中楼。
      const floorDirect: boolean = this.notifyMsgPostId === floorId;
      hilog.info(0x0000, 'LOCDIAG',
        'AUTOOPEN floor=%{public}s notifyMsgPostId=%{public}s isFloor=%{public}s floorDirect=%{public}s',
        floorId, this.notifyMsgPostId, this.notifyIsFloor, floorDirect ? '1' : '0');
      if (this.notifyIsFloor === '0' && !floorDirect && !this.notifySubPostHandled) {
        setTimeout(() => {
          // 退页守卫：900ms 后退页时不得再拉起楼中楼路由
          if (!this.pageAlive) {
            return;
          }
          this.maybeAutoOpenNotifySubPost();
        }, 900);
      }
      return true;
    } catch (e) {
      // 部分 SDK 版本缺少 getComponentUtils，静默降级
      return false;
    }
  }

  /**
   * 详情/楼层数据就绪后延时重试楼层定位：
   * 楼层卡片由 Scroll 全量渲染，首个渲染帧内 getRectangleById 往往还拿不到几何信息，
   * 直接同步定位会静默失败（表现为"只打开帖子、不落楼层"）。此处在帧后轮询直至成功。
   */
  private scheduleScrollToTargetFloor(): void {
    if (this.targetFloorId.length === 0 || this.highlightFloorId === this.targetFloorId) {
      return;
    }
    let attempts: number = 0;
    const tick = (): void => {
      // 退页守卫：重试链最长自续 ~5s，销毁后不得再调 scroller / 写高亮状态
      if (!this.pageAlive || this.highlightFloorId === this.targetFloorId) {
        return;
      }
      if (this.scrollToTargetFloor()) {
        return;
      }
      attempts++;
      if (attempts < 20) {
        setTimeout(tick, 220);
      }
    };
    setTimeout(tick, 350);
  }

  /**
   * 消息跳转收尾：楼层回复就位后，若是楼中楼回复（isFloor=0），
   * 自动拉起该楼层的楼中楼详情页，把回复者 id/内容作为定位目标传过去精确滚动高亮。
   */
  private maybeAutoOpenNotifySubPost(): void {
    if (this.notifySubPostHandled || this.notifyIsFloor !== '0') {
      return;
    }
    const floor: FloorItem | undefined = this.floors.find((f: FloorItem): boolean => f.floorId === this.targetFloorId);
    if (!floor) {
      return;
    }
    // 定位解析阶段已确认该父楼层存在目标楼中楼评论，
    // 不再依赖楼层预览自带的评论数（可能为 0 / 未展开），直接拉起详情页
    this.pushNotifySubPost(this.targetFloorId.trim(), floor.floor ?? 0);
  }

  /**
   * 2026-09-20（分区上屏）：楼层区延迟构建 + 分区淡入。
   * 数据落地后楼主卡先独立构建/绘制（首帧构建成本从"楼主卡+整页楼层"降为"楼主卡"），
   * 约 50ms 后再构建楼层区并以 120ms 延迟淡入——"楼主帖先落定、回复流随后进场"的阅读层次。
   * 楼层构建闸门 floorsReady 同时是消息/跳楼定位的隐式同步点（定位延迟 250ms > 50ms+一帧构建）。
   * gen 校验：切排序/刷新打断时作废在途 reveal。
   */
  private scheduleFloorsReveal(): void {
    if (this.floorsReady || this.floorsRevealTimer >= 0) {
      return;
    }
    const gen: number = this.fadeGeneration;
    this.floorsRevealTimer = setTimeout(() => {
      this.floorsRevealTimer = -1;
      if (gen !== this.fadeGeneration || this.floorsReady) {
        return;
      }
      this.floorsReady = true;
      // P3：淡入期间开 renderGroup —— 楼层子树离屏合成一张纹理，opacity 逐帧只做纹理级
      // 透明度合成，不再重绘整棵楼层子树；收束后关闭恢复常态。
      this.floorsRevealing = true;
      animateTo({
        duration: FLOORS_FADE_IN_MS,
        curve: Curve.EaseOut,
        delay: FLOORS_FADE_DELAY_MS,
        onFinish: (): void => {
          this.floorsRevealing = false;
        }
      }, () => {
        this.floorsOpacity = 1;
      });
    }, FLOORS_REVEAL_DELAY_MS);
  }

  /**
   * 骨架屏→内容过渡（2026-09-20 A+C 接力式打磨）：
   * 旧版交叉淡入淡出（内容 0→1 与骨架 1→0 同时 250ms）中段两层各半透明、底色透出，
   * 观感为"内容中间闪出来"。现改为接力：骨架先完全退场（180ms EaseIn，呼吸动画干净收束），
   * 内容再带 14vp 上浮进场（240ms EaseOut，"落定"运动感）——每一步都无半透明交叉。
   * C：骨架屏最短停留 180ms——早到的数据等骨架站稳再交接，避免"骨架一闪而过"。
   * 已淡入完成（缓存秒开/后台合并）时直接跳过；进行中重入由 fadeRelayRunning 拦截；
   * 途中 reload（切排序/刷新）递增 fadeGeneration 作废在途定时器。
   */
  private fadeInContent(): void {
    this.clearSkeletonDelay();
    if (this.loadState === LoadState.Error) {
      return;
    }
    // §防永久骨架：contentOpacity 可能被其他路径（如动画回调重入）先行置 1，
    // 此时若直接 return，下方定时器链永不注册，loadState 会永久停在 Loading，
    // 骨架屏（loadState===Loading && skeletonVisible）随之永久挂起。
    // 故此处补一条状态机收敛路径：已淡入完成就只负责把状态推进到 Success。
    if (this.contentOpacity >= 1) {
      if (this.loadState === LoadState.Loading) {
        this.loadState = LoadState.Success;
      }
      return;
    }
    if (this.fadeRelayRunning) {
      return;
    }
    this.fadeRelayRunning = true;
    const gen: number = this.fadeGeneration;
    const stale = (): boolean => gen !== this.fadeGeneration;
    // C：骨架最短停留
    const shownElapsed: number = this.skeletonShownAt > 0 ? Date.now() - this.skeletonShownAt : 0;
    const skeletonHold: number = Math.max(0, SKELETON_MIN_DISPLAY_MS - shownElapsed);
    setTimeout(() => {
      if (stale()) {
        this.fadeRelayRunning = false;
        return;
      }
      // A 第一步：骨架完全退场
      animateTo({ duration: 180, curve: Curve.EaseIn }, () => {
        this.skeletonOpacity = 0;
      });
      // A 第二步：骨架退场后内容上浮进场
      setTimeout(() => {
        if (stale()) {
          this.fadeRelayRunning = false;
          return;
        }
        animateTo({ duration: 240, curve: Curve.EaseOut }, () => {
          this.contentOpacity = 1;
          this.contentTranslateY = 0;
        });
        setTimeout(() => {
          this.fadeRelayRunning = false;
          if (!stale() && this.loadState === LoadState.Loading) {
            this.loadState = LoadState.Success;
          }
        }, 250);
      }, 185);
    }, skeletonHold);
  }

  /**
   * 缓存命中直出（§P0-2）：命中内存/磁盘缓存时不再走 250ms 交叉淡入 + 260ms 后置切态，
   * 直接在当帧把内容推到不透明并切 Success，打开即内容、且底栏（排序胶囊/评论岛）同步就位。
   * 网络首帧路径仍走 fadeInContent()，观感一字未改。
   * 已出现骨架屏（>120ms 才拿到缓存，如冷启动首次读盘较慢）时回落淡入，避免骨架屏"硬消失"。
   */
  private showCachedContent(): void {
    this.clearSkeletonDelay();
    if (this.loadState === LoadState.Loading && this.skeletonVisible) {
      this.fadeInContent();
      return;
    }
    this.contentOpacity = 1;
    this.skeletonOpacity = 0;
    this.contentTranslateY = 0;
    this.loadState = LoadState.Success;
    // 分区上屏：缓存直出同样楼主卡先行，楼层区下一帧补齐
    this.scheduleFloorsReveal();
  }

  /**
   * 发起首屏详情请求（合流版）：单独成方法以便与磁盘缓存读并行发出（§Z1）。
   * §P0-1：点击时起的预取若仍在途，合流版直接等它，不另发一次同参请求。
   */
  /** 清掉迟滞骨架定时器（数据到达 / 新一轮加载 / 退页时都要清） */
  private clearSkeletonDelay(): void {
    if (this.skeletonDelayTimer !== -1) {
      clearTimeout(this.skeletonDelayTimer);
      this.skeletonDelayTimer = -1;
    }
  }

  private startDetailRequest(): Promise<ThreadDetailResult> {
    return TiebaService.getInstance().fetchThreadDetailCoalesced(
      this.tid, 1, this.sortType, this.seeLz, this.forumId, this.commentRn, 0, '',
      // 身份补齐完成后回调：只刷新身份相关字段，不打断用户浏览
      (merged: ThreadDetailResult) => { this.applyDetailResult(merged); }
    );
  }

  async loadDetail(force: boolean = false): Promise<void> {
    // 加载代次（2026-12-06）：后发请求作废在途旧请求。
    // 排序胶囊改为常驻可点后，用户可以在上一轮请求未回时立刻反向切回（正序→倒序→正序），
    // 两轮响应到达顺序不确定 —— 旧响应若仍写缓存/覆写 UI，就会出现「标签是正序、内容却是倒序」
    // 的串档。凡 await 之后先校验代次，过期响应整体丢弃（不写缓存、不预取、不定位、不改状态）。
    const gen: number = ++this.detailLoadGen;
    // §TD 首屏耗时打点（纯日志，零行为影响）：__td0 为本轮加载起点，
    // 用于核算「缓存段 + 合流 await 段」各自耗时与骨架屏悬挂时长。
    const __td0: number = Date.now();
    // 是否已有内容（切排序 / 只看楼主 / 刷新）：有 → 旧内容原地保留，数据到达后直接替换，
    // 不再「啪地清空 + 骨架屏覆盖 + 双层淡入」——那正是详情页切页时"闪一下/顿一下"的观感来源
    // （2026-12-05 切页无感治理 · 第 1 档延伸）。
    const keepOldContent: boolean = this.detail !== null;
    this.loadState = LoadState.Loading;
    this.clearSkeletonDelay();
    if (!keepOldContent) {
      // 首屏：骨架屏覆盖、内容透明，等待淡入
      this.contentOpacity = 0.0;
      this.skeletonOpacity = 1.0;
      // A+C：内容回到上浮起点；作废在途接力动画（刷新打断上一轮过渡时，
      // 旧定时器不得把新骨架提前收掉或把旧内容推上场）
      this.contentTranslateY = CONTENT_RISE_VP;
      // 分区上屏：楼层区回到未构建态（数据落地后楼主卡先绘制，楼层区由 scheduleFloorsReveal 补齐）
      this.floorsReady = false;
      this.floorsOpacity = 0;
      // P3：重载打断上一轮淡入时，onFinish 可能不再回调，这里一并复位 renderGroup 开关
      this.floorsRevealing = false;
    } else {
      // 有旧内容：不动透明度/楼层闸门（屏幕保持原样），
      // 只注册一条 300ms 迟滞兜底 —— 慢网迟迟不回才落骨架屏，让用户看得到加载反馈；
      // 命中缓存/网络够快时这条永远不会触发，切换全程无闪、无白屏。
      // 显式保证旧内容可见（防止上一轮过渡遗留的 0 透明度/残留骨架把画面吃掉）
      this.skeletonVisible = false;
      this.contentOpacity = 1;
      this.skeletonOpacity = 0;
      this.contentTranslateY = 0;
      this.skeletonDelayTimer = setTimeout(() => {
        this.skeletonDelayTimer = -1;
        if (this.loadState === LoadState.Loading && this.detail !== null) {
          this.skeletonVisible = true;
          this.skeletonShownAt = Date.now();
          animateTo({ duration: 160, curve: Curve.EaseOut }, () => {
            this.contentOpacity = 0;
            this.skeletonOpacity = 1;
          });
        }
      }, 300);
    }
    this.fadeGeneration++;
    this.fadeRelayRunning = false;
    // 重置分页状态
    this.currentPage = 1;
    this.hasMoreFloors = true;
    // 无感翻页：复位滚动预取节流基线（换帖 / 切排序 / 只看楼主 / 刷新后重新起算，
    // 避免拿上一份内容的偏移做节流判断），并收回可能残留的尾部提示/失败态
    this.lastPrefetchY = -1;
    this.endLoadMoreHint();
    this.loadMoreFailed = false;
    const cacheKey = this.threadDetailCacheKey();
    // 1. 秒开：非强制刷新时优先内存缓存，其次磁盘缓存（stale 也先显示），网络结果返回后再覆盖
    //    §P0-2：缓存命中直接直出（不淡入、不等 260ms 后置切态），打开即内容
    let __tdCache: string = force ? 'force' : 'miss';
    // §Z1（2026-09-19）：磁盘读（10~150ms）不再阻塞网络请求发出 —— 内存未命中即先起请求再读盘，
    // 两者并行；磁盘结果仍先落地做秒开、网络结果到达后覆盖，落地顺序与改造前逐帧一致，只是省掉串行等待。
    let netPromise: Promise<ThreadDetailResult> | null = null;
    let __ta0: number = 0;
    if (!force) {
      const cached = TiebaService.getInstance().getThreadDetailCache(cacheKey);
      if (cached) {
        __tdCache = 'mem';
        this.applyDetailResult(cached);
        this.applyCollectedState(cached);
        this.showCachedContent();
      } else {
        netPromise = this.startDetailRequest();
        __ta0 = Date.now();
        // 并行窗口内先挂一次拒绝兜底：请求若在「发出→await」之间快速失败（断网等）
        // 不会产生未处理拒绝告警；真实错误仍由下方 try/await 捕获处理。
        netPromise.catch((): void => {
        });
        // 冷启动秒开：磁盘缓存（过期数据也先显示），后台网络刷新校正
        const disk = await TiebaService.getInstance().getThreadDetailFromDisk(this.tid, this.sortType, this.seeLz);
        if (gen !== this.detailLoadGen) {
          // 读盘期间用户已反向切排序：本轮整段作废（连磁盘结果都不落，否则会白闪一帧旧排序内容）
          return;
        }
        if (disk) {
          __tdCache = 'disk';
          this.applyDetailResult(disk);
          this.applyCollectedState(disk);
          this.showCachedContent();
        }
      }
    }
    console.info(`[TD] page enter tid=${this.tid} force=${force ? '1' : '0'} cache=${__tdCache} elapsed=${Date.now() - __td0}ms`);
    try {
      // §Z1：上面已随磁盘读并行发出的直接复用；__ta0 记的是请求发出时刻，
      // 故 page await cost 仍是整段请求耗时（与改造前同口径，便于 A/B 对比）。
      if (netPromise === null) {
        __ta0 = Date.now();
        netPromise = this.startDetailRequest();
      }
      const result = await netPromise;
      if (gen !== this.detailLoadGen) {
        // 更晚的一次加载已接管：本次响应整体丢弃（不写内存/磁盘缓存、不覆写 UI、不预取、不定位）
        console.info(`[TD] stale result dropped gen=${gen} cur=${this.detailLoadGen} tid=${this.tid}`);
        return;
      }
      const __ta1: number = Date.now();
      // 残缺空壳刷新判定：接口偶发返回"有标题但正文/楼层全空"的响应，
      // 且页面当前已展示可读内容（通常是缓存秒开成功后的后台刷新）。
      // 此时保留页面现状：不写缓存（service 缓存层同样过滤空壳）、不覆写浏览历史、不预取，
      // 避免好内容被空壳结果二次清空。
      const refreshShell: boolean = !this.hasVisibleDetailContent(result.detail, result.floors)
        && this.hasVisibleDetailContent(this.detail, this.floors);
      // 读法（2026-09-19 补）：cache=mem/disk 时下面的 cost 是「后台兜底刷新」耗时——
      // 内容在上一条 page enter 时已直出可见，这不是首屏可交互耗时；
      // 只有 cache=miss/force 才是用户真正在等的那一段。
      console.info(`[TD] page await tid=${this.tid} cache=${__tdCache} cost=${__ta1 - __ta0}ms floors=${result.floors.length} refreshShell=${refreshShell ? '1' : '0'} elapsed=${__ta1 - __td0}ms`);
      if (!refreshShell) {
        TiebaService.getInstance().putThreadDetailCache(cacheKey, result);
        // 写磁盘缓存：冷启动重进该帖也能秒开
        TiebaService.getInstance().saveThreadDetailToDisk(result, this.tid, this.sortType, this.seeLz);
        this.applyDetailResult(result);
        this.applyCollectedState(result);
        // 2026-09-20 快路径免淡入：数据在 120ms 骨架屏窗口内到达（快网络 / 按下预取及时），
        // 骨架屏从未出现 → 内容无需 0→1 淡入，直接不透明上屏，省 250ms 感知延迟。
        // 已有内容后的重载（切排序 / 只看楼主 / 刷新）骨架屏立即放行，仍走交叉淡入，表现与改造前一致；
        // 数据慢于 120ms 时骨架屏已出现，也回落淡出骨架屏路径，避免硬切。
        if (this.loadState === LoadState.Loading && !this.skeletonVisible) {
          this.showCachedContent();
        } else {
          this.fadeInContent();
        }
        // 分区上屏：楼主卡先绘制，楼层区延迟构建 + 分区淡入
        this.scheduleFloorsReveal();
        // 楼中楼预览点赞补齐：pb/page 详情接口的楼中楼不含点赞字段，
        // 对含楼中楼的楼层静默调用 pb/floor 校正预览点赞数/已赞状态
        // §Z4a：延后起跑（见 scheduleSubPostPreviewEnrich），不与首屏渲染/下一页预取抢连接
        this.scheduleSubPostPreviewEnrich();
        // 浏览历史已在 applyDetailResult 里记录（覆盖缓存秒开 / 网络两条路径，且每页只写一次）
        // 预取下一页楼层：滚动翻页时直接命中缓存，减少等待
        if (this.hasMoreFloors) {
          TiebaService.getInstance().prefetchThreadNextPage(this.tid, this.currentPage, this.sortType, this.seeLz, this.forumId, this.commentRn);
        }
      } else {
        // 空壳刷新：保留当前已展示内容与收藏态，仅完成淡入收尾，不打断浏览
        this.fadeInContent();
      }
      // 消息页定位：post_id 多数是楼中楼评论 pid（楼层列表里永远不存在），
      // 首页未命中时不盲目翻遍全帖，先探测其父楼层与评论归属再决定定位路径
      if (this.targetFloorId.length > 0) {
        const hitNow: boolean = this.targetFloorLoaded();
        hilog.info(0x0000, 'LOCDIAG',
          'detailReady target=%{public}s isFloor=%{public}s page1Pids=[%{public}s] hitOnPage1=%{public}s hasMore=%{public}s totalFloorPage=%{public}d',
          this.targetFloorId, this.notifyIsFloor,
          this.floors.slice(0, 5).map((f: FloorItem): string => `${f.floorId}`).join(','),
          hitNow ? '1' : '0', this.hasMoreFloors ? '1' : '0', this.totalFloorPage);
        if (hitNow) {
          // post_id 恰好是楼层 pid（楼层直回）：原地滚动高亮
          this.scheduleScrollToTargetFloor();
        } else {
          setTimeout(() => {
            if (!this.pageAlive) {
              return;
            }
            this.resolveNotifyTarget();
          }, 250);
        }
      }
    } catch (e) {
      if (gen !== this.detailLoadGen) {
        // 过期一轮的失败不再弹错误/改状态（当前展示由更晚的那一轮负责）
        return;
      }
      if (this.detail) {
        // 已有缓存内容可显示（秒开），后台刷新失败时保留缓存内容，不打断浏览
        this.fadeInContent();
      } else {
        this.loadState = LoadState.Error;
        this.errorMsg = (e as Error).message ?? '加载失败';
      }
    }
  }

  /**
   * 消息跳转目标解析：post_id 在已加载楼层中未命中时调用。
   * 通知里 post_id 多数是"楼中楼评论 pid"而非楼层 pid（楼层列表里永远不存在），
   * 而 pb/floor 接口对 quote_pid / post_id 都宽容——任选其一都能解析到所属父楼层。
   * 这里先调一次楼中楼接口探测：
   * - 若 post_id 出现在该楼层的评论列表中 → 消息是楼中楼回复：
   *   父楼层已在帖内则滚动过去再拉楼中楼精准定位；
   *   父楼层尚未加载（深楼层 / 服务端只回单页的帖）则直接进楼中楼页按评论 pid 高亮；
   * - 若 post_id 不在评论列表（疑似真实楼层 pid）或请求失败 → 退回按楼层页翻找。
   */
  private async resolveNotifyTarget(): Promise<void> {
    if (this.notifyResolveHandled || this.targetFloorId.length === 0 || this.notifyMsgPostId.length === 0) {
      return;
    }
    this.notifyResolveHandled = true;
    const post: string = this.notifyMsgPostId;
    const probePid: string = this.notifyQuotePid.length > 0 ? this.notifyQuotePid : post;
    let commentResolved: boolean = false;
    try {
      const sub: SubPostDetail = await TiebaService.getInstance().fetchSubPostDetail(
        this.tid, probePid, this.forumId, 0, 1);
      const commentIds: string[] = sub.comments.map((c: CommentItem): string => `${c.commentId}`);
      const parentFloorNum: number = sub.parent?.floor ?? 0;
      hilog.info(0x0000, 'LOCDIAG',
        'NOTIFYRESOLVE tid=%{public}s post=%{public}s probe=%{public}s OK parentFloor=%{public}d comments=%{public}d postInComments=%{public}s commentIds=[%{public}s]',
        this.tid, post, probePid, parentFloorNum, sub.comments.length,
        commentIds.indexOf(post) >= 0 ? '1' : '0', commentIds.slice(0, 8).join(','));
      if (commentIds.indexOf(post) >= 0) {
        commentResolved = true;
        // P5 修复：**优先按 pid 匹配父楼层**（floorId === probePid 一定命中，probePid 就是父楼层 pid），
        // 楼号仅作兜底——旧逻辑先比 floor 号，FloorItem.floor 偶发为 0/非真实楼号时匹配失败，
        // 会误走"push 楼中楼新页"把用户从帖子里突然拉走（LOGDIAG floorDirect=0 实锤）
        let parentFloor: FloorItem | undefined =
          this.floors.find((f: FloorItem): boolean => f.floorId === probePid);
        if (parentFloor === undefined && parentFloorNum > 0) {
          parentFloor = this.floors.find((f: FloorItem): boolean => f.floor === parentFloorNum);
        }
        if (parentFloor !== undefined) {
          // 父楼层已在帖内：滚动过去后由楼中楼自动定位通道拉起详情页
          this.targetFloorId = parentFloor.floorId;
          this.notifyIsFloor = '0';
          this.notifySubPostHandled = false;
          this.scheduleScrollToTargetFloor();
        } else {
          // 父楼层未加载：直接进楼中楼详情页按评论 pid 精确高亮
          this.pushNotifySubPost(probePid, parentFloorNum);
        }
      }
    } catch (e) {
      hilog.info(0x0000, 'LOCDIAG',
        'NOTIFYRESOLVE tid=%{public}s probe=%{public}s FAIL msg=%{public}s',
        this.tid, probePid, `${(e as Error).message ?? '?'}`.slice(0, 120));
    }
    if (!commentResolved) {
      // 探测失败或 post_id 不在评论列表：post_id 疑似真实楼层 pid，退回按楼层翻页
      if (this.hasMoreFloors) {
        this.loadMoreFloors();
      } else if (!this.locateNoticeShown) {
        this.locateNoticeShown = true;
        this.getUIContext().getPromptAction().showToast({ message: '未能在本帖定位到该楼层，可能已被删除' });
      }
    }
  }

  /** 直接打开楼中楼详情页并按通知消息的评论 pid 精确定位高亮（P5：延迟 + 用户操作保护，避免"页面自己跳走"吞掉点击） */
  private pushNotifySubPost(pid: string, floorNum: number): void {
    if (this.notifySubPostHandled) {
      return;
    }
    this.notifySubPostHandled = true;
    // 延迟 650ms：让定位滚动与首屏渲染先落定；期间用户若已开始操作（打开回复面板）则放弃自动跳页，
    // 留在帖内由用户自己决定——修复"从消息进入点不动/页面突然被拉走"的体验问题
    setTimeout(() => {
      if (!this.pageAlive || this.replyShow) {
        hilog.info(0x0000, 'LOCDIAG', 'AUTOOPEN skip pid=%{public}s replyShow=%{public}s', pid, this.replyShow ? '1' : '0');
        return;
      }
      this.openingSubPost = true;
      this.getUIContext().getRouter().pushUrl({
        url: 'pages/SubPostDetail',
        params: {
          tid: this.tid,
          pid: pid,
          floor: `${floorNum ?? 0}`,
          forumId: this.forumId,
          forumName: this.forumName,
          notifyReplyerId: this.notifyReplyerId,
          notifyReplyerName: this.notifyReplyerName,
          notifyContent: this.notifyContent,
          notifyCommentPid: this.notifyMsgPostId
        }
      }).then(() => {
        this.openingSubPost = false;
      }).catch(() => {
        this.openingSubPost = false;
        this.getUIContext().getPromptAction().showToast({ message: '楼中楼定位打开失败，请稍后重试' });
      });
    }, 650);
  }

  private async recordThreadHistory(detail: ThreadDetailModel, tid: string): Promise<void> {
    const item: PersonalContentItem = {
      id: tid,
      tid: tid,
      title: detail.title,
      forumName: detail.forumName,
      forumId: detail.forumId ?? '',
      forumAvatar: detail.forumAvatar ?? '',
      author: detail.author,
      abstract: detail.contentText,
      replyNum: detail.replyNum,
      createTime: detail.createTime
    };
    // 账号 ID / 浏览时间戳 / 同帖去重置顶 / 上限截断统一由 HistoryStore 处理
    await HistoryStore.getInstance().record(item);
  }

  // 加载更多楼层（下一页）
  /**
   * @param silent 后台预取路径（滚动预取）传 true：尾部先静默、超时才浮出 loading，失败也不打扰用户
   *               （由触底/滚动兜底重试）；用户显式路径（触底 onReachEnd、点击重试、消息楼层定位）
   *               保持默认 false：立即浮出 loading，失败给出可点重试。
   */
  async loadMoreFloors(silent: boolean = false): Promise<void> {
    // [LMD] 诊断（临时）：入口快照 —— 区分「没被调用 / 被早退 / 请求失败 / 渲染不涨」
    const lmdT0: number = Date.now();
    hilog.info(0x0000, 'LMD',
      'in p=%{public}d floors=%{public}d mounted=%{public}d pending=%{public}d loading=%{public}d more=%{public}d silent=%{public}d cols=%{public}d',
      this.currentPage + 1, this.floors.length, this.mountedFloorCount,
      this.floorMountPending() ? 1 : 0, this.loadingMore ? 1 : 0, this.hasMoreFloors ? 1 : 0,
      silent ? 1 : 0, this.replyColumns());
    // 防重复请求
    if (this.loadingMore || !this.hasMoreFloors) {
      return;
    }
    // 分帧挂载在途：先等这一页楼层挂完再发下一请求。
    // 否则内容高还没涨完，滚动预取会误判"又到底了"，连续追加多页、帧负载叠在一起。
    // 消息楼层定位（targetFloorId 非空）必须连续翻页直到命中，不受此限。
    if (this.targetFloorId.length === 0 && this.floorMountPending()) {
      return;
    }
    this.loadingMore = true;
    this.beginLoadMoreHint(silent);
    try {
      const nextPage = this.currentPage + 1;
      // 优先使用已预取的下一页（秒接），未命中再发网络请求
      const cached = TiebaService.getInstance().takeThreadNextPage(this.tid, this.sortType, this.seeLz, nextPage);
      const result: ThreadDetailResult = cached !== undefined
        ? cached
        : await TiebaService.getInstance().fetchThreadDetail(
          this.tid, nextPage, this.sortType, this.seeLz, this.forumId, this.commentRn, 0
        );
      // 2026-12-07（退场在途数据根治）：pop 已开始就丢弃在途页——真机日志实锤：
      // 详情页 exit 后 0ms 仍在应用 p=3 的 29 层整表重建，吧主页返回首帧被拖到 168ms。
      if (this.pageHiding) {
        return;
      }
      // 追加新楼层到现有列表
      this.floors = [...this.floors, ...result.floors];
      // P4 修复：渐进挂载前缀必须同步扩大，否则新页不渲染 → 内容高不变 → 无法滚动 →
      // 触底不再触发 → 新页永远不显示（长帖"只能加载部分楼层"死锁根因）
      // 2026-12-05 分帧：常规路径每帧挂 8 张（消除 264~352ms 长帧）；
      // 消息楼层定位路径保持即时挂载（要立刻判断是否命中目标层）。
      if (this.targetFloorId.length > 0) {
        this.mountFloorsUpTo(this.mountedFloorCount + result.floors.length);
      } else {
        this.queueMountFloors(this.mountedFloorCount + result.floors.length);
      }
      this.floorDataSource.append(result.floors);
      // 图墙开着（用户在图墙里滑到底触发补页）：新楼层的图追加进图墙，不重置滚动
      this.syncGalleryData();
      // 新追加楼层的楼中楼点赞补齐改为「滚到哪补哪」（2026-12-05）：
      // 不再在此处对新页批量发起，由分帧挂载完成 / 滚动停止时按视口内楼层补齐
      this.currentPage = nextPage;
      this.totalFloorPage = result.detail.totalPage ?? this.totalFloorPage;
      this.hasMoreFloors = this.currentPage < this.totalFloorPage;
      // [LMD] 诊断（临时）：追加成功 —— floors/mounted 涨幅是分诊关键
      hilog.info(0x0000, 'LMD',
        'out ok p=%{public}d floors=%{public}d->%{public}d mounted=%{public}d total=%{public}d more=%{public}d incoming=%{public}d cols=%{public}d ms=%{public}d',
        nextPage, this.floors.length - result.floors.length, this.floors.length,
        this.mountedFloorCount, this.totalFloorPage, this.hasMoreFloors ? 1 : 0,
        result.floors.length, this.replyColumns(), Date.now() - lmdT0);
      // 甲方案（2026-12-13）：新页到达后补齐窗口 —— 用户停在底部时新楼层要逐帧出现，
      // 否则视口下方的占位灰块会一直留着（窗口只在滚动时推进）。
      if (this.replyColumns() > 1) {
        this.pumpWinExtend(this.winTargetEndByBuffer((this.pageHeight > 0 ? this.pageHeight : 800) * 2));
      }
      // 消息页定位：追加楼层后若目标已就位则延时滚动（首帧几何可能未就绪）；
      // 若目标仍不在当前列表，继续向后加载直到命中或到底
      if (this.targetFloorId.length > 0) {
        if (this.targetFloorLoaded()) {
          hilog.info(0x0000, 'LOCDIAG',
            'locateHIT page=%{public}d floorsLoaded=%{public}d totalFloorPage=%{public}d target=%{public}s',
            this.currentPage, this.floors.length, this.totalFloorPage, this.targetFloorId);
          this.scheduleScrollToTargetFloor();
        } else if (this.hasMoreFloors) {
          hilog.info(0x0000, 'LOCDIAG',
            'locateMORE page=%{public}d floorsLoaded=%{public}d totalFloorPage=%{public}d target=%{public}s notHit tailPids=[%{public}s]',
            this.currentPage, this.floors.length, this.totalFloorPage, this.targetFloorId,
            this.floors.slice(-3).map((f: FloorItem): string => `${f.floorId}`).join(','));
          this.loadMoreFloors();
        } else if (!this.locateNoticeShown) {
          // 翻到帖子末页仍未命中：给出一次明确提示（可能楼层已被删除/折叠），避免静默落空
          this.locateNoticeShown = true;
          hilog.info(0x0000, 'LOCDIAG',
            'locateFAIL tid=%{public}s targetFloorId=%{public}s notifyIsFloor=%{public}s replyer=%{public}s(%{public}s) content=[%{public}s] floorsLoaded=%{public}d currentPage=%{public}d totalFloorPage=%{public}d headPids=[%{public}s] tailPids=[%{public}s]',
            this.tid, this.targetFloorId, this.notifyIsFloor,
            this.notifyReplyerName, this.notifyReplyerId, this.notifyContent.slice(0, 80),
            this.floors.length, this.currentPage, this.totalFloorPage,
            this.floors.slice(0, 5).map((f: FloorItem): string => `${f.floorId}`).join(','),
            this.floors.slice(-5).map((f: FloorItem): string => `${f.floorId}`).join(','));
          this.getUIContext().getPromptAction().showToast({ message: '未能在本帖定位到该楼层，可能已被删除' });
        }
      }
      // 预取再下一页：保持滚动到底时总有缓存可用
      if (this.hasMoreFloors) {
        TiebaService.getInstance().prefetchThreadNextPage(this.tid, this.currentPage, this.sortType, this.seeLz, this.forumId, this.commentRn);
      }
    } catch (e) {
      // [LMD] 诊断（临时）：失败原因（网络/接口/解析）
      hilog.warn(0x0000, 'LMD', 'out fail p=%{public}d floors=%{public}d silent=%{public}d msg=%{public}s',
        this.currentPage + 1, this.floors.length, silent ? 1 : 0, (e as Error).message ?? '');
      // 加载失败时不更新页码，允许重试；后台预取失败保持静默（由触底/滚动兜底重试）
      this.loadMoreFailed = !silent;
      console.error('加载更多楼层失败:', (e as Error).message);
    } finally {
      this.endLoadMoreHint();
      this.loadingMore = false;
    }
  }

  /** 尾部加载提示起手：显式路径立即浮出；后台预取路径先静默，超时 DETAIL_LOAD_HINT_DELAY 才浮出 */
  private beginLoadMoreHint(silent: boolean): void {
    this.clearLoadingHintTimer();
    this.loadMoreFailed = false;
    if (!silent) {
      this.loadingHintVisible = true;
      return;
    }
    this.loadingHintVisible = false;
    this.loadingHintTimer = setTimeout(() => {
      this.loadingHintTimer = -1;
      this.loadingHintVisible = true;
    }, DETAIL_LOAD_HINT_DELAY);
  }

  /** 尾部加载提示收尾：清延时器 + 收回提示（无论成败提示都归于静默，失败态另行置位） */
  private endLoadMoreHint(): void {
    this.clearLoadingHintTimer();
    this.loadingHintVisible = false;
  }

  /** 清理尾部提示延时器（beginLoadMoreHint 重排前 + aboutToDisappear 退页时调用） */
  private clearLoadingHintTimer(): void {
    if (this.loadingHintTimer !== -1) {
      clearTimeout(this.loadingHintTimer);
      this.loadingHintTimer = -1;
    }
  }

  /**
   * 用户已触底：若后台预取仍在途，立即浮出提示 —— 用户已经滑到边界在等，不宜再保持静默，
   * 否则尾部是一片空白占位（比转圈更糟）。
   */
  private revealLoadHintOnReachEnd(): void {
    if (this.loadingMore && !this.loadMoreFailed) {
      this.clearLoadingHintTimer();
      this.loadingHintVisible = true;
    }
  }

  /**
   * 帖子详情滚动预取（2026-12-05 改为「备料不上菜」）：与沉浸阅读（onDetailScroll）**共用同一个 onScroll 挂点**。
   *
   * 原行为：剩余距离 < 1600vp（约 2 屏）就把下一页数据**落地追加**进列表 —— 追加发生在用户
   * 还在滑动的时候，那一次整表 diff 就是滑动途中的"顿一下"，且此时永远轮不到尾部转圈出现。
   *
   * 现行为（数据照旧提前备好，落地上屏推迟到接近底部）：
   * - 下一页数据的**网络预取**由上一页落地成功后的 `prefetchThreadNextPage` 覆盖（不变）；
   * - 滚动中剩余 < DETAIL_FLOOR_MOUNT_DISTANCE（约 0.7 屏）才触发 `loadMoreFloors(true)` 落地，
   *   此时尾部哨兵转圈出现（floorMountPending 驱动）→ 分帧挂载 → 内容从上方接上 —— 对齐
   *   「触底占位加载条」机制；滑动全程 floors 零变动；
   * - 真正触底（onReachEnd）走显式路径，语义不变。
   */
  private onDetailScrollPrefetch(): void {
    if (this.loadState !== LoadState.Success || this.loadingMore || !this.hasMoreFloors) {
      return;
    }
    if (this.detailContentH <= 0 || this.detailViewportH <= 0) {
      return;
    }
    // 绝对位置取 Scroller 真值（onScroll 入参语义在工具链间有差异，口径同 onDetailScroll）
    let y: number = 0;
    try {
      y = this.scroller.currentOffset().yOffset;
    } catch (e) {
      return;
    }
    const remaining: number = this.detailContentH - this.detailViewportH - y;
    // [LMD] 诊断（临时）：剩余距离与几何（500ms 节流）—— 判断滚动预取为何没触发
    if (remaining < 3000 && Date.now() - this.lmdPrefetchAt > 500) {
      this.lmdPrefetchAt = Date.now();
      hilog.info(0x0000, 'LMD', 'prefetch remain=%{public}d ch=%{public}d vh=%{public}d y=%{public}d cols=%{public}d',
        Math.round(remaining), Math.round(this.detailContentH), Math.round(this.detailViewportH),
        Math.round(y), this.replyColumns());
    }
    if (remaining > DETAIL_FLOOR_MOUNT_DISTANCE) {
      return;
    }
    // 节流：偏移变化超过 DETAIL_PREFETCH_THROTTLE 才允许再次触发，避免同一轮滚动连续请求
    if (this.lastPrefetchY >= 0 && Math.abs(y - this.lastPrefetchY) < DETAIL_PREFETCH_THROTTLE) {
      return;
    }
    this.lastPrefetchY = y;
    this.loadMoreFloors(true);
  }

  async doComment(): Promise<void> {
    const content = this.commentText.trim();
    if (content.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '请输入评论内容' });
      return;
    }
    if (!AuthManager.getInstance().isLogin()) {
      this.getUIContext().getPromptAction().showToast({ message: '请先登录' });
      return;
    }
    if (!this.pendingReply) {
      this.pendingReply = true;
      this.getUIContext().getPromptAction().showToast({ message: '再次点击发送，确认发布这条回帖' });
      return;
    }
    this.sending = true;
    // 防封闸门（2026-12-06）：与 ReplySheet 共用同一闸门。此入口按约定必须过闸，
    // 否则任何新增/遗留发布路径都会绕过间隔与冷却。
    const guardKind: WriteKind = 'reply';
    try {
      await WriteGuard.getInstance().acquire(guardKind, this.tid, '', content);
    } catch (gateErr) {
      this.sending = false;
      this.pendingReply = false;
      this.getUIContext().getPromptAction().showToast({ message: (gateErr as Error).message ?? '发送过于频繁' });
      return;
    }
    try {
      const targetForum = this.detail?.forumName ?? this.forumName;
      const result = await TiebaService.getInstance().publishReply(targetForum, this.tid, content, this.forumId);
      try {
        await WriteGuard.getInstance().settle(guardKind, true, '');
      } catch (e2) {
        hilog.info(0x0000, 'WriteGuard', 'settle fail %{public}s', (e2 as Error).message ?? '');
      }
      this.getUIContext().getPromptAction().showToast({ message: result.message });
      this.commentText = '';
      this.replyTarget = '';
      this.pendingReply = false;
      // 回帖后强制网络刷新，避免缓存旧内容
      await this.loadDetail(true);
    } catch (e) {
      this.pendingReply = false;
      try {
        await WriteGuard.getInstance().settle(guardKind, false, (e as Error).message ?? '');
      } catch (e2) {
        hilog.info(0x0000, 'WriteGuard', 'settle fail %{public}s', (e2 as Error).message ?? '');
      }
      this.getUIContext().getPromptAction().showToast({ message: (e as Error).message ?? '回帖失败' });
    } finally {
      this.sending = false;
    }
  }

  /**
   * 页面主体层：官方壳（底部 Tabs 悬浮条）/ 兜底 Dock + 弹窗浮层；顶栏两条路径共用同一份内容。
   * 内容让位常量未动：Scroll 首项仍是 height(98) 占位，正好等于官方 title bar 高度。
   */
  @Builder
  DetailRoot() {
    Stack({ alignContent: Alignment.Bottom }) {
      // API26+ 真机沉浸光感：官方 Tabs 悬浮条壳 —— 底部 Dock 整体放入 .tabBar() 槽位，
      // 悬浮条本体挂 barFloatingStyle.systemMaterial 才渲染官方材质（与 Index 首页同一机制）。
      // 其余环境/设备走原手写叠放路径（布局与定稿完全一致），留作稳定兜底。
      // （2026-09-13 回退记录：「平板横屏岛与帖子卡左对齐」的岛壳解耦方案（内容层移出 Tabs +
      // FloatingIslandOnly 纯岛壳）已按用户要求回退 —— 底栏保持居中；官方沉浸材质不变。）
      if (this.materialSupported) {
        this.ImmersiveDockShell()
        // 2026-12-06（真机反馈「切排序/只看楼主后没法立马切回去」根治）：
        // 排序胶囊的显隐只看「有没有内容」，不再看 loadState —— 原写法在点击的同一帧写入
        // Loading 就把整排按钮从组件树上摘掉，网络往返期间按钮根本不存在，
        // 想切回去时无处可点（且第二击会穿透到下层楼层卡）。改后切排序期间按钮常驻，
        // 选中态随 sortType/seeLz 即时翻转，可立刻反向切回；过期响应由 loadDetail 代次守卫丢弃。
        if (this.detail) {
          if (THREAD_DETAIL_SORT_OFFICIAL_SLOT) {
            // 2026-12-06（第二修）：官方槽位壳必须随「排序 / 只看楼主」状态重建。
            // 原因：Tabs 常驻后，tabBar() 槽位里的 @Builder 不会因 sortType / seeLz 变化重绘，
            // 标签与选中高亮会永久冻在首次渲染那一帧（真机实测：只看楼主内容已切换、标签仍是「只看全部」；
            // 点正序则高亮不动，看着像没反应）。旧版靠「Loading 时整个壳卸载、Success 时重建」掩盖了这点。
            // 这里用会变的状态拼 ForEach key：key 变 → 壳重建 → 标签当帧正确；
            // key 不变（例如数据落地、滚动、楼层挂载）→ 壳常驻，保留「加载期间按钮不消失、可立刻反向切回」的收益。
            ForEach([`sortpill_${this.sortType}_${this.seeLz ? 1 : 0}`], (pillKey: string) => {
              this.SortPillShell()
            })
          } else {
            this.SortRowOverlay()
          }
        }
      } else {
        this.ContentLayer()
        this.BottomDock()
      }
      /**
       * 长按收藏钮 → 分类面板（共用组件 FavCategoryPicker，§6.8 系统半模态）。
       * 组件自身 0×0 不参与本页布局，`bindSheet` 挂在组件内部；本页只驱动开合（pickerShow），
       * 「完成」回调 applyPickCategory 才落库 → 下滑 / 点遮罩关闭 = 零副作用。
       */
      FavCategoryPicker({
        show: $pickerShow,
        categories: $pickerCategories,
        mappings: $pickerMappings,
        checked: $pickerChecked,
        creating: $pickerCreating,
        targets: this.pickerTargets,
        accountId: this.pickerAccountId,
        isDark: this.isDark,
        fontScale: this.fontScale,
        onDone: (checked: string[]) => { this.applyPickCategory(checked); }
      })
      // 链接跳转确认浮层（沉浸光感卡片，风格与收藏页确认弹窗一致）
      if (this.showLinkDialog) {
        this.LinkConfirmDialog()
      }
      // 回复面板（P1 回复功能）：morph 覆盖层挂 Stack 最顶层（盖住底栏与排序行）；
      // 材质 = 页面内自绘真磨砂（官方 systemMaterial 实验已回退，见 ReplySheet 头注释）；
      // 键盘顶起由系统 KeyboardAvoidMode 推页天然完成，scrim 高度上浮 40% 防推页露缝
      ReplySheet({
        show: $replyShow,
        closeTick: this.replyCloseTick,
        mentionCandidates: this.replyMentionCandidates(),
        replyMode: this.replyMode,
        replyPid: this.replyPid,
        replyAuthor: this.replyAuthor,
        replyUid: this.replyUid,
        replySubPid: this.replySubPid,
        isDark: this.isDark,
        forumName: this.detail?.forumName ?? this.forumName,
        tid: this.tid,
        forumId: this.forumId,
        panelWidth: this.replyPanelWidth,
        anchor: this.replyAnchor,
        prefill: this.replyPrefill,
        floorNum: this.replyFloorNum,
        winW: this.currentWidth,
        winH: this.pageHeight,
        onSent: (kind: string, newPid: string, content: string, images?: string[]): void => { this.onReplyPanelSent(kind, newPid, content, images); },
        onClose: (): void => { this.onReplyPanelClosed(); }
      })
      // 跳转官方贴吧确认弹窗已迁到系统 CustomDialog（见宿主 jumpDialogController / JumpTiebaDialogCard）：
      // 原自绘浮层挂在页面 body 内，systemMaterial 必然判 out of scope，只有系统弹窗宿主才吃官方沉浸材质
      // ===== 全部图片墙（2026-12-05）：挂在预览层之下、内容层与底栏之上 =====
      // 与预览层同树 → 图墙开图/关图共用同一套飞行层（跨路由/跨层转场在 docs/一镜到底动画实现.md 已判死）
      if (this.galleryShow) {
        this.GalleryWall()
      }
      // ===== 打开方向触摸屏障（2026-12-06）：openImagePreview 到预览挂载之间的全屏透明拦截层 =====
      // 透明层默认命中（Default），拦住解码空窗/飞行期落在下层内容（楼层/评论卡）的快速连点，
      // 防误开回复框；飞行层（hitTest None）叠在其上不受影响。previewShow=true 后由 @Watch 撤除。
      if (this.previewShieldShow) {
        Column()
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.Default)
      }
      // ===== 一镜到底预览层（2026-09-27 v2.2，页内同树挂载，替代 bindContentCover 模态）=====
      // 模态层是独立合成层，挂载首帧永远可能落后一拍（此前多次「闪一下」的根因）；
      // 同树挂载后时序完全受控：预览先挂，飞行层叠在其上，等预览首图 onLoad（或 250ms 兜底）
      // 才撤——预览没画好之前屏幕上始终是飞行层稳定末帧，结构上不可能闪。
      if (this.previewShow) {
        PreviewView({
          previewParams: this.previewParams,
          closing: this.previewClosing,
          initialPixelMap: this.morphPixelMap,
          initialPixelMapPath: this.morphSrc,
          galleryEnabled: true,
          // 先取「九宫格钮」实时矩形作为图墙黑块膨胀起点（此刻预览仍挂载，几何有效），再瞬收预览
          onOpenGallery: (): void => { this.openGalleryFromNode('preview_gallery_btn'); },
          onClose: (index: number): void => this.finishClosePreview(index),
          // 收藏图片（P4.6）：预览器收藏钮 → 弹确认弹窗（普通图 pic_url / 表情包 pic_id+package_id）
          onCollectMeme: (url: string, pckId: number, picId: number): void => { this.askCollectMeme(url, pckId, picId); },
          onReady: (): void => {
            if (this.previewShow) {
              this.morphOverlayShow = false;
            }
          }
        })
          // 代次 id（2026-12-05）：见 previewOpenEpoch 注释——强制每次打开都是全新实例，
          // 杜绝「刚关完马上再开」命中未销毁旧实例、新参数被吞（打开上次那张）的问题
          .id(`preview_${this.previewOpenEpoch}`)
      }
      // ===== 一镜到底飞行层（2026-09-27 v2，自绘）=====
      // 单一图片节点装在「格子矩形 → Contain 矩形」弹簧插值的 Cover 容器里：
      // 起点帧 = 宫格格子逐像素、终点帧 = 预览页首帧逐像素，全程只有一张图、
      // 无 geometryTransition 的两端内容交叉淡化（双影/闪现根源）。
      // hitTestBehavior None：纯视觉层，不挡任何交互。
      if (this.morphOverlayShow) {
        Stack() {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(Color.Black)
            .opacity(this.morphBgOpacity)
            .hitTestBehavior(HitTestMode.None)
          Stack() {
            Image(this.morphPixelMap !== null ? this.morphPixelMap : this.morphSrc)
              .width('100%')
              .height('100%')
              .objectFit(ImageFit.Cover)
              .draggable(false)
              .hitTestBehavior(HitTestMode.None)
          }
          .width(this.morphW)
          .height(this.morphH)
          .position({ x: this.morphX, y: this.morphY })
          // 滚动跟随补偿：关闭/打断 morph 期间内容滚动时，飞行图贴住目标格子一起走
          .translate({ x: 0, y: this.morphFollowY })
          .borderRadius(this.morphRadius)
          .clip(true)
          // HitTestMode.None 只豁免自身，子节点默认仍参与命中——飞行层各节点必须逐个
          // 显式穿透，否则关闭 morph 期间（约 400ms）飞行图片会挡住宫格点击，
          // 表现为「退出后要等一会才能点开下一张」
          .hitTestBehavior(HitTestMode.None)
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.bg(this.isDark))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      const width = newValue.width as number;
      const height = newValue.height as number;
      // 尺寸同值短路（2026-09-18 旋转丝滑）：旋转期逐帧回调，同尺寸时写 @State 与重算 splitMode()
      // 都是白做（下方 applySplitSwitch 另有「split 结果未变不切」守卫，这里再省掉每帧的判定开销）。
      // 注意判据用 currentWidth（下方 width>0 才回填，故 0 = 未初始化时不会误早退）。
      if (width === this.currentWidth && height === this.pageHeight) {
        return;
      }
      if (width > 0) {
        this.currentWidth = width;
      }
      // §4.9 DT-A：同点回填窗口高，供 isLandscape() / splitMode() 判定
      if (height > 0) {
        this.pageHeight = height;
      }
      // 图墙常态：黑块尺寸跟随窗口（旋转/分屏/小窗），避免留边；入场/退场期间不打断形变
      if (this.galleryShow && !this.galleryEntering && !this.galleryExiting) {
        this.galleryBackdropX = 0;
        this.galleryBackdropY = 0;
        this.galleryBackdropW = this.currentWidth;
        this.galleryBackdropH = this.pageHeight;
        this.galleryBackdropR = 0;
      }
      // 形态切换平滑化：只在「是否分栏」的结果真正变化时才切（一次旋转只切一次）
      const nextSplit: boolean = this.splitMode();
      if (nextSplit !== this.isSplit) {
        this.applySplitSwitch(nextSplit);
      }
    })
    // 一镜到底图片预览（2026-09-27 v2.2）：预览为页内全屏层（不再用 bindContentCover 模态——
    // 其独立合成层挂载首帧落后一拍是「打开后闪一下」的根源）；系统返回/侧滑由页级
    // onBackPress 拦截（见 onBackPress），飞行层与预览的层级/时序在同树内完全受控。
  }

  build() {
    if (THREAD_DETAIL_OFFICIAL_TITLE_BAR && this.materialSupported) {
      // 官方槽位路径：Navigation + 自定义 title（height 固定 98，与改造前悬浮顶栏几何一致）
      // barStyle STACK：内容区延伸到标题栏之下（官方建议，标题栏材质获得最佳沉浸体验的前提）
      // backgroundColor 显式透明：避免标题栏自带底色压住滚动经过的内容
      // 与下方 ImmersiveDockShell 的 Tabs 悬浮条合起来 =「顶部 titleBar + 底部 Tabs」两端官方槽位齐备
      Navigation() {
        this.DetailRoot()
      }
      .title({ builder: this.DetailTitleBar(), height: THREAD_DETAIL_TITLE_BAR_HEIGHT },
        { barStyle: BarStyle.STACK, backgroundColor: Color.Transparent })
      .mode(NavigationMode.Stack)
      // 全部图片墙（2026-12-05）：系统 TitleBar 层绘制在页面内容**之上**且占满 98 顶栏带
      // （实测节点树：TitleBar[0,86]~[196]，Default 命中 → 吞掉该带内所有点击）。
      // 图墙顶栏的返回钮正好在这条带里，被它挡住 = 「按了没反应」。
      // 图墙打开期间整条标题栏不渲染（图墙自己是全屏黑底，无观感影响）。
      // ⚠️ 用独立状态位 galleryTitleHidden 而不是 galleryShow：galleryShow 要到退场动画结束
      // 才落 false，若同帧回切标题栏，标题内容会按「旧值 galleryShow=true」重建 → 顶栏永久透明
      // （真机复现：退出图墙后吧名胶囊消失）。这里退场一开始就先把标题栏恢复，此时图墙黑块还盖着顶部。
      .hideTitleBar(this.galleryTitleHidden)
      .hideBackButton(true)
      .width('100%')
      .height('100%')
      .backgroundColor(Color.Transparent)
      .clip(false)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    } else {
      // 兜底路径：改造前原样（页面主体悬浮 LegacyTopBar + manualGlass/backgroundBlurStyle 真磨砂）
      this.DetailRoot()
    }
  }

  // ===== 平板适配判据（§4.9 DT-A）=====

  /** 横竖屏：用宽高比（同 §4.7 S-B / §4.8 T-B），不用宽度阈值 */
  private isLandscape(): boolean {
    return this.currentWidth > this.pageHeight;
  }

  /**
   * 回复区列数（§4.9 DT-G）：手机（含横屏 / 分屏 / 窄窗）恒 1；大屏（平板）**横竖屏均 2 列**
   * （2026-09-16 用户拍板「竖屏和横屏回复区域都改成两列」，原恒 3 作废）。
   * 形态闸门必须放首行：只按宽度判会让手机横屏（约 780vp ≥ 600）误命中多列。
   */
  private replyColumns(): number {
    // 窗口闸门最前（2026-09-17 小窗 / 分屏适配）：窗口宽 <600（自由多窗小窗 / 分屏窄窗）一律单列
    // ——须在设备恒值分支（Pura X Max / 大折叠恒 2）之前，防小窗误命中
    if (this.currentWidth > 0 && this.currentWidth < Breakpoint.sm) {
      return 1;
    }
    // Pura X Max（阔折叠展开 7.7"，2026-09-17 立项）：右栏回复 2 列瀑布流——屏幅与大折叠
    // （Mate X 8"）同量级，恒 1 列（阔直屏 Pura X 6.3" 口径）会拉出 ~560vp 超长行，按大折叠 2 列
    if (isPuraXMaxDevice()) {
      return 2;
    }
    // 阔直屏（docs/TiebaPura阔直屏适配.md §4.4，2026-09-15 用户二次改定）：回复区恒 1 列
    // （竖屏单列；横屏分栏保留、右栏回复单列）
    if (isWideBarDevice()) {
      return 1;
    }
    // 大折叠（2026-09-16 拍板横竖屏均 2 列；2026-12-09 起竖屏不再分栏走单列 FloorList，
    // 故本值实际只在**横屏分栏的右栏**生效 = 右栏 2 列瀑布流）——平板同值，分支保留（判据独立）
    if (isLargeFoldDevice()) {
      return 2;
    }
    if (!this.isWideFormDevice) {
      return 1;
    }
    if (this.currentWidth < Breakpoint.sm) {
      return 1;
    }
    // 2026-09-17 用户二次拍板：平板横竖屏均 2 列（横 3 只活了半天即回调；与 09-16 首拍同值）
    return 2;
  }

  /**
   * 是否左右分栏（§4.9 DT-I，大屏横屏）：主楼独占左栏、回复独占右栏。
   * 大折叠（2026-12-09 用户改定 A 方案）：**横屏才分栏**，竖屏不再分栏（原 2026-09-16「横竖屏均分栏」
   * 作废——竖屏分栏把主楼压到屏宽/3，观感等同横屏三列）；折叠态外屏窄走原路径单列。
   */
  /**
   * 分栏左栏宽度（vp）= **屏宽 / 3**（2026-09-17 用户拍板「帖子卡片跟回复卡片等宽」推广到平板，
   * 大折叠 2026-09-16 同款先例）——推导：主楼卡宽 = L − 24（左 16/右 8 内距）；
   * 回复每列 = (R − 24 − 12)/2，R = W − L − 12（分栏缝 12），两者相等 ⇔ L = W/3（列缝 12 恰好凑平）。
   * currentWidth 未就绪时回退 420。
   */
  private splitMainWidth(): number {
    if (this.currentWidth > 0) {
      return Math.round(this.currentWidth / 3);
    }
    return DETAIL_MAIN_WIDTH;
  }

  private splitMode(): boolean {
    // 大折叠（Mate X 系列展开，2026-12-09 用户改定 A 方案）：**横屏才分栏**，竖屏走单列 FloorList。
    // 原「横竖屏均分栏」（2026-09-16）在竖屏下把主楼压到屏宽/3（splitMainWidth），三列等宽观感等同
    // 横屏形态、正文每行仅 8~9 字，故与本页平板档口径统一（平板档本就是横屏才分栏）。
    if (isLargeFoldDevice()) {
      return this.currentWidth >= Breakpoint.sm && this.isLandscape();
    }
    return this.isWideFormDevice && this.currentWidth >= Breakpoint.sm && this.isLandscape();
  }

  /**
   * 形态切换平滑化（2026-09-13 二次优化 —— 消除「闪一下」）。
   *
   * 上一版把 `contentOpacity` **瞬间归零**再淡入，那一帧「内容啪地消失」正是用户看到的闪烁；
   * 且重建本身是同步的，并不需要提前隐藏。现改为**三段全动画、无瞬间跳变**：
   *   ① 淡出 100ms（`animateTo`，渐变而非瞬变）；
   *   ② 在内容不可见时才写 `isSplit` → 结构切换与全量重建发生在透明期，用户看不见；
   *   ③ 淡入 160ms。
   * 全程都有过渡，没有「空白帧」，故不闪。未就绪（首屏 / 无数据）时直接切，不参与动画，
   * 避免与首屏 fadeIn 打架。
   */
  private applySplitSwitch(next: boolean): void {
    if (this.loadState !== LoadState.Success || !this.detail) {
      this.isSplit = next;
      return;
    }
    animateTo({
      duration: 100,
      curve: Curve.EaseIn,
      onFinish: () => {
        this.isSplit = next;
        setTimeout(() => {
          animateTo({ duration: 160, curve: Curve.EaseOut }, () => {
            this.contentOpacity = 1;
          });
        }, 16);
      }
    }, () => {
      this.contentOpacity = 0;
    });
  }

  /**
   * 官方悬浮岛 Dock 宽度（vp，形态分档）：
   * - **手机（含横屏 / 分屏 / 窄窗）**：保持原「屏宽 − 64」（下限 240）**逐像素不变** ——
   *   ⚠️ 不可对手机封顶：手机屏宽并非都是 360（393vp 等主流机型，「屏宽 − 64」= 329），
   *   任何平板档封顶值作用于手机都会实实在在收窄手机底栏（用户真机已驳回一次）。
   * - **平板 / 大屏形态**：封顶到 `DETAIL_DOCK_TABLET_WIDTH`(592 = 现有基础 296 宽一倍，
   *   2026-09-14 用户要求「底栏在现有基础宽一倍，跳转框跟着拉伸」)，防「屏宽 − 64」在
   *   1024 下拉成 960vp 通栏，同时比 296 观感更舒展。
   * 消费方（官方岛 barWidth / SortPillShell 定位公式）全部经此单点 → 排序壳左缘
   * = (currentWidth − 592) / 2 − 16，自动跟随新宽度与岛保持左对齐（-16 为真机微调项，
   * 宽度变化后如仍偏差只调该值）。
   */
  private dockPillWidth(): number {
    const w: number = this.currentWidth > 0 ? this.currentWidth - 64 : 296;
    if (!this.isWideFormDevice) {
      return w > 240 ? w : 240;
    }
    // 大折叠（docs/TiebaPura大折叠适配.md §5，2026-09-15 用户拍板）：底栏与「跳转到贴吧官方」
    // 弹窗同宽（dialogCardWidth 口径，400 封顶），横竖屏同值；平板维持 592 档；
    // SortPillShell 定位公式与 ReplyControls 宽度均经本单点，自动跟随。
    if (isLargeFoldDevice()) {
      return this.dialogCardWidth();
    }
    const capped: number = w > DETAIL_DOCK_TABLET_WIDTH ? DETAIL_DOCK_TABLET_WIDTH : w;
    return capped > 240 ? capped : 240;
  }

  /** 官方悬浮岛底距（vp）：岛底留白 30，与旧评论胶囊 margin bottom 一致 */
  private dockBottomMargin(): number {
    return 30;
  }

  /**
   * 官方悬浮岛总高（vp）：仅包裹评论条；排序切换行已移出为独立悬浮胶囊层。
   * 大折叠（2026-09-15 用户反馈横竖屏均「岛内部偏高、图标文字上下留空偏多」）收一档 66 → 62，
   * CommentBar 岛内 height/padding 联动收 4（内容区不变、整体更紧凑）；平板 / 手机维持 66。
   */
  private dockPillHeight(): number {
    return isLargeFoldDevice() ? 62 : 66;
  }

  // ===== 「帖子沉浸式阅读」交互（2026-09-18，设置 → 个性化 / AppStorage `immersiveReading`）=====

  /**
   * 底部浮层（岛内评论条 / 排序胶囊 / 排序兜底 / 兜底底栏）隐藏位移（vp，向下）。
   * 2026-09-18 三轮改「收回」口径：= (底距 + 岛高) × 0.6 ≈ −58 —— 只下沉约 0.6 倍自身堆叠高，
   * 余下部分由 `opacity(0)` 淡掉；触区仍由 `enabled(false)` 保证（与位移量无关）。
   * 四个底部挂点共用本函数 → 同节奏；位移不再含 +200 出屏余量，各形态档（手机 / 平板 / 大折叠 /
   * 阔直屏）自动按自身几何等比收敛。
   */
  private immersiveBottomSink(): number {
    return -((this.dockBottomMargin() + this.dockPillHeight()) * IMMERSIVE_FLY_SCALE);
  }

  /** 顶栏隐藏位移（vp，向上）：= 官方标题栏高 98 × 0.6 ≈ −59（同「收回」口径，其余交给 opacity 淡出） */
  private immersiveTopSink(): number {
    return -(THREAD_DETAIL_TITLE_BAR_HEIGHT * IMMERSIVE_FLY_SCALE);
  }

  /**
   * 帖子详情滚动 → 沉浸显隐判定。挂点 = 内容主滚动区（竖屏 Scroll / 横屏分栏右栏，共用 `this.scroller`）。
   * 规则（用户拍板）：
   * ① **阈值不对称** —— 向下累计 24vp 藏起、向上累计 12vp 恢复（上滑更容易唤出 UI）；
   * ② **置顶保护** —— 滚动位置 ≤ 8vp（含顶部回弹负值）恒显示，滑到底再回顶一定看得到返回钮；
   * ③ **跳变保护** —— 单次位移 > 240vp 视为命令式 scrollTo 定位 / 旋转分栏切换，丢弃本次方向判定；
   * ④ 触底（onReachEnd）/ 返回本页 / 关闭开关三处立即复位。
   * 分栏左栏（主楼）不挂：主楼通常不满一屏，且与右栏共用一个累计器会互相污染基线。
   */
  private onDetailScroll(_x: number, _y: number): void {
    // 2026-12-07（退出动画掉帧根治）：pop 开始（onPageHide）后，退场页的 fling 惯性仍在逐帧
    // 驱动窗口化/沉浸态写 @State，与首页首帧渲染抢帧（真机 FSTAT：pop 瞬间 123ms）。
    // 退场页不再参与任何滚动副作用。
    if (this.pageHiding) {
      return;
    }
    // P0-2 归因打点：只记时间戳，供 FSTAT 判定本窗口是否在滚动（首行，先于所有早退分支）
    PerfTrace.noteScroll();
    // 楼中楼点赞批量落地的"滚动中不写 floors"判定（2026-12-05，普通字段零重建）
    this.lastDetailScrollAt = Date.now();
    // 2026-12-06 楼层窗口化：卸载/回挂检查（内部 100ms 降频）
    this.floorWinCheck();
    // 停手收紧保险：最后一次滚动后 500ms 补一次窗口收紧（某些交互不触发 onScrollStop）
    this.scheduleIdleSlim();
    // 一镜到底 v2.3（2026-09-27）：关闭/打断 morph 飞行期间，飞行图跟随内容滚动——
    // 把滚动差值反向补偿到飞行容器的 translate 上（与弹簧驱动的 position 分属不同
    // 属性，互不干扰），飞行图贴住目标格子一起走，不再「原地停留后消失」。
    // 仅关闭/打断方向生效（目标是格子，会随内容移动）；打开方向目标是屏幕固定位置，不跟随。
    if (this.morphScrollScope === 'detail') {
      this.updateMorphFollow();
    }
    if (!this.immersiveReading) {
      return;
    }
    // 绝对位置取 Scroller 真值（onScroll 入参语义在工具链间有差异，不作累计位置依赖）
    let pos: number = this.immersiveLastY;
    try {
      pos = this.scroller.currentOffset().yOffset;
    } catch (e) {
      return;
    }
    if (!this.immersiveLastReady) {
      this.immersiveLastY = pos;
      this.immersiveLastReady = true;
      return;
    }
    const delta: number = pos - this.immersiveLastY;
    this.immersiveLastY = pos;
    if (delta === 0) {
      return;
    }
    // ② 置顶保护：顶部恒显示
    if (pos <= IMMERSIVE_READ_TOP_KEEP) {
      this.immersiveAccum = 0;
      if (this.immersiveHidden) {
        this.showImmersive();
      }
      return;
    }
    // ③ 跳变保护
    if (Math.abs(delta) > IMMERSIVE_READ_JUMP_LIMIT) {
      this.immersiveAccum = 0;
      return;
    }
    if (delta > 0) {
      // 向下滚（看更下方内容）→ 累计 24vp 藏起
      this.immersiveAccum = this.immersiveAccum > 0 ? this.immersiveAccum + delta : delta;
      if (!this.immersiveHidden && this.immersiveAccum >= IMMERSIVE_READ_HIDE_DIST) {
        this.hideImmersive();
        this.immersiveAccum = 0;
      }
    } else {
      // 向上滚 → 只要 12vp 就恢复
      this.immersiveAccum = this.immersiveAccum < 0 ? this.immersiveAccum + delta : delta;
      if (this.immersiveHidden && this.immersiveAccum <= -IMMERSIVE_READ_REVEAL_DIST) {
        this.showImmersive();
        this.immersiveAccum = 0;
      }
    }
  }

  /**
   * 复位沉浸态（展开顶栏 / 底栏）。触底、返回本页、关闭开关三处调用。
   * `immersiveLastReady` 一并清掉：下一次滚动只记录基线，不拿旧位置算增量（防误藏）。
   * 复位走 `showImmersive()`：命令式跳转 / 返回是「瞬间到位」的场景，与上滑唤出同一入口。
   */
  private resetImmersive(): void {
    this.immersiveAccum = 0;
    this.immersiveLastReady = false;
    if (this.immersiveHidden) {
      this.showImmersive();
    }
  }

  /** 设置开关变化（@Watch）：关掉开关立即复位，避免页面停留在隐藏态 */
  onImmersiveReadingChanged(): void {
    if (!this.immersiveReading) {
      this.resetImmersive();
    }
  }

  /**
   * 藏起（DT-N 错帧编排，2026-09-19 回退 P-B′ 后恢复）：内容**立即**起步（180ms EaseIn 收回），
   * 玻璃**晚撤** `IMMERSIVE_GLASS_LAG_MS`(180ms) —— 撤玻璃那一刻槽内已 `opacity(0)` + 位移到位 =
   * 空槽，系统那一记「无过渡硬切」被藏到不可见之后（P-B′ 之前的同帧撤玻璃 = 玻璃抢跑，硬切格外显眼）。
   */
  private hideImmersive(): void {
    this.clearImmersiveGlassTimer();
    this.immersiveShowPending = false;
    this.immersiveHidden = true;
    this.immersiveGlassTimer = setTimeout(() => {
      this.immersiveGlassTimer = -1;
      this.immersiveGlassHidden = true;
    }, IMMERSIVE_GLASS_LAG_MS);
  }

  /**
   * 唤出（隐藏过程的反向）：**先给玻璃**，下一帧（`IMMERSIVE_GLASS_LEAD_MS` = 16）再放内容滑回
   * （260ms + springMotion 轻回弹）。顺序不可反：内容先滑回时玻璃会在归位途中凭空出现，那一帧的
   * 「内容悬空」更扎眼。幂等：已是可见态直接返回；`immersiveShowPending` 防置顶保护分支每帧调用
   * 把内容无限顺延（症状：回顶后要等弹跳结束才滑回来）。
   */
  private showImmersive(): void {
    if (!this.immersiveHidden) {
      return;
    }
    this.immersiveGlassHidden = false;
    if (this.immersiveShowPending) {
      return;
    }
    this.immersiveShowPending = true;
    this.clearImmersiveGlassTimer();
    this.immersiveGlassTimer = setTimeout(() => {
      this.immersiveGlassTimer = -1;
      this.immersiveShowPending = false;
      this.immersiveHidden = false;
    }, IMMERSIVE_GLASS_LEAD_MS);
  }

  /** 清理玻璃侧延时器（hideImmersive / showImmersive 重排前 + aboutToDisappear 退页时调用） */
  private clearImmersiveGlassTimer(): void {
    if (this.immersiveGlassTimer !== -1) {
      clearTimeout(this.immersiveGlassTimer);
      this.immersiveGlassTimer = -1;
    }
  }

  /** 退页清理：藏起 180ms / 唤出 16ms 窗口内退出本页时，延时回调不再落到已销毁的组件上 */
  aboutToDisappear(): void {
    DiagBeacon.scene('leave', 'page=ThreadDetail');
    // 停手收紧保险定时器清理
    if (this.idleSlimTimer !== -1) {
      clearTimeout(this.idleSlimTimer);
      this.idleSlimTimer = -1;
    }
    // 退场瘦身泵清理
    if (this.exitSlimTimer !== -1) {
      clearTimeout(this.exitSlimTimer);
      this.exitSlimTimer = -1;
    }
    // §AUDIT（2026-09-29 定时器审计）：存活守卫——无句柄的延时链回调（自动开楼中楼/滚动重试/
    // 淡入接力/点赞补齐等）以本标志短路，销毁后不再写 @State / 调路由 / 发请求
    this.pageAlive = false;
    // 2026-12-06（吧主页返回掉帧治理）：退页即丢弃「排队未开始」的后台图片预取——
    // 上百楼帖的楼层图预取队列退出即废弃，避免返回后继续占用下载并发并与吧主页滑动争帧；
    // in-flight 下载不受影响（已发出的流量取消即浪费）。
    cancelPendingImagePrefetch();
    this.clearImmersiveGlassTimer();
    // 尾部提示延时器同理：预取在途时退页，1.2s 后的浮出回调不能落到已销毁的组件上
    this.clearLoadingHintTimer();
    // §Z4a 延后补齐调度器同理：延后/重试窗口内退页，回调不能再落到已销毁的组件上
    this.clearEnrichTimer();
    // 分区上屏延时器：句柄已存但此前未入清理（退页后 50ms 回调写 floorsReady）
    if (this.floorsRevealTimer !== -1) {
      clearTimeout(this.floorsRevealTimer);
      this.floorsRevealTimer = -1;
    }
    // 迟滞骨架定时器（2026-12-05）：退页后回调不能再落骨架
    this.clearSkeletonDelay();
    // 楼层分帧挂载泵（2026-12-05）：退页后不能再写 mountedFloorCount
    this.cancelFloorMountPump();
    // 楼中楼点赞批量落地（2026-12-05）：退页后不能再写 floors
    this.cancelSubPostLikesFlush();
    // 2026-12-06 楼层窗口化：退页取消卸载泵（旧目标作废）
    this.cancelFloorWinPump();
    // 2026-12-13（甲方案二轮）：退页取消窗口补齐泵
    this.cancelWinPump();
    // 递增代次作废在途淡入接力链（fadeGeneration 守卫的 stale() 短路）
    this.fadeGeneration++;
    // morph 覆盖层收尾守卫同理（250ms 收尾回调写 morphOverlayShow）
    this.morphEpoch++;
    // 图墙入场链（16ms 起膨胀 / 40ms 起内容淡入 / 190ms 退场卸载）退页时统一作废
    this.galleryEpoch++;
    this.clearGalleryEnterTimers();
  }

  /** 主页面存活守卫：aboutToDisappear 置 false，所有无句柄延时链回调据此短路 */
  private pageAlive: boolean = true;
  /**
   * 楼层 List 的预创建项数（2026-12-07 加载更多掉帧根治）。
   * - 浏览期 8 项：加载第 N 页后 List 要一次创建「可见 + 预创建」约 12 张楼层卡，
   *   之前 12 项时实测 212~230ms（[TD] proto 落地后那一帧）；
   * - 退场（pop 开始）时降到 0，finalize 只需销毁可见项。
   */
  @State floorCachedCount: number = 8;
  /**
   * 退场中守卫（2026-12-07 退出动画掉帧根治）：onPageHide 一触发（pop 开始）即置 true，
   * 滚动副作用（窗口化/沉浸/预取）全部停止。真机 FSTAT：退场页 fling 惯性逐帧改
   * floorWinStart/End → 退场页重渲染与首页首帧抢预算（pop 瞬间 123ms）。
   */
  private pageHiding: boolean = false;

  /**
   * 显隐动画参数（藏 / 唤不对称）：取值以**目标态**为准 —— `immersiveHidden` 在本帧渲染前
   * 已由 hideImmersive / showImmersive 写入，故藏起拿到 180ms EaseIn、唤出拿到 springMotion 轻回弹。
   * 注：springMotion 自带时长（由 response 决定），duration 仅对非弹簧曲线生效（保留为可读的标称值）。
   */
  private immersiveAnim(): AnimateParam {
    if (this.immersiveHidden) {
      return { duration: IMMERSIVE_HIDE_MS, curve: Curve.EaseIn };
    }
    return {
      duration: IMMERSIVE_SHOW_MS,
      curve: curves.springMotion(IMMERSIVE_SHOW_SPRING_RESPONSE, IMMERSIVE_SHOW_SPRING_DAMPING)
    };
  }

  /**
   * 排序壳宽（vp，A 方案）：壳只占「两枚胶囊这一列」，不再开全宽。
   * 依据：TabBar 页签节点的命中区恒等于自身矩形，壳全宽时该节点横跨整行，空区照样吞走竖向滑动手势
   * （该节点是系统内部节点，`hitTestBehavior` 挂不到它身上，B 方案已实测无效）；与 ThreadList 的
   * `THREAD_LIST_FAB_SHELL_WIDTH`(84) 同一套做法，区别只在那边是两枚定宽 56 圆钮（28+56），
   * 这边两枚胶囊宽度随字号自适应，故按字号实时推算。
   * 推导（胶囊几何一字未动，只累加它们实际占宽）：
   *   64 = 两枚胶囊左右 padding 4×14 + 钮间 space 8；
   *   6 × fs(12, fontScale) = 文字宽（正序/倒序 2 字 + 只看楼主/只看全部 4 字，汉字宽 ≈ 字号）；
   *   +12 为字重切换（Medium/Regular）与字体度量的余量 —— 宁宽不挤：壳偏宽只多几 vp 死区，
   *   偏窄会让 Tabs 压缩/裁掉胶囊文字。
   * 结果：标准字号 148、极大字号(1.35) 172，仍远小于全宽，该行两侧余下大片可滑动区。
   */
  private sortPillShellWidth(): number {
    return 64 + 6 * fs(12, this.fontScale) + 12;
  }

  /** API26+ 悬浮玻璃路径：真实 Tabs 单内容承载页叠层，底部 Dock 放入 .tabBar() 槽位
   *  （引擎认可 tabBar 槽位属于 TabBar 生效范围，悬浮条本体挂官方材质） */
  @Builder
  ImmersiveDockShell() {
    Tabs({ barPosition: BarPosition.End }) {
      TabContent() {
        this.ContentLayer()
      }
      .tabBar(this.FloatingDock())
    }
    .width('100%')
    .height('100%')
    .vertical(false)
    .scrollable(false)
    .barOverlap(true)
    .barHeight(this.dockPillHeight())
    .barBackgroundColor(Color.Transparent)
    // 去掉底栏默认模糊背板：barBackgroundBlurStyle 默认值是 BlurStyle.COMPONENT_REGULAR，
    // 不关它会在悬浮岛后方渲染一条全宽磨砂带，上边缘看起来像一条细光感线（坑 26 同源）。
    // 悬浮岛的玻璃由 barFloatingStyle.systemMaterial 承担，与该属性无关，关掉不影响官方材质。
    .barBackgroundBlurStyle(BlurStyle.NONE)
    // 沉浸阅读（DT-M 杠杆① / DT-N 玻璃侧状态位）：隐藏态把胶囊宽度收 0 ⇒ 零面积 ⇒ 系统玻璃无从渲染；
    // barWidth 与 barBottomMargin 同层同源，响应式生效已由既有 dockNudge 机制验证。
    // ⚠️ 已知遗留（根因未解）：系统侧胶囊有最小宽地板（A1 实测宽 56），隐藏态会残留一枚小胶囊（文档 §4.9「遗留」）。
    .barFloatingStyle({
      barWidth: {
        smallBarWidth: this.immersiveGlassHidden ? 0 : this.dockPillWidth(),
        mediumBarWidth: this.immersiveGlassHidden ? 0 : this.dockPillWidth(),
        largeBarWidth: this.immersiveGlassHidden ? 0 : this.dockPillWidth()
      },
      // 首帧重排触发（2026-09-13）：见 dockNudge 声明处的说明，0.5vp 微变触发系统重排悬浮条。
      barBottomMargin: this.dockBottomMargin() + this.dockNudge * 0.5,
      // 沉浸阅读隐藏态（DT-P / 实验 L1，2026-09-19）：换官方「空材质」⇒ 悬浮条的材质层不再渲染。
      // 与 P-B 的「撤材质（不传 / 传 undefined）」是两条路 —— 后者是「不设置」，系统回落自己的
      // 默认材质（真机实测 = 一层白背板）；本档是显式「关材质」，官方语义即「无材质效果」。
      // 隐藏态 barWidth 收 0 仍被系统最小宽地板钳住（约 56px）留一枚空壳，但空壳此刻无材质可画。
      // 判读：胶囊彻底消失 = L1 成立；若反而出现更大白板 = 白底是悬浮条自身默认背景 → 转 L2。
      systemMaterial: this.immersiveGlassHidden ? ImmMaterial.empty() : ImmMaterial.floatingBar()
    })
    .backgroundColor(Color.Transparent)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .clip(false)
  }

  /**
   * 官方悬浮岛（tabBar 槽位）= 评论条内容层。**玻璃由系统侧渲染**（`barFloatingStyle.systemMaterial`），
   * 槽宽也由系统按 `barWidth`（= `dockPillWidth()`）约束 —— 平板等宽屏下岛内元素照样收在岛宽内。
   * 2026-09-19：P-B′「自绘玻璃岛」按用户要求回退（平板出问题），恢复系统侧玻璃 + DT-N 错帧编排。
   * 回退主因记录：P-B′ 期间槽内容变成「全宽铺开、靠 CommentBar 自身居中」，宽屏下与岛宽脱钩 →
   * 平板岛内元素铺到屏宽两侧；且玻璃改由应用层绘制后，沉浸隐藏的错帧编排一并失效。
   */
  @Builder
  FloatingDock() {
    Column() {
      this.CommentBar(true)
    }
    .width('100%')
    .height('100%')
    // 首帧垂直居中兜底（2026-09-13）：官方悬浮条槽位的首帧高度可能被系统临时算大（含安全区等），
    // 而 Column 默认主轴 Start（顶对齐）→ 槽内内容整体顶在槽顶、偏上，且点赞/收藏/发送（42 高）
    // 与跳转胶囊（46 高）偏移量随高度略异 → 真机表现「首帧各元素不齐，旋转一下重排后才正常」。
    // 改为 justifyContent(Center)：**无论槽首帧多高，内容 Row(66) 始终居中于槽**，首帧即正确；
    // 槽高正常（=66）时与顶对齐等价，手机零变化。
    .justifyContent(FlexAlign.Center)
    .padding({ left: 8, right: 8 })
    // 沉浸阅读（DT-N）：内容侧下沉 + 淡出 + 禁用命中（玻璃侧错帧由 hideImmersive / showImmersive 编排）
    .translate({ y: this.immersiveHidden ? this.immersiveBottomSink() : 0 })
    .opacity(this.immersiveHidden ? 0 : 1)
    // opacity 0 的组件仍参与命中测试，必须显式禁用，避免「看不见但能点到点赞/收藏/发送」
    .enabled(!this.immersiveHidden)
    .animation(this.immersiveAnim())
  }

  /** 排序切换胶囊独立悬浮层（官方壳路径）：正序/只看全部两枚钮不进入悬浮岛，
   *  各自完整玻璃胶囊悬浮于评论岛上方，几何复刻旧 Dock：钮底距岛顶 8vp。
   *  外层 Column 底部 margin = 岛底余量(30) + 岛高(66)，使钮底恰好悬于岛顶上方 8vp。 */
  @Builder
  SortRowOverlay() {
    Column() {
      this.ReplyControls()
    }
    .width('100%')
    .margin({ bottom: this.dockBottomMargin() + this.dockPillHeight() })
    // 沉浸阅读（2026-09-18）：兜底路径排序行走同一套下沉显隐
    .translate({ y: this.immersiveHidden ? this.immersiveBottomSink() : 0 })
    .opacity(this.immersiveHidden ? 0 : 1)
    .enabled(!this.immersiveHidden)
    .animation(this.immersiveAnim())
  }

  /**
   * 排序胶囊官方槽位壳（官方壳路径专用）：搭一个「只有 tabBar 的真实 Tabs」把排序行送进官方槽位。
   * 依据：官方 A 档「按钮与选择类」只有 Slider / Toggle / Select，Button / Chip / SegmentButton 全属 B 档，
   * 仅在 Navigation 标题栏与 Tabs(barPosition: End) 底部 TabBar 内生效（官方文档 §4.1/§4.2）；
   * 而这两枚胶囊悬浮在页面中部，原写法必判 Material inactive: out of scope。
   * 关键三点：
   * ① TabContent 留空（内容区高度 = 壳高 46 - barHeight 46 = 0），壳里实际只有 tabBar 一行；
   * ② 不传 .barFloatingStyle(...) —— 官方悬浮背板整体不生成，不会凭空多出一条玻璃底
   *    （Index.ets 收藏编辑态已验证「不传 floating style 即彻底移除官方背板」）；
   * ③ **壳宽收窄成「两枚胶囊这一列」**（A 方案，宽度见 sortPillShellWidth）：页签节点的命中区
   *    恒等于壳矩形，壳开全宽时该节点横跨整行、空区照样吞掉竖向滑动（该节点是系统内部节点，
   *    hitTestBehavior 挂不到它身上，B 方案已在 ThreadList 实测无效）；收窄后死区与两枚胶囊重合，
   *    该行两侧恢复可滑动。
   * 几何：壳高 = barHeight = 46；底距 = 岛底余量(30) + 岛高(66) —— 与改造前 SortRowOverlay 的
   * margin-bottom 逐项相同；壳宽收窄后由外层全宽 Row 用 padding-left 32 钉回改造前的左缘，
   * 故两枚胶囊的位置/大小/间距一行未改，只是玻璃来源换成官方材质、壳不再横跨整行。
   */
  @Builder
  SortPillShell() {
    // 水平定位（2026-09-13）：公式定位 + 横屏实测左移修正 ——
    // 基准 = (currentWidth − 底栏宽) / 2（底栏由系统居中，壳左缘对齐底栏左缘）；
    // 手机档 (393 − 329) / 2 = 32 逐像素不变。
    // 横屏分栏（splitMode）下真机实测排序壳偏右（官方岛视觉左缘与公式值存在系统级偏差）；
    // 修正量经真机二轮校准：28（偏左）→ 38（更偏左）→ 定 16（28 偏左说明左移过量，回撤 12）。
    // 真机微调项：偏差变化时只调这一个值；竖屏 / 手机不修正。
    // Row 与壳都挂 hitTestBehavior(None)：自身不参与触摸测试，子节点（两枚胶囊）与兄弟节点照常
    // （与 ThreadList FabSlotShell 的同名处理一致）。
    Row() {
      Tabs({ barPosition: BarPosition.End }) {
        TabContent()
          .tabBar(this.SortRowInSlot())
      }
      .width(this.sortPillShellWidth())
      .height(THREAD_DETAIL_SORT_ROW_HEIGHT)
      .vertical(false)
      .scrollable(false)
      // 不挂 barOverlap：官方说明 barOverlap(true) 会把底栏默认模糊触发为 BlurStyle.COMPONENT_THICK，
      // 残留的模糊背板/阴影会投在胶囊下方（真机可见一条全宽渐变带 + 细线）；本壳 TabContent 为空、
      // 内容区高度恒 0，barOverlap 无任何布局作用，纯负资产。底栏岛壳 ImmersiveDockShell 内容要延伸
      // 到悬浮岛之下才需要 barOverlap，且有 barFloatingStyle 重构整条 bar，故不受影响。
      .barHeight(THREAD_DETAIL_SORT_ROW_HEIGHT)
      .barBackgroundColor(Color.Transparent)
      // 去掉底栏默认模糊背板：barBackgroundBlurStyle 默认值是 BlurStyle.COMPONENT_REGULAR，
      // 不显式关掉时即使 barBackgroundColor 透明，槽内仍会渲染一条磨砂板遮挡内容。
      .barBackgroundBlurStyle(BlurStyle.NONE)
      .backgroundColor(Color.Transparent)
      .clip(false)
      .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .height(THREAD_DETAIL_SORT_ROW_HEIGHT)
    .justifyContent(FlexAlign.Start)
    // 水平定位（2026-09-13）：基准 = (currentWidth − 底栏宽) / 2（底栏居中、壳左缘对齐底栏左缘）；
    // 横屏分栏真机微调：底栏加宽到 592 后实测胶囊仍偏右 → 左移量 16 → 28 → 40（2026-09-14 两轮校准，偏差变化时只调这一个值）；
    // 竖屏 / 手机维持公式（手机 (393 − 329) / 2 = 32 逐像素不变）。
    .padding({
      // 大折叠（2026-09-15 真机反馈）：不套用 −40 平板分栏修正——那是平板 592 底栏的系统偏差校准值，
      // 大折叠底栏 400（dialogCardWidth 口径），纯公式定位已对齐底栏左缘，再减 40 会把排序壳推出底栏外。
      // 阔直屏（2026-09-17 用户云调试反馈横屏排序钮偏左 + 离底栏远）同理排除：纯公式即与底栏左缘对齐
      left: Math.max(0, (this.currentWidth - this.dockPillWidth()) / 2
        - (this.splitMode() && !isLargeFoldDevice() && !isPuraXMaxDevice() && !isWideBarDevice() ? 40 : 0))
    })
    .hitTestBehavior(HitTestMode.None)
    // 底距沿用原壳上的 margin（岛底余量 30 + 岛高 66），margin 已移交外层 Row，壳自身不再设；
    // 横屏分栏追加 14vp 呼吸（真机反馈横屏下排序行与底栏贴住）——大折叠不套用（2026-09-15
    // 真机反馈大折叠横屏排序胶囊离底栏太远，其底栏 400 较矮，与竖屏同距即可）；阔直屏同理不套用
    // （2026-09-17 用户反馈横屏排序钮离底栏远，回落与竖屏同距）
    .margin({ bottom: this.dockBottomMargin() + this.dockPillHeight()
      + (this.splitMode() && !isLargeFoldDevice() && !isPuraXMaxDevice() && !isWideBarDevice() ? 14 : 0) })
    // 沉浸阅读（2026-09-18 三轮；2026-09-19 回退 P-B′ 后不变）：约 0.6 倍高下沉 + 淡出。
    // 本行是应用节点（排序壳兜底叠加层），与底栏岛内容层同帧起步；玻璃侧错帧不改本行。
    .translate({ y: this.immersiveHidden ? this.immersiveBottomSink() : 0 })
    .opacity(this.immersiveHidden ? 0 : 1)
    .enabled(!this.immersiveHidden)
    .animation(this.immersiveAnim())
  }

  /** 排序行（官方槽位版）：外层 Column 撑满壳宽，内层 Row 塞满 Column，几何与 SortRowOverlay 内
   *  ReplyControls 逐项一致（space 8、padding top4/bottom8、两钮靠左排列）。
   *  行宽跟随壳宽（'100%'）而非写死「屏宽 - 64vp」：A 方案把壳宽收窄成两枚胶囊这一列后，
   *  若行仍按屏宽算宽度会溢出壳，且 100% 的参照物已从「屏宽」变成「壳宽」，必须同步改。
   *  左缘 32 由 SortPillShell 外层 Row 的 padding-left 承担，本行不再负责定位。 */
  @Builder
  SortRowInSlot() {
    Column() {
      Row({ space: 8 }) {
        this.SortPillInSlot(this.sortType === 0 ? '正序' : '倒序', this.sortType === 0, (): void => {
          this.toggleSortType();
        })
        this.SortPillInSlot(this.seeLz ? '只看楼主' : '只看全部', this.seeLz, (): void => {
          this.toggleSeeLz();
        })
      }
      .width('100%')
      .padding({ top: 4, bottom: 8 })
      .justifyContent(FlexAlign.Start)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  /**
   * 排序胶囊（官方槽位版）：几何与旧 SortPill 逐项一致（高 34 / 左右 padding 14 / 字号 12 /
   * Radius.full / 选中与未选中两态），只把玻璃换成官方沉浸材质，并按官方口径删掉
   * backgroundColor / border / backgroundBlurStyle / shadow 四项（材质自带底、描边与阴影，不要与材质叠用）：
   * - Button 必须显式 backgroundColor(Color.Transparent)：Button 自带品牌蓝默认填充，不清底会透出蓝底；
   * - seg(false) 为 THIN 中性档、seg(true) 为 REGULAR 档，与顶栏 DetailTitleBar 同款（上下两端观感统一）。
   */
  @Builder
  SortPillInSlot(label: string, active: boolean, onTap: () => void) {
    Button(label)
      .fontSize(fs(12, this.fontScale))
      .fontColor(active ? Theme.segActiveText(this.isDark) : $r('sys.color.font_secondary'))
      .fontWeight(active ? FontWeight.Medium : FontWeight.Regular)
      .backgroundColor(Color.Transparent)
      // 无阴影档：两枚胶囊浮在白卡上方，材质自带阴影落在卡面合并成一层淡阴影（真机反馈要求去除）；
      // 顶栏 DetailTitleBar 胶囊仍用 seg（带阴影）。
      .systemMaterial(ImmMaterial.segFlat(active))
      .borderRadius(Radius.full)
      .height(34)
      .padding({ left: 14, right: 14 })
      .onClick(onTap)
  }

  /**
   * 顶部满宽渐显带（丢帧治理 P2 2026-09-26：原 DST_IN 遮罩要求内容层整体 blendMode(OFFSCREEN)，
   * 滚动时每帧全屏离屏合成 + 回读，大屏旗舰 120Hz 下 GPU 填充率瓶颈；改为「页面底色 → 透明」
   * 渐变条直接盖在内容上，视觉近似（内容被底色渐隐 ≈ alpha 渐显）且零离屏。
   * 高度固定 = 吧名胶囊下沿（TOP_FADE_BAND_HEIGHT = 44 状态栏让位 + 44 胶囊高），
   * 带外内容不受影响、不参与命中测试。因为只挂在楼层内容层上，悬浮顶栏（返回/分享/吧名胶囊）保持全实。
   * 回退 = 恢复 linearGradient colors 两档 alpha 形态 + .blendMode(DST_IN, OFFSCREEN)，
   * 以及两处内容容器的 .blendMode(SRC_OVER, OFFSCREEN)。
   */
  @Builder
  TopFadeBand() {
    Stack()
      .width('100%')
      .height(TOP_FADE_BAND_HEIGHT)
      .linearGradient({
        direction: GradientDirection.Bottom,
        colors: [
          [Theme.bg(this.isDark), 0.0],
          [this.isDark ? '#00101114' : '#00F2F4F7', 1.0]
        ]
      })
      .hitTestBehavior(HitTestMode.None)
  }

  /**
   * 官方槽位标题栏：整行搬进 Navigation 的 title 槽位。
   * 几何与旧悬浮顶栏逐项一致（外层 high 98 / padding top 44 + bottom 10 + 左右 Spacing.lg、Row high 44、
   * 吧名胶囊 58% 宽 + 左右 padding 16 + 居中），只把玻璃从 segGlass + backgroundBlurStyle 自绘换成官方沉浸材质：
   * - 返回钮 / 分享钮 / 吧名胶囊 → ImmMaterial.seg(false)（THIN 中性档，与首页、进吧顶栏同一套材质语言）；
   * - 三处都是 Button，必须显式 backgroundColor(Color.Transparent)：Button 自带品牌蓝默认填充，不清底会透出蓝底；
   * - 不挂 border / backgroundBlurStyle / shadow：官方明确不建议与 systemMaterial 同用（会互相覆盖）；
   * - 旧外壳 Stack 的「透明 border / shadow 清底」与 zIndex(10) 一并去掉（槽内不再需要叠层序）。
   * 图标/文字色沿用系统可反色资源（icon_primary / font_primary），满足官方自动反色前提。
   */
  @Builder
  DetailTitleBar() {
    Stack() {
      Row() {
        Button() {
          SymbolGlyph($r('sys.symbol.chevron_left')).fontColor([$r('sys.color.icon_primary')]).fontSize(fs(24, this.fontScale))
        }
        .width(44)
        .height(44)
        .backgroundColor(Color.Transparent)
        .systemMaterial(ImmMaterial.seg(false))
        .borderRadius(Radius.full)
        .onClick(() => { this.goBack(); })
        Blank()
        // 分享按钮（右上角）：与返回钮同档玻璃，点按分享当前帖子
        //（与首页 ThreadCard 分享同机制：Share Kit 系统分享面板，失败兜底剪贴板）
        Button() {
          SymbolGlyph($r('sys.symbol.share')).fontColor([$r('sys.color.icon_primary')]).fontSize(fs(24, this.fontScale))
        }
        .width(44)
        .height(44)
        .backgroundColor(Color.Transparent)
        .systemMaterial(ImmMaterial.seg(false))
        .borderRadius(Radius.full)
        .accessibilityText('分享帖子')
        .onClick(() => { this.shareThread(this.buildSharePayload()); })
      }
      .width('100%')
      .height(44)
      .align(Alignment.Start)
      Button() {
        Text(this.detail ? `${this.detail.forumName || this.forumName || '贴吧'}吧` : `${this.forumName || '贴吧'}吧`)
          .fontSize(fs(16, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: '85%' })
      }
      .backgroundColor(Color.Transparent)
      .systemMaterial(ImmMaterial.seg(false))
      .borderRadius(Radius.full)
      .height(44)
      .width('58%')
      .padding({ left: 16, right: 16 })
      .align(Alignment.Center)
      .accessibilityText('进入贴吧主页')
      .onClick(() => { this.openForumHome(); })
    }
    .width('100%')
    .height(98)
    .padding({ left: Spacing.lg, right: Spacing.lg, top: 44, bottom: 10 })
    .backgroundColor(Color.Transparent)
    // 沉浸阅读（2026-09-18 三轮）：整行上移约 0.6 倍高（−59）+ 淡出，藏起 180ms EaseIn / 唤出 260ms 轻回弹。
    // 槽位高度固定 98 不参与内容布局（Scroll 首项自带 98 占位），故位移不影响正文排布。
    .translate({ y: this.immersiveHidden ? this.immersiveTopSink() : 0 })
    // 一镜到底（2026-09-27 v2）：顶栏绘制在页面内容层之上，飞行层盖不住它——
    // 透明度与飞行层黑幕浓度反向联动（黑幕起 → 顶栏同步隐，黑幕落 → 顶栏同步现），
    // 消除「morph 期间顶栏浮在黑幕上、模态挂载瞬间顶栏被盖掉」的闪变。
    // 全部图片墙（2026-12-05）：官方标题栏绘制在页面内容层之上，页内浮层盖不住它 →
    // 图墙打开期间顶栏整体隐去，否则图墙顶部会浮着详情页那条顶栏（文档 §4.4 第 9 条）
    // 只在「看图层/飞行层真的在场」时才用黑幕浓度反向联动；否则恒 1 —— 防止历史残留的
    // morphBgOpacity 把顶栏（吧名胶囊/返回/分享）压成透明。
    // 图墙不再参与这里的显隐：图墙打开时由 hideTitleBar 整条不渲染，恢复时机也已提前到退场起点。
    .opacity(this.immersiveHidden ? 0
      : (this.previewShow || this.morphOverlayShow ? 1 - this.morphBgOpacity : 1))
    // opacity 0 的组件仍参与命中测试，必须显式禁用，避免"看不见但能点到返回/分享"
    .enabled(!this.immersiveHidden
      && (!(this.previewShow || this.morphOverlayShow) || this.morphBgOpacity < 0.5))
    .animation(this.immersiveAnim())
  }

  /**
   * 兜底路径顶栏（改造前原样）：页面主体悬浮层（内容可穿过）+ segGlass 极淡底 + backgroundBlurStyle 真模糊磨砂。
   * 仅在官方 title 槽位不可用时挂载（见 ContentLayer 的条件挂载）。
   */
  @Builder
  LegacyTopBar() {
    Stack() {
      Row() {
        Button() {
          SymbolGlyph($r('sys.symbol.chevron_left')).fontColor([$r('sys.color.icon_primary')]).fontSize(fs(24, this.fontScale))
        }
        .width(44)
        .height(44)
        .backgroundColor(Theme.segGlass(this.isDark, false))
        .border({ width: 0.5, color: Theme.manualGlassBorder() })
        .backgroundBlurStyle(BlurStyle.Thin, { scale: 0.85 })
        .shadow(Theme.segGlassShadow(this.isDark, false))
        .borderRadius(Radius.full)
        .onClick(() => { this.goBack(); })
        Blank()
        // 分享按钮（右上角）：UI 与返回按钮一致（44 圆钮 + segGlass 极淡底 + backgroundBlurStyle 真模糊磨砂），
        // 点按分享当前帖子（与首页 ThreadCard 分享同机制：Share Kit 系统分享面板，失败兜底剪贴板）
        Button() {
          SymbolGlyph($r('sys.symbol.share')).fontColor([$r('sys.color.icon_primary')]).fontSize(fs(24, this.fontScale))
        }
        .width(44)
        .height(44)
        .backgroundColor(Theme.segGlass(this.isDark, false))
        .border({ width: 0.5, color: Theme.manualGlassBorder() })
        .backgroundBlurStyle(BlurStyle.Thin, { scale: 0.85 })
        .shadow(Theme.segGlassShadow(this.isDark, false))
        .borderRadius(Radius.full)
        .accessibilityText('分享帖子')
        .onClick(() => { this.shareThread(this.buildSharePayload()); })
      }
      .width('100%')
      .height(44)
      .align(Alignment.Start)
      Button() {
        Text(this.detail ? `${this.detail.forumName || this.forumName || '贴吧'}吧` : `${this.forumName || '贴吧'}吧`)
          .fontSize(fs(16, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: '85%' })
      }
      .backgroundColor(Theme.segGlass(this.isDark, false))
      .border({ width: 0.5, color: Theme.manualGlassBorder() })
      .backgroundBlurStyle(BlurStyle.Thin, { scale: 0.85 })
      .shadow(Theme.segGlassShadow(this.isDark, false))
      .borderRadius(Radius.full)
      .height(44)
      .width('58%')
      .padding({ left: 16, right: 16 })
      .align(Alignment.Center)
      .accessibilityText('进入贴吧主页')
      .onClick(() => { this.openForumHome(); })
    }
    .width('100%')
    .height(98)
    .padding({ left: Spacing.lg, right: Spacing.lg, top: 44, bottom: 10 })
    .backgroundColor(Color.Transparent)
    .border({ width: 0, color: Color.Transparent })
    .shadow({ radius: 0, color: Color.Transparent, offsetY: 0 })
    .zIndex(10)
    // 沉浸阅读（2026-09-18 三轮）：与官方槽位路径 DetailTitleBar 同款（0.6 倍上移 + 淡出 + 禁用命中）
    // （图墙已改由 hideTitleBar 整条隐藏，不再走这里的透明度）
    .translate({ y: this.immersiveHidden ? this.immersiveTopSink() : 0 })
    .opacity(this.immersiveHidden ? 0 : 1)
    .enabled(!this.immersiveHidden)
    .animation(this.immersiveAnim())
  }

  /** 内容层（主楼/楼层 Scroll 全量渲染 + 骨架屏/错误态 + 悬浮顶栏），借壳与兜底分支共用 */
  @Builder
  ContentLayer() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 内容层：detail 就绪即挂载，透明度由 fadeInContent 控制淡入（0→1）
        if (this.detail) {
          // 楼层容器修复（2026-09）：原 List(虚拟滚动) 的可视窗口与沉浸绘制区错位，
          // 楼层一旦滚过"正序栏/底栏"那条横线就被当作视口外整层剔除（消失）。
          // 该剔除与懒加载无关：底栏移除、全量 ForEach(仍在 List 内)均复现。
          // 改用 Scroll + Column 全量渲染后不再消失，故固定此方案。
          if (this.isSplit) {
            // ===== 横屏分栏（§4.9 DT-I）：左栏固定宽 =「帖子本身宽度」，右栏回复三列瀑布流 =====
            // 沉浸四项（overlay / blendMode / backgroundColor / opacity）必须**整体**挂在这一层：
            // 只挂右栏会让顶部渐隐只盖右栏、blendMode 作用域错位（DT-E 红线）。
            Column() {
              Column().width('100%').height(98)
              Row({ space: Spacing.md }) {
                // 左栏：主楼（独立滚动；不挂 onReachEnd / id —— 主楼不参与分页与楼层定位）
                // 首项放「幽灵表头占位」（2026-09-13）：右栏第一排卡片上方有「回复 N 条」表头 +
                // 12 间距，左栏主楼卡若直接顶格会比右栏卡片高出一截（真机反馈错位）。
                // 占位与 ReplySectionHeader 同几何（随字号缩放同步），Column space 12 与右栏同构
                // → 主楼卡顶 ≡ 右栏第一排卡片顶。
                Scroll(this.scrollerLeft) {
                  Column({ space: Spacing.md }) {
                    this.ReplyHeaderGhost()
                    this.PostHeader()
                    // 侧卡（2026-12-05）：主楼内容少时补相册卡 + 数据卡，只在分栏档渲染
                    this.SideExtras()
                  }
                  .width('100%')
                  // 主楼短于视口时顶对齐（Scroll 对小内容默认垂直居中）
                  .constraintSize({ minHeight: '100%' })
                }
                .width(this.splitMainWidth())
                .scrollBar(BarState.Off)
                .clip(false)
                .edgeEffect(EdgeEffect.Spring)
                .padding({ left: Spacing.lg, right: 8, bottom: 160 })

                // 右栏：回复区（保留 id / onReachEnd / 底部让位 → 楼层定位与分页公式零改动）
                // 弃用 WaterFlow + sections（错位修复二，同竖屏分支）：回归 Scroll + 列内独立堆叠
                Scroll(this.scroller) {
                  Column({ space: Spacing.md }) {
                    if (this.floorsReady) {
                      Column({ space: Spacing.md }) {
                        this.ReplySectionHeader()
                        this.FloorColumnsBlock()
                        this.FooterSentinel()
                      }
                      .width('100%')
                      .opacity(this.floorsOpacity)
                      .renderGroup(this.floorsRevealing)
                    }
                  }
                  .width('100%')
                  // 回复少时顶对齐（Scroll 对小内容默认垂直居中）
                  .constraintSize({ minHeight: '100%' })
                  // 无感翻页：内容高采集（滚动预取剩余距离 = 内容高 - 视口高 - 偏移）
                  .onAreaChange((_oldValue: Area, newValue: Area) => {
                    this.detailContentH = newValue.height as number;
                  })
                }
                .layoutWeight(1)
                .width('100%')
                .padding({ left: 8, right: Spacing.lg, bottom: 160 })
                .id('thread_scroll_content')
                .scrollBar(BarState.Off)
                .clip(false)
                .edgeEffect(EdgeEffect.Spring)
                // 无感翻页：视口高采集
                .onAreaChange((_oldValue: Area, newValue: Area) => {
                  this.detailViewportH = newValue.height as number;
                })
                .onReachEnd(() => {
                  // [LMD] 诊断（临时）：分栏右栏触底（1s 节流）
                  if (Date.now() - this.lmdReachAt > 1000) {
                    this.lmdReachAt = Date.now();
                    hilog.info(0x0000, 'LMD', 'reachEnd split=1 p=%{public}d floors=%{public}d mounted=%{public}d more=%{public}d',
                      this.currentPage, this.floors.length, this.mountedFloorCount, this.hasMoreFloors ? 1 : 0);
                  }
                  // 沉浸阅读：触底即复位（用户到这里多半要用评论栏）
                  this.resetImmersive();
                  // 无感翻页：已到边界，后台预取若仍在途则立即浮出提示（不再静默）
                  this.revealLoadHintOnReachEnd();
                  if (!this.loadingMore && this.hasMoreFloors) {
                    this.loadMoreFloors();
                  }
                })
                // 滚到哪补哪（2026-12-05）：滚动停稳后按视口内楼层补齐楼中楼点赞
                .onScrollStop(() => {
                  this.enrichVisibleSubPostLikes();
                  // 2026-12-06 楼层窗口化：停歇立即收敛（卸载/回挂到位）
                  this.floorWinCheck();
                  // 停手 320ms 后补一次「窗口向可见区收紧」（idleSlimWindow 要求停手 >300ms）
                  setTimeout(() => {
                    if (this.pageAlive) {
                      this.floorWinCheck();
                    }
                  }, 320);
                })
                // 沉浸阅读（2026-09-18）：方向阈值驱动顶栏 / 底栏显隐（左栏主楼不挂，见 onDetailScroll 注释）
                // 无感翻页（2026-09-19）：同一挂点串联滚动预取（.onScroll 只能挂一个，不能另起挂点）
                // P4（2026-09-26）：同一挂点再串联楼层渐进挂载推进
                .onScroll((xOffset: number, yOffset: number) => {
                  this.onDetailScroll(xOffset, yOffset);
                  this.onDetailScrollPrefetch();
                  this.maybeMountMoreFloors(yOffset);
                })
              }
              .width('100%')
              .layoutWeight(1)
              .alignItems(VerticalAlign.Top)
            }
            .width('100%')
            .height('100%')
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
            .overlay(this.TopFadeBand(), { align: Alignment.Top })
            .backgroundColor(Theme.bg(this.isDark))
            .opacity(this.contentOpacity)
            .translate({ y: this.contentTranslateY })
          } else {
          // ===== 竖屏 / 手机：Scroll + Column，楼层「列内独立堆叠」多列（2026-09-13 错位修复二）=====
          // 弃用 WaterFlow + sections：真机两轮复现「FlowItem 内容按全宽测量却被按三列摆放」的
          // 引擎级段计数竞态（卡片重叠 / 内容跨列溢出），无法可靠修复；改用与 Scroll 兼容的
          // 「列内独立堆叠」三列 Row（瀑布流观感本质 = 无行内对齐留白），通栏项 / 定位 / 分页 /
          // 沉浸属性全部回到改造前已验证的 Scroll 挂点。楼层仍全量渲染（规避历史 List 视口剔除 bug）。
          if (USE_LIST_MODE) {
            // A 方案：List + LazyForEach 系统虚拟化（见 FloorList 注释）
            this.FloorList()
          } else {
          Scroll(this.scroller) {
            Column({ space: Spacing.md }) {
              // 预留顶栏高度作为初始间距
              Column().width('100%').height(98)
              // 主楼通栏满宽（2026-09-17 二次拍板：等宽仅横屏分栏生效，竖屏不用）
              this.PostHeader()
              if (this.floorsReady) {
                Column({ space: Spacing.md }) {
                  this.ReplySectionHeader()
                  this.FloorColumnsBlock()
                  this.FooterSentinel()
                }
                .width('100%')
                .opacity(this.floorsOpacity)
                .renderGroup(this.floorsRevealing)
              }
            }
            .width('100%')
            // 内容少时必须顶对齐：Scroll 对「小于视口的内容」默认垂直居中（真机表现为主楼悬在
            // 页面中部、上方大片空白）。Scroll 无 alignment 属性 → 用 minHeight 让列恒占满视口，
            // Column 默认主轴 Start → 内容自上而下；内容多时 minHeight 不生效，滚动照常。
            .constraintSize({ minHeight: '100%' })
            // 无感翻页：内容高采集（滚动预取剩余距离 = 内容高 - 视口高 - 偏移）
            .onAreaChange((_oldValue: Area, newValue: Area) => {
              this.detailContentH = newValue.height as number;
            })
          }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          // 为底部悬浮回复栏留出滚动空间，最后一项可完整滚入屏幕
          .padding({ left: Spacing.lg, right: Spacing.lg, top: 0, bottom: 160 })
          .edgeEffect(EdgeEffect.Spring)
          // 无感翻页：视口高采集
          .onAreaChange((_oldValue: Area, newValue: Area) => {
            this.detailViewportH = newValue.height as number;
          })
          // 滚动触底：自动加载下一页楼层（loadingMore/hasMore 双防重）
          .onReachEnd(() => {
            // [LMD] 诊断（临时）：竖屏/单列触底（1s 节流）
            if (Date.now() - this.lmdReachAt > 1000) {
              this.lmdReachAt = Date.now();
              hilog.info(0x0000, 'LMD', 'reachEnd split=0 p=%{public}d floors=%{public}d mounted=%{public}d more=%{public}d',
                this.currentPage, this.floors.length, this.mountedFloorCount, this.hasMoreFloors ? 1 : 0);
            }
            // 沉浸阅读：触底即复位（用户到这里多半要用评论栏）
            this.resetImmersive();
            // 无感翻页：已到边界，后台预取若仍在途则立即浮出提示（不再静默）
            this.revealLoadHintOnReachEnd();
            if (!this.loadingMore && this.hasMoreFloors) {
              this.loadMoreFloors();
            }
          })
          // 滚到哪补哪（2026-12-05）：滚动停稳后按视口内楼层补齐楼中楼点赞
          .onScrollStop(() => {
            this.enrichVisibleSubPostLikes();
            // 2026-12-06 楼层窗口化：停歇立即收敛（卸载/回挂到位）
            this.floorWinCheck();
            // 停手 320ms 后补一次「窗口向可见区收紧」（idleSlimWindow 要求停手 >300ms）
            setTimeout(() => {
              if (this.pageAlive) {
                this.floorWinCheck();
              }
            }, 320);
          })
          .id('thread_scroll_content')
          // 沉浸阅读（2026-09-18）：方向阈值驱动顶栏 / 底栏显隐
          // 无感翻页（2026-09-19）：同一挂点串联滚动预取（.onScroll 只能挂一个，不能另起挂点）
          // P4（2026-09-26）：同一挂点再串联楼层渐进挂载推进
          .onScroll((xOffset: number, yOffset: number) => {
            this.onDetailScroll(xOffset, yOffset);
            this.onDetailScrollPrefetch();
            this.maybeMountMoreFloors(yOffset);
          })
          // 沉浸：绘制扩展到状态栏与底部安全区，滚动可视区 = 整屏，无独立裁剪层
          .clip(false)
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
          // 顶部满宽渐显带：只挂在楼层内容层上（悬浮顶栏是同级兄弟节点，不受此遮罩影响，胶囊钮保持全实）
          .overlay(this.TopFadeBand(), { align: Alignment.Top })
          .backgroundColor(Theme.bg(this.isDark))
          .opacity(this.contentOpacity)
          .translate({ y: this.contentTranslateY })
          }
          }
        }
        // 骨架屏覆盖层：Loading 期间盖在内容上方，透明度由 fadeInContent 控制淡出（1→0）
        // §P0-4：skeletonVisible 未放行（首屏 120ms 窗口内命中缓存）时不挂载，全程无骨架屏
        if (this.loadState === LoadState.Loading && this.skeletonVisible) {
          ThreadDetailSkeleton()
            .layoutWeight(1)
            .opacity(this.skeletonOpacity)
        }
        if (this.loadState === LoadState.Error) {
          ErrorView({ message: this.errorMsg, onRetry: () => { this.loadDetail(); } }).layoutWeight(1)
        }

        // 悬浮顶栏（内容可穿过）；官方 title 槽位路径下三元素已在槽位里（DetailTitleBar），这里不再叠一层
        if (!(THREAD_DETAIL_OFFICIAL_TITLE_BAR && this.materialSupported)) {
          this.LegacyTopBar()
        }
    }
    .width('100%')
    .height('100%')
    // 不再在此处限制底部高度/背景：楼层内容自带 backgroundColor 与底部留白，
    // 保证内容层透明，让底部沉浸悬浮栏背后的内容可透出。
  }

  /** 底部悬浮栏（排序栏 + 评论栏）叠放：root Stack(Bottom) 内贴底悬浮，两栏分体、楼层内容可穿行其后 */
  @Builder
  BottomDock() {
    Column() {
      if (this.loadState === LoadState.Success && this.detail) {
        this.ReplyControls()
      }
      this.CommentBar(false)
    }
    .width('100%')
    .align(Alignment.Bottom)
    // 沉浸阅读（2026-09-18 三轮）：兜底底栏（排序行 + 评论条）约 0.6 倍高下沉 + 淡出（该路径无官方玻璃，无时序问题）
    .translate({ y: this.immersiveHidden ? this.immersiveBottomSink() : 0 })
    .opacity(this.immersiveHidden ? 0 : 1)
    .enabled(!this.immersiveHidden)
    .animation(this.immersiveAnim())
  }

  /** 排序切换行：正序 / 只看全部两枚独立玻璃小胶囊。旧叠放路径贴于评论条上方，
   *  官方壳路径经 SortRowOverlay 悬浮于评论岛上方。
   *  宽度与评论条同源（`dockPillWidth()`，手机基线 296）→ 排序行左缘 = 底栏左缘
   *  （父 `BottomDock` 的 `align(Alignment.Bottom)` 水平居中，两行左缘天然对齐）。 */
  @Builder
  ReplyControls() {
    Row({ space: 8 }) {
      this.SortPill(this.sortType === 0 ? '正序' : '倒序', this.sortType === 0, (): void => {
        this.toggleSortType();
      })
      this.SortPill(this.seeLz ? '只看楼主' : '只看全部', this.seeLz, (): void => {
        this.toggleSeeLz();
      })
    }
    .width(this.dockPillWidth())
    .padding({ top: 4, bottom: 8 })
    .justifyContent(FlexAlign.Start)
    .backgroundColor(Color.Transparent)
    .zIndex(9)
  }

  /** 排序切换胶囊：正序/只看全部各自独立的真磨砂玻璃小胶囊。
   *  不挂 systemMaterial：钮悬浮于楼层内容上方，属页面主体元素，官方材质槽位
   *  （Navigation 标题栏 / Tabs 底部栏 / 弹窗）之外，systemMaterial 挂此不渲染
   *  （Material inactive: out of scope，ThreadList 排序段同受此限）。
   *  内容区玻璃唯一可靠途径 = backgroundBlurStyle 真磨砂 + segGlass 极淡底色
   *  （亮色近透明，让楼层文字滑过钮后仍可透出）+ 白高光描边 + 浮起阴影。
   *  两路径（官方壳悬浮层 / 旧叠放）均使用同一完整样式，不再随 materialSupported 简化 */
  @Builder
  SortPill(label: string, active: boolean, onTap: () => void) {
    Button(label)
      .fontSize(fs(12, this.fontScale))
      .fontColor(active ? Theme.segActiveText(this.isDark) : $r('sys.color.font_secondary'))
      .fontWeight(active ? FontWeight.Medium : FontWeight.Regular)
      .backgroundColor(Theme.segGlass(this.isDark, active))
      .border({ width: 0.5, color: Theme.manualGlassBorder() })
      .backgroundBlurStyle(active ? BlurStyle.Regular : BlurStyle.Thin,
        { scale: active ? 0.8 : 0.85 })
      .shadow(Theme.segGlassShadow(this.isDark, active))
      .borderRadius(Radius.full)
      .height(34)
      .padding({ left: 14, right: 14 })
      .onClick(onTap)
  }

  // 点赞请求进行中标志：防止连点产生"点赞→立即取消"连环请求（贴吧对该模式限流，报 3280001）
  private likeInFlight: boolean = false;

  private async toggleLike(): Promise<void> {
    if (this.likeInFlight) {
      return;
    }
    this.likeInFlight = true;
    try {
      await this.doToggleLike();
    } finally {
      this.likeInFlight = false;
    }
  }

  private async doToggleLike(): Promise<void> {
    const previous: boolean = this.liked;
    const next: boolean = !previous;
    this.liked = next;
    // Optimistically update like count
    if (this.detail) {
      const d = this.detail;
      const currentCount = d.likeCount ?? 0;
      this.detail = {
        tid: d.tid, postId: d.postId, forumId: d.forumId,
        forumAvatar: d.forumAvatar, title: d.title, forumName: d.forumName,
        author: d.author, authorAvatar: d.authorAvatar, authorId: d.authorId,
        content: d.content, contentText: d.contentText,
        images: d.images, replyNum: d.replyNum,
        likeCount: currentCount + (next ? 1 : -1),
        isLiked: next,
        isCollected: d.isCollected,
        createTime: d.createTime, page: d.page, totalPage: d.totalPage,
      };
    }
    try {
      await TiebaService.getInstance().togglePostAgree(this.tid, this.detail?.postId ?? '', next);
      TiebaService.getInstance().invalidateThreadDetailCache(this.threadDetailCacheKey());
      Haptic.light();
      await this.persistPersonalState(CACHE_KEY.PERSONAL_LIKED, next);
    } catch (e) {
      this.liked = previous;
      // Revert count on failure
      if (this.detail) {
        const d = this.detail;
        const currentCount = d.likeCount ?? 0;
        this.detail = {
          tid: d.tid, postId: d.postId, forumId: d.forumId,
          forumAvatar: d.forumAvatar, title: d.title, forumName: d.forumName,
          author: d.author, authorAvatar: d.authorAvatar, authorId: d.authorId,
          content: d.content, contentText: d.contentText,
          images: d.images, replyNum: d.replyNum,
          likeCount: currentCount + (next ? -1 : 1),
          isLiked: previous,
          isCollected: d.isCollected,
          createTime: d.createTime, page: d.page, totalPage: d.totalPage,
        };
      }
      this.getUIContext().getPromptAction().showToast({ message: '点赞失败，已恢复原状态' });
    }
  }

  /**
   * 楼层点赞/取消点赞
   */
  private async toggleFloorLike(floor: FloorItem): Promise<void> {
    if (this.likeInFlight) {
      return;
    }
    this.likeInFlight = true;
    try {
      await this.doToggleFloorLike(floor);
    } finally {
      this.likeInFlight = false;
    }
  }

  private async doToggleFloorLike(floor: FloorItem): Promise<void> {
    const previous: boolean = floor.isLiked ?? false;
    const next: boolean = !previous;
    const floorId = floor.floorId;

    // 乐观更新
    const nextFloors: FloorItem[] = this.floors.map((f: FloorItem): FloorItem => {
      if (f.floorId === floorId) {
        const currentCount = f.likeCount ?? 0;
        return {
          floorId: f.floorId, floor: f.floor, author: f.author,
          authorAvatar: f.authorAvatar, authorId: f.authorId,
          contentText: f.contentText, images: f.images,
          fragments: f.fragments,
          createTime: f.createTime, isAuthor: f.isAuthor,
          comments: f.comments, commentsTotal: f.commentsTotal,
          commentsHasMore: f.commentsHasMore,
          likeCount: currentCount + (next ? 1 : -1),
          isLiked: next,
          level: f.level, ipLocation: f.ipLocation,
        };
      }
      return f;
    });
    this.floors = nextFloors;
    this.updateFloorDataSourceItem(floorId, nextFloors);

    try {
      await TiebaService.getInstance().togglePostAgree(this.tid, floorId, next, 1);
      TiebaService.getInstance().invalidateThreadDetailCache(this.threadDetailCacheKey());
      Haptic.light();
    } catch (e) {
      // 回滚
      const rollbackFloors: FloorItem[] = this.floors.map((f: FloorItem): FloorItem => {
        if (f.floorId === floorId) {
          const currentCount = f.likeCount ?? 0;
          return {
            floorId: f.floorId, floor: f.floor, author: f.author,
            authorAvatar: f.authorAvatar, authorId: f.authorId,
            contentText: f.contentText, images: f.images,
            fragments: f.fragments,
            createTime: f.createTime, isAuthor: f.isAuthor,
            comments: f.comments, commentsTotal: f.commentsTotal,
            commentsHasMore: f.commentsHasMore,
            likeCount: currentCount + (next ? -1 : 1),
            isLiked: previous,
            level: f.level, ipLocation: f.ipLocation,
          };
        }
        return f;
      });
      this.floors = rollbackFloors;
      this.updateFloorDataSourceItem(floorId, rollbackFloors);
      const msg = (e as Error).message ?? '操作失败';
      this.getUIContext().getPromptAction().showToast({ message: msg });
    }
  }

  /**
   * 楼中楼（楼层内嵌预览）点赞/取消点赞
   */
  private async toggleCommentLike(parentFloorId: string, comment: CommentItem): Promise<void> {
    if (this.likeInFlight) {
      return;
    }
    this.likeInFlight = true;
    try {
      await this.doToggleCommentLike(parentFloorId, comment);
    } finally {
      this.likeInFlight = false;
    }
  }

  private async doToggleCommentLike(parentFloorId: string, comment: CommentItem): Promise<void> {
    const previous: boolean = comment.isLiked ?? false;
    const next: boolean = !previous;
    const commentId: string = comment.commentId;
    const floorId: string = parentFloorId;
    // 防御：预览数据若缺失真实 id（commentId 形如 "xxx-comment-y" 的合成值），
    // 该 ID 无法被服务端识别，直接提示并引导进详情页操作
    if (!/^\d+$/.test(commentId)) {
      this.getUIContext().getPromptAction().showToast({ message: '请进入楼中楼详情页点赞' });
      return;
    }

    this.updateCommentLikeState(floorId, commentId, next, next ? 1 : -1);
    try {
      await TiebaService.getInstance().togglePostAgree(this.tid, commentId, next, 2);
      Haptic.light();
    } catch (e) {
      this.updateCommentLikeState(floorId, commentId, previous, next ? -1 : 1);
      const msg = (e as Error).message ?? '操作失败';
      this.getUIContext().getPromptAction().showToast({ message: msg });
    }
  }

  // 更新指定楼层下某条楼中楼的点赞状态（乐观更新/回滚共用）
  private updateCommentLikeState(floorId: string, commentId: string, likedState: boolean, delta: number): void {
    const nextFloors: FloorItem[] = this.floors.map((f: FloorItem): FloorItem => {
      if (f.floorId !== floorId) {
        return f;
      }
      const updatedComments: CommentItem[] = (f.comments ?? []).map((c: CommentItem): CommentItem => {
        if (c.commentId !== commentId) {
          return c;
        }
        return {
          commentId: c.commentId,
          author: c.author,
          authorAvatar: c.authorAvatar,
          authorId: c.authorId,
          parentPostId: c.parentPostId,
          replyToId: c.replyToId,
          content: c.content,
          images: c.images,
          fragments: c.fragments,
          floor: c.floor,
          createTime: c.createTime,
          isAuthor: c.isAuthor,
          level: c.level,
          isLiked: likedState,
          likeCount: (c.likeCount ?? 0) + delta,
        };
      });
      return {
        floorId: f.floorId, floor: f.floor, author: f.author,
        authorAvatar: f.authorAvatar, authorId: f.authorId,
        contentText: f.contentText, images: f.images,
        fragments: f.fragments,
        createTime: f.createTime, isAuthor: f.isAuthor,
        comments: updatedComments, commentsTotal: f.commentsTotal,
        commentsHasMore: f.commentsHasMore,
        likeCount: f.likeCount, isLiked: f.isLiked,
        level: f.level, ipLocation: f.ipLocation,
      };
    });
    this.floors = nextFloors;
    this.updateFloorDataSourceItem(floorId, nextFloors);
  }

  // 同步楼层数据源：List 虚拟化下这是唯一渲染源（@State floors 不再直接驱动楼层区）
  private updateFloorDataSourceItem(floorId: string, items: FloorItem[]): void {
    // 2026-12-07（头像闪烁根治）：统一走单点通知（onDataChange），不再整表 setData。
    // 整表 reload 会重建全部可见楼层卡 → 卡内头像节点全部重建 = 「点一下赞，屏幕闪一下」。
    // 单点通知能生效的前提是 LazyForEach 的 key 含楼中楼点赞指纹（见 FloorList 的 key）。
    const idx: number = items.findIndex((f: FloorItem): boolean => f.floorId === floorId);
    if (idx >= 0) {
      this.floorDataSource.updateItem(idx, items[idx]);
    }
  }

  /**
   * 楼中楼预览点赞补齐。
   * pb/page 详情接口返回的楼中楼预览（sub_post）只有内容、不含点赞字段，
   * 因此 ThreadDetail 楼中楼预览点赞数恒为 0。这里对"含楼中楼"的楼层逐个调用
   * pb/floor 接口（与 SubPostDetail 同源，含真实点赞数/已赞状态），按 commentId
   * 将点赞信息合并回预览条目，使预览与楼中楼详情页数据一致。
   * 全程后台静默：失败忽略、串行 + 间隔请求，不打断用户浏览。
   */
  /**
   * §Z4a（2026-09-19）：首屏缺赞补齐的延后调度。
   * 原来紧跟 fadeInContent 立刻开跑，与首屏渲染 / 下一页预取同抢连接池；延后 400ms 起跑，
   * 预览点赞是次要信息，晚几百毫秒无感。
   * 延后窗口内 loadMore 若已用即时补齐拿走 enrichingSubPostLikes 锁（行为与改造前一致，未改），
   * 本次回调不放弃而是按重试间隔轮询：subPostLikesFetched 让每层只补一次，
   * 故轮询只会挑出「尚未补齐」的楼层（含被抢先的首页楼层），不会重复请求、也不会永久停在 0。
   */
  /** §Z4a：清理延后补齐调度器（重排前 + 退页时调用） */
  private clearEnrichTimer(): void {
    if (this.enrichTimer !== -1) {
      clearTimeout(this.enrichTimer);
      this.enrichTimer = -1;
    }
  }

  private scheduleSubPostPreviewEnrich(delayMs: number = SUBPOST_ENRICH_DELAY_MS): void {
    if (this.enrichTimer !== -1) {
      return;
    }
    this.enrichTimer = setTimeout((): void => {
      this.enrichTimer = -1;
      if (this.enrichingSubPostLikes) {
        this.scheduleSubPostPreviewEnrich(SUBPOST_ENRICH_RETRY_MS);
        return;
      }
      this.enrichVisibleSubPostLikes();
    }, delayMs);
  }

  /**
   * 楼中楼预览点赞补齐 · 视口版（2026-12-05）：**滚到哪补哪**。
   * 原实现是「新数据落地就补这一批的前 12 个」——连续翻页时每页都跑一批串行 pb/floor 请求
   * 与解码，和用户正在看的图抢资源（长帧日志 dec 4~7 次/窗口持续出现）。
   * 现改为：只补「当前视口内（上下各留 200vp 缓冲）」且未补过的楼层，一屏最多 6 个；
   * 触发点：数据落地延时调度 / 滚动停止（onScrollStop）/ 分帧挂载完成。滚动中不发起。
   */
  private enrichVisibleSubPostLikes(): void {
    if (this.enrichingSubPostLikes || !this.pageAlive) {
      return;
    }
    if (this.loadState !== LoadState.Success || !this.floorsReady) {
      return;
    }
    // 正在滚动（或刚停不到停稳窗口）：不发起，等 onScrollStop / 延时调度再触发
    if (Date.now() - this.lastDetailScrollAt < SUBPOST_LIKES_SETTLE_MS) {
      return;
    }
    let vpTop: number = 0;
    let vpHeight: number = 0;
    const ui = this.getUIContext();
    try {
      const componentUtils = ui.getComponentUtils();
      const scrollRect = componentUtils.getRectangleById('thread_scroll_content');
      if (!scrollRect) {
        return;
      }
      vpTop = scrollRect.windowOffset.y;
      vpHeight = scrollRect.size.height;
    } catch (e) {
      return;
    }
    const vpBottom: number = vpTop + vpHeight;
    const margin: number = 200;
    const targets: FloorItem[] = [];
    const mounted: FloorItem[] = this.mountedFloors();
    for (let i: number = 0; i < mounted.length && targets.length < 6; i++) {
      const f: FloorItem = mounted[i];
      if (!/^\d+$/.test(f.floorId) || (f.comments ?? []).length === 0) {
        continue;
      }
      if (this.subPostLikesFetched.has(f.floorId)) {
        continue;
      }
      let top: number = 0;
      let height: number = 0;
      try {
        const rect = ui.getComponentUtils().getRectangleById(`floor_${f.floorId}`);
        if (!rect) {
          continue;
        }
        top = rect.windowOffset.y;
        height = rect.size.height;
      } catch (e) {
        continue;   // 组件未创建（分帧尚未挂到该层）→ 跳过，滚到时再补
      }
      const bottom: number = top + height;
      if (bottom < vpTop - margin || top > vpBottom + margin) {
        continue;
      }
      targets.push(f);
      this.subPostLikesFetched.add(f.floorId);
    }
    if (targets.length === 0) {
      return;
    }
    this.enrichingSubPostLikes = true;
    const runNext = (idx: number): void => {
      if (idx >= targets.length) {
        this.enrichingSubPostLikes = false;
        return;
      }
      const floor: FloorItem = targets[idx];
      TiebaService.getInstance().fetchSubPostDetail(this.tid, floor.floorId, this.forumId, floor.floor)
        .then((res: SubPostDetail): void => { this.mergeSubPostLikeCounts(floor.floorId, res.comments); })
        .catch(() => { /* 单楼层补齐失败静默，预览保持原值 */ })
        .finally((): void => {
          setTimeout((): void => {
            // 退页守卫：串行补齐链最多 6 层自续，销毁后不再发请求 / 写 @State
            if (!this.pageAlive) {
              return;
            }
            runNext(idx + 1);
          }, 120);
        });
    };
    runNext(0);
  }

  // 将 pb/floor 返回的楼中楼点赞信息**暂存**（2026-12-05：不再逐个整表替换 floors）
  //
  // 原实现每个楼层回来后立刻 `this.floors = nextFloors`，而补齐是串行的（间隔 120ms、每批最多 12 层），
  // 等于 1.5 秒内整表替换十几次 → ForEach 反复遍历全部楼层 key（真机长帧日志 AceForEach×544），
  // 滚动中可见楼层卡被反复重建，是"平时滑动偏涩"的主要来源之一。
  // 现改为：滚动期间只收集到 pendingSubPostLikes，停稳 SUBPOST_LIKES_SETTLE_MS 后一次性合并写回。
  private mergeSubPostLikeCounts(floorId: string, fetched: CommentItem[]): void {
    if (!fetched || fetched.length === 0) {
      return;
    }
    this.pendingSubPostLikes.set(floorId, fetched);
    this.scheduleSubPostLikesFlush();
  }

  /** 排一次批量落地：滚动中推迟，停稳后统一写回 */
  private scheduleSubPostLikesFlush(): void {
    if (this.subPostLikesFlushTimer !== -1) {
      return;
    }
    const tryFlush = (): void => {
      this.subPostLikesFlushTimer = -1;
      if (!this.pageAlive || this.pendingSubPostLikes.size === 0) {
        return;
      }
      // 还在滚动（或刚停不到窗口时长）：延后重试，避免滚动中整表替换
      if (Date.now() - this.lastDetailScrollAt < SUBPOST_LIKES_SETTLE_MS) {
        this.subPostLikesFlushTimer = setTimeout(tryFlush, SUBPOST_LIKES_SETTLE_MS);
        return;
      }
      this.flushSubPostLikes();
    };
    this.subPostLikesFlushTimer = setTimeout(tryFlush, SUBPOST_LIKES_SETTLE_MS);
  }

  /** 把暂存的楼中楼点赞一次合并写回 floors（一次整表替换；未变化的楼层对象原样复用） */
  private flushSubPostLikes(): void {
    const pending: Map<string, CommentItem[]> = this.pendingSubPostLikes;
    if (pending.size === 0) {
      return;
    }
    let changed: boolean = false;
    // 2026-12-07（加载完成后头像闪烁根治）：记录真正变化的楼层下标，落地时逐个单点通知，
    // 不再整表 setData —— 整表 reload 会重建全部可见楼层卡（约 12 张），卡内头像节点
    // 全部重建 = 用户看到的「加载完成后头像再闪一下」。
    const changedIdxs: number[] = [];
    const nextFloors: FloorItem[] = this.floors.map((f: FloorItem, fIdx: number): FloorItem => {
      const fetched: CommentItem[] | undefined = pending.get(f.floorId);
      if (fetched === undefined || fetched.length === 0) {
        return f;
      }
      const likeById: Map<string, CommentItem> = new Map<string, CommentItem>();
      fetched.forEach((fc: CommentItem): void => {
        if (fc.commentId.length > 0) {
          likeById.set(fc.commentId, fc);
        }
      });
      let floorChanged: boolean = false;
      const comments: CommentItem[] = (f.comments ?? []).map((c: CommentItem): CommentItem => {
        const fc: CommentItem | undefined = likeById.get(c.commentId);
        if (!fc) {
          return c;
        }
        const likeCount: number = Number(fc.likeCount ?? 0);
        const isLiked: boolean = fc.isLiked === true;
        if ((c.likeCount ?? 0) === likeCount && (c.isLiked ?? false) === isLiked) {
          return c;
        }
        floorChanged = true;
        return {
          commentId: c.commentId,
          author: c.author,
          authorAvatar: c.authorAvatar,
          authorId: c.authorId,
          parentPostId: c.parentPostId,
          replyToId: c.replyToId,
          content: c.content,
          images: c.images,
          fragments: c.fragments,
          floor: c.floor,
          createTime: c.createTime,
          isAuthor: c.isAuthor,
          level: c.level,
          isLiked: isLiked,
          likeCount: likeCount,
        };
      });
      if (!floorChanged) {
        return f;
      }
      changed = true;
      changedIdxs.push(fIdx);
      return {
        floorId: f.floorId, floor: f.floor, author: f.author,
        authorAvatar: f.authorAvatar, authorId: f.authorId,
        contentText: f.contentText, images: f.images,
        fragments: f.fragments,
        createTime: f.createTime, isAuthor: f.isAuthor,
        comments: comments, commentsTotal: f.commentsTotal,
        commentsHasMore: f.commentsHasMore,
        likeCount: f.likeCount, isLiked: f.isLiked,
        level: f.level, ipLocation: f.ipLocation,
      };
    });
    pending.clear();
    if (!changed) {
      return;
    }
    this.floors = nextFloors;
    // 2026-12-07（头像闪烁根治）：只对变化的楼层发单点通知（onDataChange），
    // 未变化的楼层节点完全不动 —— 头像不重建、不闪。整表 setData 已废除。
    for (const idx of changedIdxs) {
      this.floorDataSource.updateItem(idx, nextFloors[idx]);
    }
  }

  /** 清掉待落地的楼中楼点赞（换帖 / 切排序 / 只看楼主 / 退页） */
  private cancelSubPostLikesFlush(): void {
    if (this.subPostLikesFlushTimer !== -1) {
      clearTimeout(this.subPostLikesFlushTimer);
      this.subPostLikesFlushTimer = -1;
    }
    this.pendingSubPostLikes.clear();
  }

  /**
   * 格式化楼层时间显示
   */
  private formatFloorTime(time: string): string {
    if (!time || time.length === 0) return '';
    // 如果已经是 MM-DD HH:mm 格式就直接返回
    if (/^\d{1,2}-\d{1,2}\s+\d{1,2}:\d{2}$/.test(time)) return time;
    // 如果是 YYYY-MM-DD HH:mm:ss 格式，截取 MM-DD HH:mm
    const match = time.match(/(\d{1,2}-\d{1,2})[ T](\d{1,2}:\d{2})/);
    if (match) return `${match[1]} ${match[2]}`;
    // 否则返回原始时间
    return time;
  }

  private async persistPersonalState(key: string, enabled: boolean): Promise<void> {
    if (this.detail === null) return;
    const accountId: string = AuthManager.getInstance().getUser()?.userId ?? '';
    if (accountId.length === 0) return;
    const cacheKey: string = `${key}_${accountId}`;
    const item: PersonalContentItem = {
      id: this.detail.tid, tid: this.detail.tid, title: this.detail.title,
      forumName: this.detail.forumName, author: this.detail.author,
      abstract: this.detail.contentText, replyNum: this.detail.replyNum,
      createTime: this.detail.createTime, accountId
    };
    const raw = await CacheManager.getInstance().get(cacheKey);
    const current: PersonalContentItem[] = raw ? JSON.parse(raw) as PersonalContentItem[] : [];
    const next: PersonalContentItem[] = current.filter((entry: PersonalContentItem): boolean => entry.tid !== item.tid);
    if (enabled) next.unshift(item);
    // v1.18 不再 slice(0,100) 截断：该缓存承载收藏页全量收藏（秒开/计数/排序数据源），截断会造成未分类数量缺失、分类内帖子丢失
    await CacheManager.getInstance().put(cacheKey, JSON.stringify(next));
    if (key === CACHE_KEY.PERSONAL_COLLECTED) {
      const userId: string = accountId;
      try {
        const tbs: string = await TiebaService.getInstance().getOperationTbs();
        if (enabled) {
          await TiebaService.getInstance().addThreadCollection(item.tid, this.forumId, userId, tbs,
            this.detail?.postId ?? '');
          // v1.11：收藏成功记录本地收藏时间（threadstore 无 collect_time，「添加时间」排序数据源）
          await FavoriteStore.getInstance().recordCollectTime(accountId, item.tid);
        } else {
          await TiebaService.getInstance().removeThreadCollection(item.tid, this.forumId, userId, tbs);
          await FavoriteStore.getInstance().removeCollectTime(accountId, item.tid);
        }
      } catch (e) {
        const errMsg: string = (e as Error).message ?? '未知错误';
        console.error(`[收藏] 云端同步失败: enabled=${enabled}, tid=${item.tid}, fid=${this.forumId}, userId=${userId}, error=${errMsg}`);
        this.getUIContext().getPromptAction().showToast({ message: `${enabled ? '已记录收藏' : '已取消收藏'}，云端同步失败: ${errMsg}` });
      }
    }
  }

  // v68: 详情接口未解析 isCollected，改用本地收藏缓存判断收藏状态
  private async isCollectedLocally(tid: string): Promise<boolean> {
    const accountId: string = AuthManager.getInstance().getUser()?.userId ?? '';
    if (accountId.length === 0) {
      return false;
    }
    try {
      const raw = await CacheManager.getInstance().get(`${CACHE_KEY.PERSONAL_COLLECTED}_${accountId}`);
      if (!raw || raw.length === 0) {
        return false;
      }
      const list = JSON.parse(raw) as PersonalContentItem[];
      return list.some((entry: PersonalContentItem): boolean => entry.tid === tid);
    } catch (e) {
      return false;
    }
  }

  // ===== 长按收藏钮 → 收藏并归类（共用面板 FavCategoryPicker，方案 A：关闭零副作用）=====

  /**
   * 长按收藏钮打开分类面板：面板内只勾选 / 新建分类，**不落库**。
   * 打开时按账号现读分类与映射；默认勾选口径：
   *  · 帖子已在某（些）自定义分类 → 勾其现有分类（否则「完成」的替换式写入会把已有归类抹掉）；
   *  · 其余情况（未收藏 / 已在未分类）→ 勾「未分类」。
   */
  private async openCategoryPicker(): Promise<void> {
    const accountId: string = AuthManager.getInstance().getUser()?.userId ?? '';
    if (accountId.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '请先登录后再收藏归类' });
      return;
    }
    if (this.detail === null) {
      return;
    }
    const store = FavoriteStore.getInstance();
    this.pickerAccountId = accountId;
    this.pickerCategories = await store.loadCategories(accountId);
    this.pickerMappings = await store.loadMappings(accountId);
    this.pickerTargets = [this.tid];
    const owned: string[] = this.pickerMappings
      .filter((m: CategoryMapping): boolean => m.tid === this.tid && m.categoryId !== CATEGORY_DEFAULT_ID)
      .map((m: CategoryMapping): string => m.categoryId);
    this.pickerChecked = owned.length > 0 ? owned : [CATEGORY_DEFAULT_ID];
    // 每次打开都回收起态：上次遗留的输入行不出现（组件内草稿由 beginCreate 自行清空）
    this.pickerCreating = false;
    this.pickerShow = true;
    Haptic.light();
  }

  /**
   * 面板「完成」：先补收藏（未收藏时），再按勾选替换式归类 —— 两步都只在这里发生，
   * 下滑 / 点遮罩关闭面板不经过本方法，故天然零副作用。
   * 只勾「未分类」= 移出全部自定义分类（与收藏页移入面板同语义）。
   */
  private async applyPickCategory(checked: string[]): Promise<void> {
    const accountId: string = this.pickerAccountId;
    const detail = this.detail;
    if (accountId.length === 0 || detail === null) {
      this.pickerShow = false;
      return;
    }
    const wasCollected: boolean = this.collected;
    if (!wasCollected) {
      // 先按短按收藏的同一条链路落库（本地缓存 + 云端 + 收藏时间），保证两种入口状态一致
      this.collected = true;
      await this.persistPersonalState(CACHE_KEY.PERSONAL_COLLECTED, true);
    }
    const targets: string[] = checked.filter((id: string): boolean => id !== CATEGORY_DEFAULT_ID);
    await FavoriteStore.getInstance().setThreadCategories(accountId, this.tid, detail.forumName, targets);
    // 广播分类/映射变更：收藏页是常驻组件（切 Tab 不重建、onPageShow 不回调），除非它自己打开面板（@Link 回写），
    // 否则这里落库的结果不会回流 —— 面板内新建的分类、本次归类都要靠这条广播才能即时显示（2026-09-17）
    AppStorage.setOrCreate<number>('favCatChanged', (AppStorage.get<number>('favCatChanged') ?? 0) + 1);
    this.pickerShow = false;
    Haptic.light();
    const names: string[] = targets
      .map((id: string): string => this.pickerCategories.find((c: FavCategory): boolean => c.id === id)?.name ?? '')
      .filter((n: string): boolean => n.length > 0);
    const label: string = names.length > 0 ? `「${names.join('、')}」` : '未分类';
    this.getUIContext().getPromptAction().showToast({
      message: wasCollected ? `已归类到${label}` : `已收藏并归类到${label}`
    });
  }

  private openForumHome(): void {
    const name = (this.detail?.forumName ?? this.forumName).trim();
    const fid = (this.detail?.forumId ?? this.forumId ?? '').trim();
    if (name.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '贴吧信息暂不可用' });
      return;
    }
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/ThreadList',
      params: { kw: name, forumName: name, fid: fid }
    }).catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: '贴吧主页打开失败，请稍后重试' });
    });
  }

  private goBack(): void {
    try {
      this.getUIContext().getRouter().back();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '返回失败，请稍后重试' });
    }
  }

  /** 详情页分享 payload：从当前详情/入参汇总分享所需字段（与首页 ThreadCard 同构） */
  private buildSharePayload(): ThreadSharePayload {
    const d = this.detail;
    const forum = d ? (d.forumName.length > 0 ? d.forumName : this.forumName) : this.forumName;
    return {
      tid: d ? d.tid : this.tid,
      title: d ? d.title : '贴吧帖子',
      forumName: forum,
      author: d ? d.author : '',
      abstract: d ? d.contentText : '',
      firstImage: ''
    };
  }

  /**
   * 详情页分享：与首页同一机制 —— 鸿蒙官方 Share Kit 系统分享面板。
   * 主路径：@kit.ShareKit → systemShare.SharedData(general.link) + ShareController.show()
   * 兜底：ShareKit 不可用/拉起失败自动降级写入系统剪贴板，提示用户手动粘贴
   * 排障：最外层 try/catch 捕获所有异常→Toast 显式反馈，避免"点了没反应"
   */
  private shareThread(data: ThreadSharePayload): void {
    try {
      if (!data || data.tid.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: '帖子信息缺失，无法分享' });
        return;
      }
      const threadUrl: string = `https://tieba.baidu.com/p/${data.tid}`;
      const titleLine: string =
        data.forumName.length > 0 ? `[${data.forumName}] ${data.title}` : data.title;
      const rawAbstract: string = data.abstract ?? '';
      const descriptionText: string =
        rawAbstract.length > 0
          ? (rawAbstract.length > 140 ? `${rawAbstract.substring(0, 140)}…` : rawAbstract)
          : '';
      const fullText: string =
        descriptionText.length > 0
          ? `${titleLine}\n${descriptionText}\n${threadUrl}`
          : `${titleLine}\n${threadUrl}`;
      // 取 UIAbilityContext（hostContext 强转，与页内打开链接/官方贴吧同款写法）
      let abilityCtx: common.UIAbilityContext | null = null;
      try {
        const hostCtx = this.getUIContext().getHostContext();
        abilityCtx = hostCtx as common.UIAbilityContext;
      } catch (ctxErr) {
        abilityCtx = null;
      }
      if (!abilityCtx) {
        // Context 拿不到：直接兜底剪贴板
        this.getUIContext().getPromptAction().showToast({ message: '系统分享不可用，正在复制链接' });
        this.copyShareToClipboard(fullText, titleLine, threadUrl);
        return;
      }

      // ========== 主路径：Share Kit 系统分享面板 ==========
      try {
        // ★ 纯链接分享：utd.UniformDataType.HYPERLINK + content 字段（图片才用 uri + fileUri）
        const sharedData: systemShare.SharedData = new systemShare.SharedData({
          utd: utd.UniformDataType.HYPERLINK,
          content: threadUrl,
          title: titleLine,
          description: descriptionText
        });
        const controller: systemShare.ShareController = new systemShare.ShareController(sharedData);
        // ★ controller.show() 返回 Promise，必须单独 .catch() 才能捕获异步错误
        controller.show(abilityCtx, {
          previewMode: systemShare.SharePreviewMode.DETAIL,
          selectionMode: systemShare.SelectionMode.SINGLE
        }).then(() => {
          // Promise.resolve = 系统分享面板已成功拉起（用户可能取消/成功，都算面板弹了）
          this.getUIContext().getPromptAction().showToast({ message: '系统分享面板已弹出' });
        }).catch((showErr: BusinessError) => {
          // Promise 异步 reject：面板拉起失败（权限/UTD 不支持/其他），code+msg 全量 Toast 便于定位
          const code = showErr?.code ?? 'unknown';
          const msg = showErr?.message ?? String(showErr);
          this.getUIContext().getPromptAction().showToast({
            message: `分享面板失败[${code}]：${msg}`
          });
          this.copyShareToClipboard(fullText, titleLine, threadUrl);
        });
        return;
      } catch (shareErr) {
        this.getUIContext().getPromptAction().showToast({ message: '系统分享不可用，正在复制链接' });
        this.copyShareToClipboard(fullText, titleLine, threadUrl);
      }
    } catch (outerErr) {
      // 全局兜底：任何异常都弹 Toast，避免用户感觉点了没反应
      const errMsg: string = outerErr instanceof Error ? outerErr.message : String(outerErr);
      this.getUIContext().getPromptAction().showToast({ message: `分享异常：${errMsg}` });
    }
  }

  /** 分享兜底：写入系统剪贴板（pasteboard @kit.BasicServicesKit），失败亦有 Toast 反馈 */
  private copyShareToClipboard(fullText: string, title: string, url: string): void {
    try {
      const sysPasteboard = pasteboard.getSystemPasteboard();
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, fullText);
      sysPasteboard.setData(pasteData, (err: BusinessError | undefined) => {
        if (err) {
          this.getUIContext().getPromptAction().showToast({
            message: `复制失败：${err.message || String(err)}`
          });
        } else {
          this.getUIContext().getPromptAction().showToast({
            message: `已复制「${title}」链接，粘贴即可分享`
          });
        }
      });
    } catch (clipboardErr) {
      const errMsg: string = clipboardErr instanceof Error ? clipboardErr.message : String(clipboardErr);
      this.getUIContext().getPromptAction().showToast({
        message: `剪贴板不可用：${errMsg}；帖子链接：${url}`
      });
    }
  }

  @Builder
  PostHeader() {
    Column({ space: Spacing.md }) {
      Row({ space: Spacing.sm }) {
        this.Avatar(this.detail!.authorAvatar ?? '', this.detail!.author, 38, this.detail!.authorId ?? '')
        Column({ space: 2 }) {
          Row({ space: 6 }) {
            Text(this.detail!.author || '贴吧用户')
              .fontSize(fs(14, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Theme.textPrimary(this.isDark))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .onClick(() => {
                this.openUserProfile(this.detail!.authorId ?? '', this.detail!.author);
              })
            if ((this.detail?.level ?? 0) > 0) {
              Text(`${this.detail!.level}`)
                .fontSize(fs(10, this.fontScale))
                .fontColor(Color.White)
                .fontWeight(FontWeight.Bold)
                .backgroundColor(Theme.levelColor(this.detail!.level ?? 0))
                .borderRadius(Radius.sm)
                .padding({ left: 5, right: 5, top: 1, bottom: 1 })
            }
          }
          Row({ space: 6 }) {
            Text('楼主')
              .fontSize(fs(11, this.fontScale))
              .fontColor(Theme.brand())
            if ((this.detail?.createTime ?? '').length > 0) {
              Text(`· ${this.formatFloorTime(this.detail!.createTime)}`)
                .fontSize(fs(11, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
            }
          }
        }
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')

      // 帖子标题同样支持长按选中复制（无 onClick 无手势冲突，独立可选区域）；
      // 纪元重建清选中（复制成功 → toast + title 纪元自增 → 节点重建）
      ForEach([this.copyEpochOf('title')], (titleCopyEpoch: number) => {
        Text(this.detail!.title)
          .fontSize(fs(20, this.fontScale))
          .fontWeight(FontWeight.Bold)
          .fontColor(Theme.textPrimary(this.isDark))
          .copyOption(CopyOptions.LocalDevice)
          .draggable(false)
          .width('100%')
          .onCopy(() => { this.onTextCopied('title'); })
      }, (titleCopyEpoch: number) => `title_${titleCopyEpoch}`)

      this.RichTextContent(this.detail!.fragments ?? [], this.detail!.contentText || '（楼主未提供正文）', fs(17), Theme.textPrimary(this.isDark), 28, 'main')

      if (this.detail!.images.length > 0) {
        // 通栏主楼：capMaxWidth=true（336 封顶防拉伸）
        this.ImageGrid(this.detail!.images, true, false)
      }

    }
    .width('100%')
    .padding(Spacing.lg)
    .backgroundColor(Theme.bgCard(this.isDark))
    // 卡片圆角 26：比全局 Radius.lg（=16）更圆、比 32 收敛（32 观感过大，真机反馈收一档）。
    // 不走全局令牌（改 Radius.lg 会波及全工程），此处按详情页卡片单独写死。
    .borderRadius(26)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  ReplySectionHeader() {
    Row({ space: Spacing.sm }) {
      Text('回复')
        .fontSize(fs(16, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.textPrimary(this.isDark))
      Text(`${this.detail?.replyNum ?? 0} 条`)
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
    }
    .width('100%')
    .padding({ left: 4, right: 4, top: 2, bottom: 2 })
  }

  /**
   * 幽灵回复表头（横屏分栏·左栏专用，2026-09-13）：与 `ReplySectionHeader` **同几何**的透明占位行
   * —— 右栏第一排卡片上方有「回复 N 条」表头 + space 12，左栏主楼卡顶需与之对齐。
   * 结构 / 字号 / padding 与真表头逐项一致（字号缩放自动同步），仅文字为空格 → 撑高等高、不显示。
   */
  @Builder
  ReplyHeaderGhost() {
    Row({ space: Spacing.sm }) {
      Text(' ')
        .fontSize(fs(16, this.fontScale))
        .fontWeight(FontWeight.Bold)
        .width('100%')
        .padding({ left: 4, right: 4, top: 2, bottom: 2 })
    }
    .width('100%')
  }

  // ===== 分栏左栏侧卡（2026-12-05）：本帖图片相册卡 + 本帖数据卡 =====

  /**
   * 分栏左栏补充内容入口：只在 isSplit 分支的左栏 Column 里调用 →
   * 手机竖/横屏单列、平板竖屏、窄窗/折叠态外屏等单列路径完全看不到，零回归面。
   * 外层 Column space=md 与左栏既有「幽灵表头 → 主楼卡」的 12vp 节奏同源（卡与卡不贴）。
   */
  @Builder
  SideExtras() {
    Column({ space: Spacing.md }) {
      if (this.collectAllImages().length > 0) {
        this.SideAlbumCard()
      }
      this.SideStatsCard()
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * 本帖图片相册卡：
   * - 头部「本帖图片 · N 张」+ 保存全部（系统安全控件 SaveButton，点击即临时获得图库写入授权）；
   * - 缩略宫格固定 3 列、最多 6 张（2 行），显式总高压掉 Grid 自测量；格间隙 6 与主楼宫格一致；
   * - 缩略点击进既有「一镜到底」预览（urls = 本帖全部图片，index = 该图全局位置，可左右滑看全帖图）；
   * - 图片多于 6 张时底部给「查看全部 N 张」入口；保存进行中在缩略图下方显示进度（不压按钮，避免
   *   遮挡安全控件导致授权失败）。
   */
  @Builder
  SideAlbumCard() {
    Column({ space: Spacing.md }) {
      Row({ space: Spacing.sm }) {
        Text('本帖图片')
          .fontSize(fs(16, this.fontScale))
          .fontWeight(FontWeight.Bold)
          .fontColor(Theme.textPrimary(this.isDark))
        Text(`${this.collectAllImages().length} 张`)
          .fontSize(fs(12, this.fontScale))
          .fontColor(Theme.textTertiary(this.isDark))
        Blank()
        // 保存全部：不覆写任何样式属性（安全控件有字体/图标尺寸与对比度约束，改样式易被判非法而授权失败）
        SaveButton({
          icon: SaveIconStyle.FULL_FILLED,
          text: SaveDescription.SAVE_ALL,
          buttonType: ButtonType.Capsule
        })
          .enabled(!this.sideSaving)
          .onClick(async (_event: ClickEvent, result: SaveButtonOnClickResult) => {
            if (this.sideSaving) {
              return;
            }
            if (result !== SaveButtonOnClickResult.SUCCESS) {
              this.getUIContext().getPromptAction().showToast({ message: '未获得保存授权，请重试' });
              return;
            }
            await this.saveAllImages();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Grid() {
        ForEach(this.sideAlbumImages(), (img: string, idx: number) => {
          GridItem() {
            Stack() {
              ThreadGridImage({
                src: img,
                isDark: this.isDark,
                onAspect: (aspect: number): void => {
                  if (aspect > 0) {
                    this.gridAspectByUrl.set(img, aspect);
                  }
                }
              })
                .width('100%')
                .height(DETAIL_SIDE_ALBUM_CELL_H)
            }
            .width('100%')
            .height(DETAIL_SIDE_ALBUM_CELL_H)
            // 缩略圆角与卡片语言一致（12 = Radius.md），clip 后才生效
            .borderRadius(Radius.md)
            .clip(true)
            // 一镜到底定位 id：dtal_ 前缀与主楼/楼层宫格（dtgu_）分开，同 URL 两处节点不撞车
            .id(this.sideAlbumCellNodeId(idx))
            .onClick(() => this.openSideAlbumImage(idx))
          }
        }, (img: string, idx: number) => `side_${idx}_${this.urlHash(img)}`)
      }
      .columnsTemplate('1fr 1fr 1fr')
      .columnsGap(DETAIL_SIDE_ALBUM_GAP)
      .rowsGap(DETAIL_SIDE_ALBUM_GAP)
      .width('100%')
      .height(Math.ceil(this.sideAlbumImages().length / 3) * DETAIL_SIDE_ALBUM_CELL_H
        + (Math.ceil(this.sideAlbumImages().length / 3) - 1) * DETAIL_SIDE_ALBUM_GAP)

      if (this.collectAllImages().length > DETAIL_SIDE_ALBUM_MAX) {
        // 整行可点（高 32 + 浅底胶囊）：比裸文字行大得多的命中区，也把「可点」表达清楚
        Row({ space: 4 }) {
          Text(`查看全部 ${this.collectAllImages().length} 张`)
            .fontSize(fs(12, this.fontScale))
            .fontColor(Theme.brand())
          Text('›')
            .fontSize(fs(14, this.fontScale))
            .fontColor(Theme.brand())
        }
        .width('100%')
        .height(32)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .backgroundColor(Theme.divider(this.isDark))
        .borderRadius(Radius.sm)
        // 节点 id：图墙入场动画从这里取「起点矩形」（宽扁条 → 收成短胶囊再膨胀）
        .id('album_view_all')
        // 「查看全部」= 进全部图片墙（2026-12-05）：不再走单张预览，
        // 从设计上绕开「预览实例记住上次第几张」那条链
        .onClick(() => this.openGalleryFromNode('album_view_all'))
      }

      if (this.sideSaving) {
        Row({ space: Spacing.sm }) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color(Theme.brand())
          Text(`正在保存 ${this.sideSavedCount}/${this.sideSaveTotal}`)
            .fontSize(fs(12, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
      }
    }
    .width('100%')
    // 与主楼卡同款：内边距 16、圆角 26、卡底同色 → 三张卡视觉上是同一套卡语言
    .padding(Spacing.lg)
    .backgroundColor(Theme.bgCard(this.isDark))
    .borderRadius(26)
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * 本帖数据卡：全部从已加载楼层本地现算，零网络请求。
   * - 参与人数（回复作者去重）——主楼头部只有回复总数，没有人数；
   * - 24h 回复时段分布（24 根等宽柱 + 0/6/12/18/23 轴刻度）；
   * - 最热楼层 Top3（按点赞，点击滚动定位右栏对应楼层）。
   * 纯文字帖也照常显示（不依赖图片），补上相册卡在无图场景的空白。
   */
  @Builder
  SideStatsCard() {
    Column({ space: Spacing.md }) {
      Row({ space: Spacing.sm }) {
        Text('本帖数据')
          .fontSize(fs(16, this.fontScale))
          .fontWeight(FontWeight.Bold)
          .fontColor(Theme.textPrimary(this.isDark))
        Blank()
        Text(`基于已加载 ${this.floors.length} 条`)
          .fontSize(fs(11, this.fontScale))
          .fontColor(Theme.textTertiary(this.isDark))
      }
      .width('100%')

      Row() {
        Text('参与人数')
          .fontSize(fs(13, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
        Blank()
        Text(`${this.sideParticipantCount()} 人`)
          .fontSize(fs(13, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
      }
      .width('100%')

      Column({ space: Spacing.sm }) {
        Row() {
          Text('回复时段')
            .fontSize(fs(12, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
          Blank()
          Text('24 小时')
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
        }
        .width('100%')

        Row({ space: 3 }) {
          ForEach(this.sideBarHeights(), (barH: number, hour: number) => {
            Column() {
              Column()
                .width('100%')
                .height(barH)
                .borderRadius(2)
                // 零值留 3vp 底痕（分割线色），有值才上主题蓝 → 24 根柱恒在，不会塌成断档空白
                .backgroundColor(barH > DETAIL_SIDE_BAR_BASE_H ? Theme.brand() : Theme.divider(this.isDark))
            }
            .layoutWeight(1)
            .height(DETAIL_SIDE_BAR_AREA_H)
            .justifyContent(FlexAlign.End)
          }, (barH: number, hour: number) => `bar_${hour}_${barH}`)
        }
        .width('100%')
        .height(DETAIL_SIDE_BAR_AREA_H)
        .alignItems(VerticalAlign.Bottom)

        Row() {
          Text('0')
            .fontSize(fs(10, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
          Blank()
          Text('6')
            .fontSize(fs(10, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
          Blank()
          Text('12')
            .fontSize(fs(10, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
          Blank()
          Text('18')
            .fontSize(fs(10, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
          Blank()
          Text('23')
            .fontSize(fs(10, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      if (this.sideTopFloors().length > 0) {
        Column({ space: Spacing.xs }) {
          Text('最热楼层')
            .fontSize(fs(12, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
            .width('100%')
            .padding({ bottom: 2 })
          ForEach(this.sideTopFloors(), (floor: FloorItem, rank: number) => {
            this.SideHotFloorRow(floor, rank)
          }, (floor: FloorItem) => `hot_${floor.floorId}`)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
    }
    .width('100%')
    .padding(Spacing.lg)
    .backgroundColor(Theme.bgCard(this.isDark))
    .borderRadius(26)
    .alignItems(HorizontalAlign.Start)
  }

  /** 最热楼层单行：序号 + 点赞数 + 作者（限宽省略）+ 正文摘要（占剩余宽，单行截断） */
  @Builder
  SideHotFloorRow(floor: FloorItem, rank: number) {
    Row({ space: Spacing.sm }) {
      Text(`${rank + 1}`)
        .fontSize(fs(11, this.fontScale))
        .fontColor(Theme.brand())
        .width(12)
        .textAlign(TextAlign.Center)
      Text(`♥ ${floor.likeCount ?? 0}`)
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.brand())
      Text(floor.author)
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textSecondary(this.isDark))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 76 })
      Text(this.floorSnippet(floor))
        .fontSize(fs(12, this.fontScale))
        .fontColor(Theme.textPrimary(this.isDark))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .alignItems(VerticalAlign.Center)
    .onClick(() => this.jumpToSideFloor(floor))
  }

  // ===== 全部图片墙（2026-12-05）=====

  /**
   * 全部图片墙（规范 §4.1 D 类浮层页）：黑底（与看图页同色）+ 沉浸顶栏 + 虚拟化图墙。
   * - 与看图层同属本页页内层：两边开图共用同一套飞行层，进出都是一镜到底；
   * - 顶部 98 透明占位行：图片滚动时从顶栏下方穿过，才会被黑色渐显带吃掉（沉浸）；
   * - 底部让位 = 系统安全区 + 30 呼吸：小白条沉浸，同时最后一行不被压；
   * - Grid + LazyForEach 虚拟化：上百张图不会一次性全部进加载链。
   */
  @Builder
  GalleryWall() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 入场形变的唯一对象：纯黑块（起点 = 触发件实时矩形 → 240ms 膨胀到全屏，圆角 16→0）。
      // 只动纯色块、不动网格：没有内容重排，上百张图也不会掉帧/糊边。
      Column()
        .width(this.galleryBackdropW)
        .height(this.galleryBackdropH)
        .position({ x: this.galleryBackdropX, y: this.galleryBackdropY })
        .borderRadius(this.galleryBackdropR)
        .backgroundColor(Color.Black)
        .hitTestBehavior(HitTestMode.None)
      // 入场/退场期间吃住整屏点击：黑块没铺满、或正在缩回露出帖子页时，都别让手指点到下面
      if (this.galleryEntering || this.galleryExiting) {
        Column()
          .width('100%')
          .height('100%')
          .onClick(() => {
          })
      }
      // 内容层（网格 + 顶栏 + 多选底栏）：延迟 40ms、180ms EaseOut 淡入 + 上浮 8 → 0
      Stack({ alignContent: Alignment.TopStart }) {
      Grid(this.galleryScroller) {
        ForEach(this.gallerySpacerCells(), (col: number) => {
          // Blank 只能挂在 Row/Column/Flex 下，占位用空 Column（透明、无内容）
          GridItem() {
            Column()
              .width('100%')
              .height(GALLERY_TOP_INSET)
          }
        }, (col: number) => `gsp_${col}`)
        LazyForEach(this.galleryDataSource, (url: string, _idx: number) => {
          GridItem() {
            Stack({ alignContent: Alignment.TopEnd }) {
              ThreadGridImage({
                src: url,
                isDark: true,
                onAspect: (aspect: number): void => {
                  if (aspect > 0) {
                    this.gridAspectByUrl.set(url, aspect);
                  }
                }
              })
                .width('100%')
                .height('100%')
              // 多选勾选角标（2026-12-05）：与收藏页编辑态 / 移入分类面板同源的「自绘圆头对勾」
              // —— 22 圆、选中品牌蓝实底 + 白路径勾，未选半透明黑底 + 2vp 白圈；
              // 勾出现走 opacity+scale 0.6 → 1（220ms Friction），与其它页多选观感一致。
              // ⚠️ Path.commands 坐标单位是 px（非 vp），必须 vp2px 换算，否则会缩小并锚在左上角。
              if (this.gallerySelecting) {
                Stack() {
                  if (this.isWallSelected(url)) {
                    Path()
                      .commands(`M${vp2px(6)} ${vp2px(11.6)} L${vp2px(9.8)} ${vp2px(15.3)} L${vp2px(16.2)} ${vp2px(7.4)}`)
                      .width(22)
                      .height(22)
                      .stroke(Color.White)
                      .strokeWidth(2.4)
                      .fillOpacity(0)
                      .strokeLineCap(LineCapStyle.Round)
                      .strokeLineJoin(LineJoinStyle.Round)
                      .transition(
                        TransitionEffect.OPACITY
                          .combine(TransitionEffect.scale({ x: 0.6, y: 0.6 }))
                          .animation({ duration: 220, curve: Curve.Friction })
                      )
                  }
                }
                .width(22)
                .height(22)
                .borderRadius(11)
                .backgroundColor(this.isWallSelected(url) ? Theme.brand() : '#59000000')
                // 未选态用白圈而非灰圈：底是照片，灰圈在亮图上会消失
                .border({ width: 2, color: this.isWallSelected(url) ? Color.Transparent : '#CCFFFFFF' })
                // 亮照片上白圈/蓝圆都要有一层淡阴影才立得住
                .shadow({ radius: 6, color: '#40000000', offsetY: 1 })
                .offset({ x: -6, y: 6 })
              }
            }
            .width('100%')
            // 正方形格子：高显式取 galleryCellSize（aspectRatio 在此组合下不生效，见方法注释）
            .height(this.galleryCellSize())
            // §2.4 radius.grid：大图宫格统一 18；先 clip 再挂点击，按压反馈才随格子形状走
            .borderRadius(Radius.grid)
            .clip(true)
            .id(this.wallCellNodeId(url))
            .onClick(() => {
              if (this.gallerySelecting) {
                this.toggleWallSelection(url);
                return;
              }
              this.openWallImage(url);
            })
            // 长按（规范 §6.4：350ms）：直接进多选并选中这张（用户定稿，不弹中间菜单）；
            // 已在多选态则等同于勾选切换
            .gesture(
              LongPressGesture({ repeat: false, duration: 350 })
                .onAction(() => {
                  if (this.gallerySelecting) {
                    this.toggleWallSelection(url);
                  } else {
                    this.enterWallSelectMode(url);
                  }
                })
            )
          }
        }, (url: string) => this.wallCellNodeId(url))
      }
      .columnsTemplate(this.galleryColumnsTemplate())
      .columnsGap(GALLERY_CELL_GAP)
      .rowsGap(GALLERY_CELL_GAP)
      .width('100%')
      .height('100%')
      .padding({ bottom: this.galleryBottomInset + GALLERY_BOTTOM_BREATH })
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onScroll(() => {
        if (this.morphScrollScope === 'wall') {
          this.updateMorphFollow();
        }
      })
      .onReachEnd(() => {
        // 滑到底：沿用帖子分页继续补楼层 → 新楼层图追加进图墙（append 增量，不重置滚动）
        if (!this.loadingMore && this.hasMoreFloors) {
          this.loadMoreFloors(true);
        }
      })

      this.GalleryTopBar()
      // 多选底栏（图墙栈内，层级高于图墙与顶栏）
      if (this.gallerySelecting) {
        this.GallerySelectBar()
      }
      }
      .width('100%')
      .height('100%')
      .opacity(this.galleryContentOpacity)
      .translate({ y: this.galleryContentDy })
      // 淡入期间内容不可点（opacity 0 仍参与命中，必须显式禁用）
      .enabled(!this.galleryEntering)
    }
    .width('100%')
    .height('100%')
    // 底色交给「黑块」承担：整层不能自带黑底，否则膨胀观感被全屏黑盖住
    .backgroundColor(Color.Transparent)
    // 上下两端都沉浸：黑底（黑块）铺到状态栏与手势条之下
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    // 退场整层淡出（180ms EaseIn）；进场由黑块膨胀 + 内容错帧负责
    .opacity(this.galleryFade)
  }

  /**
   * 图墙顶栏（标准档 98 = 44 让位 + 44 钮行 + 10 呼吸）：
   * - 黑色渐显带 88：图片滚到顶栏区渐隐进黑里，不是硬切；
   * - 返回圆钮 44（规范 §4.4）：材质与看图页控制钮同款兜底玻璃（body 内自绘浮层拿不到官方材质）；
   * - 外层与 Row 都 hitTest None：只豁免自身，返回钮（子节点）仍可点，空白区可点穿到图墙滚动。
   */
  @Builder
  GalleryTopBar() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column()
        .width('100%')
        .height(88)
        .linearGradient({
          direction: GradientDirection.Bottom,
          colors: [
            [Color.Black, 0.0],
            ['#00000000', 1.0]
          ]
        })
        .hitTestBehavior(HitTestMode.None)
      if (this.gallerySelecting) {
        // 多选态顶栏：取消 / 已选 N 张 / 全选
        Row() {
          Text('取消')
            .fontSize(fs(15, this.fontScale))
            .fontColor(Color.White)
            .height(44)
            .padding({ left: 4, right: 8 })
            .onClick(() => { this.exitWallSelectMode(); })
          Text(`已选 ${this.gallerySelected.length} 张`)
            .fontSize(fs(16, this.fontScale))
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.isWallAllSelected() ? '取消全选' : '全选')
            .fontSize(fs(15, this.fontScale))
            .fontColor(Color.White)
            .height(44)
            .padding({ left: 8, right: 4 })
            .onClick(() => { this.toggleWallSelectAll(); })
        }
        .width('100%')
        .height(44)
        .padding({ left: Spacing.lg, right: Spacing.lg })
        .margin({ top: 44 })
        .alignItems(VerticalAlign.Center)
        .hitTestBehavior(HitTestMode.Transparent)
      } else {
        Row({ space: Spacing.sm }) {
          // 返回钮：与看图页控制钮同一写法（Stack + onClick，预览页已验证可用；
          // 早前用 Button() 承载 SymbolGlyph 在图墙上点按无响应）
          Stack() {
            SymbolGlyph($r('sys.symbol.chevron_left'))
              .fontColor([Color.White])
              .fontSize(fs(24, this.fontScale))
          }
          .width(44)
          .height(44)
          .borderRadius(Radius.full)
          .backgroundColor(Theme.glassControlSolid(true))
          .border({ width: 0.5, color: Theme.glassControlLine(true) })
          .shadow({ radius: 12, color: '#40000000', offsetY: 2 })
          .clip(true)
          .accessibilityText('返回')
          .onClick(() => { this.closeGallery(); })
          Text(`全部图片 · ${this.collectAllImages().length} 张`)
            .fontSize(fs(16, this.fontScale))
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Blank()
        }
        .width('100%')
        .height(44)
        .padding({ left: Spacing.lg, right: Spacing.lg })
        .margin({ top: 44 })
        .alignItems(VerticalAlign.Center)
        // Transparent：自身与子节点都参与命中，但不阻塞兄弟（下方图墙仍可滚动/点按）
        .hitTestBehavior(HitTestMode.Transparent)
      }
    }
    .width('100%')
    .height(98)
    .zIndex(2)
    .hitTestBehavior(HitTestMode.Transparent)
  }

  /**
   * 多选底栏：悬浮玻璃条（黑底版），左「已选 N 张 / 正在保存 x/y」，右「保存」
   * （系统安全控件：点击才拿到图库临时授权，长按/程序调用拿不到）。
   * 外层全屏 Column 只做底部对齐 + hitTest None → 空白区不挡图墙滚动与勾选。
   */
  @Builder
  GallerySelectBar() {
    Column() {
      Row({ space: Spacing.md }) {
        Text(this.gallerySaving
          ? `正在保存 ${this.gallerySaveDone}/${this.gallerySaveTotal}`
          : `已选 ${this.gallerySelected.length} 张`)
          .fontSize(fs(14, this.fontScale))
          .fontColor(Color.White)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (this.gallerySaving) {
          LoadingProgress()
            .width(18)
            .height(18)
            .color(Color.White)
        }
        SaveButton({
          icon: SaveIconStyle.FULL_FILLED,
          text: SaveDescription.SAVE,
          buttonType: ButtonType.Capsule
        })
          .enabled(!this.gallerySaving && this.gallerySelected.length > 0)
          .onClick(async (_event: ClickEvent, result: SaveButtonOnClickResult) => {
            if (result !== SaveButtonOnClickResult.SUCCESS) {
              this.getUIContext().getPromptAction().showToast({ message: '未获得保存授权，请重试' });
              return;
            }
            await this.saveWallSelected();
          })
      }
      .width('100%')
      .height(60)
      .padding({ left: Spacing.lg, right: Spacing.lg })
      .backgroundColor('#E61B1E24')
      .borderRadius(30)
      .border({ width: 0.5, color: '#33FFFFFF' })
      .shadow({ radius: 16, color: '#66000000', offsetY: 4 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .padding({ left: Spacing.lg, right: Spacing.lg, bottom: this.galleryBottomInset + GALLERY_BOTTOM_BREATH })
    .justifyContent(FlexAlign.End)
    .hitTestBehavior(HitTestMode.None)
  }

  // ===== 平板适配 §4.9（2026-09-13 错位修复二：弃 WaterFlow+sections，改列内独立堆叠）=====

  /**
   * 楼层区（多列 / 单列统一入口）：
   * - 多列档：三列「列内独立堆叠」Row（`i % 3` 交替分桶）—— 瀑布流的观感本质（无行内对齐留白），
   *   但不依赖 `WaterFlowSections`（真机两轮复现段计数与 ForEach 展开的竞态：FlowItem 内容按全宽
   *   测量却被按三列摆放 → 卡片重叠 / 内容跨列溢出，无法可靠修复，故弃用）。
   * - 单列档（手机 / 窄窗）：原 `ForEach` 逐像素回归。
   * `.id('floor_' + floorId)` 与高亮底必须**随卡进列** —— 楼层定位靠它取几何（列内 `width('100%')`
   * 引用列宽，约束链完整，不存在 WaterFlow 段排放的宽度歧义）。
   */
  /**
   * 单列楼层 List 渲染（2026-12-07 A 方案：系统虚拟化）。
   * 与 Scroll + ForEach 的差别：List 只创建「可见区 + cachedCount」的 ListItem，离屏项不参与
   * 绘制、滚动时不重绘全量；楼层增删走 LazyForEach 增量通知。因此不再需要楼层窗口化
   * （floorWinStart/End）、分帧挂载（mountedFloorCount）与占位块——「窗口追不上露灰块」
   * 与「每帧重渲染 20 层」两个问题从根上消失。
   */
  @Builder
  FloorList() {
    List({ scroller: this.scroller, space: Spacing.md }) {
      ListItem() {
        Column().width('100%').height(98)
      }
      ListItem() {
        this.PostHeader()
      }
      if (this.floorsReady) {
        ListItem() {
          this.ReplySectionHeader()
        }
        // 2026-12-07（楼层「滑到才出现」根治）：楼层卡构建约 20ms，预创建不足时下一层会等到
        // 「即将进视口」才建，表现为边缘「跳出来」。预创建统一由外层 List 的 cachedCount(12) 承担
        //（LazyForEach 的 cachedCount 在当前 SDK 需要 LazyForEachOptions 对象，用 List 层即可）。
        // 2026-12-07（点赞无反应根治）：key 必须包含点赞态与楼中楼指纹——
        // LazyForEach 的 key 不变时节点会被复用且不重跑 item builder（UI 停留在旧赞数）。
        LazyForEach(this.floorDataSource, (floor: FloorItem) => {
          ListItem() {
            this.FloorCardItem(floor)
          }
        }, (floor: FloorItem) => {
          // 2026-12-07（头像闪烁根治）：key 必须包含「楼中楼点赞指纹」——
          // 否则单点 updateItem（onDataChange）在 key 未变时会被框架复用旧节点、界面不刷新，
          // 当初为绕开这一点只能整表 setData，而整表 reload 会重建全部可见卡 → 头像闪一下。
          // 指纹用**整数累加**（无字符串分配）：千楼帖整表 reload 重算全部 key 也只要 ~0.1ms。
          let fp: number = 0;
          const cs: CommentItem[] | undefined = floor.comments;
          if (cs !== undefined) {
            for (const c of cs) {
              fp = (fp * 31 + (c.likeCount ?? 0) + (c.isLiked === true ? 1000 : 0)) | 0;
            }
          }
          return `${floor.floorId}_${floor.floor}_${floor.isLiked ? 1 : 0}_${floor.likeCount ?? 0}_${floor.commentsTotal ?? 0}_${cs?.length ?? 0}_${fp}`;
        })
        ListItem() {
          this.FooterSentinel()
        }
        // 2026-12-07（List 底部裁剪根治）：底部让位必须做成「内容项」，不能用 List 的 padding——
        // List 的 padding 是裁剪区（内容滚进 padding 区就被裁掉），Scroll 的 padding 才是内容外边距。
        // 之前用 padding(bottom:160) 导致「内容在底栏上方 160vp 处就消失、仿佛那里是屏幕底」。
        ListItem() {
          Column().width('100%').height(160)
        }
      }
    }
    .width('100%')
    .height('100%')
    // 2026-12-07：预创建项数由 floorCachedCount 驱动（浏览期 12 项约 4~5 屏，保证「下一层跟着
    // 屏幕边缘出现」；退场时降到 0，finalize 只销毁可见项）。
    .cachedCount(this.floorCachedCount)
    .scrollBar(BarState.Off)
    // 只保留水平内边距；bottom 让位由末尾 160vp 空白 ListItem 承担（List 的 padding 会裁内容）
    .padding({ left: Spacing.lg, right: Spacing.lg })
    .edgeEffect(EdgeEffect.Spring)
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      this.detailViewportH = newValue.height as number;
    })
    .onReachEnd(() => {
      this.resetImmersive();
      this.revealLoadHintOnReachEnd();
      if (!this.loadingMore && this.hasMoreFloors) {
        this.loadMoreFloors();
      }
    })
    .onScrollStop(() => {
      this.enrichVisibleSubPostLikes();
    })
    .id('thread_scroll_content')
    .onScroll((xOffset: number, yOffset: number) => {
      this.onDetailScroll(xOffset, yOffset);
      this.onDetailScrollPrefetch();
    })
    .clip(false)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .overlay(this.TopFadeBand(), { align: Alignment.Top })
    .backgroundColor(Theme.bg(this.isDark))
    .opacity(this.contentOpacity)
    .translate({ y: this.contentTranslateY })
  }

  @Builder
  FloorColumnsBlock() {
    if (this.replyColumns() > 1) {
      // ===== 2026-12-13 甲方案（多列「加载更多不上屏」根治）=====
      // 旧实现让「列」本身成为 ForEach 项，由列 key 承担刷新职责，两条路都是错的：
      //   key 含 col.length → 每补挂 2 层整列十几张卡销毁重建（单步 150~200ms，一页 2~3 秒连续重帧）；
      //   key 不含长度   → ForEach 复用旧子树、内层 ForEach 不执行 → 新楼层永远不显示
      //（实测：detailContentH 恒 1912，而 floors 29→284、mounted 6→284、lens 3,3→141,143）。
      // 现改为「列是静态结构、卡片才是 ForEach 项」：列容器不参与 diff，key 只认楼层
      // → 新楼层必然新建、老卡必然复用；渲染范围交给窗口 [winStart, winEnd)，
      // 且数据源直接用全量 floors（与 mounted 前缀解耦，从根上消除「前缀没推进 → 不显示」）。
      Row({ space: Spacing.md }) {
        this.FloorColumn(0)
        this.FloorColumn(1)
        if (this.replyColumns() >= 3) {
          this.FloorColumn(2)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
    } else {
      // 单列档：卡片间距收紧到 Spacing.sm(8)。外层通栏 Column 的 space=md(12) 本是给主楼 / 表头 /
      // 哨兵之间用的，单列时 ForEach 直接展开会被它一并套用 → 楼层卡之间偏松（2026-09-18 真机反馈）。
      // 此处独立容器给 sm，只影响单列卡间距；表头 / 哨兵与外层的间距（12）不变，多列档列内间距（md）不变。
      Column({ space: Spacing.sm }) {
        // P4：单列同样只渲染挂载前缀
        // 2026-12-05 分块渲染：外层按块 ForEach（未变化块复用引用，ForEach 跳过该子树），
        // 内层按块内挂载截断渲染 —— 加载更多不再整表遍历几百条 key（长帧日志 AceForEach×571）。
        // 块间/块内间距同为 sm，视觉与改前连续排列完全一致。
        ForEach(this.floorChunks, (chunk: FloorItem[], ci: number) => {
          Column({ space: Spacing.sm }) {
            // 2026-12-06 楼层窗口化：idx < floorWinStart 的已卸载楼层渲染为实测高度占位，
            // 真卡只保留窗口 [floorWinStart, mountedFloorCount)——退出销毁量与帖内滑动量解耦。
            // 占位必须挂 'floor_' + floorId 锚点 id：卸载后窗口首层就是占位，无 id 则窗口几何探测
            // （floorWinCheck 的 getRectangleById）失效 → 回挂永不触发 → 回滑见空白、滑回窗口内才恢复
            // → 「楼层消失又出现、来回滑来回闪」；骨架灰底让占位区呈「加载中」而非「楼层消失」。
            ForEach(this.floorChunkItems(ci, chunk), (floor: FloorItem, li: number) => {
              if (ci * DETAIL_FLOOR_RENDER_CHUNK + li >= this.floorWinStart
                && ci * DETAIL_FLOOR_RENDER_CHUNK + li < this.floorWinEnd) {
                this.FloorCardItem(floor)
              } else {
                Column()
                  .id('floor_' + floor.floorId)
                  .width('100%')
                  .height(this.floorHeightOf(floor))
                  .backgroundColor(this.isDark ? '#1B2430' : '#EDF1F5')
                  .borderRadius(26)
              }
            }, (floor: FloorItem) => `${floor.floorId}_${floor.floor}`)
          }
          .width('100%')
        }, (chunk: FloorItem[], ci: number) => {
          // 块身份 = 序号 + 整表纪元（2026-12-06 修正）：
          // 2026-12-05 为修「加载更多顿挫」把 key 缩成纯序号（内容变化不重建），代价是
          // **整表换血但块数不变**时界面整页冻结（切正序/倒序、只看楼主块数恰好相同时，
          // 数据已换、画面一张不重画 —— 真机实测与此前"切了没反应"的根因）。
          // 纪元只在 applyDetailResult（整表替换）时 +1：换表 → 块重建、顺序当帧正确；
          // 追加（loadMoreFloors）纪元不变 → 尾块仍然稳定，顿挫修复效果保留。
          return `fc_${this.floorEpoch}_${ci}`;
        })
        }
        .width('100%')
    }
  }

  /**
   * 多列中的一列（2026-12-13 甲方案）：静态容器 + 卡片级 ForEach。
   *
   * 两个必须遵守的约束：
   * 1) `@Builder` 传参是**值语义**，状态变化不会刷新参数 —— 所以只传常量 colIdx，
   *    数据必须在内部读 `this.*`（依赖追踪才成立）。把分桶数组当参数传会导致列内永不刷新。
   * 2) 分桶输入用**全量 floors**（不是 mounted 前缀）：窗口 [floorWinStart, floorWinEnd) 才是渲染范围，
   *    这样「数据到达但前缀没推进」「追加后前缀推进了但列没重建」两类问题都不可能发生。
   */
  @Builder
  FloorColumn(colIdx: number) {
    Column({ space: Spacing.md }) {
      ForEach(this.floorColumnsData(this.floors)[colIdx] ?? [],
        (cell: ColCell) => {
          if (cell.idx >= this.floorWinStart && cell.idx < this.floorWinEnd) {
            this.FloorCardItem(cell.floor)
          } else {
            // 窗口外占位：高度取实测（从未挂载过则结构估算），并挂 floor_ 锚点供窗口几何探测。
            // 2026-12-13（甲方案二轮）：底色改为主题背景（原来是骨架灰块）——多列窗口靠补齐泵
            // 保证视口内始终是真卡，占位只在视口外短暂存在，用背景色让它「看不见」而不是显眼灰块。
            Column()
              .id('floor_' + cell.floor.floorId)
              .width('100%')
              .height(this.floorHeightOf(cell.floor))
              .backgroundColor(Theme.bg(this.isDark))
          }
        }, (cell: ColCell) => {
          // key 必须带「窗口内 / 窗口外」状态位：占位与真卡是两种节点，窗口推进时只有换 key 才会重建；
          // 只用 floorId 的话 ForEach 认为该楼层没变 → 占位永远不会变成真卡（本 bug 的同类陷阱）。
          const inWin: boolean = cell.idx >= this.floorWinStart && cell.idx < this.floorWinEnd;
          return `${cell.floor.floorId}_${cell.floor.floor}_${inWin ? 'r' : 'p'}`;
        })
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * 楼层分桶（方案 B「带滞回的最短列」，2026-09-14）：默认按 `i % 列数` 轮转（保序观感），
   * 仅当轮转目标列与最短列的估算高差 > `DETAIL_COL_BALANCE_THRESHOLD`（≈一张短卡高）时
   * 改投最短列补位 —— 连续一列短卡 / 一列长卡时列尾差被钳回一卡以内，且穿插次数最少。
   * 高度为**确定性估算**（正文行数 + 图片宫格行 + 楼中楼条 + 固定件），同步可算、无测量循环；
   * 分桶是前缀稳定贪心：翻页追加时从头重算，旧卡落列不变（不跳位），定位 / 高亮 id 随卡走零改动。
   *
   * 2026-12-13（甲方案）：输出 ColCell（带全局序号）供窗口过滤；**不要给返回值做跨帧缓存** ——
   * 窗口变化时 ForEach 必须重新 diff 才能把占位换成真卡，若返回同一数组引用可能直接跳过。
   * O(楼层数) 的估算在几百层量级是微秒级，每帧算 2~3 遍可忽略。
   */
  private floorColumnsData(list: FloorItem[]): ColCell[][] {
    const cols: number = Math.max(1, this.replyColumns());
    const buckets: ColCell[][] = [];
    const heights: number[] = [];
    for (let c = 0; c < cols; c++) {
      buckets.push([]);
      heights.push(0);
    }
    const colWidth: number = this.multiColWidth(cols);
    for (let i = 0; i < list.length; i++) {
      let target: number = i % cols;
      let shortest: number = 0;
      for (let c = 1; c < cols; c++) {
        if (heights[c] < heights[shortest]) {
          shortest = c;
        }
      }
      if (heights[target] - heights[shortest] > DETAIL_COL_BALANCE_THRESHOLD) {
        target = shortest;
      }
      // 记录全局楼层序号：窗口过滤必须按全局 idx（桶内下标每列重置，比对会错位）
      buckets[target].push({ floor: list[i], idx: i });
      heights[target] += this.estimateFloorCardHeight(list[i], colWidth) + Spacing.md;
    }
    // [LMD] 诊断（临时）：分桶 + 窗口快照（仅在 floors/窗口变化时输出一行，避免每帧刷屏）
    if (cols > 1) {
      const lmdKey: string = `${this.floors.length}_${this.floorWinStart}_${this.floorWinEnd}`;
      if (this.lmdColKey !== lmdKey) {
        this.lmdColKey = lmdKey;
        const real: number = buckets.reduce((s: number, b: ColCell[]): number =>
          s + b.filter((c: ColCell): boolean => c.idx >= this.floorWinStart && c.idx < this.floorWinEnd).length, 0);
        hilog.info(0x0000, 'LMD',
          'colRender cols=%{public}d floors=%{public}d mounted=%{public}d lens=%{public}s win=[%{public}d,%{public}d) real=%{public}d',
          cols, this.floors.length, this.mountedFloorCount,
          buckets.map((b: ColCell[]): string => `${b.length}`).join(','),
          this.floorWinStart, this.floorWinEnd, real);
      }
    }
    return buckets;
  }

  /**
   * 楼层卡估算高（vp，仅供列均衡分桶，不求像素准只求相对准）：
   * 头部 / 底部 / 卡内留白取常数 128；正文 = 行数 × 26（行高）+ 8（每行字数 ≈ 列宽 / 16 字号）；
   * 图片宫格 = 显式总高（行 × 格高〔gridCellHeight()〕+ 间隙，与渲染同式）；楼中楼预览条 40。
   * 各卡共享同一底数，常数误差在「列高差」里互相抵消。
   */
  private estimateFloorCardHeight(floor: FloorItem, colWidth: number): number {
    let h: number = 128;
    const text: string = floor.contentText ?? '';
    if (text.length > 0) {
      const charsPerLine: number = Math.max(8, Math.floor(colWidth / 16));
      h += Math.min(Math.ceil(text.length / charsPerLine), 20) * 26 + 8;
    }
    const imgRows: number = Math.ceil((floor.images ?? []).length / 3);
    if (imgRows > 0) {
      h += imgRows * this.gridCellHeight() + (imgRows - 1) * 6 + 12;
    }
    if ((floor.comments ?? []).length > 0 || (floor.commentsTotal ?? 0) > 0) {
      // 楼中楼区估算高度：链接态 40→22、无链接态 40→22（容器 bottom 0 + 末条评论 bottom 0），同步校准跳楼定位预估
      h += 22;
    }
    return h;
  }

  /** 单张楼层卡（含定位锚点 id 与高亮底，竖屏 / 横屏 / 单列 / 多列共用同一份包装） */
  @Builder
  FloorCardItem(floor: FloorItem) {
    Column() {
      this.FloorCard(floor)
    }
    .id('floor_' + floor.floorId)
    .width('100%')
    .backgroundColor(this.highlightFloorId === floor.floorId ? (this.isDark ? '#1A3173FF' : '#1A3173FF') : Color.Transparent)
    // 高亮底色层：圆角必须与楼层卡（26）一致，否则高亮时外角会露出直角/小圆角
    .borderRadius(this.highlightFloorId === floor.floorId ? 26 : 0)
    .clip(true)
    // 2026-12-06 楼层窗口化：实测高度回填（卸载后的占位用它，回滑零跳变）
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      this.recordFloorHeight(floor.floorId, newValue.height as number);
    })
  }

  /**
   * 触底哨兵（通栏普通节点）：四态条件渲染（2026-09-19 无感翻页改造）。
   * 已回归 Scroll + Column 结构，无 WaterFlow 段计数约束，可自由条件渲染。
   *
   * 折中口径：后台预取路径（滚动预取）**先静默** —— 不转圈、不显字，只保留固定高度占位，
   * 超过 DETAIL_LOAD_HINT_DELAY 仍未返回才浮出 loading；用户显式路径（触底 / 点重试）立即浮出。
   * 三态统一 DETAIL_FOOTER_SENTINEL_H 等高：内容追加时视口不发生位移，滚动不抽搐。
   */
  @Builder
  FooterSentinel() {
    Column() {
      if (this.hasMoreFloors) {
          Column() {
            // 2026-12-05 无感形态定稿：分帧挂载期间不再强制转圈（块 key 稳定化后追加无顿挫，
            // 转圈失去意义）。回到原三态 —— 正常路径（预取命中秒接）全程无感，
            // 仅网络超过 DETAIL_LOAD_HINT_DELAY 仍未返回才浮出转圈（慢网/断网兜底）。
            if (this.loadingHintVisible) {
              Row({ space: 8 }) {
                LoadingProgress()
                  .width(20)
                  .height(20)
                  .color(Theme.textSecondary(this.isDark))
                Text('正在加载更多回复...')
                  .fontSize(fs(13, this.fontScale))
                  .fontColor(Theme.textSecondary(this.isDark))
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
            } else if (this.loadMoreFailed) {
              Button('加载失败，点击重试')
                .fontSize(fs(13, this.fontScale))
                .fontColor(Theme.brand())
                .backgroundColor(Color.Transparent)
                .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                .onClick(() => { this.loadMoreFloors(); })
            }
            // 静默态（后台预取在途且未超时）：不显形、不转圈，仅留等高占位
          }
          .width('100%')
          .height(DETAIL_FOOTER_SENTINEL_H)
          .justifyContent(FlexAlign.Center)
        } else if (this.floors.length > 0) {
          // 与加载态统一等高：最后一批追加完成时哨兵高度不变，视口零位移
          Text('— 已经到底啦 —')
            .fontSize(fs(12, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
            .width('100%')
            .height(DETAIL_FOOTER_SENTINEL_H)
            .textAlign(TextAlign.Center)
        }
      }
      .width('100%')
  }

  // 单个楼层卡片：楼层头部 + 正文 + 图片九宫格 + 楼中楼预览
  // ForEach key = floorId_floor，稳定复用节点；楼层数据变化由 @State floors 驱动整楼重绘。
  @Builder
  FloorCard(floor: FloorItem) {
    Column({ space: Spacing.sm }) {
      // 楼层头部
      Row({ space: Spacing.sm }) {
        this.Avatar(floor.authorAvatar ?? '', floor.author, 36, floor.authorId ?? '')
        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Text(floor.author || '贴吧用户')
              .fontSize(fs(14, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Theme.textPrimary(this.isDark))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .onClick(() => {
                this.openUserProfile(floor.authorId ?? '', floor.author);
              })
            // 等级徽章
            if (floor.level !== undefined) {
              Text(`${floor.level}`)
                .fontSize(fs(10, this.fontScale))
                .fontColor(Color.White)
                .fontWeight(FontWeight.Bold)
                .backgroundColor(Theme.levelColor(floor.level ?? 0))
                .borderRadius(Radius.sm)
                .padding({ left: 5, right: 5, top: 1, bottom: 1 })
            }
            // 楼主标签
            if (floor.isAuthor) {
              Text('楼主')
                .fontSize(fs(10, this.fontScale))
                .fontColor(Color.White)
                .backgroundColor(Theme.brand())
                .borderRadius(Radius.sm)
                .padding({ left: 6, right: 6, top: 1, bottom: 1 })
            }
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          // 时间 · 楼层 · IP —— 左对齐与用户名对齐
          Row({ space: 0 }) {
            Text(this.formatFloorTime(floor.createTime))
              .fontSize(fs(11, this.fontScale))
              .fontColor(Theme.textSecondary(this.isDark))
            if (floor.floor > 0) {
              Text(` · 第${floor.floor}楼`)
                .fontSize(fs(11, this.fontScale))
                .fontColor(Theme.textSecondary(this.isDark))
            }
            if (floor.ipLocation && floor.ipLocation.length > 0) {
              Text(` · 来自${floor.ipLocation}`)
                .fontSize(fs(11, this.fontScale))
                .fontColor(Theme.textTertiary(this.isDark))
            }
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
        }
        .layoutWeight(1)
        Blank()

        // 楼层点赞按钮 — 使用 Button 组件确保点击可靠
        Button({ type: ButtonType.Circle }) {
          Row({ space: 3 }) {
            SymbolGlyph($r('sys.symbol.heart'))
              .fontSize(fs(18, this.fontScale))
              .fontColor([(floor.isLiked ?? false) ? $r('sys.color.icon_emphasize') : $r('sys.color.icon_secondary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .hitTestBehavior(HitTestMode.None)
            Text(`${floor.likeCount ?? 0}`)
              .fontSize(fs(12, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor((floor.isLiked ?? false) ? $r('sys.color.icon_emphasize') : $r('sys.color.font_secondary'))
              .hitTestBehavior(HitTestMode.None)
          }
          .hitTestBehavior(HitTestMode.None)
        }
        .width(56)
        .height(36)
        .backgroundColor(Color.Transparent)
        .onClick(() => { this.toggleFloorLike(floor); })
      }
      .width('100%')
      .hitTestBehavior(HitTestMode.Transparent)

      // 正文（onTap：楼层整卡点击方案的补全——copyOption Text 吞单击，点文字需显式回调）
      this.RichTextContent(floor.fragments ?? [], floor.contentText, fs(16), Theme.textPrimary(this.isDark), 26, `floor_${floor.floorId}`,
        (): void => {
          this.openReplyPanel('', `${floor.floor > 0 ? floor.floor : ''}`, floor.floorId ?? '', floor.author ?? '');
        })

      if (floor.images.length > 0) {
        // 列内楼层卡：capMaxWidth=true（2026-09-16 拍板「宫格图片不要拉伸」——平板 2 列后列宽 ≈494 > 336，
        // 跟随列宽会把宫格拉宽、格宽 164 vs 格高 120 横向拉伸；封顶 336 后格宽 108/格高 120 ≈ 手机档比例。
        // 3 列 / 单列档列宽 ≤ 336 封顶不生效逐像素不变；楼层卡根 Column 已 alignItems Start → 限宽后靠左）
        this.ImageGrid(floor.images, true, false)
      }
      if ((floor.comments ?? []).length > 0 || (floor.commentsTotal ?? 0) > 0) {
        this.CommentList(floor.comments ?? [], floor.commentsTotal ?? (floor.comments ?? []).length, floor.commentsHasMore === true, floor.floorId, floor.floor)
      }
    }
    .width('100%')
    .padding(Spacing.lg)
    .backgroundColor(Theme.bgCard(this.isDark))
    // 卡片圆角 26：与楼主卡、首页 ThreadCard 统一（不借用全局令牌 Radius.lg）
    .borderRadius(26)
    .alignItems(HorizontalAlign.Start)
    // 楼层整卡点击 = 回复该楼层（P3.13：与楼中楼评论整卡同逻辑，「回复」按钮已删）——
    // 子组件（头像/作者名/点赞/图片/楼中楼评论卡）各有 onClick 命中最深层不冒泡 → 各归各；
    // 正文文字走 RichTextContent 的 onTap（copyOption Text 吞单击，见该 builder 注释）
    .onClick(() => {
      this.openReplyPanel('', `${floor.floor > 0 ? floor.floor : ''}`, floor.floorId ?? '', floor.author ?? '');
    })
  }

  @Builder
  CommentList(comments: CommentItem[], total: number = comments.length, hasMore: boolean = false, parentPid: string = '', parentFloor: number = 0) {
    Column({ space: 8 }) {
      Text(`${total} 条楼中楼回复`)
        .fontSize(fs(13, this.fontScale))
        .fontColor(Theme.textTertiary(this.isDark))
        // 标题文字水平居中显示
        .width('100%')
        .textAlign(TextAlign.Center)
      ForEach(comments, (comment: CommentItem, commentIndex: number) => {
        Column() {
          Stack({ alignContent: Alignment.TopEnd }) {
            // 整卡内容行点击 = 回复该条评论（A2 整卡方案）：子组件（头像/作者名/图片格）各有
            // 自己的 onClick，命中最深层后不冒泡 → 各归各；时间行/正文的独立 onClick 已统一收拢到这里
            Row({ space: Spacing.sm }) {
              // 头像使用与主楼层一致的 36vp，保证左右绝对对齐
              this.Avatar(comment.authorAvatar ?? '', comment.author, 36, comment.authorId ?? '')
              Column({ space: 4 }) {
                // 作者行：名称 + 等级徽章 + 楼主标签（与主楼层样式完全对齐）
                Row({ space: 6 }) {
                  Text(comment.author || '贴吧用户')
                    .fontSize(fs(14, this.fontScale))
                    .fontWeight(FontWeight.Medium)
                    .fontColor(Theme.textPrimary(this.isDark))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .onClick(() => {
                      this.openUserProfile(comment.authorId ?? '', comment.author);
                    })
                  if ((comment.level ?? 0) > 0) {
                    Text(`${comment.level}`)
                      .fontSize(fs(10, this.fontScale))
                      .fontColor(Color.White)
                      .fontWeight(FontWeight.Bold)
                      .backgroundColor(Theme.levelColor(comment.level ?? 0))
                      .borderRadius(Radius.sm)
                      .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                  }
                  if (comment.isAuthor) {
                    Text('楼主')
                      .fontSize(fs(10, this.fontScale))
                      .fontColor(Color.White)
                      .backgroundColor(Theme.brand())
                      .borderRadius(Radius.sm)
                      .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                  }
                }
                .width('100%')
                .justifyContent(FlexAlign.Start)
                // 时间 · 楼中楼号（A2：回复触发统一挂在整卡内容行上，见下方 Row.onClick）
                Row({ space: 0 }) {
                  Text(this.formatFloorTime(comment.createTime))
                    .fontSize(fs(11, this.fontScale))
                    .fontColor(Theme.textSecondary(this.isDark))
                  if ((comment.floor ?? 0) > 0) {
                    Text(` · 楼${comment.floor}`)
                      .fontSize(fs(11, this.fontScale))
                      .fontColor(Theme.textSecondary(this.isDark))
                  }
                }
                .width('100%')
                .justifyContent(FlexAlign.Start)
                // 正文（纯图回复去冒号头后无文本片段，整体跳过避免「（无文字内容）」兜底）
                // A2 整卡方案补全：传 onTap → 单击文字也触发回复（copyOption Text 会吞单击，见 RichTextContent 注释）
                if ((comment.fragments ?? []).length > 0 || (comment.content ?? '').length > 0) {
                  this.RichTextContent(comment.fragments ?? [], comment.content || '（无文字内容）', fs(16), Theme.textPrimary(this.isDark), 26, `cmt_${parentPid}_${comment.commentId}`,
                    (): void => {
                      this.openReplyPanel('', `${parentFloor}`, parentPid, comment.author, comment.authorId ?? '', comment.commentId);
                    })
                }
                if ((comment.images ?? []).length > 0) {
                  // 同楼层卡：宫格 336 封顶防平板 2 列列宽拉伸（容器已 alignItems Start）
                  // singlePreview=true：楼中楼图点开单张预览，不进主图流（2026-09-20 预览解耦）
                  this.ImageGrid(comment.images ?? [], true, true, comment.imageOrigins ?? [])
                }
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
            // 整卡点击 = 回复该条评论（取证日志：排查"点了没反应"复发时看这里）
            .onClick(() => {
              hilog.info(0x0000, 'ReplySheetDbg', 'cardReply tap pid=%{public}d author=%{public}s',
                parentPid.length, comment.author ?? '');
              this.openReplyPanel('', `${parentFloor}`, parentPid, comment.author, comment.authorId ?? '', comment.commentId);
            })
            // 楼中楼点赞按钮：浮在右上角、不占行内宽度，使正文右边缘与主楼层正文右边缘对齐。
            Button({ type: ButtonType.Circle }) {
              Row({ space: 3 }) {
                SymbolGlyph($r('sys.symbol.heart'))
                  .fontSize(fs(18, this.fontScale))
                  .fontColor([(comment.isLiked ?? false) ? $r('sys.color.icon_emphasize') : $r('sys.color.icon_secondary')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .hitTestBehavior(HitTestMode.None)
                // 始终显示点赞数，即使为 0，与主楼层保持一致
                Text(`${comment.likeCount ?? 0}`)
                  .fontSize(fs(12, this.fontScale))
                  .fontWeight(FontWeight.Medium)
                  .fontColor((comment.isLiked ?? false) ? $r('sys.color.icon_emphasize') : $r('sys.color.font_secondary'))
                  .hitTestBehavior(HitTestMode.None)
              }
              .hitTestBehavior(HitTestMode.None)
            }
            .width(56)
            .height(36)
            .backgroundColor(Color.Transparent)
            .onClick(() => { this.toggleCommentLike(parentPid, comment); })
          }
          .width('100%')
          // 左右 padding 清零，实现内部Row元素与主楼层Row元素左右绝对对齐
          // 无链接卡（total<=3）的最后一条评论 padding-bottom 收 0：卡底留空 = 楼层卡 padding(16)，与顶部一致；
          // 非最后一条或链接卡（total>3，间距由容器 space 8 提供）保持 8 不变
          .padding({ left: 0, right: 0, top: 8, bottom: (total > 3 || (commentIndex ?? 0) < comments.length - 1) ? 8 : 0 })
          // 评论分隔线：非最后一条时显示，左边距=头像36+space8=44vp，与正文左边缘对齐
          if ((commentIndex ?? 0) < comments.length - 1) {
            Divider()
              .vertical(false)
              .strokeWidth(0.5)
              .color(Theme.divider(this.isDark))
              .opacity(0.5)
              .margin({ left: 44, right: 8 })
          }
        }
        .width('100%')
      }, (comment: CommentItem, commentIndex: number) => `${comment.commentId}_${comment.isLiked ? 1 : 0}_${comment.likeCount ?? 0}_${commentIndex ?? 0}`)
      if (total > 3) {
        Row() {
          Blank()
          // 文字链按压反馈（2026-12-07）：原 Button 写法只设普通属性，但 Button 内置按压态
          // （灰底 + 投影 + 胶囊内边距）优先级高于普通属性，按下时会把透明底与几何全部顶掉，
          // 表现为一块外扩的带阴影灰胶囊。改用 Text + 自绘按压态：几何完全自控、无任何内置按钮样式。
          // （A 方案的 stateStyles 已被 SDK 排除：每态只允许 1 个属性，且属性值含 this 三元表达式时
          //   ets-loader 变换器崩溃 00308018 "Node must have a real position"。）
          Text(this.openingSubPost ? '正在打开楼中楼' : '查看更多楼中楼')
            .fontSize(fs(12, this.fontScale))
            .fontColor(Theme.brand())
            .enabled(!this.openingSubPost)
            // 上下保持原几何（top 2 / bottom 0）：链接下沿到卡底由楼层卡 padding(Spacing.lg) 单层承担，与顶部用户名行上方留空(16)一致
            // 左右各留 6vp：按压底贴住文字但不挤压字形（0 会紧贴字形边缘）
            .padding({ left: 6, right: 6, top: 2, bottom: 0 })
            .borderRadius(8)
            .backgroundColor(this.subPostPressPid === parentPid ? (this.isDark ? '#333173FF' : '#1A3173FF') : Color.Transparent)
            .onTouch((event: TouchEvent) => {
              if (event.type === TouchType.Down) {
                this.subPostPressPid = parentPid;
              } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
                this.subPostPressPid = '';
              }
            })
            .onClick(() => { this.openSubPostDetail(parentPid, parentFloor, total); })
          Blank()
        }
        .width('100%')
        // 链接下移 6vp：卡底视觉留空 16→10（translate 不改布局占位，下方无后续内容，安全）
        .translate({ y: 6 })
      }
    }
    .width('100%')
    // 外层左右padding清零，避免挤压内部Row的水平可用宽度导致元素错位
    // 底部 padding 收 0：链接态由楼层卡 padding(16)+链接下移6 承担（视觉 10）；
    // 无链接态由最后一条评论自身 padding-bottom(8)+楼层卡 padding(16) 承担（视觉 24），不再额外叠 10
    .padding({ left: 0, right: 0, top: 10, bottom: 0 })
    // 楼中楼预览容器底色与楼层卡同源（Theme.bgCard）：浅深档都与楼层卡同色，避免深色下出现"框中框"视觉冗余
    .backgroundColor(Theme.bgCard(this.isDark))
    .borderRadius(Radius.md)
  }

  private openSubPostDetail(parentPid: string, parentFloor: number, total: number): void {
    if (this.openingSubPost || parentPid.trim().length === 0 || total <= 3) {
      return;
    }
    const normalizedPid: string = parentPid.trim();
    if (normalizedPid.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '当前楼层信息暂不可用，请稍后重试' });
      return;
    }
    this.openingSubPost = true;
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/SubPostDetail',
      params: {
        tid: this.tid,
        pid: normalizedPid,
        floor: `${parentFloor}`,
        forumId: this.forumId,
        forumName: this.forumName,
        parentAuthor: this.floors.find((floor: FloorItem): boolean => floor.floorId === normalizedPid)?.author ?? ''
      }
    }).then(() => {
      this.openingSubPost = false;
    }).catch(() => {
      this.openingSubPost = false;
      this.getUIContext().getPromptAction().showToast({ message: '楼中楼详情打开失败，请稍后重试' });
    });
  }

  /**
   * 页级返回拦截（2026-09-27 v2.2/v2.3）：预览为页内全屏层（非模态），系统返回键/侧滑在此拦截——
   * 预览开着 → 交 PreviewView 复位缩放并走关闭 morph，返回键不退出详情页；
   * 打开 morph 飞行中 → **打断**：弹簧从当前位置反向飞回格子（官方一镜到底同款打断体验）；
   * 其它飞行层残留 → 作废在途回调并撤层。
   */
  onBackPress(): boolean {
    // 回复面板展开 → 反向 morph 收面板（返回手势被吃掉，不退页；用户拍板 2026-12-04）
    if (this.replyShow) {
      this.replyCloseTick = this.replyCloseTick + 1;
      return true;
    }
    if (this.previewShow) {
      this.closeImagePreview();
      return true;
    }
    if (this.openingMorph) {
      this.interruptOpenMorph();
      return true;
    }
    // 全部图片墙：层级顺序 = 预览 → 多选 → 图墙 → 帖子详情（一级一级退）
    if (this.galleryShow) {
      if (this.gallerySelecting) {
        this.exitWallSelectMode();
        return true;
      }
      this.closeGallery();
      return true;
    }
    if (this.morphOverlayShow) {
      this.morphEpoch++;
      this.morphOverlayShow = false;
    }
    // 真正退页（默认返回）：转场动画期间渐进卸楼层，finalize 只销毁少量真卡
    this.beginExitSlim();
    return false;
  }

  onPageHide(): void {
    // pop 开始：停掉退场页的一切滚动副作用（见 onDetailScroll 首行守卫）
    this.pageHiding = true;
    // 退场瘦身（2026-12-07）：预创建项数降到 0，finalize 只销毁可见项，
    // 不再销毁「可见 + 12 缓存」约 17 项（真机退场帧 286ms 的主因之一）。
    this.floorCachedCount = 0;
  }

  onPageShow(): void {
    // 从楼中楼等二级页返回本页：恢复滚动副作用与预创建量
    this.pageHiding = false;
    this.floorCachedCount = 8;
    this.fontSizeTick++;
    this.openingSubPost = false;
    this.isDark = isDarkMode();
    // 沉浸阅读：返回本页（含从楼中楼返回）复位为「顶栏 / 底栏可见」，且丢弃旧滚动基线
    // （子页返回后滚动位置可能被楼层定位改过，拿旧基线算增量会误藏）
    this.resetImmersive();
  }

  @Builder
  Avatar(url: string, author: string, size: number, authorId: string) {
    Stack() {
      Text((author.trim().length > 0 ? author : '吧').substring(0, 1))
        .width(size)
        .height(size)
        .fontSize(Math.max(11, Math.floor(size * 0.44)))
        .fontColor(Color.White)
        .textAlign(TextAlign.Center)
        .backgroundColor(Theme.brand())
        .borderRadius(Radius.full)
      if (url.trim().length > 0) {
        AvatarImage({ url: url.trim(), avatarSize: size })
      }
    }
    .width(size)
    .height(size)
    .onClick(() => {
      this.openUserProfile(authorId, author);
    })
  }

  /** 头像点击：跳转作者用户主页 */
  private openUserProfile(authorId: string, author: string): void {
    const id: string = `${authorId ?? ''}`.trim();
    if (id.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '该用户信息暂不可用' });
      return;
    }
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/UserProfile',
      params: { userId: id, userName: author }
    }).catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: '用户主页打开失败，请稍后重试' });
    });
  }

  /**
   * 主图预览列表（2026-09-20 预览解耦）：只含主楼 + 楼层图片，**不再收集楼中楼（comments）图片**。
   * 楼中楼图片预览独立：宫格点击走单张预览（见 ImageGrid 的 singlePreview 分支），
   * 左右滑动不会再切进楼中楼图片。ImagePreview 流式补页的 extractStreamImages 同步只收楼层图。
   */
  private collectAllImages(): string[] {
    const all: string[] = [];
    if (this.detail && this.detail.images && this.detail.images.length > 0) {
      all.push(...this.detail.images);
    }
    for (const floor of this.floors) {
      if (floor.images && floor.images.length > 0) {
        all.push(...floor.images);
      }
    }
    return all;
  }

  /**
   * 原图直链列表（2026-12-11「默认显示原图」）：与 collectAllImages 严格同序。
   * 老磁盘缓存里的详情数据没有 imageOrigins → 逐项对齐补空串，预览侧回落省流档（不阻塞、不报错）。
   */
  private collectAllOrigins(): string[] {
    const all: string[] = [];
    if (this.detail && this.detail.images && this.detail.images.length > 0) {
      const detailOrigins: string[] = this.detail.imageOrigins ?? [];
      for (let i = 0; i < this.detail.images.length; i++) {
        all.push(i < detailOrigins.length ? detailOrigins[i] : '');
      }
    }
    for (const floor of this.floors) {
      if (floor.images && floor.images.length > 0) {
        const floorOrigins: string[] = floor.imageOrigins ?? [];
        for (let i = 0; i < floor.images.length; i++) {
          all.push(i < floorOrigins.length ? floorOrigins[i] : '');
        }
      }
    }
    return all;
  }

  private getImageGlobalOffset(localImages: string[]): number {
    const all = this.collectAllImages();
    if (localImages.length === 0) return 0;
    const firstUrl = localImages[0];
    const idx = all.indexOf(firstUrl);
    return idx >= 0 ? idx : 0;
  }

  // ===== 分栏左栏侧卡：相册 / 数据（2026-12-05）=====

  /** 相册卡展示用图片（本帖全部图片的前 6 张，含主楼 + 已加载楼层） */
  private sideAlbumImages(): string[] {
    const all: string[] = this.collectAllImages();
    return all.length > DETAIL_SIDE_ALBUM_MAX ? all.slice(0, DETAIL_SIDE_ALBUM_MAX) : all;
  }

  /**
   * 相册格子定位 id：`dtal_` 前缀，与主楼/楼层宫格的 `dtgu_` 分开。
   * 同一 URL 会同时存在于主楼宫格与相册卡（同 URL 的 dtgu_ id 已有先例），
   * 两处必须各自唯一，否则 getRectangleById 取到别的格子 → 飞行起点错位。
   */
  private sideAlbumCellNodeId(idx: number): string {
    const album: string[] = this.sideAlbumImages();
    return `dtal_${this.urlHash(album[idx] ?? '')}`;
  }

  /** 相册缩略点击：进一镜到底预览（全帖图片 + 精确 index，左右滑可看全部） */
  private openSideAlbumImage(idx: number): void {
    const album: string[] = this.sideAlbumImages();
    const img: string = album[idx] ?? '';
    if (img.length === 0) {
      return;
    }
    // 与宫格点击同款预热：转场动画期间基础档/高清档并行起跑
    ImageCache.warmImages([ImageCache.toThumbUrl(img)], 1, 1, 'g_');
    ImageCache.resolvePreview(img).catch((): void => {});
    const allImages: string[] = this.collectAllImages();
    let globalIdx: number = allImages.indexOf(img);
    if (globalIdx < 0) {
      globalIdx = 0;
    }
    const previewParams: Record<string, Object> = {
      'urls': allImages,
      'origins': this.collectAllOrigins(),
      'index': globalIdx,
      'tid': this.tid,
      'sortType': this.sortType,
      'seeLz': this.seeLz,
      'forumId': this.forumId,
      'commentRn': this.commentRn,
      'loadedPage': this.currentPage,
      'totalPage': this.totalFloorPage
    };
    this.openImagePreview(previewParams, this.sideAlbumCellNodeId(idx), img);
  }

  // ===== 全部图片墙（2026-12-05）=====

  /**
   * 图墙列数：只复用现有断点（规范 §2.5 / §4.8「不新造阈值」）——
   * 窗口 <600 三列 / 600~840 四列 / 840~1440 五列 / ≥1440 六列。
   */
  private galleryColumns(): number {
    const w: number = this.currentWidth > 0 ? this.currentWidth : 360;
    if (w < Breakpoint.sm) {
      return 3;
    }
    if (w < Breakpoint.md) {
      return 4;
    }
    if (w < Breakpoint.lg) {
      return 5;
    }
    return 6;
  }

  private galleryColumnsTemplate(): string {
    const cols: number = this.galleryColumns();
    let tpl: string = '1fr';
    for (let i = 1; i < cols; i++) {
      tpl += ' 1fr';
    }
    return tpl;
  }

  /** 顶部占位行（透明格）：撑出顶栏高度，图片滚动时从顶栏下方穿过 → 沉浸 + 渐显带才有意义 */
  private gallerySpacerCells(): number[] {
    const out: number[] = [];
    const cols: number = this.galleryColumns();
    for (let i = 0; i < cols; i++) {
      out.push(i);
    }
    return out;
  }

  /** 图墙格子定位 id：dtwl_ + URL 哈希（与 dtgu_ / dtal_ 前缀分开，飞行起点唯一不撞车） */
  private wallCellNodeId(url: string): string {
    return `${GALLERY_CELL_ID_PREFIX}${this.urlHash(url)}`;
  }

  /**
   * 图墙格子边长（vp）：**显式算死，不用 aspectRatio 让引擎反推**。
   * 实测 aspectRatio(1) 在「Grid 列宽 1fr + 子节点 Image 自适应」组合下没落地——
   * 每格按图片自身比例出高，同排高低不齐（真机/模拟器都已复现）。口径同宫格总高必须显式计算。
   */
  private galleryCellSize(): number {
    const cols: number = this.galleryColumns();
    const w: number = this.currentWidth > 0 ? this.currentWidth : 360;
    const contentW: number = w - GALLERY_CELL_GAP * (cols - 1);
    return Math.max(48, contentW / cols);
  }

  /** 兼容不同 SDK 的 AvoidArea 字段结构（底部安全区高度） */
  private avoidAreaBottomHeight(area: AvoidAreaCompatLike): number {
    if (area.bottom && area.bottom.rect && area.bottom.rect.height) {
      return area.bottom.rect.height;
    }
    if (area.bottomRect && area.bottomRect.height) {
      return area.bottomRect.height;
    }
    return 0;
  }

  /**
   * 读一次底部安全区（三源取最大：导航指示条 / 手势区 / 系统区；口径同 UserProfile.initSafeArea）。
   * 图墙底部让位 = 该值 + 30 呼吸（规范 §2.6：安全区不固化常量）。
   */
  private async initGallerySafeArea(): Promise<void> {
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const win = await window.getLastWindow(ctx);
      let h: number = 0;
      try {
        h = Math.max(h, this.avoidAreaBottomHeight(
          win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) as AvoidAreaCompatLike));
      } catch (e) {
      }
      try {
        h = Math.max(h, this.avoidAreaBottomHeight(
          win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM_GESTURE) as AvoidAreaCompatLike));
      } catch (e) {
      }
      try {
        h = Math.max(h, this.avoidAreaBottomHeight(
          win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM) as AvoidAreaCompatLike));
      } catch (e) {
      }
      // 防御：个别设备 TYPE_SYSTEM 返回异常大值，>120vp 按无效处理（上限 ≈ 三键导航 + 手势区）
      if (h > 0 && h <= 120) {
        this.galleryBottomInset = h;
      }
    } catch (e) {
    }
  }

  /** 同步图墙数据（图墙关着时零成本；补页追加只追加增量，不重置滚动位置） */
  private syncGalleryData(): void {
    if (!this.galleryShow) {
      return;
    }
    const urls: string[] = this.collectAllImages();
    const current: number = this.galleryDataSource.totalCount();
    if (current === 0) {
      this.galleryDataSource.setData(urls);
      return;
    }
    if (urls.length > current) {
      this.galleryDataSource.append(urls.slice(current));
    }
  }

  /**
   * 打开图片墙：看图页若开着先瞬收（图片→网格不做飞行，规范里也不要求），图墙 180ms 淡入。
   * 图墙与预览层同属本页页内层（同一棵树），故两边开图共用同一套飞行层。
   */
  /** 从某个触发件打开图墙：先取该节点实时矩形作为黑块膨胀起点（取不到则中心小方块兜底） */
  private openGalleryFromNode(nodeId: string): void {
    this.openGallery(this.getVpRectById(nodeId), nodeId);
  }

  private openGallery(origin: number[] | null = null, nodeId: string = ''): void {
    if (this.galleryShow) {
      return;
    }
    // 记住来源：退场「收回来源」的目标（优先重查实时几何，节点已没则用这张快照）
    this.galleryOriginNodeId = nodeId;
    this.galleryOriginRect = origin;
    this.galleryExiting = false;
    // 作废预览的在途链并瞬收（不飞回、不闪）
    // 凡作废打开链必清屏障（不变式）：openImagePreview 挂的 previewShieldShow 只能由
    // previewShow=true 的 @Watch 或作废路径撤除，漏一处即整页失活
    this.morphEpoch = this.morphEpoch + 1;
    this.previewShieldShow = false;
    this.previewShow = false;
    this.previewClosing = false;
    this.morphOverlayShow = false;
    this.openingMorph = false;
    // 关键：清掉飞行层的黑幕浓度。从看图层点九宫格进来时，morphBgOpacity 还是上次打开时的 1，
    // 而详情页顶栏透明度是 `1 - morphBgOpacity` —— 不清就会在图墙关闭后留下「吧名胶囊消失」
    // （顶栏整体 opacity 0，只是胶囊最显眼）
    this.morphBgOpacity = 0;
    this.morphPixelMap = null;
    this.morphSrc = '';
    this.galleryDataSource.setData(this.collectAllImages());
    this.initGallerySafeArea();
    // 黑底页：系统栏图标转白（否则浅色主题的近黑图标在纯黑上看不见）
    this.applyGalleryBarStyle(true);

    const epoch = ++this.galleryEpoch;
    const winW: number = this.currentWidth > 0 ? this.currentWidth : 360;
    const winH: number = this.pageHeight > 0 ? this.pageHeight : 800;
    // 起点矩形：触发件实测值；宽扁条（左栏「查看全部」）先收成 200 宽短胶囊，
    // 避免首帧出现一条横贯的宽黑带；无矩形时用屏幕中心 160 方块
    let sx: number = winW / 2 - 80;
    let sy: number = winH / 2 - 80;
    let sw: number = 160;
    let sh: number = 160;
    if (origin !== null) {
      sw = Math.max(24, origin[2]);
      sh = Math.max(24, origin[3]);
      sx = origin[0];
      sy = origin[1];
      if (sw > 200) {
        sx = sx + (sw - 200) / 2;
        sw = 200;
      }
    }
    this.galleryBackdropX = sx;
    this.galleryBackdropY = sy;
    this.galleryBackdropW = sw;
    this.galleryBackdropH = sh;
    this.galleryBackdropR = Math.min(16, Math.min(sw, sh) / 2);
    this.galleryContentOpacity = 0;
    this.galleryContentDy = 8;
    this.galleryFade = 1;
    this.galleryEntering = true;
    this.galleryShow = true;
    // 打开即隐藏系统标题栏（否则它压在黑块/图墙之上，还会吞掉顶栏带的点击）
    this.galleryTitleHidden = true;

    this.clearGalleryEnterTimers();
    // 零动画占位一帧后再膨胀（与 ReplySheet 的「接力盖住」同机制）
    this.galleryAnimTimer = setTimeout(() => {
      this.galleryAnimTimer = -1;
      if (this.galleryEpoch !== epoch || !this.galleryShow) {
        return;
      }
      this.getUIContext().animateTo({ duration: 240, curve: Curve.EaseOut }, () => {
        this.galleryBackdropX = 0;
        this.galleryBackdropY = 0;
        this.galleryBackdropW = winW;
        this.galleryBackdropH = winH;
        this.galleryBackdropR = 0;
      });
      // 内容错帧：延后 40ms、180ms 淡入 + 上浮 8 → 0
      this.galleryContentTimer = setTimeout(() => {
        this.galleryContentTimer = -1;
        if (this.galleryEpoch !== epoch || !this.galleryShow) {
          return;
        }
        this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
          this.galleryContentOpacity = 1;
          this.galleryContentDy = 0;
        });
        setTimeout(() => {
          if (this.galleryEpoch === epoch && this.galleryShow) {
            this.galleryEntering = false;
          }
        }, 260);
      }, 40);
    }, 16);
  }

  private clearGalleryEnterTimers(): void {
    if (this.galleryAnimTimer !== -1) {
      clearTimeout(this.galleryAnimTimer);
      this.galleryAnimTimer = -1;
    }
    if (this.galleryContentTimer !== -1) {
      clearTimeout(this.galleryContentTimer);
      this.galleryContentTimer = -1;
    }
    if (this.galleryExitTimer !== -1) {
      clearTimeout(this.galleryExitTimer);
      this.galleryExitTimer = -1;
    }
  }

  /**
   * 关闭图片墙（左上返回钮 / 返回键）——「收回来源」退场，与进场对称：
   * ① 内容层 120ms EaseIn 淡出 + 下移 8（网格本身不缩放，避免图片糊边）；
   * ② 黑块 220ms EaseOut 收回触发件矩形（圆角 0→16）：从哪长出来就缩回哪；
   * ③ 220ms 后卸载并恢复系统栏配色 —— 颜色切换不再和黑屏消失同帧，消除「闪色」。
   */
  private closeGallery(): void {
    if (!this.galleryShow || this.galleryExiting) {
      return;
    }
    this.clearGalleryEnterTimers();
    const epoch = ++this.galleryEpoch;
    this.galleryEntering = false;
    this.galleryExiting = true;
    this.gallerySelecting = false;
    this.gallerySelected = [];

    // 收回目标：优先重查来源节点实时几何 → 打开时快照 → 屏幕下方一条兜底（不缩到虚空）
    let target: number[] | null = this.galleryOriginNodeId.length > 0
      ? this.getVpRectById(this.galleryOriginNodeId)
      : null;
    if (target === null) {
      target = this.galleryOriginRect;
    }
    const winW: number = this.currentWidth > 0 ? this.currentWidth : 360;
    const winH: number = this.pageHeight > 0 ? this.pageHeight : 800;
    if (target === null) {
      target = [winW / 2 - 80, winH - 80, 160, 60];
    }
    // 宽扁条同样收成 200 短胶囊（与进场同口径）
    let tw: number = Math.max(24, target[2]);
    let tx: number = target[0];
    const ty: number = target[1];
    const th: number = Math.max(24, target[3]);
    if (tw > 200) {
      tx = tx + (tw - 200) / 2;
      tw = 200;
    }
    const tr: number = Math.min(16, Math.min(tw, th) / 2);

    // ⓪ 立即恢复系统标题栏：此刻黑块仍盖满全屏（正要开始缩），切换看不见；
    // 若拖到卸载那一帧再恢复，标题内容会按「galleryShow 仍为 true」的旧值重建 → 顶栏永久透明
    this.galleryTitleHidden = false;

    // ① 内容先退：淡出同时下移，作废后续任何淡入
    this.getUIContext().animateTo({ duration: 120, curve: Curve.EaseIn }, () => {
      this.galleryContentOpacity = 0;
      this.galleryContentDy = 8;
    });
    // ② 黑块收回来源
    this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
      this.galleryBackdropX = tx;
      this.galleryBackdropY = ty;
      this.galleryBackdropW = tw;
      this.galleryBackdropH = th;
      this.galleryBackdropR = tr;
    });
    // ③ 卸载 + 恢复系统栏配色
    this.galleryExitTimer = setTimeout(() => {
      this.galleryExitTimer = -1;
      if (this.galleryEpoch !== epoch || !this.pageAlive) {
        return;
      }
      this.galleryShow = false;
      this.galleryExiting = false;
      this.galleryFade = 1;
      this.galleryContentOpacity = 0;
      this.galleryContentDy = 8;
      this.applyGalleryBarStyle(false);
    }, 230);
  }

  // ----- 图墙多选 / 长按 -----

  /** 进入多选模式并选中该图（长按任一格直接进入，不弹中间菜单 —— 用户定稿） */
  private enterWallSelectMode(url: string): void {
    if (this.gallerySaving) {
      return;
    }
    this.gallerySelecting = true;
    this.gallerySelected = url.length > 0 ? [url] : [];
  }

  private exitWallSelectMode(): void {
    this.gallerySelecting = false;
    this.gallerySelected = [];
  }

  private isWallSelected(url: string): boolean {
    return this.gallerySelected.indexOf(url) >= 0;
  }

  /** 勾选/取消勾选（多选模式下点击格子） */
  private toggleWallSelection(url: string): void {
    const idx: number = this.gallerySelected.indexOf(url);
    if (idx >= 0) {
      this.gallerySelected = this.gallerySelected.filter((item: string): boolean => item !== url);
    } else {
      this.gallerySelected = [...this.gallerySelected, url];
    }
  }

  /** 全选状态：图墙里所有已加载的图都已选中 */
  private isWallAllSelected(): boolean {
    const total: number = this.collectAllImages().length;
    return total > 0 && this.gallerySelected.length >= total;
  }

  private toggleWallSelectAll(): void {
    if (this.isWallAllSelected()) {
      this.gallerySelected = [];
      return;
    }
    this.gallerySelected = this.collectAllImages();
  }

  /** 保存当前所选（SaveButton 授权后调用；失败仍保留选中态，方便重试） */
  private async saveWallSelected(): Promise<void> {
    if (this.gallerySaving || this.gallerySelected.length === 0) {
      return;
    }
    const urls: string[] = [...this.gallerySelected];
    this.gallerySaving = true;
    this.gallerySaveDone = 0;
    this.gallerySaveTotal = urls.length;
    try {
      await this.runSaveImages(urls, (done: number): void => {
        this.gallerySaveDone = done;
      });
      // 保存成功后退出多选（与相册一致：选完即完成一次操作）
      this.exitWallSelectMode();
    } finally {
      this.gallerySaving = false;
    }
  }


  /**
   * 图墙期间系统栏配色：黑底页 → 状态栏/导航栏图标一律白色（否则浅色主题的 #1A1A1A 图标
   * 压在纯黑上一片看不见，就是「状态栏不正常」的观感）。
   * 关闭时按主题档恢复（口径同 EntryAbility / Theme：深色 #FFFFFF、浅色 #1A1A1A）。
   */
  private applyGalleryBarStyle(whiteOnBlack: boolean): void {
    try {
      const mainWindow = AppStorage.get<window.Window>('mainWindow');
      if (!mainWindow) {
        return;
      }
      const contentColor: string = (whiteOnBlack || this.isDark) ? '#FFFFFF' : '#1A1A1A';
      mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
        statusBarContentColor: contentColor,
        navigationBarContentColor: contentColor
      }).catch((): void => {
      });
    } catch (e) {
    }
  }

  /** 图墙格子点击：从该格起飞到全屏预览（index = 该图在帖图全局列表中的位置，可左右滑看全帖） */
  private openWallImage(url: string): void {
    const allImages: string[] = this.collectAllImages();
    let globalIdx: number = allImages.indexOf(url);
    if (globalIdx < 0) {
      globalIdx = 0;
    }
    ImageCache.warmImages([ImageCache.toThumbUrl(url)], 1, 1, 'g_');
    ImageCache.resolvePreview(url).catch((): void => {});
    const previewParams: Record<string, Object> = {
      'urls': allImages,
      'origins': this.collectAllOrigins(),
      'index': globalIdx,
      'tid': this.tid,
      'sortType': this.sortType,
      'seeLz': this.seeLz,
      'forumId': this.forumId,
      'commentRn': this.commentRn,
      'loadedPage': this.currentPage,
      'totalPage': this.totalFloorPage
    };
    this.morphScrollScope = 'wall';
    this.openImagePreview(previewParams, this.wallCellNodeId(url), url);
  }

  /** 本次飞行来源容器的当前滚动位置（关闭/打断跟随补偿按来源取，不能用详情页的 scroller） */
  private morphSourceScrollY(): number {
    try {
      return this.morphScrollScope === 'wall'
        ? this.galleryScroller.currentOffset().yOffset
        : this.scroller.currentOffset().yOffset;
    } catch (e) {
      return 0;
    }
  }

  /**
   * 关闭/打断飞行期间的内容滚动跟随（规范 §6.3 F6 明确要求，仅关闭方向）：
   * 把来源容器的滚动差值反向补偿到飞行容器 translate —— 飞行图贴住格子一起走，不再原地停留。
   */
  private updateMorphFollow(): void {
    if (!this.morphOverlayShow || this.previewShow || this.openingMorph) {
      return;
    }
    this.morphFollowY = -(this.morphSourceScrollY() - this.morphStartScrollY);
  }

  /** 参与人数：已加载楼层的回复作者去重（authorId 优先，缺失回退昵称） */
  private sideParticipantCount(): number {
    const seen: Set<string> = new Set<string>();
    for (const floor of this.floors) {
      const authorId: string = floor.authorId ?? '';
      const key: string = authorId.length > 0 ? authorId : floor.author;
      if (key.length > 0) {
        seen.add(key);
      }
    }
    return seen.size;
  }

  /**
   * 楼层时间 → 小时（0~23），无法识别返回 -1。
   * 帖子列表页大量用相对时间（「12 小时前」「3 分钟前」「2 天前」「刚刚」），
   * 只认 `HH:mm` 会让这些楼层全部丢失、柱状图恒为平线（模拟器已复现）。
   */
  private sideHourOf(time: string): number {
    if (time.length === 0) {
      return -1;
    }
    // ①绝对时刻：`MM-DD HH:mm` / `YYYY-MM-DD HH:mm:ss` / 「昨天 12:30」——小时直接取
    const absolute = time.match(/[ T](\d{1,2}):\d{2}/);
    if (absolute) {
      const hour: number = parseInt(absolute[1], 10);
      return (hour >= 0 && hour < 24) ? hour : -1;
    }
    // ②相对时间：用当前时间反推所属小时
    const now: number = Date.now();
    const minutes = time.match(/(\d+)\s*分钟前/);
    if (minutes) {
      return new Date(now - parseInt(minutes[1], 10) * 60000).getHours();
    }
    const hours = time.match(/(\d+)\s*小时前/);
    if (hours) {
      return new Date(now - parseInt(hours[1], 10) * 3600000).getHours();
    }
    const days = time.match(/(\d+)\s*天前/);
    if (days) {
      return new Date(now - parseInt(days[1], 10) * 86400000).getHours();
    }
    if (time.indexOf('刚刚') >= 0 || time.indexOf('秒前') >= 0) {
      return new Date(now).getHours();
    }
    return -1;
  }

  /** 24 小时回复分布：绝对时刻与相对时间统一归一为小时分桶（解析规则见 sideHourOf） */
  private sideHourBuckets(): number[] {
    const buckets: number[] = [];
    for (let h = 0; h < 24; h++) {
      buckets.push(0);
    }
    for (const floor of this.floors) {
      const hour: number = this.sideHourOf(floor.createTime ?? '');
      if (hour >= 0 && hour < 24) {
        buckets[hour] += 1;
      }
    }
    return buckets;
  }

  /** 时段柱高（vp）：按当日峰值等比映射到 3~44，零值恒 3（底痕），24 根柱等宽不塌档 */
  private sideBarHeights(): number[] {
    const buckets: number[] = this.sideHourBuckets();
    let peak: number = 0;
    for (const count of buckets) {
      if (count > peak) {
        peak = count;
      }
    }
    const heights: number[] = [];
    for (const count of buckets) {
      if (count <= 0 || peak <= 0) {
        heights.push(DETAIL_SIDE_BAR_BASE_H);
        continue;
      }
      const ratio: number = count / peak;
      heights.push(DETAIL_SIDE_BAR_BASE_H + ratio * (DETAIL_SIDE_BAR_AREA_H - DETAIL_SIDE_BAR_BASE_H));
    }
    return heights;
  }

  /** 最热楼层 Top3：按点赞降序，点赞全 0 时返回空（该块整块隐藏，不显示无意义排名） */
  private sideTopFloors(): FloorItem[] {
    const liked: FloorItem[] = this.floors.filter((floor: FloorItem): boolean => (floor.likeCount ?? 0) > 0);
    liked.sort((a: FloorItem, b: FloorItem): number => (b.likeCount ?? 0) - (a.likeCount ?? 0));
    return liked.slice(0, DETAIL_SIDE_TOP_FLOORS);
  }

  /** 最热楼层摘要：压平空白后取前 48 字；纯图楼层给「[图片]」占位 */
  private floorSnippet(floor: FloorItem): string {
    const text: string = (floor.contentText ?? '').replace(/\s+/g, ' ').trim();
    if (text.length === 0) {
      return (floor.images && floor.images.length > 0) ? '[图片]' : '';
    }
    return text.length > 48 ? `${text.slice(0, 48)}…` : text;
  }

  /**
   * 最热楼层点击 → 右侧回复栏滚动定位并短暂高亮（复用消息跳楼的既有定位链）：
   * 先把目标层扩进挂载前缀（渐进挂载下未挂载的卡没有几何），再走 scheduleScrollToTargetFloor。
   * `notifySubPostHandled` 置 true：抑制「消息定位遗留的楼中楼自动拉起」，这里只要停在楼层。
   */
  private jumpToSideFloor(floor: FloorItem): void {
    const idx: number = this.floors.findIndex((f: FloorItem): boolean => f.floorId === floor.floorId);
    if (idx < 0) {
      return;
    }
    this.mountFloorsUpTo(idx + 1 + DETAIL_FLOOR_MOUNT_BATCH);
    this.notifySubPostHandled = true;
    this.highlightFloorId = '';
    this.targetFloorId = floor.floorId;
    this.scheduleScrollToTargetFloor();
  }

  /**
   * 保存全部图片（相册卡「保存全部」）：走系统安全控件 SaveButton 的临时授权。
   * 分两阶段 ——
   * ①授权窗口内先把全部媒体资源与**文件句柄**建好（createAsset 毫秒级，几十张也够用）；
   * ②再逐张拷本地文件 / 下载写入（授权过期后既有句柄仍可读写，见 SaveButton 文档）；
   * 串行写入避免一次打满图片 CDN；单张失败即删掉刚建的空白资源，避免图库残留空图。
   */
  private async saveAllImages(): Promise<void> {
    if (this.sideSaving) {
      return;
    }
    const urls: string[] = this.collectAllImages();
    if (urls.length === 0) {
      return;
    }
    this.sideSaving = true;
    this.sideSavedCount = 0;
    this.sideSaveTotal = urls.length;
    try {
      await this.runSaveImages(urls, (done: number): void => {
        this.sideSavedCount = done;
      });
    } finally {
      this.sideSaving = false;
    }
  }

  /**
   * 保存核心（相册卡「保存全部」/ 图墙多选 / 长按单张共用）：
   * 阶段一在 SaveButton 授权窗口内把全部媒体资源与**文件句柄**先建好（createAsset 毫秒级）；
   * 阶段二再逐张拷本地文件 / 下载写入（授权过期后既有句柄仍可写）。
   * report 只负责回填各自的进度状态（相册卡与图墙各一套）。
   */
  private async runSaveImages(urls: string[], report: (done: number, total: number) => void): Promise<void> {
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    let saved: number = 0;
    let failed: number = 0;
    const uris: string[] = [];
    const files: fileIo.File[] = [];
    try {
      const helper = photoAccessHelper.getPhotoAccessHelper(context);
      // 阶段一：授权窗口内批量建档（任一失败即停止，已建好的句柄继续写）
      for (let i = 0; i < urls.length; i++) {
        try {
          const uri: string = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, 'jpg');
          const dest: fileIo.File = await fileIo.open(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE);
          uris.push(uri);
          files.push(dest);
        } catch (e) {
          break;
        }
      }
      // 阶段二：逐张写字节（串行，避免一次打满图片 CDN）
      for (let i = 0; i < files.length; i++) {
        try {
          await this.writeImageToFd(urls[i], files[i]);
          saved++;
        } catch (e) {
          failed++;
          try {
            await photoAccessHelper.MediaAssetChangeRequest.deleteAssets(context, [uris[i]]);
          } catch (cleanupError) {
          }
        } finally {
          try {
            await fileIo.close(files[i]);
          } catch (closeError) {
          }
        }
        report(saved + failed, urls.length);
      }
      // 建档没走完的部分（多为授权窗口提前结束）按失败计
      if (files.length < urls.length) {
        failed += urls.length - files.length;
      }
    } catch (e) {
      failed = urls.length - saved;
    }
    const message: string = failed > 0
      ? `已保存 ${saved} 张，${failed} 张失败`
      : `已保存 ${saved} 张到图库`;
    this.getUIContext().getPromptAction().showToast({ message });
  }

  /**
   * 单张写入已建好的图库句柄（2026-12-12：保存始终原图，与「默认显示原图」开关解耦）：
   * ① o_ 原图本地拷贝 → ② pv_ 720 本地拷贝 → ③ 下载原图 URL → ④ 下载 720 兜底。
   * 批量保存（保存全部 / 图墙多选 / 相册卡）共用本方法，逐张串行。
   */
  private async writeImageToFd(url: string, dest: fileIo.File): Promise<void> {
    const all: string[] = this.collectAllImages();
    const idx: number = all.indexOf(url);
    const origins: string[] = this.collectAllOrigins();
    const originUrl: string = idx >= 0 && idx < origins.length ? origins[idx] : '';
    const hasOrigin: boolean = originUrl.length > 0 && originUrl !== url;

    let localPath: string | null = hasOrigin ? ImageCache.getOriginalCachedPath(originUrl) : null;
    if (localPath === null) {
      // 只认 pv_ 720：默认空间的文件多为历史省流档，拷它等于保存低清
      localPath = ImageCache.getPreviewCachedPath(url);
    }
    if (localPath !== null) {
      const srcFile: fileIo.File =
        fileIo.openSync(localPath.substring('file://'.length), fileIo.OpenMode.READ_ONLY);
      try {
        await fileIo.copyFile(srcFile.fd, dest.fd);
      } finally {
        fileIo.closeSync(srcFile);
      }
      return;
    }
    const headers: Record<string, string> = {
      'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
      'Referer': 'https://tieba.baidu.com/'
    };
    let bytes: ArrayBuffer = new ArrayBuffer(0);
    if (hasOrigin) {
      try {
        bytes = await HttpClient.getBinary(originUrl, headers);
      } catch (e) {
        bytes = new ArrayBuffer(0);
      }
    }
    if (bytes.byteLength === 0) {
      // 原图不可用 / 无原图档：回落 720 档（比省流 URL 清晰）
      bytes = await HttpClient.getBinary(ImageCache.toPreviewUrl(url), headers);
    }
    if (bytes.byteLength === 0) {
      throw new Error('图片内容为空');
    }
    await fileIo.write(dest.fd, bytes);
  }

  /**
   * 图片宫格（真机错位修复 2026-09-13）：`Grid` 是**可滚动容器**，嵌在 `WaterFlow.FlowItem` 内时
   * 「自测量高度」与「实际渲染高度」可能不一致（格高恒 120 但总高靠 Grid 自算），布局期用错高度
   * 会把后续 FlowItem 摆错位置 → 卡片重叠（竖屏）/ 列溢出（横屏），真机已复现。
   * 故**显式给出总高** = 行数 × 格高〔`gridCellHeight()`：手机/平板 120、大折叠与 Pura X Max 72〕
   * + (行数 − 1) × 6，测量期即终值，与首页 ThreadCard
   * 「图片尺寸测量期确定」的成品口径对齐。
   * `capMaxWidth`：仅**通栏卡**（主楼）传 true（336 封顶防通栏拉伸）；列内卡（楼层 / 楼中楼）传 false
   * —— 窄列下列宽本就 < 336，写死 336 上限没有意义，跟随列宽（'100%'）杜绝交叉轴测量歧义。
   * `singlePreview`（2026-09-20 预览解耦）：true = 楼中楼宫格，点开**单张预览**
   * （urls 只传当前这张、不带流式补页上下文，左右滑不切图）；false = 主图/楼层宫格，
   * 走全局列表 + 流式补页（原行为）。
   */
  /**
   * 宫格单格高（vp）：大折叠（2026-09-16 用户反馈竖横屏宫格图片拉伸）分栏后格宽骤降——
   * 三分屏下主楼/楼层卡内容宽 ~150-240，3 列每格仅 ~50-75vp，格高恒 120 会把图拉成细条；
   * 收至 72（竖屏 55/72≈0.76、横屏 75/72≈1.04，与手机档 94.7/120≈0.79 比例同档）。
   * 其它形态维持 120 逐像素不变。微调点唯一（此常量）。
   */
  private gridCellHeight(): number {
    // Pura X Max（阔折叠展开）与大折叠同口径：分栏 W/3 + 回复 2 列后格宽骤降，72 防拉伸
    return (isLargeFoldDevice() || isPuraXMaxDevice()) ? 72 : 120;
  }

  // ===== 一镜到底图片预览（2026-09-27 v2 自绘飞行层方案）=====

  /**
   * 宫格飞行定位 id（2026-09-27 v2.4）：`dtgu_${URL哈希}` —— 按点击图自身 URL 生成，
   * 不再经「首图 URL 推全局偏移」（首图不在全局列表/首图重复时会整组错位：飞行起点
   * 飞到别的格子、预览 index 指向全局第 0 张）。楼中楼单张同样参与（id 唯一即可）。
   * 同 URL 重复入列表时哈希撞车取首个格子，可接受。
   */
  private gridCellNodeId(images: string[], idx: number): string {
    return `dtgu_${this.urlHash(images[idx] ?? '')}`;
  }

  /** djb2 字符串哈希（base36）：同一 URL 稳定、不同 URL 基本不撞 */
  private urlHash(url: string): string {
    let h: number = 5381;
    for (let i = 0; i < url.length; i++) {
      h = ((h << 5) + h + url.charCodeAt(i)) | 0;
    }
    return (h >>> 0).toString(36);
  }

  /** 查组件窗口矩形（vp）。componentUtils 返回 px，统一转 vp；查不到/尺寸非法返回 null */
  private getVpRectById(nodeId: string): number[] | null {
    if (nodeId.length === 0) {
      return null;
    }
    try {
      const rect = this.getUIContext().getComponentUtils().getRectangleById(nodeId);
      const w = px2vp(rect.size.width);
      const h = px2vp(rect.size.height);
      if (w <= 0 || h <= 0) {
        return null;
      }
      return [px2vp(rect.windowOffset.x), px2vp(rect.windowOffset.y), w, h];
    } catch (e) {
      return null;
    }
  }

  /** 飞行图源：优先高清档（pv_）→ 基础档（2026-12-06：与列表卡/详情宫格的 g_ 空间 360 档同文件，
   *  交接帧逐像素一致——降档后默认空间已无列表缓存，不改会导致 morph 起飞退化直连、打开预览闪变） */
  private getMorphLocalPath(url: string): string | null {
    return ImageCache.getPreviewCachedPath(url) ?? ImageCache.getVerifiedCachedPath(ImageCache.toThumbUrl(url), 'g_');
  }

  /** 解码本地文件为 PixelMap；失败返回 null（打开/关闭 morph 共用，宽高比从位图读） */
  private async decodeMorphPixelMap(localPath: string): Promise<image.PixelMap | null> {
    try {
      const source = image.createImageSource(localPath.substring('file://'.length));
      const pm = await source.createPixelMap();
      await source.release();
      return pm;
    } catch (e) {
    }
    return null;
  }

  /** 给定宽高比的全屏 Contain 矩形（基于窗口尺寸）[x, y, w, h]（vp） */
  private containRectFor(aspect: number): number[] {
    const winW = this.currentWidth > 0 ? this.currentWidth : 360;
    const winH = this.pageHeight > 0 ? this.pageHeight : 780;
    let w = winW;
    let h = w / aspect;
    if (h > winH) {
      h = winH;
      w = h * aspect;
    }
    return [(winW - w) / 2, (winH - h) / 2, w, h];
  }

  /** previewShow 变化（@Watch）：预览已挂载/已收起，撤打开方向触摸屏障 */
  private clearPreviewShield(): void {
    this.previewShieldShow = false;
  }

  /**
   * 打开预览：参数先落 @State → 异步解码点击图宽高（毫秒级）→ 飞行层从格子矩形
   * 弹簧插值到 Contain 矩形（Cover 容器，全程单节点无交叉淡化）→ 动画尾段模态瞬开
   * （首帧与飞行层终态逐像素一致）→ 飞行层退场。
   * 无本地缓存/解码失败/无格子矩形 → 兜底直开（无 morph）。
   */
  private openImagePreview(params: Record<string, Object>, cellNodeId: string, url: string): void {
    // 打开代次 ++：强制 PreviewView 重建实例，参数/currentIndex 全部重新初始化
    this.previewOpenEpoch = this.previewOpenEpoch + 1;
    // 作废在途的关闭链：旧预览关闭时 previewShow=false 是异步（解码回来才落）的，
    // 若这次打开抢在那之前，旧链稍后会把 previewShow 置 false，把刚打开的新预览直接关掉
    this.morphEpoch = this.morphEpoch + 1;
    this.previewParams = params;
    this.previewClosing = false;
    // 打开方向触摸屏障（2026-12-06）：从这一帧起拦住下层所有点击，直到预览挂载（@Watch 撤）
    this.previewShieldShow = true;
    this.openCellNodeId = cellNodeId;
    // 记住本次飞行来源容器：图墙（dtwl_）关图跟随 galleryScroller，其余跟详情页 scroller
    this.morphScrollScope = cellNodeId.startsWith(GALLERY_CELL_ID_PREFIX) ? 'wall' : 'detail';
    this.openStartRect = null;
    this.openingMorph = true;
    // 打开方向目标是屏幕固定位置，不做滚动跟随，清掉上一次的补偿残留
    this.morphFollowY = 0;
    const rect = this.getVpRectById(cellNodeId);
    if (rect === null) {
      // 兜底直开：清掉上一次 morph 的交接位图，否则预览首帧会闪出上一张旧图
      this.openingMorph = false;
      this.morphPixelMap = null;
      this.previewShow = true;
      return;
    }
    this.openStartRect = rect;
    const local = this.getMorphLocalPath(url);
    if (local === null) {
      // v2.5 第一次点开（图片尚无本地缓存文件）：用宫格 onComplete 登记的原图宽高比
      // + 宫格显示源 URL（resolveThumbUrl，同源刚渲染过、解码缓存即时）照常起飞。
      // 预览挂载后走自身加载链（无本地 → 直连 URL），首图 onComplete 才撤飞行层——
      // 预览加载期间屏幕始终是飞行层稳定末帧，不闪；本地落地后静默升级为 file://。
      const aspect = this.gridAspectByUrl.get(url) ?? 0;
      if (aspect <= 0) {
        this.openingMorph = false;
        this.morphPixelMap = null;
        this.previewShow = true;
        return;
      }
      const epoch = ++this.morphEpoch;
      const target = this.containRectFor(aspect);
      this.morphPixelMap = null;
      this.morphSrc = resolveThumbUrl(url);
      this.morphX = rect[0];
      this.morphY = rect[1];
      this.morphW = rect[2];
      this.morphH = rect[3];
      this.morphRadius = 18;
      this.morphBgOpacity = 0;
      this.morphOverlayShow = true;
      const anim = previewMorphOpenAnim();
      anim.onFinish = (): void => {
        if (this.morphEpoch !== epoch) {
          return;
        }
        this.openingMorph = false;
        this.previewShow = true;
        setTimeout((): void => {
          if (this.morphEpoch === epoch) {
            this.morphOverlayShow = false;
          }
        }, 250);
      };
      this.getUIContext().animateTo(anim, () => {
        this.morphX = target[0];
        this.morphY = target[1];
        this.morphW = target[2];
        this.morphH = target[3];
        this.morphRadius = 0;
        this.morphBgOpacity = 1;
      });
      return;
    }
    const epoch = ++this.morphEpoch;
    this.decodeMorphPixelMap(local).then((pm: image.PixelMap | null): void => {
      if (this.morphEpoch !== epoch) {
        return;
      }
      if (pm === null) {
        this.openingMorph = false;
        this.morphPixelMap = null;
        this.previewShow = true;
        return;
      }
      pm.getImageInfo().then((info: image.ImageInfo): void => {
        if (this.morphEpoch !== epoch) {
          return;
        }
        if (info.size.width <= 0 || info.size.height <= 0) {
          this.openingMorph = false;
          this.morphPixelMap = null;
          this.previewShow = true;
          return;
        }
        const aspect = info.size.width / info.size.height;
        const target = this.containRectFor(aspect);
        this.morphPixelMap = pm;
        this.morphSrc = local;
        this.morphX = rect[0];
        this.morphY = rect[1];
        this.morphW = rect[2];
        this.morphH = rect[3];
        this.morphRadius = 18;
        this.morphBgOpacity = 0;
        this.morphOverlayShow = true;
        // 挂载时机用弹簧 onFinish（真实落定帧）；预览挂在飞行层之下，飞行层等
        // 预览首图 onLoad（onReady）或 250ms 兜底才撤——预览首帧抖动被稳定末帧盖住
        const anim = previewMorphOpenAnim();
        anim.onFinish = (): void => {
          if (this.morphEpoch !== epoch) {
            return;
          }
          this.openingMorph = false;
          this.previewShow = true;
          setTimeout((): void => {
            if (this.morphEpoch === epoch) {
              this.morphOverlayShow = false;
            }
          }, 250);
        };
        this.getUIContext().animateTo(anim, () => {
          this.morphX = target[0];
          this.morphY = target[1];
          this.morphW = target[2];
          this.morphH = target[3];
          this.morphRadius = 0;
          this.morphBgOpacity = 1;
        });
      });
    });
  }

  /** 系统返回/侧滑：交 PreviewView 复位缩放并回调 finishClosePreview（关闭 morph 飞回宫格） */
  private closeImagePreview(): void {
    this.previewClosing = true;
  }

  /**
   * 打断打开 morph（2026-09-27 v2.3，返回键在飞行途中触发）：
   * springMotion 弹簧可中断可重定向——反向 animateTo 从当前实时位置接续飞回格子
   * （打断期间页面可滚动，故重查格子实时矩形；查不到用点击时快照兜底）。
   * epoch++ 作废打开链的在途 onFinish/挂载定时器，预览不会被挂载。
   */
  private interruptOpenMorph(): void {
    // 打断/作废链路必须撤打开方向触摸屏障（2026-12-06 回归修复）：屏障的常规撤销点只有
    // previewShow=true 的 @Watch，而打断路径（解码在途作废/飞行层反向飞回）永远到不了那里——
    // epoch 被作废后解码回调、onFinish 全被代次守卫丢弃，屏障滞留会把整页点击/滑动全部挡死
    this.previewShieldShow = false;
    this.openingMorph = false;
    if (!this.morphOverlayShow) {
      // 解码在途、飞行层尚未出现：作废整条打开链即可
      this.morphEpoch++;
      return;
    }
    const epoch = ++this.morphEpoch;
    const rect = this.getVpRectById(this.openCellNodeId) ?? this.openStartRect;
    if (rect === null) {
      this.morphOverlayShow = false;
      return;
    }
    // 反向飞回目标是格子：同样启用滚动跟随（基线按来源容器取）
    this.morphFollowY = 0;
    this.morphStartScrollY = this.morphSourceScrollY();
    const anim = previewMorphCloseAnim();
    anim.onFinish = (): void => {
      if (this.morphEpoch !== epoch) {
        return;
      }
      this.morphOverlayShow = false;
    };
    this.getUIContext().animateTo(anim, () => {
      this.morphX = rect[0];
      this.morphY = rect[1];
      this.morphW = rect[2];
      this.morphH = rect[3];
      this.morphRadius = 18;
      this.morphBgOpacity = 0;
    });
  }

  /**
   * 关闭预览：按当前图索引定位本地文件与宫格格子 → 飞行层先落到「全屏终态」（与模态
   * 当前帧逐像素一致）→ **同帧瞬收模态**（无间隙）→ 弹簧飞回格子矩形、黑幕同步淡出。
   * 当前图无本地文件/无格子（补页图）→ 兜底瞬关。
   */
  private finishClosePreview(index: number): void {
    if (!this.previewShow) {
      return;
    }
    // 滚动跟随基线：按**本次飞行的来源容器**取（详情页 scroll / 图墙 grid 各算各的）
    this.morphFollowY = 0;
    this.morphStartScrollY = this.morphSourceScrollY();
    const epoch = ++this.morphEpoch;
    const urlsObj: Object | undefined = this.previewParams['urls'];
    const urls: string[] = Array.isArray(urlsObj) ? (urlsObj as string[]) : [];
    const url: string = index >= 0 && index < urls.length ? urls[index] : '';
    const local = url.length > 0 ? this.getMorphLocalPath(url) : null;
    // 飞回**来源格子**（帖子宫格 dtgu_ / 分栏相册卡 dtal_ / 图墙格 dtwl_）：
    // 旧实现写死 dtgu_，从相册卡或图墙打开的图关闭时会找不到格子 → 直接瞬关（无动画）。
    // 格子已被虚拟容器回收/滚出视口时 getVpRectById 返回 null → 走瞬关兜底（规范 §6.3：不做无效长动画）。
    const sourceCellId: string = this.openCellNodeId.length > 0
      ? this.openCellNodeId
      : (url.length > 0 ? this.gridCellNodeId([url], 0) : '');
    const rect = sourceCellId.length > 0 ? this.getVpRectById(sourceCellId) : null;
    if (local === null || rect === null) {
      this.previewShow = false;
      return;
    }
    this.decodeMorphPixelMap(local).then((pm: image.PixelMap | null): void => {
      if (this.morphEpoch !== epoch) {
        return;
      }
      if (pm === null) {
        this.previewShow = false;
        return;
      }
      pm.getImageInfo().then((info: image.ImageInfo): void => {
        if (this.morphEpoch !== epoch) {
          return;
        }
        if (info.size.width <= 0 || info.size.height <= 0) {
          this.previewShow = false;
          return;
        }
        const aspect = info.size.width / info.size.height;
        const start = this.containRectFor(aspect);
        // 同帧交接：飞行层先呈现模态当前帧（已解码位图，零空窗），模态随即卸载——无任何跳变
        this.morphPixelMap = pm;
        this.morphSrc = local;
        this.morphX = start[0];
        this.morphY = start[1];
        this.morphW = start[2];
        this.morphH = start[3];
        this.morphRadius = 0;
        this.morphBgOpacity = 1;
        this.morphOverlayShow = true;
        this.previewShow = false;
        const anim = previewMorphCloseAnim();
        anim.onFinish = (): void => {
          if (this.morphEpoch !== epoch) {
            return;
          }
          this.morphOverlayShow = false;
        };
        this.getUIContext().animateTo(anim, () => {
          this.morphX = rect[0];
          this.morphY = rect[1];
          this.morphW = rect[2];
          this.morphH = rect[3];
          this.morphRadius = 18;
          this.morphBgOpacity = 0;
        });
      });
    });
  }

  @Builder
  ImageGrid(images: string[], capMaxWidth: boolean = true, singlePreview: boolean = false, origins: string[] = []) {
    Grid() {
      ForEach(images, (img: string, idx: number) => {
        GridItem() {
          Stack() {
            ThreadGridImage({
              src: img,
              isDark: this.isDark,
              onAspect: (aspect: number): void => {
                if (aspect > 0) {
                  this.gridAspectByUrl.set(img, aspect);
                }
              }
            })
              .width('100%')
              .height(this.gridCellHeight())
          }
          .width('100%')
          .height(this.gridCellHeight())
          // 一镜到底 v2.4（2026-09-27）：格子挂 URL 哈希定位 id，点击时/关闭时由
          // componentUtils 查实时矩形作为飞行起/终点（px→vp 换算见 getVpRectById）。
          .id(this.gridCellNodeId(images, idx))
          .onClick(() => {
            // 预览提速 P3（2026-09-23）：点击即拉——打开预览前先把点击图的基础档
            // 灌进 ImageCache（闸门 priority=1 插队），模态转场动画期间下载已在并行进行；
            // 预览首图同步直出/高清升级都吃这条在途链。已在缓存则 warmImages 自动跳过。
            ImageCache.warmImages([ImageCache.toThumbUrl(img)], 1, 1, 'g_');
            // 高清档入口并行（2026-09-26）：点击目标图的 720 档随转场动画同步起跑，
            // 进预览首图的高清升级已在中途——治「原图加载慢」的第一棒；
            // pv_ 已在缓存时 resolvePreview 内部直接命中返回，零重复下载
            ImageCache.resolvePreview(img).catch((): void => {});
            // 楼中楼宫格（singlePreview=true）：单张预览——urls 只含当前这张（单元素 Swiper 不可滑），
            // 不带流式补页上下文；v2.4 起同样参与一镜到底（URL 哈希定位）。
            if (singlePreview) {
              // 楼中楼单图：原图直链随 singleParams 透传（缺失回落省流档）
              const singleParams: Record<string, Object> = {
                'urls': [img],
                'origins': [idx < origins.length ? origins[idx] : '']
              };
              this.openImagePreview(singleParams, this.gridCellNodeId(images, idx), img);
              return;
            }
            const allImages = this.collectAllImages();
            // 预览 index = 点击图自身在全局列表的精确位置（v2.4：不再用首图 URL 推偏移，
            // 首图不在列表/重复时会把整组映射错到全局第 0 张）
            let globalIdx: number = allImages.indexOf(img);
            if (globalIdx < 0) {
              globalIdx = this.getImageGlobalOffset(images) + idx;
            }
            // 图片流式补页（2026-09-17）：预览滑到已加载图片末尾时，会按同一组分页参数
            // （tid/sortType/seeLz/forumId/commentRn）继续拉取后续楼层页并追加图片，
            // 使「未加载楼层的图片」也能直接滑到，无需先滚回列表加载楼层。
            // loadedPage/totalPage 用于给出补页游标与上限（详见 ImagePreview.ets 的流式补页说明）。
            const previewParams: Record<string, Object> = {
              'urls': allImages,
              'origins': this.collectAllOrigins(),
              'index': globalIdx,
              'tid': this.tid,
              'sortType': this.sortType,
              'seeLz': this.seeLz,
              'forumId': this.forumId,
              'commentRn': this.commentRn,
              'loadedPage': this.currentPage,
              'totalPage': this.totalFloorPage
            };
            this.openImagePreview(previewParams, this.gridCellNodeId(images, idx), img);
          })
        }
      }, (img: string, idx: number) => img)
    }
    .columnsTemplate('1fr 1fr 1fr')
    .columnsGap(6)
    .rowsGap(6)
    .width('100%')
    // 显式总高（错位修复）：行数 × 格高 + 行间隙，消除 FlowItem 内 Grid 自测量的不确定性
    .height(Math.ceil(images.length / 3) * this.gridCellHeight() + (Math.ceil(images.length / 3) - 1) * 6)
    // §4.9 DT-J：通栏卡限宽 336 防三列被均分到 1000+vp（每格 ≈ 320vp）而格高恒 120 → 图片横向拉伸。
    // 列内卡（capMaxWidth=false）跟随列宽 '100%'；手机档通栏可用宽 ≈ 296vp < 336 → 封顶不生效（逐像素不变）。
    .constraintSize({ maxWidth: capMaxWidth ? DETAIL_IMAGE_GRID_MAX_WIDTH : '100%' })
  }

  // 提取唯一表情URL集合（给隐藏预取Image跑onComplete/onError用）
  private uniqueEmojiUrls(fragments: ContentFragment[]): string[] {
    const out: string[] = [];
    const seen: Record<string, boolean> = {};
    for (const f of fragments ?? []) {
      if (f.type === ContentFragmentType.EMOJI && f.imageUrl && f.imageUrl.length > 0) {
        if (!seen[f.imageUrl]) {
          seen[f.imageUrl] = true;
          out.push(f.imageUrl);
        }
      }
    }
    return out;
  }

  /** 是否为表情包片段（带 meme pckId/picId 的 EMOJI）——独立渲染 + 长按收藏用 */
  private isMemeFrag(f: ContentFragment): boolean {
    return f.type === ContentFragmentType.EMOJI
      && f.memePckId !== undefined && f.memePicId !== undefined
      && f.memePckId > 0 && f.memePicId > 0;
  }

  /** 文字片段（黄豆表情/文本/链接，走 Text+Span 行内渲染）——排除表情包 */
  private textFrags(fragments: ContentFragment[]): ContentFragment[] {
    return fragments.filter((f: ContentFragment): boolean => !this.isMemeFrag(f));
  }

  /** 表情包片段（独立图片渲染） */
  private memeFrags(fragments: ContentFragment[]): ContentFragment[] {
    return fragments.filter((f: ContentFragment): boolean => this.isMemeFrag(f));
  }

  /** 表情包独立渲染的宽高比（有真实宽高用 w/h，否则 1:1 兜底） */
  private memeAspect(f: ContentFragment): number {
    if (f.memeWidth !== undefined && f.memeHeight !== undefined && f.memeWidth > 0 && f.memeHeight > 0) {
      return f.memeWidth / f.memeHeight;
    }
    return 1;
  }

  /** 长按表情包 → 收藏到本地（P4.17，纯本地 Preferences，无需接口） */
  private async collectLocalMemeFromFrag(frag: ContentFragment): Promise<void> {
    const url: string = frag.memeOriginUrl ?? frag.imageUrl ?? '';
    if (url.length === 0) {
      return;
    }
    try {
      const store: LocalMemeStore = LocalMemeStore.getInstance();
      await store.init(getContext(this) as common.Context);
      const item: LocalMemeItem = {
        url: url,
        thumb: frag.imageUrl ?? url,
        width: frag.memeWidth ?? 0,
        height: frag.memeHeight ?? 0,
        addedAt: Date.now()
      };
      await store.add(item);
      this.getUIContext().getPromptAction().showToast({ message: '已收藏到本地' });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '收藏失败，请重试' });
    }
  }

  /** 预览器收藏回调 → 打开收藏确认弹窗（P4.19 恢复弹窗，快照 url/pckId/picId/缩略图） */
  private askCollectMeme(url: string, pckId: number, picId: number): void {
    this.collectMemePckId = pckId;
    this.collectMemePicId = picId;
    this.collectMemeThumb = url;
    this.collectMemeUrl = url;
    this.collectMemeController.open();
  }

  /** 确认收藏 → 收藏到本地（P4.17 本地收藏，不走账号级 collect 接口） */
  private async doCollectMeme(): Promise<void> {
    this.collectMemeController.close();
    const u: string = this.collectMemeUrl;
    if (u.length === 0) {
      return;
    }
    try {
      const store: LocalMemeStore = LocalMemeStore.getInstance();
      await store.init(getContext(this) as common.Context);
      const item: LocalMemeItem = {
        url: u,
        thumb: u,
        width: 0,
        height: 0,
        addedAt: Date.now()
      };
      await store.add(item);
      this.getUIContext().getPromptAction().showToast({ message: '已收藏到本地' });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '收藏失败，请重试' });
    }
  }

  @Builder
  RichTextContent(fragments: ContentFragment[], fallbackText: string, fontSize: number, fontColor: ResourceColor, lineHeightVal: number, regionKey: string, onTap?: () => void) {
    Column() {
      if (fragments && fragments.length > 0) {
        // 启动 EmojiLoader HTTP 预取（带 Referer/UA 防盗链头，下载字节→PixelMap），完成后 readyEmojiUrls 触发重绘
        ForEach(this.uniqueEmojiUrls(fragments), (emojiUrl: string) => {
          Blank()
            .width(0)
            .height(0)
            .onAppear(() => this.prefetchEmojisWithLoader([emojiUrl]))
        }, (u: string) => u)
        // 真正的富文本显示：
        // - EmojiLoader 已拿到 PixelMap → ImageSpan(PixelMap) 直接渲染（彻底绕开防盗链）
        // - 尚未下载完成 → 显示 "[中文]" 占位，下载完成后自动切到图
        // - 已被判定下载失败 → 显示 "[中文]" 兜底文本
        // 单元素 ForEach 包裹（key 含复制重建纪元）：复制完成后自增纪元 → key 变化 → Text 节点整体重建
        // → 选中态随节点销毁清除。纪元未变时 key 相同、节点复用，零额外开销。
        ForEach([this.copyEpochOf(regionKey)], (copyEpoch: number) => {
          Text() {
            ForEach(this.textFrags(fragments), (fragment: ContentFragment, idx: number) => {
              if (fragment.type === ContentFragmentType.EMOJI) {
                if ((fragment.imageUrl && fragment.imageUrl.length > 0) && this.hasReadyEmoji(fragment.imageUrl) && EmojiLoader.has(fragment.imageUrl)) {
                  ImageSpan(EmojiLoader.get(fragment.imageUrl) as image.PixelMap)
                    .width(fontSize * 1.2)
                    .height(fontSize * 1.2)
                    .verticalAlign(ImageSpanAlignment.CENTER)
                    .objectFit(ImageFit.Contain)
                    .borderRadius(fontSize * 0.18)
                } else if ((fragment.imageUrl && fragment.imageUrl.length > 0) && this.hasFailedEmoji(fragment.imageUrl) && fragment.text && fragment.text.length > 0) {
                  // EmojiLoader 下载失败（URL 无效）且有描述文本 → 文本兜底，避免空白
                  Span(fragment.text)
                    .fontSize(fontSize)
                    .fontColor(fontColor)
                } else if (fragment.imageUrl && fragment.imageUrl.length > 0) {
                  // 下载中 / 无文本的失败 → 直接 ImageSpan(url) 尝试（CDN 无防盗链，可直连渲染）
                  ImageSpan(fragment.imageUrl)
                    .width(fontSize * 1.2)
                    .height(fontSize * 1.2)
                    .verticalAlign(ImageSpanAlignment.CENTER)
                    .objectFit(ImageFit.Contain)
                    .borderRadius(fontSize * 0.18)
                } else if (fragment.text && fragment.text.length > 0) {
                  Span(fragment.text)
                    .fontSize(fontSize)
                    .fontColor(fontColor)
                }
              } else if (fragment.type === ContentFragmentType.IMAGE) {
                // Skip IMAGE fragments here — they are rendered separately by ImageGrid
              } else if (fragment.type === ContentFragmentType.LINK) {
                // 可点击超链接：主题色高亮 + 下划线，点击弹"是否跳转链接"确认卡片
                Span(fragment.text)
                  .fontSize(fontSize)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.isDark ? '#7FB8FF' : '#2F6BE8')
                  .decoration({
                    type: TextDecorationType.Underline,
                    color: this.isDark ? '#7FB8FF' : '#2F6BE8'
                  })
                  .onClick(() => {
                    this.openPendingLink((fragment.link !== undefined && fragment.link.length > 0) ? fragment.link : fragment.text);
                  })
              } else {
                Span(fragment.text)
                  .fontSize(fontSize)
                  .fontColor(fontColor)
              }
            }, (fragment: ContentFragment, idx: number) => this.hasReadyEmoji(fragment.imageUrl ?? '')
              ? `${idx}_${fragment.type}_${fragment.text}_${fragment.imageUrl ?? ''}_r`
              : this.hasFailedEmoji(fragment.imageUrl ?? '')
                ? `${idx}_${fragment.type}_${fragment.text}_${fragment.imageUrl ?? ''}_f`
                : `${idx}_${fragment.type}_${fragment.text}_${fragment.imageUrl ?? ''}_w`)
          }
          .fontSize(fontSize)
          .fontColor(fontColor)
          .lineHeight(lineHeightVal)
          .width('100%')
          // 长按选中复制（docs/帖子详细页长按复制文字功能补全.md 方案 A）：
          // LocalDevice 允许跨应用粘贴；draggable(false) 关闭选中拖拽防与滚动抢手势；
          // 选中色按系统默认；onCopy 弹「复制成功」并自增纪元清除选中态
          .copyOption(CopyOptions.LocalDevice)
          .draggable(false)
          .onCopy(() => { this.onTextCopied(regionKey); })
          // 单击正文（A2 整卡方案补全）：copyOption 的 Text 会接管触摸导致单击不冒泡到整卡
          // → 带可选 onTap 的调用处（楼中楼评论）显式挂回调实现"点文字=回复"；
          // 与长按选择是两种手势（按住时长区分），互不干扰；不传 onTap 时为空操作（正文等场景无影响）
          .onClick(() => {
            if (onTap !== undefined) {
              onTap();
            }
          })
        }, (copyEpoch: number) => `${regionKey}_${copyEpoch}`)
        // 表情包独立渲染（P4.6）：块级图片（对齐官方"表情包=图片"），点击打开预览（收藏走预览器里的收藏钮）
        ForEach(this.memeFrags(fragments), (frag: ContentFragment) => {
          Image(frag.imageUrl ?? '')
            .width('100%')
            .constraintSize({ maxWidth: 320 })
            .aspectRatio(this.memeAspect(frag))
            .borderRadius(12)
            .objectFit(ImageFit.Cover)
            .margin({ top: 6 })
            .onClick(() => {
              // 表情包打开单张预览：urls 用**合法域名原图**（memeOriginUrl，收藏 pic2id 需要），带 meme id
              const previewUrl: string = frag.memeOriginUrl ?? frag.imageUrl ?? '';
              const memeParams: Record<string, Object> = {
                'urls': [previewUrl],
                'memePckId': frag.memePckId ?? 0,
                'memePicId': frag.memePicId ?? 0,
              };
              this.openImagePreview(memeParams, '', previewUrl);
            })
            // 长按 350ms → 收藏到本地（P4.17），表情面板「本地」tab 可见
            .gesture(LongPressGesture({ duration: 350 })
              .onAction(() => { this.collectLocalMemeFromFrag(frag); }))
        }, (frag: ContentFragment) => `meme_${frag.memePckId}_${frag.memePicId}`)
      } else {
        // 与 Span 分支同款纪元重建：复制完成后清选中态
        ForEach([this.copyEpochOf(regionKey)], (copyEpoch: number) => {
          Text(fallbackText)
            .fontSize(fontSize)
            .fontColor(fontColor)
            .lineHeight(lineHeightVal)
            .width('100%')
            .copyOption(CopyOptions.LocalDevice)
            .draggable(false)
            .onCopy(() => { this.onTextCopied(regionKey); })
            .onClick(() => {
              if (onTap !== undefined) {
                onTap();
              }
            })
        }, (copyEpoch: number) => `${regionKey}_${copyEpoch}`)
      }
    }
    .width('100%')
  }

  // ===== 跳转官方贴吧（底部胶囊行「跳转」钮 → 确认弹窗 → 拉起官方 App 对应帖子）=====

  /** 帖子网页版链接（浏览器兜底 / 复制 / 弹窗预览用；只带 tid，不带任何登录态参数） */
  private threadWebUrl(): string {
    return `https://tieba.baidu.com/p/${this.tid}`;
  }

  /**
   * 拉起官方贴吧用的链接：贴吧 EntryAbility 的 skills 只声明了
   * scheme=https + host=wapp.baidu.com（另有 tiebaapp://router/portal、com.baidu.tieba://unidispatch），
   * 并不匹配 tieba.baidu.com，所以必须用 wapp 域名才能落到 App 内的帖子页。
   */
  private threadAppUrl(): string {
    return `https://wapp.baidu.com/p/${this.tid}`;
  }

  /**
   * 弹窗卡片宽度（vp）= min(屏幕宽 − 48vp, 400)，T-H 同款封顶——**弹窗不拉伸**（2026-09-15 用户拍板）。
   * 原实现只有下限 200 无封顶：平板屏宽 vp 下弹窗拉成通栏（系统默认 400 上限未兜住）。
   * ArkTS 的 Dimension 只接受数值 / 百分比 / 资源，不接受 calc 字符串，故换算成数值。
   * 手机档「屏宽 − 48」= 312 < 400，逐像素不变；窗口实宽优先（小窗 display ≠ 窗口），未就绪退 display。
   */
  private dialogCardWidth(): number {
    // 窗口实宽优先（2026-09-17 小窗 / 分屏适配）：小窗下 display ≠ 窗口，按 display 算会溢出窗口；
    // 全屏下两者等价。currentWidth 未就绪再退 display。
    let widthVp: number = 0;
    if (this.currentWidth > 0) {
      widthVp = this.currentWidth;
    } else {
      try {
        const info: display.Display = display.getDefaultDisplaySync();
        widthVp = info.width / info.densityPixels;
      } catch (e) {
        widthVp = 0;
      }
    }
    const w: number = widthVp - 48;
    const capped: number = w > 400 ? 400 : w;
    return Math.max(200, capped);
  }

  /**
   * 跳转官方贴吧确认弹窗（系统 CustomDialog + API 26 沉浸光感）。
   * 取自工程内同款确认卡片的口径（§4.3 / §6.4）：宽度 dialogCardWidth()、圆角 32、
   * 遮罩 #06000000、底部锚点、开合动画 220/200ms；玻璃层交给 options.systemMaterial
   * （ImmMaterial.dialog()）。
   * **上移量不是收藏 / 进吧页的 110 而是 140** —— 本页底部比它们多叠了一层「排序胶囊行」，
   * 110 会正好压在「正序 / 只看全部」两枚胶囊上（推导见下方 offset 注释）。
   * onWillDismiss 承接「点遮罩 / 返回键 / 侧滑」→ 与取消钮共用 closeJumpDialog（§4.5）。
   */
  private jumpDialogController: CustomDialogController = new CustomDialogController({
    builder: JumpTiebaDialogCard({
      isDark: $isDark,
      fontScale: $fontScale,
      targetUrl: $jumpUrlPreview,
      onConfirm: () => { this.confirmJump(); },
      onDismiss: () => { this.closeJumpDialog(); }
    }),
    autoCancel: true,
    // 底部锚点 + 上移 140vp（用户指定值）。本页底部比收藏页多叠一层，不能套收藏页的 -110：
    //   评论悬浮岛：底距 30 + 高 66 → 占「距底 30~96」；
    //   排序胶囊行：底距 96 + 高 46 → 占「距底 96~142」，行内 padding top4/bottom8 托着
    //   高 34 的钮体 → 钮体本体占「距底 104~138」。
    // 140 时弹窗底边落在钮体顶边(138)之上 2vp —— 刚好擦过胶囊行上沿、不盖住两枚胶囊文字。
    // ⚠️ 无特殊要求勿改回 -110（会实压在排序胶囊上），勿改回居中。
    alignment: DialogAlignment.Bottom,
    offset: { dx: 0, dy: -140 },
    maskColor: '#06000000',
    cornerRadius: 32,
    width: this.dialogCardWidth(),
    customStyle: false,
    systemMaterial: ImmMaterial.dialog(),
    openAnimation: { duration: 220, curve: Curve.EaseOut },
    closeAnimation: { duration: 200, curve: Curve.EaseInOut },
    // 点遮罩 / 返回键统一走 closeJumpDialog（与自绘浮层时期「点蒙层关闭」语义一致）
    onWillDismiss: () => { this.closeJumpDialog(); }
  });

  /** 收藏表情确认弹窗（P4.6）：系统 CustomDialog + 沉浸材质，居中展示 */
  private collectMemeController: CustomDialogController = new CustomDialogController({
    builder: CollectMemeDialogCard({
      isDark: $isDark,
      fontScale: $fontScale,
      thumb: $collectMemeThumb,
      onConfirm: () => { this.doCollectMeme(); },
      onDismiss: () => { this.collectMemeController.close(); }
    }),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    maskColor: '#06000000',
    cornerRadius: 32,
    width: this.dialogCardWidth(),
    customStyle: false,
    systemMaterial: ImmMaterial.dialog(),
    openAnimation: { duration: 220, curve: Curve.EaseOut },
    closeAnimation: { duration: 200, curve: Curve.EaseInOut }
  });

  /** showJumpDialog 变化即驱动系统弹窗 open/close（既有 `this.showJumpDialog = x` 调用点零改动） */
  onShowJumpChanged(): void {
    if (this.showJumpDialog) {
      this.jumpDialogController.open();
    } else {
      this.jumpDialogController.close();
    }
  }

  /**
   * 回复须知弹窗（P1 回复功能）：几何逐项复刻 jumpDialogController。
   * 「仍要回复」回调里 dontShowAgain=true 时落盘 CACHE_KEY.REPLY_NOTICE_OFF（与设置开关双向挂钩）。
   */
  private replyNoticeController: CustomDialogController = new CustomDialogController({
    builder: ReplyNoticeDialogCard({
      isDark: $isDark,
      fontScale: $fontScale,
      onConfirmReply: (dontShowAgain: boolean) => { this.confirmReplyNotice(dontShowAgain); },
      onJump: () => { this.replyNoticeController.close(); this.confirmJump(); },
      onDismiss: () => { this.replyNoticeController.close(); }
    }),
    autoCancel: true,
    alignment: DialogAlignment.Bottom,
    offset: { dx: 0, dy: -140 },
    maskColor: '#06000000',
    cornerRadius: 32,
    width: this.dialogCardWidth(),
    customStyle: false,
    systemMaterial: ImmMaterial.dialog(),
    openAnimation: { duration: 220, curve: Curve.EaseOut },
    closeAnimation: { duration: 200, curve: Curve.EaseInOut },
    onWillDismiss: () => { this.replyNoticeController.close(); }
  });

  /** 底栏回复入口（跳转框 / 发送钮共用）：登录校验 → 未关提醒先弹回复须知，否则直开回复面板 */
  private onReplyEntryTap(): void {
    // 预览阻塞态门控（2026-12-06）：预览打开/打开 morph/关闭飞回中，下层点击穿透兜底不弹回复须知
    if (this.previewShow || this.openingMorph || this.morphOverlayShow) {
      return;
    }
    if (!AuthManager.getInstance().isLogin()) {
      this.getUIContext().getPromptAction().showToast({ message: '请先登录贴吧账号' });
      return;
    }
    if (this.replyNoticeOff) {
      this.openReplyPanel('', '');
      return;
    }
    this.replyNoticeController.open();
  }

  /** 回复须知「仍要回复」：勾选不再提示则落盘（设置-使用习惯开关随之关闭），然后打开回复面板 */
  private confirmReplyNotice(dontShowAgain: boolean): void {
    this.replyNoticeController.close();
    if (dontShowAgain) {
      this.replyNoticeOff = true;
      CacheManager.getInstance().put(CACHE_KEY.REPLY_NOTICE_OFF, '1').catch(() => { /* 落盘失败仅影响下次 */ });
    }
    this.openReplyPanel('', '');
  }

  /**
   * 打开回复面板：实测底栏回复胶囊矩形（含 islandNudge 位移后的真实窗口坐标）作为 morph 起点。
   * 长按胶囊 = 跳转官方（openJumpDialog），此处点击 = 回复。
   */
  private openReplyPanel(prefill: string, floorNum: string, pid: string = '', author: string = '', replyUid: string = '', subPostPid: string = ''): void {
    // 预览阻塞态门控（2026-12-06）：预览打开/打开 morph/关闭飞回中，下层点击穿透兜底不弹回复框
    // （关闭飞回期间飞行层为纯视觉层保留滚动跟随；楼层整卡/楼中楼卡/正文 onTap 全部收口此处，一处守卫全覆盖）
    if (this.previewShow || this.openingMorph || this.morphOverlayShow) {
      return;
    }
    if (this.tid.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '帖子信息暂不可用' });
      return;
    }
    this.replyPrefill = prefill;
    this.replyFloorNum = floorNum;
    // 楼中楼模式（P3）：楼层「回复」按钮带 pid/作者 → AddPost quote_id/repostid=楼层pid；
    // subPostPid 非空 = 回复某条楼中楼评论（+sub_post_id/reply_uid）；主楼入口 pid 为空 → 主楼通道
    this.replyPid = pid;
    this.replyAuthor = author;
    this.replyUid = replyUid;
    this.replySubPid = subPostPid;
    this.replyMode = pid.length > 0 ? 'comment' : 'post';
    // 终态卡宽：宽屏吃 dockPillWidth 口径（不变宽纯纵向 morph），手机屏宽 −48
    this.replyPanelWidth = this.isWideFormDevice
      ? this.dockPillWidth()
      : (this.currentWidth - 48 > 240 ? this.currentWidth - 48 : 240);
    let anchored: boolean = false;
    try {
      const rect = componentUtils.getRectangleById('reply_pill');
      const ui = this.getUIContext();
      const ax: number = ui.px2vp(rect.windowOffset.x);
      const ay: number = ui.px2vp(rect.windowOffset.y);
      const aw: number = ui.px2vp(rect.size.width);
      const ah: number = ui.px2vp(rect.size.height);
      // 合理性校验（三轮修复：首次点开时官方岛可能尚未完成布局，量到屏幕顶部的错值，
      // 卡片像从顶上飞下来）——矩形必须在屏幕下半部、宽高非零，否则走几何兜底
      if (aw > 10 && ah > 10 && ay > this.pageHeight * 0.45 && ax >= 0 && ax + aw <= this.currentWidth + 1) {
        this.replyAnchor = { x: ax, y: ay, width: aw, height: ah };
        anchored = true;
      }
    } catch (e) {
      // 组件未挂载/未布局：走几何兜底
    }
    if (!anchored) {
      // 实测失败/非法兜底：按 dock 几何推算（岛宽居中 + 底距 30 + 岛内竖直居中）——位置恒正确
      const pillW: number = this.dockPillWidth() - 96;
      this.replyAnchor = {
        x: (this.currentWidth - pillW) / 2,
        y: this.pageHeight - this.dockBottomMargin() - this.dockPillHeight() / 2 - 23,
        width: pillW,
        height: 46
      };
    }
    this.replyShow = true;
  }

  /** 回复面板关闭动画结束（ReplySheet onClose 回调） */
  private onReplyPanelClosed(): void {
    this.replyShow = false;
  }

  /** @ 提及候选（P2.3）：本帖参与者——已加载楼层作者去重，带真实头像（按楼层顺序，上限 50） */
  private replyMentionCandidates(): MentionCandidate[] {
    const list: MentionCandidate[] = [];
    const seen: string[] = [];
    for (const f of this.floors) {
      const n: string = (f.author ?? '').trim();
      if (n.length > 0 && seen.indexOf(n) === -1) {
        seen.push(n);
        list.push({ name: n, avatar: f.authorAvatar ?? '' });
      }
      if (list.length >= 50) {
        break;
      }
    }
    return list;
  }

  /**
   * 回复面板发布成功（P3.4 热刷新）：不重拉整帖（避免骨架屏闪烁与滚动位置丢失），
   * 把刚发布的内容**本地插入**对应位置：
   * - 楼中楼：append 到目标楼层 comments（commentsTotal+1）；
   * - 主楼：append 新楼层到楼层列表末尾（楼号 = 当前最大 + 1，pid 用响应返回值）。
   * 找不到目标楼层时兜底回退整帖刷新。界面更新走工程既有「局部替换 floors 数组」模式。
   */
  private onReplyPanelSent(kind: string, newPid: string, content: string, images?: string[]): void {
    const user = AuthManager.getInstance().getUser();
    const author: string = user !== null && user.name !== undefined && user.name.length > 0 ? user.name : '我';
    const avatar: string = user !== null && user.avatar !== undefined ? user.avatar : '';
    if (kind === 'comment') {
      const idx: number = this.floors.findIndex((f: FloorItem) => f.floorId === this.replyPid);
      if (idx < 0) {
        // 找不到目标楼层（楼层未加载/分页外）→ 兜底整帖刷新
        this.loadDetail(true);
        return;
      }
      const newComment: CommentItem = {
        // 网页端 comment/add 响应可能不带 pid → 本地合成 key（保 ForEach 唯一；点赞不可用为已知取舍）
        commentId: newPid.length > 0 ? newPid : `web_${Date.now()}`,
        author: author,
        authorAvatar: avatar,
        authorId: user !== null ? user.userId : '',
        parentPostId: this.replyPid,
        content: content,
        images: images,
        createTime: '刚刚',
        isAuthor: false,
      };
      this.floors = this.floors.map((f: FloorItem, i: number): FloorItem => {
        if (i !== idx) {
          return f;
        }
        const nextComments: CommentItem[] = [...(f.comments ?? []), newComment];
        return {
          floorId: f.floorId, floor: f.floor, author: f.author,
          authorAvatar: f.authorAvatar, authorId: f.authorId,
          contentText: f.contentText, images: f.images, fragments: f.fragments,
          createTime: f.createTime, isAuthor: f.isAuthor,
          comments: nextComments,
          commentsTotal: (f.commentsTotal ?? (f.comments ?? []).length) + 1,
          commentsHasMore: f.commentsHasMore,
          likeCount: f.likeCount, isLiked: f.isLiked,
          level: f.level, ipLocation: f.ipLocation,
        };
      });
      // 2026-12-07（回复"看不到、必须退出重进"根治）：单列已改为 List + LazyForEach(floorDataSource)，
      // 界面读的是数据源、不是 this.floors —— 只改 floors 不会产生任何通知，所以卡片不更新。
      // 这里同步通知数据源；LazyForEach 的 key 含 commentsTotal / comments.length，
      // 通知一到只有这一张卡换 key 重建，其它楼层与滚动位置零影响。
      this.floorDataSource.updateItem(idx, this.floors[idx]);
      this.bumpLocalRev();
      return;
    }
    // 主楼回复：新楼层追加到列表末尾。网页端响应若不带 pid → 用本地临时 key 占位，
    // 并静默重拉楼层列表按楼号回填真实 pid（P3.5）
    const maxFloor: number = this.floors.reduce((m: number, f: FloorItem) => Math.max(m, f.floor), 0);
    const localKey: string = newPid.length > 0 ? newPid : `local_${Date.now()}`;
    const item: FloorItem = {
      floorId: localKey,
      floor: maxFloor + 1,
      author: author,
      authorAvatar: avatar,
      contentText: content,
      images: images !== undefined ? images : [],
      createTime: '刚刚',
      isAuthor: false,
      likeCount: 0,
      isLiked: false,
    };
    this.floors = [...this.floors, item];
    // P4 修复：本地插入的新楼层同样要进挂载前缀，否则渐进挂载下不可见
    this.mountFloorsUpTo(this.floors.length);
    // 2026-12-07：同步数据源 —— 单列 List 走 LazyForEach(floorDataSource)，不通知就不会出现新卡。
    // append 是增量通知（onDataAdd），只多挂这一张，不重置滚动、不重载整表。
    this.floorDataSource.append([item]);
    this.bumpLocalRev();
    if (newPid.length === 0) {
      this.refreshNewFloorPidSilently(maxFloor + 1, localKey, content);
    }
  }

  /**
   * 主楼热刷新的 pid 补齐（P3.5，静默）：网页端 post/add 响应可能不含新楼层 pid，
   * 此时本地点位用临时 key 占位（点赞/回复按钮暂不可用）→ 延时重拉第一页楼层，
   * 按楼号匹配回填真实 floorId。找不到（翻页深处/接口失败）保持现状，零打扰。
   */
  private refreshNewFloorPidSilently(floorNo: number, localKey: string, content: string): void {
    setTimeout(() => {
      // 2026-12-07 跨页增强：当前不在末页时，回复实际落在「最后一页」，只拉第 1 页永远匹配不到。
      // 末页/单页帖仍按楼号匹配；跨页时按「自己的内容 + 楼层号 ≥ 本地最大楼层 + 1」匹配（网页通道不给 pid）。
      const onLastLoadedPage: boolean = this.currentPage >= this.totalFloorPage;
      const targetPage: number = onLastLoadedPage ? 1 : Math.max(1, this.totalFloorPage);
      const me = AuthManager.getInstance().getUser();
      const myName: string = me !== null && me.name !== undefined ? me.name : '';
      const request: Promise<ThreadDetailResult> = targetPage === 1
        ? this.startDetailRequest()
        : TiebaService.getInstance().fetchThreadDetail(
            this.tid, targetPage, this.sortType, this.seeLz, this.forumId, this.commentRn, 0);
      request.then((result: ThreadDetailResult) => {
        const wanted: string = content.trim();
        const matched: FloorItem | undefined = targetPage === 1
          ? result.floors.find((f: FloorItem): boolean => f.floor === floorNo && (f.floorId ?? '').length > 0)
          : result.floors.find((f: FloorItem): boolean =>
              (f.floorId ?? '').length > 0
              && f.floor >= floorNo
              && f.contentText.trim() === wanted
              && (myName.length === 0 || f.author === myName));
        if (matched === undefined) {
          return;
        }
        const idx: number = this.floors.findIndex((f: FloorItem): boolean => f.floorId === localKey);
        if (idx < 0) {
          return;   // 已被整表刷新替换掉，无需回填
        }
        this.floors = this.floors.map((f: FloorItem): FloorItem => {
          if (f.floorId !== localKey) {
            return f;
          }
          return {
            floorId: matched.floorId, floor: matched.floor > 0 ? matched.floor : f.floor, author: f.author,
            authorAvatar: f.authorAvatar, authorId: matched.authorId ?? f.authorId,
            contentText: f.contentText, images: f.images, fragments: f.fragments,
            createTime: f.createTime, isAuthor: f.isAuthor,
            comments: f.comments, commentsTotal: f.commentsTotal,
            commentsHasMore: f.commentsHasMore,
            likeCount: f.likeCount, isLiked: f.isLiked,
            level: f.level, ipLocation: f.ipLocation,
          };
        });
        // 回填 pid 同样要通知数据源（LazyForEach key 含 floorId，换 key 才会重建这张卡 →
        // 点赞/回复按钮从"占位不可用"变为可用）
        this.floorDataSource.updateItem(idx, this.floors[idx]);
        this.bumpLocalRev();
      }).catch(() => { /* 静默：补齐失败保持现状 */ });
    }, 1500);
  }

  private openJumpDialog(): void {
    if (this.tid.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '帖子信息暂不可用' });
      return;
    }
    // 打开前算好链接预览快照（弹窗内取不到宿主方法 threadWebUrl）
    this.jumpUrlPreview = this.threadWebUrl();
    this.showJumpDialog = true;
  }

  private closeJumpDialog(): void {
    this.showJumpDialog = false;
  }

  /** 官方贴吧是否已安装（只判断包是否存在，不读取内部结构字段） */
  private isTiebaInstalled(): boolean {
    try {
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoSync(TIEBA_OFFICIAL_BUNDLE, bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return info !== undefined && info !== null;
    } catch (e) {
      return false;
    }
  }

  /** 隐式拉起（浏览器 / 应用市场网页） */
  private startViewUrl(url: string): void {
    const hostCtx = this.getUIContext().getHostContext();
    if (!hostCtx) {
      return;
    }
    try {
      const ctx: common.UIAbilityContext = hostCtx as common.UIAbilityContext;
      const want: Want = { uri: url, action: 'ohos.want.action.viewData', type: 'text/plain' };
      ctx.startAbility(want).catch(() => {
        this.getUIContext().getPromptAction().showToast({ message: '打开失败，请稍后重试' });
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '打开失败，请稍后重试' });
    }
  }

  /**
   * 确认跳转：① 限定官方贴吧 + 帖子 uri（贴吧声明了 host skills 时直达帖子页，贴吧 LITE 同思路）
   * ② 显式拉起官方贴吧入口（进 App 首页）③ 回落浏览器网页版 ④ 复制链接
   */
  private async confirmJump(): Promise<void> {
    const url: string = this.threadWebUrl();
    const appUrl: string = this.threadAppUrl();
    this.showJumpDialog = false;
    const hostCtx = this.getUIContext().getHostContext();
    if (!hostCtx) {
      this.copyJumpLink(url);
      return;
    }
    const ctx: common.UIAbilityContext = hostCtx as common.UIAbilityContext;
    // ① 限定官方贴吧 + wapp 帖子链接：命中贴吧声明的 skills，直达 App 内帖子页
    try {
      await ctx.startAbility({
        bundleName: TIEBA_OFFICIAL_BUNDLE,
        uri: appUrl,
        action: 'ohos.want.action.viewData'
      });
      return;
    } catch (e) {
      this.logJumpFail('wapp直达', e);
    }
    // ② 显式指定 EntryAbility 并带 uri：App 在 onNewWant 里解析链接也能落到帖子页
    try {
      await ctx.startAbility({
        bundleName: TIEBA_OFFICIAL_BUNDLE,
        abilityName: 'EntryAbility',
        uri: appUrl,
        action: 'ohos.want.action.viewData'
      });
      return;
    } catch (e) {
      this.logJumpFail('EntryAbility+uri', e);
    }
    // ③ 系统提供的官方入口 Want（打开 App 首页）
    try {
      const launchWant: Want = bundleManager.getLaunchWantForBundleSync(TIEBA_OFFICIAL_BUNDLE);
      await ctx.startAbility(launchWant);
      return;
    } catch (e) {
      this.logJumpFail('launchWant', e);
    }
    // ③ 显式指定常见入口 ability 名兜底（查询三方包信息受权限限制，不能只依赖检测结果）
    const abilityCandidates: string[] = ['EntryAbility', 'MainAbility'];
    for (const abilityName of abilityCandidates) {
      try {
        await ctx.startAbility({ bundleName: TIEBA_OFFICIAL_BUNDLE, abilityName: abilityName });
        return;
      } catch (e) {
        this.logJumpFail(abilityName, e);
      }
    }
    // ④ 全部拉起失败：确认已安装则回落浏览器网页版，否则引导去应用市场
    if (this.isTiebaInstalled()) {
      try {
        await ctx.startAbility({ uri: url, action: 'ohos.want.action.viewData', type: 'text/plain' });
        return;
      } catch (e) {
        this.logJumpFail('浏览器', e);
      }
      this.copyJumpLink(url);
      return;
    }
    this.getUIContext().getPromptAction().showToast({ message: '未安装官方贴吧，正在前往应用市场' });
    this.startViewUrl(TIEBA_MARKET_URL);
  }

  /** 记录跳转失败原因，便于真机 hilog 定位（不会打扰用户） */
  private logJumpFail(step: string, e: Object): void {
    const err = e as BusinessError;
    console.info(`[跳转贴吧] ${step}失败 code=${err?.code ?? ''} msg=${err?.message ?? String(e)}`);
  }

  private copyJumpLink(url: string): void {
    try {
      const sysPasteboard = pasteboard.getSystemPasteboard();
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
      sysPasteboard.setData(pasteData, (err: BusinessError | undefined) => {
        const msg: string = err ? '复制失败，请手动复制' : '无法打开官方贴吧，链接已复制';
        this.getUIContext().getPromptAction().showToast({ message: msg });
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '无法打开官方贴吧，请手动复制链接' });
    }
  }

  // ===== 链接跳转确认（点击正文/楼层/楼中楼中的链接）=====
  private openPendingLink(url: string): void {
    if (!url || url.length === 0) return;
    this.pendingLinkUrl = url;
    this.showLinkDialog = true;
  }

  private closeLinkDialog(): void {
    this.showLinkDialog = false;
  }

  private copyPendingLink(): void {
    const url: string = this.pendingLinkUrl;
    if (url.length === 0) return;
    try {
      const sysPasteboard = pasteboard.getSystemPasteboard();
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
      sysPasteboard.setData(pasteData, (err: BusinessError | undefined) => {
        this.showLinkDialog = false;
        if (err) {
          this.getUIContext().getPromptAction().showToast({ message: `复制失败：${err.message ?? String(err)}` });
        } else {
          this.getUIContext().getPromptAction().showToast({ message: '链接已复制' });
        }
      });
    } catch (e) {
      this.showLinkDialog = false;
      this.getUIContext().getPromptAction().showToast({ message: '复制失败，请重试' });
    }
  }

  private confirmOpenLink(): void {
    const url: string = this.pendingLinkUrl;
    if (url.length === 0) return;
    const hostCtx = this.getUIContext().getHostContext();
    if (hostCtx === undefined || hostCtx === null) {
      this.copyLinkFallback(url);
      return;
    }
    try {
      const ctx: common.UIAbilityContext = hostCtx as common.UIAbilityContext;
      const want: Want = {
        uri: url,
        action: 'ohos.want.action.viewData',
        type: 'text/plain'
      };
      ctx.startAbility(want).then(() => {
        this.showLinkDialog = false;
      }).catch((err: BusinessError) => {
        // 拉起失败（无可用浏览器等）：复制兜底，避免用户感觉"点了没反应"
        this.showLinkDialog = false;
        this.copyLinkFallback(url);
      });
    } catch (e) {
      this.showLinkDialog = false;
      this.copyLinkFallback(url);
    }
  }

  // 无法拉起系统浏览器时的兜底：复制链接并提示
  private copyLinkFallback(url: string): void {
    try {
      const sysPasteboard = pasteboard.getSystemPasteboard();
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
      sysPasteboard.setData(pasteData, (err: BusinessError | undefined) => {
        const tip: string = err
          ? '无法打开浏览器，且复制失败，请手动复制'
          : '无法打开浏览器，链接已复制到剪贴板';
        this.getUIContext().getPromptAction().showToast({ message: tip });
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '无法打开浏览器，请手动复制链接' });
    }
  }

  // 链接跳转确认：暗蒙层 + 沉浸光感磨砂玻璃居中卡片 + 竖排操作按钮（风格与收藏页确认弹窗一致）
  @Builder
  LinkConfirmDialog() {
    Stack() {
      // 暗色蒙层，点击外部关闭
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#06000000')
        .onClick(() => { this.closeLinkDialog(); })
        .transition(TransitionEffect.opacity(0).animation({ duration: 180, curve: Curve.EaseOut }))

      Column() {
        // 标题 + URL 预览
        Column({ space: 6 }) {
          Text('是否跳转链接')
            .fontSize(fs(17, this.fontScale))
            .fontWeight(FontWeight.Medium)
            .fontColor(Theme.textPrimary(this.isDark))
            .textAlign(TextAlign.Center)
          Text(this.pendingLinkUrl)
            .fontSize(fs(13, this.fontScale))
            .fontColor(Theme.textSecondary(this.isDark))
            .lineHeight(fs(18, this.fontScale))
            .textAlign(TextAlign.Center)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
        .padding({ left: Spacing.lg, right: Spacing.lg, top: Spacing.lg, bottom: Spacing.md })

        // 竖向操作按钮：复制链接 / 确认 / 取消
        Column({ space: Spacing.sm }) {
          Button() {
            Text('复制链接')
              .fontSize(fs(15, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Theme.textPrimary(this.isDark))
          }
          .width('100%')
          .height(44)
          .backgroundColor(Theme.bgCard(this.isDark))
          .borderRadius(Radius.full)
          .accessibilityText('复制链接')
          .onClick(() => { this.copyPendingLink(); })

          Button() {
            Text('确认')
              .fontSize(fs(15, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
          }
          .width('100%')
          .height(44)
          .backgroundColor(Theme.brand())
          .borderRadius(Radius.full)
          .accessibilityText('确认跳转')
          .onClick(() => { this.confirmOpenLink(); })

          Button() {
            Text('取消')
              .fontSize(fs(15, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Theme.textPrimary(this.isDark))
          }
          .width('100%')
          .height(44)
          .backgroundColor(Theme.bgCard(this.isDark))
          .borderRadius(Radius.full)
          .accessibilityText('取消')
          .onClick(() => { this.closeLinkDialog(); })
        }
        .width('100%')
        .padding({ left: Spacing.lg, right: Spacing.lg, bottom: Spacing.lg })
      }
      .width(overlayCardWidth())
      .padding({ top: Spacing.md })
      .backgroundColor(Theme.sheetBg(this.isDark))
      .shadow(Theme.glassShadowStyle()).backgroundEffect(ImmBlur.control())
      .systemMaterial(ImmMaterial.control())
      .borderRadius(32)
      .border({ width: { top: 1.5 }, color: Theme.sheetTopGlow(this.isDark) })
      .shadow({ radius: 48, color: '#3D000000', offsetY: 18 })
      // 弹出动画与项目其它居中确认卡一致：缩放 + 上移 + 淡入
      .transition(TransitionEffect.scale({ x: 0.92, y: 0.92 }).combine(TransitionEffect.translate({ y: 24 })).combine(TransitionEffect.opacity(0)).animation({ duration: 220, curve: Curve.EaseOut }))
    }
    .width('100%')
    .height('100%')
    .zIndex(100)
    // 消失动画：整树淡出（根级 transition，否则 if 移除时子级退场不播）
    .transition(TransitionEffect.asymmetric(
      TransitionEffect.IDENTITY,
      TransitionEffect.opacity(0).animation({ duration: 200, curve: Curve.EaseInOut })
    ))
  }


  /** 底部评论输入条外壳：inIsland=true（官方悬浮岛路径）外壳透明，胶囊与官方材质由悬浮条本体承担；
   *  inIsland=false（旧叠放路径）保留整条玻璃大胶囊兜底。内部内容两路径共用 CommentBarBody。 */
  @Builder
  CommentBar(inIsland: boolean) {
    if (inIsland) {
      Row({ space: 8 }) {
        this.CommentBarBody()
      }
      // 岛内内容宽度（2026-09-13 回退）：曾改为 `dockPillWidth() − 16` 试图解决平板裁切，但 `dockPillWidth()`
      // 在手机档 = 296 → 减 16 后手机底栏内容宽从「全屏 100%」变成 280，**破坏了手机零回归**（用户已驳回，回退）。
      .width('100%')
      // 岛内高度跟随岛总高（单点 dockPillHeight：大折叠 62 / 平板手机 66），避免双 66 漂移
      .height(this.dockPillHeight())
      // 底栏内部居中（2026-09-13）：点赞 / 收藏 / 发送钮固定宽，「跳转」胶囊 layoutWeight(1)
      // 撑满剩余 → 内容填满岛宽；显式声明居中对齐作为意图表达。
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      // 垂直居中补偿（2026-09-13 二次确认·两端统一）：官方悬浮岛的系统留白**上多下少**（与形态无关，
      // 同一系统组件），无补偿时内容整体偏上 —— 平板档曾按「仅平板移除补偿」归零，真机随即复现
      // 「点赞 / 收藏 / 跳转 / 发送整体偏上、看似不齐」（各元素高 42/46/42，偏移量随高度略异）。
      // 故补偿恢复**两端统一** bottom 8（内容区上移 4vp 贴合官方岛视觉中心）；手机档本就是 8，零变化。
      // 大折叠（2026-09-15 真机反馈横竖屏均「上面留空多于下面」）：官方岛留白差在该形态更大，
      // 补偿加大到 16（再上移 4vp）拉平上下留空；同日随后岛高收 4（66→62），补偿同步 16→12
      // 使内容区 62−12=50 与改前 66−16=50 完全一致（元素相对位置零变化，仅岛更紧凑）；
      // 手机 / 平板维持 8 不变。微调点唯一（此常量）。
      .padding({ left: 0, right: 0, top: 0, bottom: isLargeFoldDevice() ? 12 : 8 })
    } else {
      Row({ space: 8 }) {
        this.CommentBarBody()
      }
      // 底栏不拉伸（2026-09-13）：原 `calc(100% - 64vp)` 在平板下同样会被拉成通栏，
      // 改固定宽（手机基线 296，与官方悬浮岛同宽）；父 `BottomDock` 的 Column 是
      // `align(Alignment.Bottom)` → 固定宽子项天然水平居中。
      .width(this.dockPillWidth())
      .height(66)
      .padding({ left: 6, right: 6, top: 4, bottom: 4 })
      // 外层整体玻璃胶囊：真磨砂（Regular）+ 极淡底/描边/轻影，点赞/收藏直接放在上面，不再套“框中框”。
      .backgroundColor(Theme.segGlass(this.isDark, false))
      .border({ width: 0.5, color: Theme.manualGlassBorder() })
      .backgroundBlurStyle(BlurStyle.Regular, { scale: 0.85 })
      .shadow(Theme.segGlassShadow(this.isDark, false))
      .borderRadius(33)
      .margin({ bottom: 30 })
    }
  }

  /**
   * 岛内跳转胶囊 / 发送钮垂直微调（vp）：仅大折叠生效，平板 / 手机 / 其它形态恒 0 逐像素不变。
   * 历史：66 岛时代两元素偏上 → 拨 +4；岛高收 62（2026-09-15）后官方系统留白同步收、
   * 两元素转为偏下 → 拨正量归 0 回归纯公式居中。微调点唯一（此常量），观感偏差变化时只调该值。
   */
  private islandNudge(): number {
    // 当前 = 0（62 岛下两元素纯公式即居中）；如真机再报偏差，按方向改此值（偏上为正、偏下为负）
    return 0;
  }

  /** 评论条内容（点赞/收藏 + 输入区 + 发送钮）：由 CommentBar 的两种外壳共用 */
  @Builder
  CommentBarBody() {
    // 点赞按钮（含计数）：直接放在底栏大胶囊背景上，不再套独立小玻璃框
    Row({ space: 3 }) {
      SymbolGlyph($r('sys.symbol.hand_thumbsup'))
        .fontSize(fs(22, this.fontScale))
        .fontColor([this.liked ? $r('sys.color.icon_emphasize') : $r('sys.color.icon_secondary')])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .hitTestBehavior(HitTestMode.Transparent)
      Text(`${this.detail?.likeCount ?? 0}`)
        .fontSize(fs(12, this.fontScale))
        .fontColor(this.liked ? $r('sys.color.icon_emphasize') : $r('sys.color.font_secondary'))
        .fontWeight(FontWeight.Medium)
        .maxLines(1)
        .constraintSize({ minWidth: 18 })
        .hitTestBehavior(HitTestMode.Transparent)
    }
    .height(42)
    .padding({ left: 8, right: 6 })
    .alignItems(VerticalAlign.Center)
    .onClick(() => { this.toggleLike(); })

    // 收藏按钮：同样去掉独立小玻璃框。
    // 短按 = 收藏 / 取消收藏（行为不变）；长按 350ms = 弹分类面板「收藏并归类」（方案 A：下滑/点遮罩关闭零副作用）。
    // 长按与点击同挂一个组件时，长按识别成功后点击事件不再触发（与收藏页收纳夹长按置顶同机制），故短按不会被长按入口抢走。
    Row() {
      SymbolGlyph($r('sys.symbol.bookmark'))
        .fontSize(fs(22, this.fontScale))
        .fontColor([this.collected ? $r('sys.color.icon_emphasize') : $r('sys.color.icon_secondary')])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .hitTestBehavior(HitTestMode.Transparent)
    }
    .height(42)
    .padding({ left: 6, right: 6 })
    .alignItems(VerticalAlign.Center)
    .accessibilityText(this.collected ? '取消收藏，长按收藏并归类' : '收藏，长按收藏并归类')
    .onClick(() => { this.collected = !this.collected; this.persistPersonalState(CACHE_KEY.PERSONAL_COLLECTED, this.collected); })
    .gesture(LongPressGesture({ fingers: 1, repeat: false, duration: 350 })
      .onAction(() => { this.openCategoryPicker(); }))

    // 回复入口（P1 回复功能，2026-12-04）：玻璃胶囊（文字四轮加回：用户要求恢复「写回复…」），
    // 点击 → 回复须知弹窗（可关）→ ReplySheet morph 面板；长按胶囊 = 保留的跳转官方入口。
    // id('reply_pill') 供 openReplyPanel 实测胶囊矩形作 morph 起点（接力盖住）。
    Row({ space: 10 }) {
      Row() {
        Text('写回复…')
          .fontSize(fs(14, this.fontScale))
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .layoutWeight(1)
      .height(46)
      .padding({ left: 16, right: 12 })
      .backgroundColor(Theme.manualGlass(this.isDark))
      .border({ width: 0.5, color: Theme.manualGlassBorder() })
      .backgroundBlurStyle(BlurStyle.Thin, { scale: 0.9 })
      .borderRadius(33)
      .alignItems(VerticalAlign.Center)
      .offset({ y: this.islandNudge() })
      .id('reply_pill')
      .accessibilityText('回复，长按跳转到官方贴吧')
      .onClick(() => { this.onReplyEntryTap(); })
      .gesture(LongPressGesture({ fingers: 1, repeat: false, duration: 350 })
        .onAction(() => { this.openJumpDialog(); }))

      // 发送按钮（维持底栏视觉平衡）：同样打开回复面板（真正发送在面板内，含二次确认）
      Button() {
        SymbolGlyph($r('sys.symbol.paperplane'))
          .fontSize(fs(20, this.fontScale))
          .fontColor([$r('sys.color.font_on_primary')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(42)
      .height(42)
      .margin({ right: 4 })
      .offset({ y: this.islandNudge() })
      .backgroundColor(Theme.glassAccent())
      .shadow({ radius: 10, color: this.isDark ? '#733173FF' : '#403173FF', offsetY: 2 })
      .borderRadius(Radius.full)
      .accessibilityText('回复')
      .onClick(() => { this.onReplyEntryTap(); })
    }
    .layoutWeight(1)
    .alignItems(VerticalAlign.Center)
  }
}
