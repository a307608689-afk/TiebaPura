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

/**
 * P1 回复面板（2026-12-04 回复功能批次）：
 * - 形态：酷安鸿蒙版同款「大圆角玻璃卡」——输入行 / 工具行（表情切换 + 发布）/ 收藏行内嵌一张卡，
 *   表情网格面板挂在卡片下缘（替换键盘区；与卡片 PANEL_GAP 分离、四 R 角独立玻璃块）。
 * - 材质：页面内自绘真磨砂（manualGlass + backgroundBlurStyle Regular + 白 rim + 阴影）。
 *   ⚠️ 官方 systemMaterial 方案已实验并回退（2026-12-04 P1.1）：CustomDialog（含 customStyle:true）
 *   子树容器挂材质被白名单拒绝（hilog 实证 out of scope）——已验生效的子树材质均在
 *   「customStyle:false + options.systemMaterial 背板」弹窗内（背板 = 采样源）；全屏透明自绘宿主
 *   无背板 → 拒。bindSheet（SheetOptions.systemMaterial 存在）是唯一候选，用户拍板求稳回退。
 * - 动画：「接力盖住」morph——面板覆盖层从宿主底栏回复胶囊的实测矩形起步
 *   （宿主经 componentUtils.getRectangleById 实测后传入 anchor），springMotion
 *   膨胀到终态（宽度 = panelWidth，高度 = 三行合计，圆角 33→24），scrim 同步淡入；
 *   关闭反向 morph 回胶囊矩形。键盘避让 = 五轮终版「系统钉输入行 + 实测反馈补抬」：
 *   avoidArea 数值不可信（真机 bottomRect.top 比可见键盘顶高 ~500px，IME 矩形含不可见区），
 *   只用其开/关状态——卡片贴底锚定，系统避让把聚焦输入行钉到真实键盘顶，400ms 后实测
 *   卡片渲染矩形反推真实键盘顶（kbTop = 卡片底 − 输入行以下行高），弹簧补抬使底距 8vp。
 *   返回手势：宿主 onBackPress → closeTick 自增 → 反向 morph 收面板。
 *   工具行图标 = 扁平系统符号（face_smiling / keyboard，用户拍板弃用 emoji 字符字形）。
 * - 发送：publishReply（web /f/commit/post/add），保留 pendingReply 二次点击确认；
 *   成功后反向 morph 关闭并回调 onSent（宿主刷新列表）。
 * - 表情：TiebaService.emojiPanelEntries() 黄豆全集，插入编码 `#(名称)`；
 *   展示 Image.interpolation(High) 高质量插值（源图 90×90 为公开库上限）。
 *   P4.22：移除 P2「收藏行」（长按黄豆收藏并悬浮在输入区），常用走「最近」tab，
 *   收藏走帖子长按 → 表情面板「本地」tab。
 */

import { curves, componentUtils, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { pasteboard, BusinessError } from '@kit.BasicServicesKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { TiebaService, EmojiPanelEntry, PicUploadResult, MemePackage, MemePic, MyMemeData } from '../service/TiebaService';
import { LocalMemeStore, LocalMemeItem } from '../service/LocalMemeStore';
import { WriteGuard, WriteKind } from '../service/WriteGuard';
import { GlobalUserResult, GlobalUserSearchData } from '../model/DataModel';
import { AuthManager } from '../service/AuthManager';
import { EmojiLoader } from '../network/EmojiLoader';
import { CacheManager } from '../cache/CacheManager';
import { CACHE_KEY } from '../common/Constants';
import { Theme, Radius, fs } from '../common/Theme';
import image from '@ohos.multimedia.image';

/** 底栏回复胶囊实测矩形（vp），morph 起点 */
export interface ReplyAnchor {
  x: number;
  y: number;
  width: number;
  height: number;
}

/** 输入框图文混排片段：isEmoji=true 时 content 为表情名（渲染图片），false 时为普通文字 */
interface InputSegment {
  isEmoji: boolean;
  content: string;
}

/** @ 提及候选（P2.3）：本帖参与者——名字 + 真实头像（空串回退首字占位） */
export interface MentionCandidate {
  name: string;
  avatar: string;
}

// ===== 卡内三行定高（vp）：morph 数值动画要求所有尺寸可数值化 =====
const CARD_PAD: number = 12;
const INPUT_H: number = 92;
const TOOL_H: number = 44;
const CARD_GAP: number = 8;
/** 选图缩略图行高（P4.2：单行横向滚动，56 缩略图 + 内边距） */
const THUMB_H: number = 56;
/** 表情面板与回复卡之间的间距（用户拍板：两块玻璃要有分离感） */
const PANEL_GAP: number = 12;
/** 键盘打开态：聚焦输入框底边超出卡片可见底边的延伸量（vp）——系统钉「输入框底」=键盘顶时，
 *  卡片可见底边被顶到键盘顶上方 8vp（对一次性/持续跟随两种避让行为都成立） */
const KB_GAP: number = 8;
const CARD_RADIUS_OPEN: number = 24;
const CARD_RADIUS_CLOSED: number = 33;
/** 表情面板高（窗口高比例）：替换键盘区，固定比例（悬浮键盘 / 宽屏口径一致） */
const PANEL_RATIO: number = 0.42;
/** 卡片贴底间距（覆盖层贴底锚定，键盘顶起由系统推页完成） */
const BOTTOM_GAP: number = 24;
/** 最近使用上限（P2：表情包/本地图 30 条） */
const RECENT_CAP: number = 30;
/** 最近黄豆上限（P4.29 用户拍板 10 条，超出替换最旧——黄豆占位小，避免过多占面板） */
const RECENT_EMOJI_CAP: number = 10;
/** 黄豆表情下载并发上限（P4.41：同时最多 6 个，避免一次性挤几百个连接导致部分下载失败永久显示文字） */
const EMOJI_DL_CONCURRENCY: number = 6;
/** 黄豆表情下载失败重试次数（P4.41：指数退避 0.5s/1s/2s，避免一次失败就永久显示文字） */
const EMOJI_DL_MAX_RETRY: number = 3;
/** @ 选择器高度（P2：作为卡片内容态高度） */
const MENTION_H: number = 280;
/** 关闭动画：缩回胶囊的 morph 基准时长（ms）——满展开时使用，快进慢出 */
const CLOSE_MORPH_MS: number = 200;
/** 关闭动画：最短时长（ms）——打开进度很小时按比例缩短，但不低于此值 */
const CLOSE_MORPH_MIN_MS: number = 130;
/** 表情面板淡出时长（ms）：切回键盘前先淡掉面板，避免高度瞬变 */
const EMOJI_FADE_OUT_MS: number = 100;
/** 表情↔键盘切换的卡片 morph 时长（ms）：与系统键盘升降节奏对齐，快进慢出 */
const KB_SWITCH_MS: number = 230;
/** 切换兜底时限（ms）：键盘事件迟迟不来也要完成切换，避免卡在中间态 */
const EMOJI_SWITCH_FALLBACK_MS: number = 420;
/** @ 面板进/出时内容交叉淡化时长（ms）：回复框内容 ↔ 选择器内容 */
const MENTION_SWITCH_FADE_MS: number = 150;

@Component
export struct ReplySheet {
  /** 宿主开关：true 触发 morph 打开；关闭动画播完后组件回调 onClose，宿主置回 false */
  @Link @Watch('onShowChanged') show: boolean;
  /** 关闭请求令牌（宿主 onBackPress 通道）：自增 → 反向 morph 收面板（吃掉返回手势，不退页） */
  @Prop @Watch('onCloseTick') closeTick: number = 0;
  @Prop isDark: boolean = false;
  @StorageLink('fontScale') fontScale: number = 1.0;
  @Prop forumName: string = '';
  @Prop tid: string = '';
  @Prop forumId: string = '';
  /** 终态卡宽（vp）：宿主按形态决定（手机 屏宽−48 / 宽屏 dockPillWidth 封顶不变宽） */
  @Prop panelWidth: number = 296;
  /** morph 起点（底栏回复胶囊实测矩形，vp） */
  @Prop anchor: ReplyAnchor = { x: 0, y: 0, width: 296, height: 46 };
  /** 预填文本（楼层回复：`回复 @xxx：`）与楼层号（floor_num 参数） */
  @Prop prefill: string = '';
  @Prop floorNum: string = '';
  // ===== 楼中楼回复（P3 阶段一）=====
  /** 回复模式：'post' = 主楼回复（/f/commit/post/add）；'comment' = 楼中楼（c/c/comment/add） */
  @Prop replyMode: string = 'post';
  /** 楼中楼目标楼层 pid（comment 模式必传，即 c/c/comment/add 的 pid/z） */
  @Prop replyPid: string = '';
  /** 楼中楼回复对象作者（用于占位文案「回复 @xxx…」） */
  @Prop replyAuthor: string = '';
  /** 被回复评论作者的 uid（A2：回复某条楼中楼评论时携带，映射 proto reply_uid(20)；回复楼层本身为空） */
  @Prop replyUid: string = '';
  /** 被回复楼中楼评论的 pid（A2：回复评论时映射 proto sub_post_id(50)；回复楼层本身为空） */
  @Prop replySubPid: string = '';
  /** 宿主窗口尺寸（vp） */
  @Prop winW: number = 360;
  @Prop winH: number = 780;

  /** 发布成功（组件已 toast；宿主热刷新本地插入）：kind='post'|'comment'，newPid=新楼层 pid（楼中楼必返回），content=发送文本，images=图片直链（带图回复） */
  onSent: (kind: string, newPid: string, content: string, images?: string[]) => void = () => {};
  /** 关闭动画结束（宿主置 show=false） */
  onClose: () => void = () => {};

  @State visible: boolean = false;
  @State text: string = '';
  @State sending: boolean = false;
  @State pendingReply: boolean = false;
  // morph 状态（vp，数值动画）
  @State cardX: number = 0;
  @State cardY: number = 0;
  @State cardW: number = 296;
  @State cardH: number = 46;
  @State cardR: number = CARD_RADIUS_CLOSED;
  @State scrimOpacity: number = 0;
  // ===== 关闭动画（P2.5）：内容先淡出再缩回胶囊，避免文字/按钮被挤压或溢出 =====
  /** 卡片内容整体透明度（关闭时 1→0） */
  @State closeFade: number = 1;
  /** 表情面板透明度（关闭时 1→0，面板不再瞬间消失） */
  @State panelFade: number = 1;
  /** 关闭进行中（防重复触发：点遮罩 + 返回键同时来） */
  private closing: boolean = false;
  // ===== 表情面板 ↔ 键盘切换（P2.6）：单次重排，等键盘事件后一次性 morph =====
  /** 切换动画进行中（防连点） */
  private emojiSwitching: boolean = false;
  /** 待完成的方向（由键盘 avoidAreaChange 事件或兜底定时器触发完成） */
  private pendingEmojiToKeyboard: boolean = false;
  private pendingKeyboardToEmoji: boolean = false;
  /** @ 面板进/出也走同一套「等键盘事件后一次性 morph」（P2.8） */
  private pendingMentionOpen: boolean = false;
  private pendingMentionClose: boolean = false;
  private emojiSwitchTimer: number = -1;
  /** 内容交叉淡化（P2.8）：选择器内容透明度 / 回复框内容透明度 */
  @State mentionFade: number = 0;
  @State replyFade: number = 1;
  // ===== 打开/关闭竞态（P2.7）=====
  /** 打开操作令牌：关闭时自增 → 所有挂起的打开回调失效（防闪白/二次弹键盘） */
  private openEpoch: number = 0;
  /** 布局跟随令牌（P2.10）：关闭时自增 → 作废键盘推页跟随循环，杜绝它把卡片拉回展开态 */
  private layoutEpoch: number = 0;
  // 表情单字符占位映射（一表情一私有区字符，保证真实输入框与视觉层逐字宽一致）
  private slotToName: Map<string, string> = new Map<string, string>();
  private nameToSlot: Map<string, string> = new Map<string, string>();
  /** 待发布图片（P4）：每项 = cooluploadpic 上传结果（imageInfo 供发布、imageBaseSrc 供热刷新） */
  @State selectedImages: PicUploadResult[] = [];
  /** 缩略图 PixelMap（选图时由原始字节生成，与 selectedImages 下标一一对应） */
  @State thumbPixels: Array<image.PixelMap | undefined> = [];
  /** 表情图渲染宽度（vp）：由隐藏探针字实测占位字符的真实字宽自动校准（默认 15） */
  @State emojiCellW: number = 15;
  /** 当前选区（onTextSelectionChange 同步）：复制为贴吧格式用 */
  @State selStart: number = 0;
  @State selEnd: number = 0;
  /** 输入区字间距（vp）：两层必须同值 → 字符/表情间距离拉开且光标仍逐字对齐（0.5 起步） */
  private readonly INPUT_LETTER_SPACING: number = 0.5;
  // 表情面板
  @State emojiMode: boolean = false;
  /** 面板当前 tab：0 = 最近 / 1 = 黄豆 / 2 = 表情包（P4 表情包 A 方案，顺序用户拍板「最近|黄豆|表情包」） */
  @State emojiTab: number = 0;
  /** 最近使用列表（中文名，时间倒序，上限 RECENT_CAP） */
  @State recentNames: string[] = [];
  /** 最近使用的表情包/本地图（P4.27，时间倒序，上限 RECENT_CAP；与黄豆最近分开，存完整 url/缩略图/宽高） */
  @State recentMemes: MemePic[] = [];
  /** 表情包商店数据（切到 tab 2 时懒加载） */
  @State memePackages: MemePackage[] = [];
  /** 收藏的单张表情（getAllMeme.pic_ids → detail 补 url） */
  @State collectedPics: MemePic[] = [];
  /** 收藏的表情包 id（用于排序/标记；懒加载 getAllMeme） */
  @State collectedPkgIds: string[] = [];
  @State memeLoading: boolean = false;
  private memeLoaded: boolean = false;
  // ===== 本地表情收藏（P4.17，tab 3）=====
  @State localMemes: LocalMemeItem[] = [];
  @State localMemeLoading: boolean = false;
  private localMemeLoaded: boolean = false;
  // ===== @ 提及选择器（P2）=====
  /** 本帖参与者候选（宿主传入：楼层作者去重，名字 + 真实头像） */
  @Prop mentionCandidates: MentionCandidate[] = [];
  @State mentionShow: boolean = false;
  @State mentionKeyword: string = '';
  @State mentionResults: GlobalUserResult[] = [];
  @State mentionLoading: boolean = false;
  private mentionTimer: number = -1;
  @State panelH: number = 0;
  @State emojiEntries: EmojiPanelEntry[] = [];
  @State readyUrls: string[] = [];
  @State failedUrls: string[] = [];
  /** 表情下载并发闸门（P4.41）：活跃数 + 待下载队列（普通字段，不参与渲染） */
  private emojiActive: number = 0;
  private emojiQueue: string[] = [];
  /** 气泡放大预览中的表情 url（P4.23：长按任意 tab 的表情 → 上方气泡放大，松手消失） */
  @State previewUrl: string = '';
  // ===== 键盘避让（确定性方案，2026-12-04 十一轮终版·焦点代理）：日志实测铁证——
  // kbArea top(1672px=495vp) 与可见键盘顶完全一致（avoidArea 数值可信）；
  // 系统避让只保证「光标所在行」露出，**并不把聚焦组件的底边钉到键盘顶**
  // （空白输入时光标在首行，实测只推页 212vp，卡底仍被盖 113vp）——这就是延伸/补抬/重排
  // 全部失败的真正原因（在猜一个不存在的规则）。
  // 终版 = **焦点代理 + 自定位**：另放一个 1vp 隐形 TextArea 固定在屏幕顶部作为唯一焦点
  // （永远在键盘上方 → 系统推页 = 0，页面彻底不动），可见输入框只做展示（focusable=false，
  // 点击转焦到代理）；卡片位置由我们自己按「键盘真实顶 − 8」一步算准（监听 avoidAreaChange
  // 取 top，与键盘同步一次升到位），不依赖系统避让 ⇒ 一次到位、永不遮挡。
  // 代价：可见输入框无闪烁光标（文字/表情图正常显示），代理框承载真实输入与发送文本。
  /** 键盘真实顶边 y（vp，窗口系）；0 = 键盘收起。来自 avoidAreaChange 的 bottomRect.top */
  @State kbTopVp: number = 0;

  private anim(): AnimateParam {
    return { curve: curves.springMotion(0.34, 1) };
  }

  /** 缩略图行高（P4.2：有选图才占位；卡片高随之联动）
   *  P4.3：容器 64（THUMB_H+8，右上角 × 不再溢出被裁），行高再留 8 下边距 */
  private imgRowH(): number {
    return this.selectedImages.length > 0 ? THUMB_H + 8 + CARD_GAP : 0;
  }

  /** 卡片终态高：@ 选择器打开时卡片变身为选择器（同一块玻璃换内容，P2.3 用户拍板） */
  private openCardH(): number {
    if (this.mentionShow) {
      return MENTION_H;
    }
    return CARD_PAD + INPUT_H + CARD_GAP + TOOL_H + CARD_GAP + this.imgRowH() + CARD_PAD;
  }

  /** 表情面板终态高 */
  private openPanelH(): number {
    return Math.round(this.winH * PANEL_RATIO);
  }

  /** 面板根容器（.id('reply_sheet_root')）当前窗口顶偏移（vp）：系统避让推页时容器会上移，
   *  键盘/胶囊坐标都是窗口系，卡片 .position 是容器系 —— 一切定位必须经此换算（四轮修复核心） */
  private containerTopVp(): number {
    try {
      const rect = componentUtils.getRectangleById('reply_sheet_root');
      return this.getUIContext().px2vp(rect.windowOffset.y);
    } catch (e) {
      return 0;
    }
  }

  /** 面板根容器高（vp）：贴底基准用容器实测高（比 winH 更贴近真实可视域） */
  private containerHVp(): number {
    try {
      const rect = componentUtils.getRectangleById('reply_sheet_root');
      const h: number = this.getUIContext().px2vp(rect.size.height);
      return h > 0 ? h : this.winH;
    } catch (e) {
      return this.winH;
    }
  }

  /** anchor（窗口系）→ 容器系换算 */
  private anchorInContainer(): ReplyAnchor {
    const top: number = this.containerTopVp();
    return { x: this.anchor.x, y: this.anchor.y - top, width: this.anchor.width, height: this.anchor.height };
  }

  /** 键盘激活（真实键盘顶已知且表情面板未展开）：驱动卡片按键盘顶定位 */
  private kbActive(): boolean {
    return this.kbTopVp > 0 && !this.emojiMode;
  }

  /** 输入行 y（卡片内）：固定顶部（用户拍板保持原始行顺序） */
  private inputY(): number {
    return CARD_PAD;
  }

  /** 缩略图行 y（卡片内）：紧贴输入区下方 */
  private imgRowY(): number {
    return CARD_PAD + INPUT_H + CARD_GAP;
  }

  // ===== 同心圆摆位（用户拍板）：按钮圆心/端帽圆心 = 卡片下圆角的弧心，
  //  按钮弧线与卡片角弧线平行同心（径向均匀空隙），随 morph 的 cardR/cardH 动画实时跟随 =====

  /** 😊 表情按钮 x：40 触达圆的圆心对准左下角弧心（cardR, cardH−cardR） */
  private emojiBtnX(): number {
    return this.cardR - 20;
  }

  /** 😊 表情按钮 y */
  private emojiBtnY(): number {
    return this.cardH - this.cardR - 20;
  }

  /** 发布按钮 x：96 宽胶囊的右端帽（半径 18）圆心对准右下角弧心 → 距卡右 6vp */
  private publishBtnX(): number {
    return this.cardW - this.cardR - 78;
  }

  /** 发布按钮 y：距卡底 6vp（cardR−18） */
  private publishBtnY(): number {
    return this.cardH - this.cardR - 18;
  }

  /** 把编辑缓冲区解析为图文混排片段：缓冲区里每个表情 = **一个私有区占位字符**
   *  （单字符占位：与真实输入框逐字宽一致 → 光标/选区精确对齐；退格一次即整删） */
  private parseDisplaySegments(): InputSegment[] {
    const segs: InputSegment[] = [];
    const t: string = this.text;
    let buf: string = '';
    let i: number = 0;
    while (i < t.length) {
      const ch: string = t.charAt(i);
      const name: string | undefined = this.slotToName.get(ch);
      if (name !== undefined) {
        if (buf.length > 0) {
          segs.push({ isEmoji: false, content: buf });
          buf = '';
        }
        segs.push({ isEmoji: true, content: name });
        i++;
        continue;
      }
      buf += ch;
      i++;
    }
    if (buf.length > 0) {
      segs.push({ isEmoji: false, content: buf });
    }
    return segs;
  }

  /** 把用户输入（含粘贴）里能命中图库的 `#(名称)` 编译成占位字符（与表情插入同一形态） */
  private compileSlotTokens(value: string): string {
    if (this.nameToSlot.size === 0 || value.indexOf('#(') === -1) {
      return value;
    }
    let out: string = '';
    let i: number = 0;
    while (i < value.length) {
      if (value.charAt(i) === '#' && i + 1 < value.length && value.charAt(i + 1) === '(') {
        const close: number = value.indexOf(')', i);
        if (close > i + 2) {
          const name: string = value.substring(i + 2, close);
          const slot: string | undefined = this.nameToSlot.get(name);
          if (slot !== undefined) {
            out += slot;
            i = close + 1;
            continue;
          }
        }
      }
      out += value.charAt(i);
      i++;
    }
    return out;
  }

  /** 编辑缓冲区 → 贴吧协议文本：占位字符还原为 `#(名称)` 文本码 */
  private sendTextOf(buf: string): string {
    let out: string = '';
    for (let i = 0; i < buf.length; i++) {
      const ch: string = buf.charAt(i);
      const name: string | undefined = this.slotToName.get(ch);
      out += name !== undefined ? `#(${name})` : ch;
    }
    return out;
  }

  /** 输入组件高度：固定两行高度（十一轮起不再延伸——键盘避让改由焦点代理 + 自定位承担） */
  private inputH(): number {
    return INPUT_H;
  }

  /** 占位文案：楼中楼模式显示回复对象（P3 阶段一），主楼保持「写回复…」 */
  private placeholderText(): string {
    if (this.replyMode === 'comment' && this.replyAuthor.trim().length > 0) {
      return `回复 @${this.replyAuthor.trim()}…`;
    }
    return '写回复…';
  }

  /** 卡片终态 y：键盘开 → 卡片底 = 键盘真实顶 − 8（容器系自定位，含容器偏移换算）；
   *  键盘关 → 贴底（BOTTOM_GAP） */
  private restingCardY(): number {
    const contentH: number = this.openCardH() + (this.emojiMode ? PANEL_GAP + this.openPanelH() : 0);
    if (this.kbActive()) {
      return this.kbTopVp - this.containerTopVp() - KB_GAP - contentH;
    }
    return this.containerHVp() - BOTTOM_GAP - contentH;
  }

  /** 终态几何赋值（无动画）：供 applyOpenGeometry 与键盘开合的动画闭包共用 */
  private applyOpenGeometryValues(): void {
    this.cardW = this.panelWidth;
    this.cardX = Math.round((this.winW - this.panelWidth) / 2);
    this.cardH = this.openCardH();
    this.cardR = CARD_RADIUS_OPEN;
    this.cardY = this.restingCardY();
    this.panelH = this.emojiMode ? this.openPanelH() : 0;
  }

  private applyOpenGeometry(withAnim: boolean): void {
    if (withAnim) {
      animateTo(this.anim(), () => { this.applyOpenGeometryValues(); });
    } else {
      this.applyOpenGeometryValues();
    }
  }

  /** 关闭收胶囊动画（P2.5 优化）：内容已先淡出，这里用「快进慢出」的干脆曲线缩回胶囊，
   *  不再用带回弹的弹簧（收尾更利落、不与底栏胶囊打架） */
  private applyClosedGeometry(withAnim: boolean, onDone: () => void): void {
    const a: ReplyAnchor = this.anchorInContainer();
    const target = (): void => {
      this.cardW = a.width;
      this.cardH = a.height;
      this.cardX = a.x;
      this.cardY = a.y;
      this.cardR = CARD_RADIUS_CLOSED;
      this.scrimOpacity = 0;
      this.panelH = 0;
    };
    if (withAnim) {
      animateTo({ curve: Curve.EaseInOut, duration: CLOSE_MORPH_MS }, () => { target(); });
      setTimeout(() => { onDone(); }, CLOSE_MORPH_MS);
    } else {
      target();
      onDone();
    }
  }

  onShowChanged(): void {
    if (this.show) {
      // 四轮修复（首次从顶上飞）：@Watch(show) 触发时 @Prop anchor 可能尚未同步到子组件
      // （宿主同帧先写 anchor 再写 show，首代几何读到默认 {0,0} → 卡片从屏幕顶部开始长大）。
      // 改为延迟一帧初始化：先不挂载（visible=false 防闪错位帧），等 anchor 同步完成后
      // 再落几何 + 上屏 + 弹到终态 —— 首帧必在胶囊矩形上。
      // P2.7：本次打开生成操作令牌 —— 关闭时会自增令牌让所有挂起的打开回调失效，
      // 杜绝「快速收回时延迟回调又把面板点亮/弹键盘」的闪白竞态。
      const epoch: number = ++this.openEpoch;
      this.visible = false;
      this.text = this.prefill;
      this.pendingReply = false;
      this.sending = false;
      this.emojiMode = false;
      this.scrimOpacity = 0;
      this.panelH = 0;
      this.kbTopVp = 0;
      // 关闭动画状态复位（P2.5）：本次打开内容可见、面板不透明、未在关闭中
      this.closeFade = 1;
      this.panelFade = 1;
      this.closing = false;
      // 表情↔键盘切换状态复位（P2.6）
      this.emojiSwitching = false;
      this.pendingEmojiToKeyboard = false;
      this.pendingKeyboardToEmoji = false;
      // @ 面板进出状态复位（P2.8）：本次打开从回复框开始
      this.pendingMentionOpen = false;
      this.pendingMentionClose = false;
      this.mentionFade = 0;
      this.replyFade = 1;
      // P5.6 白板修复：mentionShow 必须一并复位——@ 面板停在展开态时关闭面板会把它留在 true，
      // 下次打开卡片渲染的是 @ 面板分支（内容透明度 mentionFade=0）→ 整卡内容全透明 = 白板
      this.mentionShow = false;
      this.mentionKeyword = '';
      this.mentionResults = [];
      this.mentionLoading = false;
      this.clearEmojiSwitchFallback();
      setTimeout(() => {
        // P2.7：令牌失效（期间已被关闭）→ 放弃本次打开，绝不重新点亮面板
        if (epoch !== this.openEpoch || !this.show) {
          return;
        }
        const a: ReplyAnchor = this.anchorInContainer();
        this.cardW = a.width;
        this.cardH = a.height;
        this.cardX = a.x;
        this.cardY = a.y;
        this.cardR = CARD_RADIUS_CLOSED;
        this.visible = true;
        hilog.info(0x0000, 'ReplySheetDbg', 'open: on screen from anchor=(%{public}d,%{public}d,%{public}d,%{public}d)',
          Math.round(a.x), Math.round(a.y), Math.round(a.width), Math.round(a.height));
        animateTo(this.anim(), () => {
          this.scrimOpacity = 1;
        });
        this.applyOpenGeometry(true);
        hilog.info(0x0000, 'ReplySheetDbg', 'open init anchor=(%{public}d,%{public}d,%{public}d,%{public}d) cardY=%{public}d cardH=%{public}d contTop=%{public}d contH=%{public}d',
          a.x, a.y, a.width, a.height, this.cardY, this.cardH, this.containerTopVp(), this.containerHVp());
        // 用户要求：点击回复胶囊 → 面板展开的同时自动呼出输入法（酷安/微信式直入打字态）；
        // 焦点给真实输入框（B 方案）：点击定位 / 长按拖选 / 真光标全部原生；
        // 系统避让推页由卡片自定位 + 推页跟随轮询抵消（见 applyKeyboard）
        setTimeout(() => {
          // P2.7：令牌校验——关闭后才到点的聚焦任务直接放弃（否则键盘会被二次拉起）
          if (epoch !== this.openEpoch || !this.show || this.closing || !this.visible) {
            return;
          }
          try {
            this.getUIContext().getFocusController().requestFocus('reply_input_area');
            hilog.info(0x0000, 'ReplySheetDbg', 'requestFocus ok');
          } catch (e) {
            hilog.info(0x0000, 'ReplySheetDbg', 'requestFocus fail %{public}s', (e as Error).message);
          }
        }, 150);
      }, 16);
    } else {
      this.visible = false;
    }
  }

  /**
   * 关闭（P2.9 打断动画版）：**单动画反向**，从「当前展开进度」直接缩回胶囊。
   *
   * 设计要点（用户拍板：用打断动画解决闪白，而非判断取消）：
   * ① 不先播「内容淡出」——把「卡片尺寸/位置/圆角 + 内容透明度 + 表情面板透明度 + 遮罩」
   *   全部放进同一个 animateTo：ArkUI 对同一属性重开动画会从**当前值**平滑转向新目标，
   *   所以无论打开到 30% 还是 100%，关闭都是「顺着原路当场反向」，无白板停顿、无二次长大；
   * ② 内容在收缩过程中同步淡出（不再是「先变空玻璃再缩」）；
   * ③ 表情面板不立刻从布局移除（否则瞬消），而是随卡片上移 + 同步淡出，最后随组件卸载；
   * ④ 增强：关闭时展开进度越小，时长越短（最少 CLOSE_MORPH_MIN_MS），避免长距离拖沓；
   * ⑤ 动画结束回调 onClose（宿主卸载面板）。
   * @ 面板状态关闭语义 = A：直接收回胶囊（用户拍板），不先切回回复框。
   */
  private closeSheet(): void {
    if (this.closing) {
      return;
    }
    this.closing = true;
    // 作废所有挂起的打开回调（16ms 落几何 / 150ms 聚焦），杜绝二次点亮与二次弹键盘
    this.openEpoch = this.openEpoch + 1;
    // P2.10 关键修复：作废「键盘推页跟随」循环——它每 90ms 无动画重算一次卡片位置，
    // 关闭期间会把卡片拉回展开态（日志实证 343×176 反复出现），这是闪白面板的直接原因
    this.layoutEpoch = this.layoutEpoch + 1;
    this.kbTopVp = 0;
    // 清理未完成的切换（P2.6 / P2.8）
    this.emojiSwitching = false;
    this.pendingEmojiToKeyboard = false;
    this.pendingKeyboardToEmoji = false;
    this.pendingMentionOpen = false;
    this.pendingMentionClose = false;
    // P5.6：@ 面板状态一并清零（关闭语义 A：直接收回胶囊）——
    // 不再把 mentionShow/切换透明度残留到下次打开（否则下次打开是"白板"）
    this.mentionShow = false;
    this.mentionFade = 0;
    this.replyFade = 1;
    this.clearEmojiSwitchFallback();
    // 收面板时清焦点（输入法随焦点消失收起，防下次打开残留键盘）
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (e) { /* 无焦点忽略 */ }
    // 面板尚未上屏（打开第一帧之前就关了）：没有可动画的对象，直接卸载
    if (!this.visible) {
      hilog.info(0x0000, 'ReplySheetDbg', 'close: not on screen -> unload directly');
      this.scrimOpacity = 0;
      this.onClose();
      return;
    }
    const a: ReplyAnchor = this.anchorInContainer();
    // 展开进度（0 = 还在胶囊、1 = 完全展开）：用于增强——进度越小收得越快
    const targetH: number = this.openCardH();
    const span: number = Math.max(1, targetH - a.height);
    const progress: number = Math.max(0, Math.min(1, (this.cardH - a.height) / span));
    const dur: number = Math.max(CLOSE_MORPH_MIN_MS, Math.round(CLOSE_MORPH_MS * (0.55 + progress * 0.45)));
    hilog.info(0x0000, 'ReplySheetDbg',
      'close enter cardW=%{public}d cardH=%{public}d cardX=%{public}d cardY=%{public}d anchor=(%{public}d,%{public}d,%{public}d,%{public}d) progress=%{public}d dur=%{public}d emoji=%{public}d panelH=%{public}d',
      Math.round(this.cardW), Math.round(this.cardH), Math.round(this.cardX), Math.round(this.cardY),
      Math.round(a.x), Math.round(a.y), Math.round(a.width), Math.round(a.height),
      Math.round(progress * 100), dur, this.emojiMode ? 1 : 0, Math.round(this.panelH));
    const ui = this.getUIContext();
    ui.animateTo({ curve: Curve.EaseOut, duration: dur }, () => {
      this.cardW = a.width;
      this.cardH = a.height;
      this.cardX = a.x;
      this.cardY = a.y;
      this.cardR = CARD_RADIUS_CLOSED;
      this.scrimOpacity = 0;
      // 内容与面板同一条动画淡出（不再先淡成白板）
      this.closeFade = 0;
      this.panelFade = 0;
    });
    // 诊断采样（P2.10）：每 40ms 记录卡片实际渲染尺寸/位置/内容透明度/遮罩，定位「闪白」发生在哪一帧
    const t0: number = Date.now();
    const sample = (n: number): void => {
      if (!this.visible) {
        return;
      }
      try {
        const r = componentUtils.getRectangleById('reply_card');
        hilog.info(0x0000, 'ReplySheetDbg',
          'closeSample t=%{public}d w=%{public}d h=%{public}d x=%{public}d y=%{public}d fade=%{public}d scrim=%{public}d',
          Date.now() - t0,
          Math.round(ui.px2vp(r.size.width)), Math.round(ui.px2vp(r.size.height)),
          Math.round(ui.px2vp(r.windowOffset.x)), Math.round(ui.px2vp(r.windowOffset.y)),
          Math.round(this.closeFade * 100), Math.round(this.scrimOpacity * 100));
      } catch (e) { /* 组件已卸载 */ }
      if (n > 0) {
        setTimeout(() => { sample(n - 1); }, 40);
      }
    };
    setTimeout(() => { sample(10); }, 20);
    setTimeout(() => {
      hilog.info(0x0000, 'ReplySheetDbg', 'close done -> onClose (dur=%{public}d)', dur);
      this.onClose();
    }, dur);
  }

  /** 宿主 onBackPress 通道：反向 morph 收面板（返回手势被吃掉，不退页） */
  onCloseTick(): void {
    if (this.visible && this.show) {
      this.closeSheet();
    }
  }

  // ===== 表情 =====
  private emojiUrlOf(name: string): string {
    for (const e of this.emojiEntries) {
      if (e.name === name) {
        return e.url;
      }
    }
    return '';
  }

  private isReady(url: string): boolean {
    return EmojiLoader.has(url) || this.readyUrls.indexOf(url) !== -1;
  }

  /** 表情下载入队（P4.41：并发闸门 + 失败指数退避重试，替代一次性并发下载） */
  private ensureEmoji(url: string): void {
    if (url.length === 0 || this.isReady(url) || this.failedUrls.indexOf(url) !== -1) {
      return;
    }
    if (this.emojiQueue.indexOf(url) === -1) {
      this.emojiQueue.push(url);
    }
    this.drainEmojiQueue();
  }

  /** 从队列取任务并发下载（同时最多 EMOJI_DL_CONCURRENCY 个，完成一个补一个） */
  private drainEmojiQueue(): void {
    while (this.emojiActive < EMOJI_DL_CONCURRENCY && this.emojiQueue.length > 0) {
      const url: string = this.emojiQueue.shift() as string;
      this.emojiActive++;
      this.loadEmojiWithRetry(url, 0, (): void => {
        this.emojiActive--;
        this.drainEmojiQueue();
      });
    }
  }

  /** 单个表情下载 + 失败指数退避重试（0.5s/1s/2s，最多 EMOJI_DL_MAX_RETRY 次） */
  private loadEmojiWithRetry(url: string, attempt: number, onDone: () => void): void {
    EmojiLoader.ensure(url).then(() => {
      if (this.readyUrls.indexOf(url) === -1) {
        this.readyUrls = [...this.readyUrls, url];
      }
      onDone();
    }).catch(() => {
      if (attempt + 1 >= EMOJI_DL_MAX_RETRY) {
        if (this.failedUrls.indexOf(url) === -1) {
          this.failedUrls = [...this.failedUrls, url];
        }
        onDone();
        return;
      }
      setTimeout((): void => {
        this.loadEmojiWithRetry(url, attempt + 1, onDone);
      }, 500 * Math.pow(2, attempt));
    });
  }

  private loadEmojiData(): void {
    if (this.emojiEntries.length === 0) {
      this.emojiEntries = TiebaService.getInstance().emojiPanelEntries();
    }
    // 单字符占位映射：按图库顺序分配私有区字符（U+E000 起，一个表情一个字符）
    if (this.slotToName.size === 0) {
      for (let i = 0; i < this.emojiEntries.length && i < 6000; i++) {
        const ch: string = String.fromCharCode(0xE000 + i);
        this.slotToName.set(ch, this.emojiEntries[i].name);
        this.nameToSlot.set(this.emojiEntries[i].name, ch);
      }
    }
    for (const e of this.emojiEntries) {
      this.ensureEmoji(e.url);
    }
    this.calibrateEmojiCell();
  }

  /** 恢复「最近使用」（P2）：中文名 | 分隔，时间倒序 */
  private async loadRecent(): Promise<void> {
    try {
      const v: string | undefined = await CacheManager.getInstance().get(CACHE_KEY.REPLY_EMOJI_RECENT);
      this.recentNames = (v !== undefined && v.length > 0) ? v.split('|') : [];
    } catch (e) {
      this.recentNames = [];
    }
  }

  /** 记录一次使用：去重置顶 + 上限 10（P4.29 黄豆）+ 落盘（失败仅影响下次冷启动） */
  private recordRecent(name: string): void {
    const list: string[] = [name];
    for (const n of this.recentNames) {
      if (n !== name && list.length < RECENT_EMOJI_CAP) {
        list.push(n);
      }
    }
    this.recentNames = list;
    CacheManager.getInstance().put(CACHE_KEY.REPLY_EMOJI_RECENT, list.join('|')).catch(() => { /* 忽略 */ });
  }

  /** 恢复「最近使用的表情包/本地图」（P4.27）：JSON 数组，时间倒序 */
  private async loadRecentMeme(): Promise<void> {
    try {
      const v: string | undefined = await CacheManager.getInstance().get(CACHE_KEY.REPLY_MEME_RECENT);
      if (v === undefined || v.length === 0) {
        this.recentMemes = [];
        return;
      }
      const raw: MemePic[] = JSON.parse(v) as MemePic[];
      this.recentMemes = Array.isArray(raw) ? raw.filter((m: MemePic): boolean => m !== null && m !== undefined && m.url !== undefined && m.url.length > 0) : [];
    } catch (e) {
      this.recentMemes = [];
    }
  }

  /** 记录一次表情包/本地图使用：去重置顶 + 上限 30 + 落盘（存完整 url/缩略图/宽高，发送时用） */
  private recordRecentMeme(url: string, thumb: string, w: number, h: number): void {
    if (url.length === 0) {
      return;
    }
    const entry: MemePic = {
      picId: '',
      url: url,
      thumbnail: thumb.length > 0 ? thumb : url,
      width: w,
      height: h
    } as MemePic;
    const list: MemePic[] = [entry];
    for (const m of this.recentMemes) {
      if (m.url !== url && list.length < RECENT_CAP) {
        list.push(m);
      }
    }
    this.recentMemes = list;
    CacheManager.getInstance().put(CACHE_KEY.REPLY_MEME_RECENT, JSON.stringify(list)).catch(() => { /* 忽略 */ });
  }

  /** 面板当前 tab 的数据源：黄豆全集 / 最近使用（名字 → 图库条目，未命中跳过） */
  private activeEmojiList(): EmojiPanelEntry[] {
    if (this.emojiTab === 1) {
      return this.emojiEntries;
    }
    const list: EmojiPanelEntry[] = [];
    for (const name of this.recentNames) {
      const url: string = this.emojiUrlOf(name);
      if (url.length > 0) {
        list.push({ name, url });
      }
    }
    return list;
  }

  /** 表情网格显式高度（Grid 在 Scroll 内不能用 layoutWeight；EmojiCell 实际高 = size 40 + 12，行间距 6） */
  private emojiGridHeight(count: number, cols: number): number {
    const rows: number = Math.ceil(count / cols);
    return rows * 52 + Math.max(0, rows - 1) * 6;
  }

  /** ⌫：删除缓冲区最后一个字符——单字符占位 ⇒ 删一个字符即整删一个表情 */
  private deleteLastChar(): void {
    if (this.text.length === 0) {
      return;
    }
    this.text = this.text.substring(0, this.text.length - 1);
    this.pendingReply = false;
  }

  // ===== @ 提及选择器（P2）=====
  /**
   * 打开 @ 选择器（P2.8 一次到位版）：
   * ① 当前内容淡出（回复框内容 / 若表情面板开着则面板也淡出）→
   * ② 收键盘（若有）并等收起事件 → ③ 一次性 morph 到选择器高度 + 选择器内容淡入。
   */
  private openMention(): void {
    if (this.mentionShow || this.pendingMentionOpen) {
      return;
    }
    const wasEmoji: boolean = this.emojiMode;
    this.mentionKeyword = '';
    this.mentionResults = [];
    this.mentionLoading = false;
    const ui = this.getUIContext();
    ui.animateTo({ curve: Curve.EaseInOut, duration: MENTION_SWITCH_FADE_MS }, () => {
      this.replyFade = 0;
      if (wasEmoji) {
        this.panelFade = 0;
      }
    });
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (e) { /* 无焦点忽略 */ }
    // 等内容淡出完成（表情面板还要等面板淡出）再进入切换判定
    const delay: number = wasEmoji ? MENTION_SWITCH_FADE_MS + 10 : MENTION_SWITCH_FADE_MS;
    setTimeout(() => {
      if (!this.visible || !this.show || this.closing) {
        return;
      }
      this.pendingMentionOpen = true;
      if (this.kbTopVp === 0) {
        this.finishMentionOpen();
      } else {
        this.armEmojiSwitchFallback();
      }
    }, delay);
  }

  /** 完成「→ @ 选择器」（幂等）：一次 230ms 缓动切换内容态与高度，随后选择器内容淡入 */
  private finishMentionOpen(): void {
    if (!this.pendingMentionOpen) {
      return;
    }
    this.pendingMentionOpen = false;
    this.clearEmojiSwitchFallback();
    const ui = this.getUIContext();
    this.mentionFade = 0;
    ui.animateTo({ curve: Curve.EaseOut, duration: KB_SWITCH_MS }, () => {
      this.emojiMode = false;
      this.mentionShow = true;
      this.applyOpenGeometryValues();
      this.panelFade = 1; // 面板已移除，透明度复位供下次打开
    });
    setTimeout(() => {
      if (!this.mentionShow || !this.visible || this.closing) {
        return;
      }
      ui.animateTo({ curve: Curve.EaseOut, duration: MENTION_SWITCH_FADE_MS }, () => {
        this.mentionFade = 1;
      });
    }, 30);
  }

  /** 收起选择器并切回回复框（取消/选中用户）：选择器淡出 → 聚焦（键盘升起）→ 等键盘顶 → 一次到位 */
  private closeMention(): void {
    if (this.mentionTimer !== -1) {
      clearTimeout(this.mentionTimer);
      this.mentionTimer = -1;
    }
    if (!this.mentionShow || this.pendingMentionClose) {
      return;
    }
    this.mentionKeyword = '';
    this.mentionResults = [];
    this.mentionLoading = false;
    const ui = this.getUIContext();
    ui.animateTo({ curve: Curve.EaseInOut, duration: MENTION_SWITCH_FADE_MS }, () => {
      this.mentionFade = 0;
    });
    this.pendingMentionClose = true;
    try {
      this.getUIContext().getFocusController().requestFocus('reply_input_area');
    } catch (e) { /* 焦点失败由兜底完成 */ }
    this.armEmojiSwitchFallback();
  }

  /** 完成「→ 回复框」（幂等）：一次 230ms 缓动切回内容态并按键盘顶定位，随后回复框内容淡入 */
  private finishMentionClose(): void {
    if (!this.pendingMentionClose) {
      return;
    }
    this.pendingMentionClose = false;
    this.clearEmojiSwitchFallback();
    const ui = this.getUIContext();
    this.replyFade = 0;
    ui.animateTo({ curve: Curve.EaseOut, duration: KB_SWITCH_MS }, () => {
      this.mentionShow = false;
      this.applyOpenGeometryValues();
    });
    setTimeout(() => {
      if (!this.visible || this.closing) {
        return;
      }
      ui.animateTo({ curve: Curve.EaseOut, duration: MENTION_SWITCH_FADE_MS }, () => {
        this.replyFade = 1;
      });
    }, 30);
  }

  /** 选中用户 → 在输入框末尾插入「@名字 」（贴吧协议要求 @ 后带空格），并切回回复框 */
  private insertMention(name: string): void {
    const n: string = name.trim();
    if (n.length > 0) {
      this.text = `${this.text}@${n} `;
      this.pendingReply = false;
    }
    this.closeMention();
  }

  private onMentionKeywordChange(value: string): void {
    this.mentionKeyword = value;
    if (this.mentionTimer !== -1) {
      clearTimeout(this.mentionTimer);
      this.mentionTimer = -1;
    }
    const kw: string = value.trim();
    if (kw.length === 0) {
      this.mentionResults = [];
      this.mentionLoading = false;
      return;
    }
    this.mentionLoading = true;
    this.mentionTimer = setTimeout(() => {
      this.mentionTimer = -1;
      this.doMentionSearch(kw);
    }, 400);
  }

  private doMentionSearch(keyword: string): void {
    TiebaService.getInstance().searchUserGlobal(keyword, 1, 20).then((data: GlobalUserSearchData) => {
      if (this.mentionKeyword.trim() !== keyword) {
        return;
      }
      const list: GlobalUserResult[] = [];
      if (data.exact !== null && data.exact !== undefined) {
        list.push(data.exact);
      }
      for (const u of data.list) {
        if (list.length >= 20) {
          break;
        }
        list.push(u);
      }
      this.mentionResults = list;
      this.mentionLoading = false;
    }).catch(() => {
      this.mentionResults = [];
      this.mentionLoading = false;
      this.getUIContext().getPromptAction().showToast({ message: '搜索用户失败，请稍后重试' });
    });
  }

  // ===== 图片（P4）：相册选图（≤9 张，官方口径）→ cooluploadpic 上传 → apubpost 带图回复 =====

  /** 相册选图：上限 = 9 − 已选；URI 读文件 → base64 暂存（上传在发布时统一做，发布前可反复增删） */
  private pickImages(): void {
    const remain: number = 9 - this.selectedImages.length;
    if (remain <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: '最多 9 张图片' });
      return;
    }
    try {
      const picker = new photoAccessHelper.PhotoViewPicker();
      const opts: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opts.maxSelectNumber = remain;
      picker.select(opts).then(async (result: photoAccessHelper.PhotoSelectResult) => {
        const added: PicUploadResult[] = [];
        // P4.4：单张上限 5MB（与贴吧网页上传口径一致），超限跳过并汇总提示，避免白等一次上传
        const MAX_IMG_BYTES: number = 5 * 1024 * 1024;
        let skipped: number = 0;
        for (const uri of result.photoUris) {
          try {
            const file = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
            const stat = fileIo.statSync(file.fd);
            if (stat.size > MAX_IMG_BYTES) {
              fileIo.closeSync(file);
              skipped++;
              continue;
            }
            const buf = new ArrayBuffer(stat.size);
            fileIo.readSync(file.fd, buf);
            fileIo.closeSync(file);
            const b64: string = await new util.Base64Helper().encodeToString(new Uint8Array(buf));
            added.push({ imageInfo: '', imageBaseSrc: '', pendingBase64: b64, pendingBuffer: buf } as PicUploadResult);
          } catch (e) {
            hilog.info(0x0000, 'ReplySheetDbg', 'pickImage read fail %{public}s', (e as Error).message ?? '');
          }
        }
        if (added.length > 0) {
          this.selectedImages = [...this.selectedImages, ...added];
          await this.appendThumbs(added);
          this.getUIContext().getPromptAction().showToast({
            message: skipped > 0 ? `已选 ${this.selectedImages.length}/9（${skipped} 张超过 5MB 已跳过）`
              : `已选 ${this.selectedImages.length}/9 张图片`
          });
          this.pendingReply = false;
          this.applyOpenGeometry(true);
        } else if (skipped > 0) {
          this.getUIContext().getPromptAction().showToast({ message: `图片超过 5MB，无法上传，请换一张` });
        }
      }).catch(() => { /* 用户取消选择 */ });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '无法打开相册' });
    }
  }

  /** 生成缩略图 PixelMap（选图后追加；失败留占位，不阻断选择） */
  private async appendThumbs(list: PicUploadResult[]): Promise<void> {
    const next: Array<image.PixelMap | undefined> = [...this.thumbPixels];
    for (const item of list) {
      let pm: image.PixelMap | undefined = undefined;
      if (item.pendingBuffer !== undefined) {
        try {
          const src: image.ImageSource = image.createImageSource(item.pendingBuffer);
          pm = await src.createPixelMap();
        } catch (e) {
          hilog.info(0x0000, 'ReplySheetDbg', 'thumb fail %{public}s', (e as Error).message ?? '');
        }
      }
      next.push(pm);
    }
    this.thumbPixels = next;
  }

  /** 移除一张已选图片（预览格右上角 ×）：数据与缩略图同步删除并重排高度 */
  private removeImage(idx: number): void {
    this.selectedImages = this.selectedImages.filter((_p: PicUploadResult, i: number): boolean => i !== idx);
    this.thumbPixels = this.thumbPixels.filter((_p: image.PixelMap | undefined, i: number): boolean => i !== idx);
    this.pendingReply = false;
    this.applyOpenGeometry(true);
  }

  /** 插入表情：写**一个**占位字符（单一字宽，退格一次即整删；间距观感已按用户反馈定型） */
  private insertEmoji(name: string): void {
    const slot: string | undefined = this.nameToSlot.get(name);
    this.text = `${this.text}${slot !== undefined ? slot : `#(${name})`}`;
    this.pendingReply = false;
    this.recordRecent(name);
    hilog.info(0x0000, 'ReplySheetDbg', 'insertEmoji name=%{public}s slotHit=%{public}d bufLen=%{public}d',
      name, slot !== undefined ? 1 : 0, this.text.length);
  }

  /** 复制选区（贴吧格式）：选区里的成对占位还原为 `#(名称)` 后写入系统剪贴板 */
  private copySelectionAsTieba(): void {
    const start: number = Math.min(this.selStart, this.selEnd);
    const end: number = Math.max(this.selStart, this.selEnd);
    if (start < 0 || end > this.text.length || end <= start) {
      this.getUIContext().getPromptAction().showToast({ message: '请先选中要复制的内容' });
      return;
    }
    const out: string = this.sendTextOf(this.text.substring(start, end));
    try {
      const sysPasteboard = pasteboard.getSystemPasteboard();
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, out);
      sysPasteboard.setData(pasteData, (err: BusinessError | undefined) => {
        this.getUIContext().getPromptAction().showToast({
          message: err ? '复制失败，请手动复制' : '已按贴吧格式复制'
        });
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '复制失败，请手动复制' });
    }
  }



  /** 占位字符真实字宽校准：渲染一个不可见探针字，实测宽度并回填 emojiCellW */
  private calibrateEmojiCell(): void {
    setTimeout(() => {
      try {
        const rect = componentUtils.getRectangleById('emoji_cell_probe');
        const w: number = this.getUIContext().px2vp(rect.size.width);
        if (w > 4 && w < 40) {
          this.emojiCellW = w;
          hilog.info(0x0000, 'ReplySheetDbg', 'emojiCellW=%{public}d', Math.round(w));
        }
      } catch (e) { /* 探针未就绪 → 保持默认 15 */ }
    }, 120);
  }

  // ===== 表情面板 ↔ 键盘切换（P2.6：单次重排，消除跳动）=====
  /** 切换入口：统一走「先淡出/等键盘顶 → 一次性 morph」，不再有中间态重排 */
  private toggleEmojiPanel(): void {
    if (this.emojiSwitching) {
      return;
    }
    if (this.emojiMode) {
      this.switchEmojiToKeyboard();
    } else {
      this.switchKeyboardToEmoji();
    }
  }

  /** 表情面板 → 键盘：面板淡出 + 聚焦输入框，等键盘顶事件到达后一次性切到回复框态 */
  private switchEmojiToKeyboard(): void {
    this.emojiSwitching = true;
    this.pendingEmojiToKeyboard = true;
    const ui = this.getUIContext();
    ui.animateTo({ curve: Curve.EaseInOut, duration: EMOJI_FADE_OUT_MS }, () => {
      this.panelFade = 0;
    });
    try {
      this.getUIContext().getFocusController().requestFocus('reply_input_area');
    } catch (e) { /* 焦点失败由兜底定时器处理 */ }
    this.armEmojiSwitchFallback();
  }

  /** 键盘 → 表情面板：收键盘，等收起事件到达后一次性展开面板态（面板淡入 + 高度到位） */
  private switchKeyboardToEmoji(): void {
    this.emojiSwitching = true;
    this.pendingKeyboardToEmoji = true;
    if (this.kbTopVp === 0) {
      // 键盘本来就没开：不需要等事件，直接切
      this.finishKeyboardToEmoji();
      return;
    }
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (e) { /* 无焦点忽略 */ }
    this.armEmojiSwitchFallback();
  }

  /** 完成「面板 → 键盘」（幂等）：一次 230ms 缓动把 emojiMode/几何一起切过去 */
  private finishEmojiToKeyboard(): void {
    if (!this.pendingEmojiToKeyboard) {
      return;
    }
    this.pendingEmojiToKeyboard = false;
    this.clearEmojiSwitchFallback();
    this.getUIContext().animateTo({ curve: Curve.EaseOut, duration: KB_SWITCH_MS }, () => {
      this.emojiMode = false;
      this.applyOpenGeometryValues();
      this.panelFade = 1; // 面板已随高度归零移除，透明度复位供下次打开
    });
    this.emojiSwitching = false;
  }

  /** 完成「键盘 → 面板」（幂等）：一次 230ms 缓动展开面板并淡入 */
  private finishKeyboardToEmoji(): void {
    if (!this.pendingKeyboardToEmoji) {
      return;
    }
    this.pendingKeyboardToEmoji = false;
    this.clearEmojiSwitchFallback();
    this.getUIContext().animateTo({ curve: Curve.EaseOut, duration: KB_SWITCH_MS }, () => {
      this.emojiMode = true;
      this.panelFade = 1;
      this.applyOpenGeometryValues();
    });
    this.emojiSwitching = false;
  }

  /** 兜底：键盘事件迟迟不来（聚焦失败/IME 异常）时也要完成切换，避免卡死在中间态。
   *  P2.8 起同时覆盖 @ 面板进出两个方向。 */
  private armEmojiSwitchFallback(): void {
    this.clearEmojiSwitchFallback();
    this.emojiSwitchTimer = setTimeout(() => {
      this.emojiSwitchTimer = -1;
      if (this.pendingEmojiToKeyboard) {
        this.finishEmojiToKeyboard();
      } else if (this.pendingKeyboardToEmoji) {
        this.finishKeyboardToEmoji();
      } else if (this.pendingMentionOpen) {
        this.finishMentionOpen();
      } else if (this.pendingMentionClose) {
        this.finishMentionClose();
      }
      if (this.visible && this.show) {
        this.applyOpenGeometry(false);
      }
    }, EMOJI_SWITCH_FALLBACK_MS);
  }

  private clearEmojiSwitchFallback(): void {
    if (this.emojiSwitchTimer !== -1) {
      clearTimeout(this.emojiSwitchTimer);
      this.emojiSwitchTimer = -1;
    }
  }

  // ===== 发布（主楼 publishReply / 楼中楼 publishComment，pendingReply 二次确认） =====
  private async publish(): Promise<void> {
    // 占位字符 → `#(名称)` 文本码，发送协议零变化
    const content: string = this.sendTextOf(this.text).trim();
    // P4.2：允许「只发图不发文字」——文字与图片都为空才拦
    if (content.length === 0 && this.selectedImages.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '请输入回复内容或选择图片' });
      return;
    }
    if (!AuthManager.getInstance().isLogin()) {
      this.getUIContext().getPromptAction().showToast({ message: '请先登录贴吧账号' });
      return;
    }
    if (this.sending) {
      return;
    }
    if (!this.pendingReply) {
      this.pendingReply = true;
      this.getUIContext().getPromptAction().showToast({ message: '再次点击发布，确认发布这条回复' });
      return;
    }
    this.sending = true;
    // 防封闸门（2026-12-06）：冷却 / 日上限 / 最小间隔 / 同内容去重。
    // 位置必须在 pendingReply 二次确认之后、图片上传之前——否则会出现「9 张图都传完才被拦」。
    // 闸门拒绝走独立分支、不进入下方发布链的 catch，避免对同一操作做重复记账。
    const guardKind: WriteKind = this.selectedImages.length > 0
      ? 'image' : (this.replyMode === 'comment' ? 'comment' : 'reply');
    try {
      await WriteGuard.getInstance().acquire(guardKind, this.tid, this.replyPid, content);
    } catch (gateErr) {
      this.sending = false;
      this.pendingReply = false;
      this.getUIContext().getPromptAction().showToast({ message: (gateErr as Error).message ?? '发送过于频繁' });
      return;
    }
    try {
      // 带图发布（P4）：先逐张上传 cooluploadpic → apubpost（唯一支持图片的回复通道）
      if (this.selectedImages.length > 0) {
        const infos: string[] = [];
        const baseSrcs: string[] = [];
        // 上传节流（2026-12-06 防封）：从第 2 张起每次上传前等待 1.2s，
        // 避免 9 张图在几秒内连打 9 个上传请求；单图回复零延迟变化。
        let uploadedCount: number = 0;
        for (const img of this.selectedImages) {
          if (img.imageInfo.length > 0) {
            infos.push(img.imageInfo);
            baseSrcs.push(img.imageBaseSrc);
            continue;
          }
          if (uploadedCount > 0) {
            await this.waitMs(1200);
          }
          const up: PicUploadResult = await TiebaService.getInstance().uploadReplyPicture(img.pendingBase64 ?? '', this.forumName);
          infos.push(up.imageInfo);
          baseSrcs.push(up.imageBaseSrc);
          uploadedCount += 1;
        }
        const postPid: string = this.replyMode === 'comment' ? this.replyPid : '';
        const result = await TiebaService.getInstance().publishImageReply(
          this.forumName, this.tid, postPid, content, infos, this.forumId, this.floorNum, this.replyUid, this.replySubPid);
        await this.settleGuard(guardKind, true, '');
        this.getUIContext().getPromptAction().showToast({ message: result.message });
        this.pendingReply = false;
        this.text = '';
        const imgs: string[] = baseSrcs;
        this.selectedImages = [];
        this.onSent(this.replyMode === 'comment' ? 'comment' : 'post', result.newPid ?? '', content, imgs);
        this.closeSheet();
        return;
      }
      // 纯文字：楼中楼模式走客户端 AddPost（TiebaLite 官方字段填法），replySubPid 非空 = 回复某条评论；主楼走网页端通道
      const result = this.replyMode === 'comment'
        ? await TiebaService.getInstance().publishComment(this.forumName, this.tid, this.replyPid, content, this.forumId, this.replyUid, this.replySubPid)
        : await TiebaService.getInstance().publishReply(this.forumName, this.tid, content, this.forumId, this.floorNum);
      await this.settleGuard(guardKind, true, '');
      this.getUIContext().getPromptAction().showToast({ message: result.message });
      this.pendingReply = false;
      this.text = '';
      // 热刷新（P3.4）：把发布内容/新 pid 带给宿主本地插入，宿主不再整帖重拉
      this.onSent(this.replyMode === 'comment' ? 'comment' : 'post', result.newPid ?? '', content);
      this.closeSheet();
      return;
    } catch (e) {
      this.pendingReply = false;
      // 风控类失败进冷却（网络/参数类失败只回滚配额，不惩罚用户）
      await this.settleGuard(guardKind, false, (e as Error).message ?? '');
      this.getUIContext().getPromptAction().showToast({ message: (e as Error).message ?? '回帖失败' });
    } finally {
      this.sending = false;
    }
  }

  /** 闸门记账（记账失败绝不影响发布结果，只留日志） */
  private async settleGuard(kind: WriteKind, ok: boolean, detail: string): Promise<void> {
    try {
      await WriteGuard.getInstance().settle(kind, ok, detail);
    } catch (e) {
      hilog.info(0x0000, 'WriteGuard', 'settle fail %{public}s', (e as Error).message ?? '');
    }
  }

  /** 毫秒等待（图片上传节流用） */
  private async waitMs(ms: number): Promise<void> {
    await new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  aboutToAppear(): void {
    this.loadEmojiData();
    this.loadRecent();
    this.loadRecentMeme();
    this.attachKeyboardListener();
  }

  /** 面板 tab（最近 / 黄豆 / 表情包）：选中态品牌色 + 下划线指示 */
  @Builder
  PanelTab(idx: number, label: string) {
    Column({ space: 3 }) {
      Text(label)
        .fontSize(fs(13, this.fontScale))
        .fontWeight(this.emojiTab === idx ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.emojiTab === idx ? Theme.brand() : Theme.textSecondary(this.isDark))
      Column()
        .width(14)
        .height(2)
        .borderRadius(1)
        .backgroundColor(this.emojiTab === idx ? Theme.brand() : Color.Transparent)
    }
    .padding({ left: 6, right: 6 })
    .accessibilityText(`表情分类 ${label}`)
    .onClick(() => { this.switchEmojiTab(idx); })
  }

  /** 切 tab：表情包首次懒加载；本地每次重读；失败表情重试（P4.41） */
  private switchEmojiTab(idx: number): void {
    this.emojiTab = idx;
    // P4.41 切 tab 时重试之前失败的表情（网络恢复后无需重开面板；只重试失败名单，几个而已）
    if (this.failedUrls.length > 0) {
      const retry: string[] = this.failedUrls;
      this.failedUrls = [];
      for (const url of retry) {
        this.ensureEmoji(url);
      }
    }
    if (idx === 2 && !this.memeLoaded) {
      this.ensureMemesLoaded();
    }
    if (idx === 3) {
      this.ensureLocalMemesLoaded();
    }
  }

  /** 重读本地收藏（P4.39：去掉一次性缓存，每次切 tab 都读，管理页增删即时可见） */
  private async ensureLocalMemesLoaded(): Promise<void> {
    if (this.localMemeLoading) {
      return;
    }
    this.localMemeLoading = true;
    try {
      const store: LocalMemeStore = LocalMemeStore.getInstance();
      await store.init(getContext(this) as common.Context);
      this.localMemes = await store.load();
    } catch (e) {
      hilog.info(0x0000, 'ReplySheetDbg', 'localMemes fail %{public}s', (e as Error).message ?? '');
    }
    this.localMemeLoading = false;
    this.localMemeLoaded = true;
  }

  /** 移除本地收藏（长按） */
  private async removeLocalMeme(item: LocalMemeItem): Promise<void> {
    try {
      const store: LocalMemeStore = LocalMemeStore.getInstance();
      await store.init(getContext(this) as common.Context);
      this.localMemes = await store.remove(item.url);
      this.getUIContext().getPromptAction().showToast({ message: '已移除本地收藏' });
    } catch (e) {
      hilog.info(0x0000, 'ReplySheetDbg', 'removeLocalMeme fail %{public}s', (e as Error).message ?? '');
    }
  }

  /** 懒加载表情包：收藏的单张表情 + 收藏的包 id + 商店列表 */
  private async ensureMemesLoaded(): Promise<void> {
    if (this.memeLoading || this.memeLoaded) {
      return;
    }
    this.memeLoading = true;
    // 收藏数据（单张表情 + 包 id）一次解析
    try {
      const my: MyMemeData = await TiebaService.getInstance().fetchMyMemeData();
      this.collectedPics = my.pics;
      this.collectedPkgIds = my.packageIds;
    } catch (e) {
      hilog.info(0x0000, 'ReplySheetDbg', 'meme collect fail %{public}s', (e as Error).message ?? '');
    }
    // 商店列表
    try {
      this.memePackages = await TiebaService.getInstance().fetchMemeShop();
    } catch (e) {
      hilog.info(0x0000, 'ReplySheetDbg', 'meme shop fail %{public}s', (e as Error).message ?? '');
    }
    this.memeLoading = false;
    this.memeLoaded = true;
  }

  /** 从图床 url 提取图片 hash（/pic/item/<md5>.jpg 里的 md5）——A2 直接引用已有图的 upload_img_info 拼接用。
   *  优先 /pic/item/ /abpic/item/；回退从 url 末尾 <md5>.jpg 提取（缩略图 /forum/w%3D720.../<md5>.jpg 的末尾 md5
   *  与原图同 hash，P4.30 本地收藏/预览器收藏的 url 常是缩略图格式，仅 /pic/item/ 会误判"不支持发送"）。 */
  private extractPicHash(url: string): string {
    const marker: string = '/pic/item/';
    const altMarker: string = '/abpic/item/';
    let start: number = url.indexOf(marker);
    if (start >= 0) {
      start += marker.length;
    } else {
      start = url.indexOf(altMarker);
      if (start >= 0) {
        start += altMarker.length;
      }
    }
    if (start >= 0) {
      let end: number = start;
      while (end < url.length) {
        const c: string = url.charAt(end);
        if (c === '.' || c === '?' || c === '/') {
          break;
        }
        end++;
      }
      const hash: string = url.substring(start, end);
      if (hash.length >= 20 && hash.length <= 64) {
        return hash;
      }
    }
    // 回退：末尾 <md5>.ext（纯字符串扫描，ArkTS 不支持 RegExpMatchArray 结构化类型）
    const lower: string = url.toLowerCase();
    let extIdx: number = -1;
    const exts: string[] = ['.jpg', '.jpeg', '.png', '.gif', '.webp'];
    for (const ext of exts) {
      const idx: number = lower.lastIndexOf(ext);
      if (idx > extIdx) {
        extIdx = idx;
      }
    }
    if (extIdx >= 0) {
      let s: number = extIdx;
      while (s > 0) {
        const c: string = url.charAt(s - 1);
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
          s--;
        } else {
          break;
        }
      }
      const hash: string = url.substring(s, extIdx);
      if (hash.length >= 24 && hash.length <= 64) {
        return hash;
      }
    }
    return '';
  }

  /**
   * 添加表情包图片（P4.6 图片通道）：点表情 = 添加一张"已有图床图"到已选列表，与相册选图共用 9 张上限。
   * A2 直接引用：从 url 提取 hash 拼 imageInfo（"hash,w,h,false"）→ 发布时走 apubpost 不重新上传。
   */
  private addRemoteImage(url: string, thumb: string, w: number, h: number): void {
    if (this.selectedImages.length >= 9) {
      this.getUIContext().getPromptAction().showToast({ message: '最多 9 张图片' });
      return;
    }
    const hash: string = this.extractPicHash(url);
    if (hash.length === 0) {
      hilog.info(0x0000, 'ReplySheetDbg', 'addRemoteImage hash fail url=%{public}s', url);
      this.getUIContext().getPromptAction().showToast({ message: '该表情暂不支持发送' });
      return;
    }
    const imageInfo: string = `${hash},${w},${h},false`;
    const item: PicUploadResult = {
      imageInfo: imageInfo,
      imageBaseSrc: url,
      remoteUrl: url,
      thumbUrl: thumb,
    } as PicUploadResult;
    this.selectedImages = [...this.selectedImages, item];
    this.thumbPixels = [...this.thumbPixels, undefined];
    this.pendingReply = false;
    this.applyOpenGeometry(true);
    // P4.27 记入「最近表情」（表情包/本地/收藏的表情统一走这条）
    this.recordRecentMeme(url, thumb, w, h);
    hilog.info(0x0000, 'ReplySheetDbg', 'addRemoteImage info=%{public}s', imageInfo);
  }

  /** 收藏的表情包（package_ids 命中的） */
  private collectedPackages(): MemePackage[] {
    return this.memePackages.filter((p: MemePackage): boolean => this.collectedPkgIds.indexOf(p.pckId) >= 0);
  }

  /** 非收藏（商店兜底）的表情包 */
  private restPackages(): MemePackage[] {
    return this.memePackages.filter((p: MemePackage): boolean => this.collectedPkgIds.indexOf(p.pckId) < 0);
  }

  /** 表情包块：包名 + 张数（+已收藏标记）+ 表情网格（点图插入文本码） */
  @Builder
  MemePackageBlock(pkg: MemePackage, collected: boolean) {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        Text(pkg.name.length > 0 ? pkg.name : '未命名表情包')
          .fontSize(fs(13, this.fontScale))
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.textPrimary(this.isDark))
        Text(`${pkg.count} 张`)
          .fontSize(fs(11, this.fontScale))
          .fontColor(Theme.textTertiary(this.isDark))
        if (collected) {
          Text('已收藏')
            .fontSize(fs(10, this.fontScale))
            .fontColor(Theme.brand())
        }
      }
      .width('100%')
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(pkg.pics, (pic: MemePic) => {
          // 容器级 draggable(false)：Image 自身属性在 Flex 内会被系统长按拖拽绕过（本地 tab 有 GridItem 兜底才正常）
          Column() {
            Image(pic.thumbnail.length > 0 ? pic.thumbnail : pic.url)
              .width(40)
              .height(40)
              .borderRadius(6)
              .objectFit(ImageFit.Cover)
              .onClick(() => { this.addRemoteImage(pic.url, pic.thumbnail, pic.width, pic.height); })
              // P4.23 长按气泡放大预览（点仍是发送）
              .gesture(LongPressGesture({ duration: 350 })
                .onAction(() => { this.previewUrl = pic.url; })
                .onActionEnd(() => { this.previewUrl = ''; }))
              .bindPopup(this.previewUrl === pic.url && pic.url.length > 0, {
                builder: () => { this.EmojiPreviewBubble(pic.thumbnail.length > 0 ? pic.thumbnail : pic.url, 96) },
                placement: Placement.Top,
                enableArrow: true,
                popupColor: Color.White,
                mask: false,
                autoCancel: true,
                onStateChange: (e: PopupStateChangeParam) => {
                  if (!e.isVisible) {
                    this.previewUrl = '';
                  }
                }
              })
          }
          .draggable(false)
          .margin({ right: 6, bottom: 6 })
        }, (pic: MemePic) => `meme_${pkg.pckId}_${pic.picId}`)
      }
      .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** 键盘区域监听（功能性）：取真实键盘顶 → 卡片按容器坐标自定位。
   *  B 方案下焦点在可见输入框 → 系统也会推页，推页过程容器坐标连续变化，
   *  这里在 700ms 内以 60ms 步进「无动画复算」把卡片钉在屏幕同一位置（视觉上卡片稳定、
   *  背景帖子滑动），最后收一次弹簧对齐。仍保留 %{public} 日志供回归排查。 */
  private attachKeyboardListener(): void {
    try {
      const ctx = this.getUIContext().getHostContext();
      if (!ctx) {
        return;
      }
      window.getLastWindow(ctx).then((w: window.Window) => {
        w.on('avoidAreaChange', (data) => {
          if (data.type !== window.AvoidAreaType.TYPE_KEYBOARD) {
            return;
          }
          const h: number = data.area.bottomRect.height;
          const topVp: number = this.getUIContext().px2vp(data.area.bottomRect.top);
          hilog.info(0x0000, 'ReplySheetDbg', 'kbArea top=%{public}d h=%{public}d -> topVp=%{public}d contTop=%{public}d',
            data.area.bottomRect.top, h, Math.round(topVp), Math.round(this.containerTopVp()));
          // 复位/合法性校验：高度 0 或顶边越界 → 视作收起
          const nextTop: number = (h > 0 && topVp > 0 && topVp < this.winH) ? topVp : 0;
          if (nextTop === this.kbTopVp) {
            return;
          }
          this.kbTopVp = nextTop;
          // 正在关闭（打断动画进行中）：只记录键盘状态，绝不再触发重排，避免与反向动画抢属性
          if (this.closing) {
            return;
          }
          if (!this.visible || !this.show) {
            return;
          }
          // 表情↔键盘 / @ 面板进出切换中：由 finish 系列函数一次性完成几何（避免两次重排造成跳动）
          if (this.pendingEmojiToKeyboard || this.pendingKeyboardToEmoji
            || this.pendingMentionOpen || this.pendingMentionClose) {
            if (this.pendingEmojiToKeyboard) {
              this.finishEmojiToKeyboard();
            } else if (this.pendingKeyboardToEmoji) {
              this.finishKeyboardToEmoji();
            } else if (this.pendingMentionOpen) {
              this.finishMentionOpen();
            } else {
              this.finishMentionClose();
            }
            // 切换后的推页/安全区校正只做一次（推页动画约 300ms 结束），不再连续无动画复算
            setTimeout(() => {
              if (this.visible && this.show && !this.closing) {
                this.applyOpenGeometry(false);
              }
            }, 340);
            return;
          }
          this.applyOpenGeometry(true);
          // 推页跟随：6 × 90ms 无动画复算（containerTopVp 实时读取 → 卡片屏幕位置恒定）。
          // P2.10：捕获布局令牌 + closing 守卫——关闭一旦开始，本循环立即失效，
          // 绝不允许它把卡片拉回展开态（曾导致关闭时白色卡片闪现）
          const epoch: number = this.layoutEpoch;
          const tick = (n: number): void => {
            if (n <= 0 || !this.visible || !this.show || this.closing || epoch !== this.layoutEpoch) {
              return;
            }
            this.applyOpenGeometry(false);
            setTimeout(() => { tick(n - 1); }, 90);
          };
          setTimeout(() => { tick(6); }, 90);
          setTimeout(() => { this.logRendered(1); }, 800);
        });
      }).catch(() => { /* 窗口未就绪 */ });
    } catch (e) { /* 静默 */ }
  }

  /** 打印卡片/输入框渲染位置与关键状态（phase 仅用于区分时序） */
  private logRendered(phase: number): void {
    try {
      const ui = this.getUIContext();
      const card = componentUtils.getRectangleById('reply_card');
      const cardTop: number = ui.px2vp(card.windowOffset.y);
      const cardBottom: number = ui.px2vp(card.windowOffset.y + card.size.height);
      let taBottom: number = -1;
      try {
        const ta = componentUtils.getRectangleById('reply_input_area');
        taBottom = ui.px2vp(ta.windowOffset.y + ta.size.height);
      } catch (e2) { /* 输入框未挂载 */ }
      hilog.info(0x0000, 'ReplySheetDbg',
        'phase=%{public}d cardTop=%{public}d cardBottom=%{public}d taBottom=%{public}d cardY=%{public}d cardH=%{public}d kbTop=%{public}d inputH=%{public}d contTop=%{public}d contH=%{public}d',
        phase, Math.round(cardTop), Math.round(cardBottom), Math.round(taBottom),
        Math.round(this.cardY), Math.round(this.cardH), Math.round(this.kbTopVp), Math.round(this.inputH()),
        Math.round(this.containerTopVp()), Math.round(this.containerHVp()));
    } catch (e) {
      hilog.info(0x0000, 'ReplySheetDbg', 'logRendered phase=%{public}d fail', phase);
    }
  }

  build() {
    if (this.visible) {
      Stack({ alignContent: Alignment.TopStart }) {
        // scrim（高度上浮 40%：KeyboardAvoidMode OFFSET 推页时底部不露缝）
        Column()
          .width('100%')
          .height(`${Math.round(this.winH * 1.4)}`)
          .backgroundColor('#000000')
          .opacity(this.scrimOpacity * 0.45)
          .onClick(() => { this.closeSheet(); })

        // 占位字符宽度校准探针（近乎不可见）：实测私有区字符真实字宽，回填 emojiCellW，
        // 让视觉层表情图宽度 = 真实输入框里该字符的宽度 → 两层逐字对齐（B 方案校准点）
        Text(String.fromCharCode(0xE000))
          .fontSize(fs(15, this.fontScale))
          .lineHeight(22)
          .opacity(0.01)
          .id('emoji_cell_probe')
          .position({ x: 0, y: 0 })
          .hitTestBehavior(HitTestMode.None)

        // ===== 回复卡（morph 主体）=====
        // P2.3：@ 选择器打开时「同一块玻璃换内容」——回复框内部整体隐藏、卡片高度 morph 到
        // 选择器高度并显示搜索+候选列表，选完（或取消）切回回复框并恢复键盘。
        Stack({ alignContent: Alignment.TopStart }) {
          // 内容包裹层（P2.5）：关闭时整体淡出，卡片先变「空玻璃」再缩回胶囊
          Stack({ alignContent: Alignment.TopStart }) {
          if (this.mentionShow) {
            // ===== @ 选择器内容（占据卡片）=====
            Column({ space: 8 }) {
              Row({ space: 8 }) {
                Text('@')
                  .fontSize(fs(15, this.fontScale))
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Theme.brand())
                  .width(16)
                  .textAlign(TextAlign.Center)
                TextInput({ text: this.mentionKeyword, placeholder: '搜索要 @ 的用户' })
                  .layoutWeight(1)
                  .height(34)
                  .fontSize(fs(13, this.fontScale))
                  .placeholderFont({ size: fs(13, this.fontScale) })
                  .placeholderColor(Theme.textTertiary(this.isDark))
                  .fontColor(Theme.textPrimary(this.isDark))
                  // 浅色：6% 黑淡灰底（原深色底在浅色主题下突兀）；深色：10% 白
                  .backgroundColor(this.isDark ? '#1FFFFFFF' : '#14000000')
                  .borderRadius(17)
                  .padding({ left: 12, right: 12 })
                  .onChange((v: string) => { this.onMentionKeywordChange(v); })
                Text('取消')
                  .fontSize(fs(13, this.fontScale))
                  .fontColor(Theme.textSecondary(this.isDark))
                  .onClick(() => { this.closeMention(); })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Scroll() {
                Column({ space: 2 }) {
                  if (this.mentionKeyword.trim().length === 0) {
                    if (this.mentionCandidates.length === 0) {
                      Text('暂无本帖参与者')
                        .fontSize(fs(13, this.fontScale))
                        .fontColor(Theme.textTertiary(this.isDark))
                        .width('100%')
                        .height(80)
                        .textAlign(TextAlign.Center)
                    }
                    ForEach(this.mentionCandidates, (c: MentionCandidate) => {
                      this.MentionRow(c.name, '', c.avatar)
                    }, (c: MentionCandidate) => `mc_${c.name}`)
                  } else if (this.mentionLoading) {
                    Text('搜索中…')
                      .fontSize(fs(13, this.fontScale))
                      .fontColor(Theme.textTertiary(this.isDark))
                      .width('100%')
                      .height(80)
                      .textAlign(TextAlign.Center)
                  } else if (this.mentionResults.length === 0) {
                    Text('没有找到相关用户')
                      .fontSize(fs(13, this.fontScale))
                      .fontColor(Theme.textTertiary(this.isDark))
                      .width('100%')
                      .height(80)
                      .textAlign(TextAlign.Center)
                  } else {
                    ForEach(this.mentionResults, (u: GlobalUserResult) => {
                      this.MentionRow(u.showName, u.intro, u.avatar)
                    }, (u: GlobalUserResult) => `mu_${u.userId}_${u.showName}`)
                  }
                }
                .width('100%')
              }
              .layoutWeight(1)
              .scrollBar(BarState.Off)
            }
            .width(this.cardW - CARD_PAD * 2)
            .height(MENTION_H - CARD_PAD * 2)
            .position({ x: CARD_PAD, y: CARD_PAD })
            // 选择器内容交叉淡化（P2.8）：进入 @ 时淡入，退出时淡出
            .opacity(this.mentionFade)
          } else {
          // 回复框内容（P2.8：外层 Stack 承载交叉淡化的透明度）
          Stack({ alignContent: Alignment.TopStart }) {
          // 底层：**真实输入框（B 方案核心）**——可聚焦、可点击定位光标、长按拖选、系统选择手柄
          // 全部原生；文字透明（视觉由上层图文层承担）、光标用品牌色可见。
          // 缓冲区里表情 = 单个占位字符，与上层表情图同宽 → 两层逐字对齐，光标/选区精确落在图上。
          TextArea({ text: this.text })
            .width(this.cardW - CARD_PAD * 2)
            .height(this.inputH())
            .fontSize(fs(15, this.fontScale))
            .letterSpacing(this.INPUT_LETTER_SPACING)
            .fontColor(Color.Transparent)
            .backgroundColor(Color.Transparent)
            .padding({ left: 14, right: 14, top: 10, bottom: 10 })
            .borderRadius(Radius.md)
            .id('reply_input_area')
            .caretColor(Theme.brand())
            .position({ x: CARD_PAD, y: this.inputY() })
            .onFocus(() => {
              // 表情面板开着时点击输入区 → 收起面板切回键盘（用户拍板）
              if (this.emojiMode) {
                this.emojiMode = false;
                this.applyOpenGeometry(true);
              }
            })
            .onChange((value: string) => {
              // 粘贴/手打的 `#(名称)`（命中图库）编译成占位字符
              this.text = this.compileSlotTokens(value);
              this.pendingReply = false;
            })
            .onTextSelectionChange((start: number, end: number) => {
              this.selStart = start;
              this.selEnd = end;
            })
            .onCopy(() => {
              // 系统复制的是含占位字符的原文 → 立即覆盖为贴吧格式（#(名称)）
              this.copySelectionAsTieba();
            })

          // 上层：图文混排渲染层（唯一视觉来源·十六轮）：单一文本流——文字 Span / 表情 ImageSpan
          // （宽度 = 实测占位字宽 emojiCellW，与底层真实字符同宽 → 光标/选区/换行完全对齐）
          Text() {
            ForEach(this.parseDisplaySegments(), (s: InputSegment, idx: number) => {
              if (s.isEmoji) {
                // 宽度 = 1 个占位字（与底层占位字符同宽）→ 光标/选区精确对齐；间距保持原观感
                if (this.isReady(this.emojiUrlOf(s.content))) {
                  ImageSpan(EmojiLoader.get(this.emojiUrlOf(s.content)) as image.PixelMap)
                    .width(this.emojiCellW)
                    .height(this.emojiCellW * 1.25)
                    .verticalAlign(ImageSpanAlignment.CENTER)
                    .objectFit(ImageFit.Contain)
                } else if (this.emojiUrlOf(s.content).length > 0) {
                  // 兜底：未就绪 → 直连 CDN（贴吧 emoji CDN 无防盗链）
                  ImageSpan(this.emojiUrlOf(s.content))
                    .width(this.emojiCellW)
                    .height(this.emojiCellW * 1.25)
                    .verticalAlign(ImageSpanAlignment.CENTER)
                    .objectFit(ImageFit.Contain)
                } else {
                  Span(' ')
                    .fontSize(fs(15, this.fontScale))
                }
              } else {
                Span(s.content)
                  .fontSize(fs(15, this.fontScale))
                  .fontColor(Theme.textPrimary(this.isDark))
              }
            }, (s: InputSegment, idx: number) => `seg_${idx}_${s.content}`)
          }
          .width(this.cardW - CARD_PAD * 2)
          .height(this.inputH())
          .fontSize(fs(15, this.fontScale))
          .letterSpacing(this.INPUT_LETTER_SPACING)
          // 行高不设（与底层真实输入框同为系统默认行高）——十六轮修复：显式 22 会让两层
          // 每行差 ~2vp，光标随行数增加越来越偏上
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .textAlign(TextAlign.Start)
          .align(Alignment.TopStart)
          .hitTestBehavior(HitTestMode.None)
          .position({ x: CARD_PAD, y: this.inputY() })

          // 占位层（独立 Text，仅空输入时显示；与正文层同位置同排版 → 第一行严格对齐）
          if (this.text.length === 0) {
            Text(this.placeholderText())
              .width(this.cardW - CARD_PAD * 2)
              .height(this.inputH())
              .fontSize(fs(15, this.fontScale))
              .letterSpacing(this.INPUT_LETTER_SPACING)
              .fontColor(Theme.textSecondary(this.isDark))
              .padding({ left: 14, right: 14, top: 10, bottom: 10 })
              .textAlign(TextAlign.Start)
              .align(Alignment.TopStart)
              .hitTestBehavior(HitTestMode.None)
              .position({ x: CARD_PAD, y: this.inputY() })
          }

          // 选图缩略图行（P4.2）：输入区下方横向滚动，每张右上角 × 可删；卡片高度随行联动
          if (this.selectedImages.length > 0) {
            Scroll() {
              Row({ space: 8 }) {
                ForEach(this.selectedImages, (item: PicUploadResult, idx: number) => {
                  // P4.3：容器 64×64，图片 56 贴右上，× 18 也贴右上角——全部在容器内，
                  // 不再用 offset 溢出（溢出部分会被滚动容器裁掉）
                  Stack({ alignContent: Alignment.TopEnd }) {
                    if (this.thumbPixels[idx] !== undefined) {
                      Image(this.thumbPixels[idx])
                        .width(THUMB_H)
                        .height(THUMB_H)
                        .borderRadius(10)
                        .objectFit(ImageFit.Cover)
                        .hitTestBehavior(HitTestMode.None)
                    } else if (item.thumbUrl !== undefined && item.thumbUrl.length > 0) {
                      // 表情包图（P4.6）：用已有图床缩略图 url 渲染，无需本地 PixelMap
                      Image(item.thumbUrl)
                        .width(THUMB_H)
                        .height(THUMB_H)
                        .borderRadius(10)
                        .objectFit(ImageFit.Cover)
                        .hitTestBehavior(HitTestMode.None)
                    } else {
                      Column()
                        .width(THUMB_H)
                        .height(THUMB_H)
                        .borderRadius(10)
                        .backgroundColor(this.isDark ? '#33FFFFFF' : '#11000000')
                    }
                    // 删除角标 ×（贴容器右上角，压在图片角上，完整可见）
                    Text('×')
                      .fontSize(fs(13, this.fontScale))
                      .fontColor(Color.White)
                      .width(18)
                      .height(18)
                      .textAlign(TextAlign.Center)
                      .borderRadius(9)
                      .backgroundColor('#99000000')
                      .accessibilityText('移除图片')
                      .onClick(() => { this.removeImage(idx); })
                  }
                  .width(THUMB_H + 8)
                  .height(THUMB_H + 8)
                }, (item: PicUploadResult, idx: number) => `thumb_${idx}`)
              }
              .padding({ left: 2, right: 2 })
            }
            .width(this.cardW - CARD_PAD * 2)
            .height(THUMB_H + 8)
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .align(Alignment.TopStart)
            .position({ x: CARD_PAD, y: this.imgRowY() })
          }

          // P4.22：移除 P2「收藏行」（长按黄豆收藏的表情悬浮在输入区，易被误解为异常；
          // 常用走「最近」tab 自动记录，收藏走帖子长按 → 本地 tab，收藏行已冗余）

          // 😊 表情切换（同心圆摆位：40 触达圆圆心 = 卡片左下角弧心；扁平系统符号）
          Column() {
            SymbolGlyph(this.emojiMode ? $r('sys.symbol.keyboard') : $r('sys.symbol.face_smiling'))
              .fontSize(fs(20, this.fontScale))
              .fontColor([Theme.textSecondary(this.isDark)])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(40)
          .height(40)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .borderRadius(20)
          .position({ x: this.emojiBtnX(), y: this.emojiBtnY() })
          .accessibilityText(this.emojiMode ? '收起表情面板' : '打开表情面板')
          .onClick(() => { this.toggleEmojiPanel(); })

          // @ 提及按钮（P2）：紧邻 😊 右侧，同基线（同心圆节奏不受影响）
          Text('@')
            .fontSize(fs(19, this.fontScale))
            .fontWeight(FontWeight.Medium)
            .fontColor(Theme.textSecondary(this.isDark))
            .width(40)
            .height(40)
            .textAlign(TextAlign.Center)
            .borderRadius(20)
            .position({ x: this.emojiBtnX() + 42, y: this.emojiBtnY() })
            .accessibilityText('提及用户')
            .onClick(() => { this.openMention(); })

          // 图片按钮（P4）：@ 右侧同基线（与 😊/@ 同款居中摆位）；选图上限 9 张，角标挂右上
          Stack({ alignContent: Alignment.Center }) {
            SymbolGlyph($r('sys.symbol.picture'))
              .fontSize(fs(20, this.fontScale))
              .fontColor([this.selectedImages.length > 0 ? Theme.brand() : Theme.textSecondary(this.isDark)])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .hitTestBehavior(HitTestMode.None)
            if (this.selectedImages.length > 0) {
              Text(`${this.selectedImages.length}`)
                .fontSize(fs(10, this.fontScale))
                .fontWeight(FontWeight.Bold)
                .fontColor(Color.White)
                .backgroundColor(Theme.brand())
                .borderRadius(8)
                .padding({ left: 4, right: 4, top: 0.5, bottom: 0.5 })
                .offset({ x: 12, y: -12 })
            }
          }
          .width(40)
          .height(40)
          .borderRadius(20)
          .position({ x: this.emojiBtnX() + 84, y: this.emojiBtnY() })
          .accessibilityText('添加图片')
          .onClick(() => { this.pickImages(); })

          // 发布按钮（同心圆摆位：胶囊右端帽圆心 = 卡片右下角弧心，距卡右/卡底各 6vp）
          Button() {
            Text(this.sending ? '发布中' : (this.pendingReply ? '确认发布' : '发布'))
              .fontSize(fs(14, this.fontScale))
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .maxLines(1)
          }
          .width(96)
          .height(36)
          .backgroundColor(Theme.glassAccent())
          .borderRadius(Radius.full)
          .shadow({ radius: 10, color: this.isDark ? '#733173FF' : '#403173FF', offsetY: 2 })
          .enabled(!this.sending)
          .accessibilityText('发布回复')
          .position({ x: this.publishBtnX(), y: this.publishBtnY() })
          .onClick(() => { this.publish(); })
          }
          .width('100%')
          .height('100%')
          // 回复框内容交叉淡化（P2.8）：@ 面板切回时淡入，避免内容瞬现
          .opacity(this.replyFade)
          }
          }
          .width('100%')
          .height('100%')
          .opacity(this.closeFade)
        }
        .position({ x: this.cardX, y: this.cardY })
        .size({ width: this.cardW, height: this.cardH })
        // 诊断埋点用：实测卡片渲染矩形（不参与定位）
        .id('reply_card')
        // 关闭缩小期间裁切内容（P2.5：配合内容淡出，杜绝溢出/半截）
        .clip(true)
        .borderRadius(this.cardR)
        .backgroundColor(Theme.manualGlass(this.isDark))
        .border({ width: 0.5, color: Theme.manualGlassBorder() })
        .backgroundBlurStyle(BlurStyle.Regular, { scale: 0.9 })
        .shadow(Theme.glassShadowStyle())
        .onClick(() => { /* 空白点击不透 scrim */ })

        // ===== 表情网格面板（卡片下缘展开，替换键盘区）=====
        // P2：顶部 tab（黄豆 / 最近使用）+ 网格 + 右下角 ⌫ 删除键
        if (this.panelH > 0) {
          Stack({ alignContent: Alignment.TopStart }) {
            Column() {
              // tab 行（最近 | 黄豆 | 表情包 | 本地 + 右侧表情管理入口）
              Row() {
                Row({ space: 18 }) {
                  this.PanelTab(0, '最近')
                  this.PanelTab(1, '黄豆')
                  this.PanelTab(2, '表情包')
                  this.PanelTab(3, '本地')
                }
                .layoutWeight(1)
                .padding({ left: 4 })
                .alignItems(VerticalAlign.Center)

                // 表情管理页入口（P4.20）：浅灰圆角小方块 + 齿轮图标
                Button() {
                  SymbolGlyph($r('sys.symbol.gearshape'))
                    .fontSize(fs(15, this.fontScale))
                    .fontColor([Theme.textSecondary(this.isDark)])
                }
                .width(26)
                .height(26)
                .borderRadius(Radius.sm)
                .backgroundColor(this.isDark ? '#26FFFFFF' : '#0D000000')
                .accessibilityText('表情管理')
                .onClick(() => {
                  this.getUIContext().getRouter().pushUrl({ url: 'pages/MemeManager' }).catch(() => {});
                })
              }
              .width('100%')
              .height(26)
              .alignItems(VerticalAlign.Center)

              if (this.emojiTab === 2) {
                // ===== 表情包 tab（P4 表情包 A 方案）：分包展示，点表情插入文本码 =====
                if (this.memeLoading && this.memePackages.length === 0) {
                  Column() {
                    LoadingProgress()
                      .width(28)
                      .height(28)
                      .color(Theme.brand())
                  }
                  .width('100%')
                  .layoutWeight(1)
                  .justifyContent(FlexAlign.Center)
                } else if (this.memePackages.length === 0) {
                  Column() {
                    Text('表情包加载失败，请检查网络后重试')
                      .fontSize(fs(13, this.fontScale))
                      .fontColor(Theme.textTertiary(this.isDark))
                  }
                  .width('100%')
                  .layoutWeight(1)
                  .justifyContent(FlexAlign.Center)
                } else {
                  // 「我的收藏」分组优先，空收藏时只展示商店
                  Scroll() {
                    Column({ space: 14 }) {
                      if (this.collectedPics.length > 0) {
                        Text('收藏的表情')
                          .fontSize(fs(13, this.fontScale))
                          .fontWeight(FontWeight.Medium)
                          .fontColor(Theme.textSecondary(this.isDark))
                          .width('100%')
                        Flex({ wrap: FlexWrap.Wrap }) {
                          ForEach(this.collectedPics, (pic: MemePic) => {
                            Column() {
                              Image(pic.thumbnail.length > 0 ? pic.thumbnail : pic.url)
                                .width(40)
                                .height(40)
                                .borderRadius(6)
                                .objectFit(ImageFit.Cover)
                                .onClick(() => { this.addRemoteImage(pic.url, pic.thumbnail, pic.width, pic.height); })
                                .gesture(LongPressGesture({ duration: 350 })
                                  .onAction(() => { this.previewUrl = pic.url; })
                                  .onActionEnd(() => { this.previewUrl = ''; }))
                                .bindPopup(this.previewUrl === pic.url && pic.url.length > 0, {
                                  builder: () => { this.EmojiPreviewBubble(pic.thumbnail.length > 0 ? pic.thumbnail : pic.url, 96) },
                                  placement: Placement.Top,
                                  enableArrow: true,
                                  popupColor: Color.White,
                                  mask: false,
                                  autoCancel: true,
                                  onStateChange: (e: PopupStateChangeParam) => {
                                    if (!e.isVisible) {
                                      this.previewUrl = '';
                                    }
                                  }
                                })
                            }
                            .draggable(false)
                            .margin({ right: 6, bottom: 6 })
                          }, (pic: MemePic) => `mypic_${pic.picId}`)
                        }
                        .width('100%')
                      }
                      if (this.collectedPackages().length > 0) {
                        Text('我的收藏')
                          .fontSize(fs(13, this.fontScale))
                          .fontWeight(FontWeight.Medium)
                          .fontColor(Theme.textSecondary(this.isDark))
                          .width('100%')
                        ForEach(this.collectedPackages(), (pkg: MemePackage) => {
                          this.MemePackageBlock(pkg, true)
                        }, (pkg: MemePackage) => `collected_${pkg.pckId}`)
                      }
                      if (this.restPackages().length > 0) {
                        if (this.collectedPackages().length > 0) {
                          Text('商店')
                            .fontSize(fs(13, this.fontScale))
                            .fontWeight(FontWeight.Medium)
                            .fontColor(Theme.textSecondary(this.isDark))
                            .width('100%')
                        }
                        ForEach(this.restPackages(), (pkg: MemePackage) => {
                          this.MemePackageBlock(pkg, false)
                        }, (pkg: MemePackage) => `shop_${pkg.pckId}`)
                      } else if (this.collectedPackages().length === 0) {
                        Column({ space: 4 }) {
                          Text('还没有收藏的表情包')
                            .fontSize(fs(13, this.fontScale))
                            .fontColor(Theme.textTertiary(this.isDark))
                        }
                        .width('100%')
                      }
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
                    .padding({ bottom: 40 })
                  }
                  .width('100%')
                  .layoutWeight(1)
                  .scrollBar(BarState.Off)
                  .align(Alignment.TopStart)
                }
              } else if (this.emojiTab === 3) {
                // ===== 本地收藏 tab（P4.17）：长按帖子表情收藏，点发送（图片通道）=====
                if (this.localMemeLoading && this.localMemes.length === 0) {
                  Column() {
                    LoadingProgress()
                      .width(28)
                      .height(28)
                      .color(Theme.brand())
                  }
                  .width('100%')
                  .layoutWeight(1)
                  .justifyContent(FlexAlign.Center)
                } else if (this.localMemes.length === 0) {
                  Column({ space: 4 }) {
                    Text('还没有本地收藏的表情')
                      .fontSize(fs(13, this.fontScale))
                      .fontColor(Theme.textTertiary(this.isDark))
                    Text('长按帖子里的表情即可收藏')
                      .fontSize(fs(11, this.fontScale))
                      .fontColor(Theme.textTertiary(this.isDark))
                  }
                  .width('100%')
                  .layoutWeight(1)
                  .justifyContent(FlexAlign.Center)
                } else {
                  Grid() {
                    ForEach(this.localMemes, (item: LocalMemeItem) => {
                      GridItem() {
                        Image(item.thumb.length > 0 ? item.thumb : item.url)
                          .width(40)
                          .height(40)
                          .borderRadius(6)
                          .objectFit(ImageFit.Cover)
                          .draggable(false)
                          .onClick(() => { this.addRemoteImage(item.url, item.thumb, item.width, item.height); })
                          // P4.23 长按气泡放大预览（移除改走管理页多选）
                          .gesture(LongPressGesture({ duration: 350 })
                            .onAction(() => { this.previewUrl = item.url; })
                            .onActionEnd(() => { this.previewUrl = ''; }))
                          .bindPopup(this.previewUrl === item.url, {
                            builder: () => { this.EmojiPreviewBubble(item.thumb.length > 0 ? item.thumb : item.url, 96) },
                            placement: Placement.Top,
                            enableArrow: true,
                            popupColor: Color.White,
                            mask: false,
                            autoCancel: true,
                            onStateChange: (e: PopupStateChangeParam) => {
                              if (!e.isVisible) {
                                this.previewUrl = '';
                              }
                            }
                          })
                      }
                      // 禁用拖拽（同黄豆网格：长按拖拽 ghost 会卡住）
                      .draggable(false)
                    }, (item: LocalMemeItem) => `local_${item.url}`)
                  }
                  .columnsTemplate('1fr 1fr 1fr 1fr 1fr 1fr 1fr')
                  .rowsGap(6)
                  .columnsGap(6)
                  .width('100%')
                  .layoutWeight(1)
                  .scrollBar(BarState.Off)
                  .padding({ top: 2, bottom: 8 })
                }
              } else if (this.emojiTab === 0) {
                // 最近 tab（P4.27）：分两区「最近黄豆」（上）「最近表情」（下）
                if (this.recentNames.length === 0 && this.recentMemes.length === 0) {
                  Column() {
                    Text('暂无最近使用')
                      .fontSize(fs(13, this.fontScale))
                      .fontColor(Theme.textTertiary(this.isDark))
                  }
                  .width('100%')
                  .layoutWeight(1)
                  .justifyContent(FlexAlign.Center)
                } else {
                  Scroll() {
                    Column({ space: 10 }) {
                      if (this.recentNames.length > 0) {
                        Text('最近黄豆')
                          .fontSize(fs(12, this.fontScale))
                          .fontColor(Theme.textTertiary(this.isDark))
                          .width('100%')
                          .height(18)
                          .padding({ left: 4 })
                        Grid() {
                          ForEach(this.activeEmojiList(), (e: EmojiPanelEntry) => {
                            GridItem() {
                              this.EmojiCell(e.name, e.url, 40)
                            }
                            .draggable(false)
                          }, (e: EmojiPanelEntry) => `recent_emoji_${e.name}`)
                        }
                        .columnsTemplate('1fr 1fr 1fr 1fr 1fr 1fr 1fr')
                        .editMode(false)
                        .rowsGap(6)
                        .columnsGap(6)
                        .width('100%')
                        .height(this.emojiGridHeight(this.activeEmojiList().length, 7))
                        .scrollBar(BarState.Off)
                      }
                      if (this.recentMemes.length > 0) {
                        Text('最近表情')
                          .fontSize(fs(12, this.fontScale))
                          .fontColor(Theme.textTertiary(this.isDark))
                          .width('100%')
                          .height(18)
                          .padding({ left: 4 })
                        Grid() {
                          ForEach(this.recentMemes, (m: MemePic) => {
                            GridItem() {
                              Image(m.thumbnail.length > 0 ? m.thumbnail : m.url)
                                .width(40)
                                .height(40)
                                .borderRadius(6)
                                .objectFit(ImageFit.Cover)
                                .onClick(() => { this.addRemoteImage(m.url, m.thumbnail, m.width, m.height); })
                                // 长按气泡放大预览（移除走管理页/最近无需移除）
                                .gesture(LongPressGesture({ duration: 350 })
                                  .onAction(() => { this.previewUrl = m.url; })
                                  .onActionEnd(() => { this.previewUrl = ''; }))
                                .bindPopup(this.previewUrl === m.url && m.url.length > 0, {
                                  builder: () => { this.EmojiPreviewBubble(m.thumbnail.length > 0 ? m.thumbnail : m.url, 96) },
                                  placement: Placement.Top,
                                  enableArrow: true,
                                  popupColor: Color.White,
                                  mask: false,
                                  autoCancel: true,
                                  onStateChange: (e: PopupStateChangeParam) => {
                                    if (!e.isVisible) {
                                      this.previewUrl = '';
                                    }
                                  }
                                })
                            }
                            .draggable(false)
                          }, (m: MemePic) => `recent_meme_${m.url}`)
                        }
                        .columnsTemplate('1fr 1fr 1fr 1fr 1fr 1fr 1fr')
                        .rowsGap(6)
                        .columnsGap(6)
                        .width('100%')
                        .height(this.emojiGridHeight(this.recentMemes.length, 7))
                        .scrollBar(BarState.Off)
                      }
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
                    .padding({ top: 2, bottom: 8 })
                  }
                  .width('100%')
                  .layoutWeight(1)
                  .scrollBar(BarState.Off)
                  .align(Alignment.TopStart)
                }
              } else {
                // 黄豆 tab（emojiTab === 1）
                Grid() {
                  ForEach(this.activeEmojiList(), (e: EmojiPanelEntry) => {
                    GridItem() {
                      this.EmojiCell(e.name, e.url, 40)
                    }
                    // 禁用拖拽：否则长按会触发 GridItem 隐式拖拽，拖拽预览 ghost 卡在输入框上方不消失
                    .draggable(false)
                  }, (e: EmojiPanelEntry) => `grid_${this.emojiTab}_${e.name}`)
                }
                .columnsTemplate('1fr 1fr 1fr 1fr 1fr 1fr 1fr')
                .editMode(false)
                .rowsGap(6)
                .columnsGap(6)
                .width('100%')
                .layoutWeight(1)
                .scrollBar(BarState.Off)
                .padding({ top: 2, bottom: 8 })
              }
            }
            .width('100%')
            .height('100%')

            // ⌫ 删除键（浮于网格右下角）：删缓冲区末字符——单字符占位 ⇒ 删一个即整删一个表情
            Button({ type: ButtonType.Circle }) {
              SymbolGlyph($r('sys.symbol.delete_left'))
                .fontSize(fs(18, this.fontScale))
                .fontColor([Theme.textSecondary(this.isDark)])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .width(40)
            .height(40)
            .backgroundColor(this.isDark ? '#B31B1E24' : '#B3FFFFFF')
            .borderRadius(Radius.full)
            .shadow({ radius: 8, color: this.isDark ? '#66000000' : '#1F101824', offsetY: 2 })
            .position({ x: this.cardW - 70, y: this.panelH - 62 })
            .accessibilityText('删除一个字符')
            .onClick(() => { this.deleteLastChar(); })
          }
          .position({ x: this.cardX, y: this.cardY + this.cardH + PANEL_GAP })
          .size({ width: this.cardW, height: this.panelH })
          // 关闭时随卡片内容一起淡出（P2.5：面板不再瞬间消失）
          .opacity(this.panelFade)
          .backgroundColor(Theme.manualGlass(this.isDark))
          .border({ width: 0.5, color: Theme.manualGlassBorder() })
          .backgroundBlurStyle(BlurStyle.Regular, { scale: 0.9 })
          // 四个 R 角（用户拍板）：独立玻璃块，与卡片 PANEL_GAP 分离
          .borderRadius(CARD_RADIUS_OPEN)
          .shadow(Theme.glassShadowStyle())
          .padding({ left: 10, right: 10, top: 10, bottom: 8 })
        }

      }
      .width('100%')
      .height('100%')
      // id 供 containerTopVp/containerHVp 实测容器窗口偏移与高度（坐标系统一换算的基准）
      .id('reply_sheet_root')
      .hitTestBehavior(this.show ? HitTestMode.Default : HitTestMode.None)
      .align(Alignment.TopStart)
    }
  }

  /** @ 选择器行：真实头像（失败/缺失回退首字）+ 显示名（+ 简介）；点击插入 `@名字 ` */
  @Builder
  MentionRow(name: string, desc: string, avatar: string) {
    Row({ space: 10 }) {
      // 首字占位在下、真实头像在上：头像加载失败时图片透明，自然露出首字（零额外状态）
      Stack() {
        Text(name.length > 0 ? name.substring(0, 1) : '?')
          .width(32)
          .height(32)
          .borderRadius(16)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.isDark ? '#1FFFFFFF' : '#14000000')
          .fontSize(fs(14, this.fontScale))
          .fontColor(Theme.textSecondary(this.isDark))
        if (avatar.length > 0) {
          Image(avatar)
            .width(32)
            .height(32)
            .borderRadius(16)
            .objectFit(ImageFit.Cover)
            .interpolation(ImageInterpolation.High)
        }
      }
      .width(32)
      .height(32)
      Column({ space: 2 }) {
        Text(name.length > 0 ? name : '（未命名）')
          .fontSize(fs(14, this.fontScale))
          .fontColor(Theme.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (desc.length > 0) {
          Text(desc)
            .fontSize(fs(11, this.fontScale))
            .fontColor(Theme.textTertiary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height(46)
    .padding({ left: 4, right: 4 })
    .alignItems(VerticalAlign.Center)
    .borderRadius(Radius.md)
    .accessibilityText(`提及 ${name}`)
    .onClick(() => { this.insertMention(name); })
  }

  /** 长按表情气泡放大预览内容（P4.23）：白气球 + 尖角由 bindPopup 提供，这里只放放大表情。
   *  黄豆/最近走 EmojiLoader 的 PixelMap（CDN 防盗链，直连 URL 会空白）；表情包/本地直连图床 URL。
   *  size：黄豆源图 90 用 56 已合适；表情包/本地图床大图用 96（P4.26 用户反馈前者偏小）。 */
  @Builder
  EmojiPreviewBubble(url: string, size: number) {
    Column() {
      if (EmojiLoader.has(url)) {
        Image(EmojiLoader.get(url) as image.PixelMap)
          .width(size)
          .height(size)
          .objectFit(ImageFit.Contain)
      } else {
        Image(url)
          .width(size)
          .height(size)
          .objectFit(ImageFit.Contain)
          .interpolation(ImageInterpolation.High)
      }
    }
    .padding(6)
  }

  /** 表情格：PixelMap 就绪显示图，否则占位中文短名；点击插入 / 长按气泡放大预览 */
  @Builder
  EmojiCell(name: string, url: string, size: number) {
    Column() {
      if (url.length > 0 && this.isReady(url)) {
        Image(EmojiLoader.get(url) as image.PixelMap)
          .width(size)
          .height(size)
          .objectFit(ImageFit.Contain)
          .interpolation(ImageInterpolation.High)
          .draggable(false)
      } else {
        Text(this.isReady(url) ? '' : name.length > 2 ? name.substring(0, 2) : name)
          .fontSize(fs(10, this.fontScale))
          .fontColor(Theme.textTertiary(this.isDark))
          .width(size)
          .height(size)
          .textAlign(TextAlign.Center)
      }
    }
    .width('100%')
    .height(size + 12)
    .justifyContent(FlexAlign.Center)
    .draggable(false)
    .accessibilityText(`表情 ${name}`)
    .onClick(() => { this.insertEmoji(name); })
    // P4.23 长按气泡放大预览（松手消失）；未就绪时触发下载，完成后重绘
    .gesture(LongPressGesture({ fingers: 1, repeat: false, duration: 350 })
      .onAction(() => {
        this.previewUrl = url;
        if (!this.isReady(url)) {
          this.ensureEmoji(url);
        }
      })
      .onActionEnd(() => { this.previewUrl = ''; }))
    .bindPopup(this.previewUrl === url && url.length > 0, {
      builder: () => { this.EmojiPreviewBubble(url, 56) },
      placement: Placement.Top,
      enableArrow: true,
      popupColor: Color.White,
      mask: false,
      autoCancel: true,
      onStateChange: (e: PopupStateChangeParam) => {
        if (!e.isVisible) {
          this.previewUrl = '';
        }
      }
    })
  }
}
