# 帖子楼层与信息流渲染架构（List 虚拟化 · 整层消失）

> 合并自（2026-12-08）：`帖子详细页楼层虚拟化（List + LazyForEach）— 改造与踩坑记录.md`、`楼层整层消失（List 虚拟滚动视口剔除）排查与修复 — 维护文档.md` —— 两份原文件已删除，内容全文收录于本文（改造记录 §一~§十九，整层消失专题 §二十）。
> 现行状态：帖子详情 / 吧主页 / 首页单列均走 `List + LazyForEach`，三处 `USE_LIST_MODE` 开关可整页回退；「整层消失」根因已于 2026-12-08 定位（让位被容器当作视口边界），规避三规则见 §20.3.1。
> 纪律：改动任何滚动容器 / 让位 / `cachedCount` 前，先读 **§二十**（整层消失）与 **§九**（`cachedCount` 与单卡成本）。

## 目录

- [〇、结论速览](#sec0)
- [一、为什么换](#sec1)
- [二、新方案结构](#sec2)
- [三、踩坑点](#sec3)
- [四、数据对比](#sec4)
- [五、回归测试清单](#sec5)
- [六、回退](#sec6)
- [七、本次保留但暂不启用的资产](#sec7)
- [八、吧主页 List 改造的坑](#sec8)
- [九、cachedCount 与单卡创建成本的权衡](#sec9)
- [十、卡片瘦身](#sec10)
- [十一、图片落地分批泵](#sec11)
- [十二、退场瘦身适配 List](#sec12)
- [十三、已知问题](#sec13)
- [十四、回归清单](#sec14)
- [十五、改动内容](#sec15)
- [十六、首页特有的坑](#sec16)
- [十七、验证数据](#sec17)
- [十八、当前全站状态](#sec18)
- [十九、已知问题汇总](#sec19)
- [二十、整层消失专题](#sec20)
  - [20.1 现象特征](#sec20-1)
  - [20.2 涉及文件与改动点](#sec20-2)
  - [20.3 排查过程](#sec20-3)
  - [20.4 修复方案](#sec20-4)
  - [20.5 修复后必须注意的连带变化](#sec20-5)
  - [20.6 取舍与后续优化方向](#sec20-6)
  - [20.7 类似问题的快速排查清单](#sec20-7)
  - [20.8 版本记录](#sec20-8)
  - [20.9 2026-12-07 重新启用 List 的规避方式](#sec20-9)
- [附录、旧文档映射与引用变更](#appX)

## 〇、结论速览
<a id="sec0"></a>

### 0.1 现在是什么结构

| 页面 | 渲染方式 | `cachedCount` | 开关 |
|---|---|---|---|
| 帖子详情（单列） | `List + LazyForEach` | 浏览 8 / 退场 0 | `ThreadDetail.USE_LIST_MODE` |
| 吧主页（单列） | `List + LazyForEach` | 浏览 3 / 转场 1 | `ThreadList.USE_LIST_MODE` |
| 首页推荐流 / 关注流（单列） | `List + LazyForEach` | 3 | `HomeTab.USE_LIST_MODE` |
| 多列 / 分屏 / 搜索态 | 各页原 `Scroll` / `WaterFlow` 分支 | — | 同上（仅单列生效） |

**涉及文件**：`pages/ThreadDetail.ets`、`pages/ThreadList.ets`、`pages/HomeTab.ets`、`components/CommonComponents.ets`（卡片瘦身）、`common/ImgLandPump.ets`（图片落地泵）。回退备份见各阶段开头的 `backup/*_20261207/`。

### 0.2 三条不可违反的规避规则（整层消失的唯一真因）

`List` / `WaterFlow` 的 `padding` 是**裁剪区**（`Scroll` 的是内容外边距）——把底栏 / 顶栏让位写成容器 `padding`，那条让位线就成了容器判定的屏幕边缘，滚过它的项被剔除：

1. 底部 / 顶部让位一律用**末尾 / 首部空白 item**，不用容器 `padding`；
2. 容器**不挂任何 `padding`**（左右同样会裁卡片圆角），边距间距放 item 内的 `padding` / `margin`；
3. 悬浮底栏**不参与容器高度 / 视口计算**；`clip(false)` + `expandSafeArea` 可原样保留，沉浸外观不动。

### 0.3 性能结论（改参数前先看这条）

- 瓶颈是**单张卡片的创建成本**（`ThreadCard` / `FloorCardItem` 各约 15~20ms），不是预创建总量 —— 单纯调 `cachedCount` 只是把成本挪位置（§九）；
- 根本解法是卡片瘦身：操作栏 / 头像 / 图片 seed 按「滚动中延后、静止立即」分批挂载（§十）；
- 图片落地写入必须过泵（每 16ms 最多 2 张），否则停手瞬间 19~33 张同帧落地 = 180~254ms 长帧（§十一）；
- 退场前把 `floorDataSource` 截断到可见区 8 项，`finalize` 销毁量从 ~13 降到 8（§十二）。

### 0.4 出问题先做什么

1. **整层消失 / 内容在底栏上方就没了** → 直接查让位方式（§0.2 三规则），5 分钟内可用「换 `Scroll` + `Column` 全量渲染」做 A/B 定性（§20.7 排查清单）；
2. **滚动顿挫** → 先看 `FSTAT` 帧数据里的 `dec` / `img` / `win` 计数，区分「解码」「图片落地」「窗口推进」哪一路（§十三、§十九）；
3. **快速连点 / 翻页跳位** → 与本架构无关，属列表滚动锚点与数据同步，见 §八 坑 7~11。

### 0.5 回退

三处 `USE_LIST_MODE = false` 可单页回退到「`Scroll` + 手写窗口化」；整页装包回退见 §六（详情）、§六 之后的阶段二 / 阶段三开头（吧主页 / 首页各有一套备份包）。


## 一、为什么换（旧方案的死结）
<a id="sec1"></a>

旧方案是 `Scroll + Column + ForEach`，外层再叠一层「手写窗口化」：

- `floorWinStart / floorWinEnd` 控制真卡渲染区间；
- `mountedFloorCount` + 分帧泵控制数据挂载量；
- 窗口外楼层渲染为「实测高度占位块」。

真机实测暴露两个无法同时解决的问题：

| 现象 | 根因 |
|---|---|
| 滚动持续 50~120ms/帧（120Hz 丢 6~14 帧） | 滚动时整个 `Column`（窗口内 18~24 层真卡）都要参与绘制；每层卡约 20ms |
| 快速滑动露连续灰块 | 窗口每帧调整有滞后，fling 一帧跨 2~3 层就滑出窗口 |

调整参数只是在两端之间来回：**窗口调大 → 帧更重；窗口调小 → 灰块更多**。
真机日志（`[FWIN]`）显示：窗口稳定在 19 层时，帧依然是 70~80ms（窗口 10 帧不变、帧数不变），
证明成本来自「滚动时全量参与绘制」，不是「改窗口」。

## 二、新方案结构
<a id="sec2"></a>

```
List(scroller) {
  ListItem { 98vp 顶部留白（顶栏让位） }
  ListItem { PostHeader()                     }   // 主楼
  if (floorsReady) {
    ListItem { ReplySectionHeader()           }
    LazyForEach(floorDataSource, floor => ListItem { FloorCardItem(floor) })
    ListItem { FooterSentinel()               }   // 加载中/到底
    ListItem { 160vp 空白                      }   // 底栏让位（见坑 1）
  }
}
.cachedCount(12)
```

要点：

- 楼层渲染的**唯一数据源**是 `FloorDataSource`（`IDataSource`，`setData / append / updateItem`），
  不再依赖 `@State floors` 直接驱动；
- 主楼、回复头、尾部哨兵都是 `ListItem`，与楼层同处一个虚拟列表；
- 单列走 `FlatList` 分支；**多列（平板/分屏）仍走旧 `Scroll` 分支**，本次未改。

## 三、踩坑点（现象 → 根因 → 修法）
<a id="sec3"></a>

### 坑 1：内容在底栏上方 160vp 处就消失，「仿佛那里是屏幕底部」

- **现象**：滚动时内容到屏幕底部上方一段距离就没了，新楼层也在那条线才「跳出来」。
- **根因**：把 `Scroll` 的 `padding({ bottom: 160 })`（给底栏让位）原样搬到了 `List`。
  - `Scroll` 的 `padding` 是**内容外边距**：内容能滚进 padding 区；
  - `List` 的 `padding` 是**裁剪区**：内容一旦滚进 padding 就被裁掉。
  - 结果 List 的可见区变成「屏幕高 − 160vp」。
- **修法**：List 的 `padding` 只保留左右；底部让位改成**末尾一个 160vp 高的空白 `ListItem`**。
- **同源结论（2026-12-08）**：本坑与历史「楼层整层消失」**是同一个根因**——底部让位被容器当作视口边界（那条"底栏上缘横线"就是容器判定的屏幕底边）。历史根因文档已据此改写，见 §20.3.1 核心教训 2/3。**推论**：`WaterFlow` 同为虚拟滚动容器、`padding` 同为裁剪区，迁移时同样只认「让位用空白 item、容器不挂 padding」这两条，不再需要"换 Scroll 全量渲染"这种绕开式修复。
- **代码位置**：`FloorList()` 的末尾 `ListItem` + `.padding({ left, right })`。

### 坑 2：楼层点赞点了没反应（有振动、数字不变）

- **现象**：点赞能提交（振动/接口成功），但 UI 不刷新。
- **根因**：`LazyForEach` 的 key 是 `${floorId}_${floor.floor}`，**不含点赞状态**。
  key 不变时框架复用旧节点且**不重跑 item builder**，数据换了画面不换。
- **修法**：
  1. key 加入点赞态与楼中楼指纹：
     `${floorId}_${floor.floor}_${isLiked ? 1 : 0}_${likeCount}_${commentsTotal}_${comments.length}`；
  2. `updateFloorDataSourceItem()` 在 List 模式改为**整表 `setData`**——楼中楼预览赞数变化不改变楼层 key，
     单点 `updateItem` 仍可能复用节点；点赞是低频操作，整表 reload（可见项约 12 个）约 100ms 一次性，可接受。
- **代码位置**：`FloorList()` 的 `LazyForEach` key、`updateFloorDataSourceItem()`。

### 坑 3：下一层「滑到才出现」，不从屏幕边缘跟着出来

- **现象**：滚动时下一层不是平滑跟着上来，而是在屏幕边缘突然出现。
- **根因**：`List` 只创建「可见项 + cachedCount 范围」的 ListItem，而**楼层卡单张构建约 20ms**；
  `cachedCount` 太小时，下一层要等到「即将进入视口」才开始构建，20ms 内建不完 → 边缘跳出来。
- **修法**：`.cachedCount(6)` → `.cachedCount(12)`（约 4~5 屏预创建）。
  注：`LazyForEach` 的 `cachedCount` 在当前 SDK 需要 `LazyForEachOptions` 对象（传数字会编译报错
  `Type '10' has no properties in common with type 'LazyForEachOptions'`），统一由 List 层承担。
- **代码位置**：`FloorList()` 的 `.cachedCount(12)`。

### 坑 4：历史坑——List 虚拟滚动「视口剔除」导致楼层整层消失

- **历史**：早期用过 List，出现过「楼层整层消失 / 卡片重叠」，因此退回 Scroll（详见 §二十）。
- **根因已定位（2026-12-08）**：与**坑 1 同源** —— 底部/顶部让位被容器当作视口边界（虚拟容器的 `padding` 是裁剪区），**不是**原文档推断的「沉浸绘制扩展与视口错位」。因此规避重点是**让位方式**（空白 item + 容器不挂 padding），`clip(false)` + `expandSafeArea` 可原样保留；`cachedCount` 是防止「即将进入视口的项被剔到重建阶段」的补充缓冲，不是根因修复。
- **本次规避方式**：
  1. `cachedCount(12)` 让可见区上下各有数屏缓冲，滚动中不会把即将进入视口的项剔到重建；
  2. 楼层卡自身高度由内容决定（不写死高度），List 按实测高度布局，不存在「按估算高度剔除」；
  3. 楼层卡锚点 `id('floor_' + floorId)` 保留在 `FloorCardItem` 内，定位逻辑不变。
- **注意**：如果后续把 `cachedCount` 调回 2~3，历史「楼层消失」现象可能复现，改动此值需回归坑 4。

### 坑 5：手写窗口化在 List 下必须彻底停用

- **现象**：若继续跑 `floorWinCheck`，会用 `getRectangleById` 读已被 List 回收的节点，
  得到无效几何后反复改 `@State`，造成无意义重渲染。
- **修法**：`floorWinCheck()` 首行 `if (USE_LIST_MODE) return;`。
  窗口化相关字段（`floorWinStart/End`、`mountedFloorCount`、分帧泵）在 List 模式**不参与渲染**，
  仅保留代码以便 `USE_LIST_MODE=false` 时回退。
- **代码位置**：`floorWinCheck()` 首行。

### 坑 6：跳楼定位（消息/收藏进入帖子）

- **现状**：仍使用 `getRectangleById('floor_' + floorId)` + `scroller.scrollTo({ yOffset })`。
- **风险**：目标楼层离当前视口很远时，List 未创建该项 → 几何取不到 → 定位失败。
- **当前处理**：定位前会先把窗口/数据展开到目标层（旧逻辑），并保留 650ms 重试；
  本次改造未改定位链路。若后续出现「定位不到」，改法是用 `List` 的 `scrollToIndex(index)` 直接按索引跳转。

## 四、数据对比
<a id="sec4"></a>

| 指标 | 旧方案（Scroll + 手写窗口化） | 新方案（List + LazyForEach） |
|---|---|---|
| 滚动帧 | 持续 50~120ms（窗口 19 层时仍 70~80ms） | 待真机多轮验证 |
| 快速滑动灰块 | 会露（窗口追不上 fling） | 系统保证可见项已创建，理论上不露 |
| 退出销毁量 | 依赖停手收紧（2~20 层） | 可见项 + cachedCount，量级相近 |
| 复杂度 | 高（窗口/占位/分帧泵/几何校正/滞回） | 低（一个 LazyForEach + cachedCount） |

> 本节在真机跑完 P0 + 用户体感确认后补全最终数字。

## 五、回归测试清单
<a id="sec5"></a>

### 自动化（`tools/regress/p0_detail.py`，11 条）

进帖 → 深滑楼层递增 → 回滑到顶 → 楼中楼展开 → 图片预览开合 → 回复入口 → 退帖 →
返回后立刻滑（帧门禁）→ 快速甩滑 → 进程存活。

### 人工必测（List 改造专属风险）

1. **楼层定位**：消息通知/收藏点进帖，是否滚到目标楼层并高亮；
2. **楼层连续性**：千楼帖深滑到底 → 快速回顶，楼层号连续、不丢层、不重复；
3. **楼中楼展开**：展开「查看全部 N 条」后下方楼层是否正确下移（不重叠、不跳位）；
4. **图片**：宫格 → 预览 → 关闭/打断，图片飞回原格（morph 起点正确）；
5. **切排序 / 只看楼主**：整表换新、滚动位置合理；
6. **点赞**：楼层点赞、楼中楼预览点赞，计数正确、不整页跳动；
7. **回复**：发布后新楼层出现在正确位置；
8. **边缘跟随**：慢滑/快滑/甩滑时下一层是否跟着屏幕边缘自然出现；
9. **多列/分屏**：横屏或平板分栏楼层正常（走旧 Scroll 分支）。

## 六、回退
<a id="sec6"></a>

- 一行回退：`ThreadDetail.ets` 顶部 `const USE_LIST_MODE = false;` → 回到旧 Scroll + 手写窗口化；
- 装包回退：`backup/detail_scroll_conservative_20261207/app-scroll-conservative-20261207.hap`；
- 源码回退：`backup/detail_scroll_conservative_20261207/ThreadDetail.ets`。

## 七、本次保留但暂不启用的资产
<a id="sec7"></a>

- 楼层窗口化全套（`floorWinStart/End`、`mountedFloorCount`、`queueMountFloors`、`floorWinCheck`、
  `idleSlimWindow`、长滑/反向长滑保护）——`USE_LIST_MODE=false` 时仍然是可用的回退实现；
- 调试打点：`[FWIN]`（窗口）、`[TDFILL]`（数据应用）、`[TDMAP]`（楼层映射）、`[HSLOT]`（首页窗口）、
  `[TLSTALL]`（吧主页滚动停顿）。交付正式版前建议统一关闭或降级为按需开启。

---

> **阶段二：吧主页（ThreadList）List 改造与卡片瘦身**

> 日期：2026-12-07（同日续做）
> 开关：`ThreadList.ets` 顶部 `USE_LIST_MODE`（`true` = 单列走 List；多列/搜索态保持 Scroll）
> 回退备份：`backup/threadlist_scroll_20261207/`、`backup/threadcard_before_slim_20261207/`、
> `backup/list_mode_stable_20261207/`（当前稳定版）

## 八、吧主页 List 改造的坑（都在详情页踩过的基础上新增）
<a id="sec8"></a>

### 坑 7：`List` 的 `space` 与卡片边距叠加，置顶卡与帖子间距不一致

- **现象**：置顶合并卡与第一条帖子的间距，比帖子之间的间距多出一档。
- **根因**：`List({ space: 6 })` 之外，卡片自身还有边距，两者叠加；原 `Scroll` 用
  `Column({ space: 6 })` 时语义不同。
- **修法**：`List` 的 `space` 改 0，间距统一由每个 `ListItem` 内部容器的 `margin(bottom: 6)` 控制；
  置顶占位项（高 0）不加 margin。

### 坑 8：置顶卡左右边距用 `margin` 无效（贴边、圆角被拉平）

- **现象**：置顶卡贴到屏幕边缘、圆角消失，帖子卡却正常。
- **根因**：`width('100%')` + `margin(left/right: 12)` 在 `ListItem` 内会超出父容器，margin 被忽略。
- **修法**：外层再套一个 `Column`，用 `padding(left/right: 12)` 收边距，内层保留 `bgCard` + 26 圆角。

### 坑 9：切 Tab 动画新页「直接叠上来」

- **现象**：旧页快照正常滑出，新页不位移、直接出现。
- **根因**：新页的 `translate` 挂在 `List` 节点上——**`List` 是滚动容器，其渲染层会吞掉自身 translate**；
  旧页快照挂在普通 `Image` 上所以正常。
- **修法**：给 `List` 包一层普通 `Column`，`translate({ x: `${inOffset}%` })` 挂到 `Column` 上。

### 坑 10：切 Tab 时吧头被一起带走

- **现象**：吧头（吧名/关注/签到/公告）跟着列表一起滑出，原来它是静止的。
- **根因**：吧头是 `List` 的第一项，外层 `translate` 会作用于整个 List。
- **修法**：给吧头 `ListItem` 内部容器加**等量反向位移** `translate({ x: `${-inOffset}%` })`：
  切页时视觉静止，滚动时仍随内容滚走（原行为不变）。
  注：百分比基准差 24vp（吧头带左右 padding），动画中可能有极轻微抖动；如需精确可改 vp 数值抵消。

### 坑 11：`List` 的左右 `padding` 也会裁内容

- 承接坑 1：`padding` 在 `List` 上是裁剪区，**左右 padding 同样会裁掉卡片圆角边缘**。
- **修法**：List 不挂任何 padding，左右边距放到各 `ListItem` 内部容器的 `padding` 上。

## 九、`cachedCount` 与单卡创建成本的权衡（本阶段最重要的结论）
<a id="sec9"></a>

真机实测（吧主页 `TLSTALL gap`）：

| `cachedCount` | 滚动中停顿 | 说明 |
|---|---|---|
| 10 | 236ms | 一次补 5~10 张卡 |
| 5 | 209ms | 几乎没降——瓶颈不在总量 |
| 3 | 明显改善 | 一次补 2~3 张 |

**结论**：瓶颈是**单张卡片的创建成本**（`ThreadCard` 约 15~20ms，`FloorCardItem` 约 15~20ms），
不是预创建总量。单纯调 `cachedCount` 只能挪动成本位置，**根本解法是给卡片瘦身**。

当前取值：

- 详情页：`floorCachedCount = 8`（浏览期）/ `0`（退场时）；
- 吧主页：`listCachedCount = 3`（浏览期）/ `1`（转场保护窗内）。

## 十、卡片瘦身（`ThreadCard`，首页/吧主页/收藏共用）
<a id="sec10"></a>

只延后**高度固定**的节点，延后期间用等高占位，布局零跳动：

| 延后项 | 占位 | 延后时机 |
|---|---|---|
| 操作栏（分享/评论/点赞三胶囊，各带 `backgroundBlurStyle`） | 62vp（compact 56vp） | 滚动中创建的卡，+16ms |
| 作者头像（40×40） | 40×40 圆形底色 | 滚动中创建的卡，+32ms |
| 图片 seed（`getVerifiedCachedPath` 同步 `statSync`，每卡最多 9 次） | — | 所有场景 +16ms |

非滚动场景（首屏/静止）保持立即挂载，秒出体验不变。回调统一用 `disposed` 守卫。

**明确不做的**：
- 摘要文本延后——多行文本高度未知，延后会导致卡片高度跳变；
- 楼层富文本/图片宫格延后——它们决定楼层高度，楼中楼展开与跳楼定位都依赖高度。

## 十一、图片落地分批泵（`common/ImgLandPump.ets`）
<a id="sec11"></a>

- **问题**：图片从「直连缩略图」换源到「本地全尺寸图」时，主线程要写 `@State` + `CreatePixelMap` 解码
  （7~9ms/张）。列表卡停手后所有卡的 300ms 定时器同时 flush → 19~33 张同帧 → 180~254ms。
- **修法**：所有换源写入排队，每 16ms 最多落地 2 张；`ThreadCard`（`applyCachedImage` /
  `flushPendingCached`）与详情页共用同一队列。
- **代价**：图片晚约 80~100ms 上屏，肉眼不可辨。

## 十二、退场瘦身适配 List（`beginExitSlim`）
<a id="sec12"></a>

- **问题**：List 下 `floorCachedCount = 0` **只阻止新增缓存项**，退场前已创建的「可见 5 + 缓存 8」约 13 张
  楼层卡仍要全部销毁，与返回页首帧同帧 → 119ms。
- **修法**：确认退场（`onBackPress`）后延迟 32ms，把 `floorDataSource` 截断到可见区 8 项。
  动画期间视口内楼层仍在（用户看不到变化），finalize 销毁量从 ~13 降到 8。
- **风险控制**：只在 `onBackPress` 里触发，侧滑返回取消 pop 的路径不受影响。

## 十三、已知问题（未定位）
<a id="sec13"></a>

- 吧主页**快速滚动**中仍偶发 100~186ms 的帧（`FSTAT`：`dec0 / img0 / win0`），
  这些时刻应用侧无任何日志，已排除网络、图片落地、窗口推进、解码回退。
  后续定位需要给 `List` 的 item 创建加耗时探针；首页迁 List 时一并处理。

## 十四、回归清单（在第五节基础上补充）
<a id="sec14"></a>

- 置顶卡：一个框包住所有置顶帖、左右留白 + 圆角、与帖子间距一致；
- 切 Tab（热门/最新/精选）：旧页从一侧滑出、新页从对侧滑入、**吧头静止**；
- 左右滑切排序手势；
- 卡片观感：滚动中头像/操作栏晚 1~2 帧出现（应几乎不可辨）、静止时秒出；
- 侧滑返回（手势）后立刻滑动；
- 首页滑动（`ThreadCard` 共用，一并受益）。

---

> **阶段三：首页（HomeTab）List 改造**

> 日期：2026-12-07（同日续做）
> 开关：`HomeTab.ets` 顶部 `USE_LIST_MODE`（`true` = 推荐流与关注流单列都走 List；多列保持 Scroll）
> 回退备份：`backup/home_scroll_20261207/`（Scroll 版）、`backup/home_list_stable_20261207/`（当前稳定版）

## 十五、改动内容
<a id="sec15"></a>

1. `RecommendList()` / `FollowingList()`：`List + LazyForEach(recDataSource / folDataSource)`，`cachedCount(3)`；
   左右边距放 `ListItem` 内 `padding`，底部让位用 150vp 空白 `ListItem`；
2. 手写窗口化在 List 模式下**两个 feed 都停用**（`slotUpdateWindow / slotReset / slotSyncAfterDataChange`
   首行 `if (USE_LIST_MODE) return;`）；`HSLOT` 日志随之静默；
3. 预取阈值：List 模式用 `HOME_PREFETCH_DISTANCE_LIST = 5000`（原 3000）；
4. 刷新成功后 500ms 静默预取下一页。

## 十六、首页特有的坑
<a id="sec16"></a>

### 坑 12：切 feed 动画不需要自己挂 translate（与吧主页相反）

- 首页的横向位移由**外层 feed 视图**（`feedOffsetOf(feed)`）承担，`List` 在容器内部，
  因此不会出现吧主页「List 吞掉自身 translate」的问题，也不需要顶栏反向抵消。
- 结论：改造前先确认位移挂点在哪一层，能省一轮返工。

### 坑 13：List 无内容高 → 预取判定回退估算 → 预取过频

- **现象**：`[PREFETCH] FIRE` 每 0.8s 一次，`remaining` 恒为 2996~2999（`threshold=3000`）。
- **根因**：`List` 没有内容层 `onAreaChange`，`homeContentRealH` 不再更新，`feedContentH()` 回退到
  `estimateWaterfallContentH`；而估算值随 `threads.length` 增长——每次加载 20 条后
  `remaining` 立刻回到阈值边缘，于是又触发。
- **修法**：List 模式预取阈值 3000 → **5000**（约 2 屏），`onReachEnd` 触底兜底不变。
  验证：`remaining` 变为 -442 / 2339 / 509 / 4991 等分散值，触发间隔拉开到 0.6~5s。

### 坑 14：刷新后「正在加载更多…」频繁出现

- **根因**：刷新只取第一页（约 20 条），而预取阈值 5000vp 让用户滑 1 屏多就触发加载。
- **修法**：刷新成功后延迟 500ms **静默**预取下一页（`loadMoreHomeThreads(true)`），
  用户开始滑动时已有 40 条；加 `homeLoadToken` 代际校验防止刷新期间串数据。

## 十七、验证数据（首页 A 方案完成后）
<a id="sec17"></a>

- 52 个统计窗口，≥60ms 仅 2 处（112ms 首屏/切 feed、70ms 静止）；
- `HSLOT` 无输出（窗口化已停用）、`win0` 全程；
- 历史问题（整屏空白、连续闪烁、回滑空白、预取过频）均未复现。

## 十八、当前全站状态
<a id="sec18"></a>

| 页面 | 渲染方式 | 开关 |
|---|---|---|
| 帖子详情 | `List + LazyForEach`（`cachedCount` 8 / 退场 0） | `ThreadDetail.USE_LIST_MODE` |
| 吧主页 | `List + LazyForEach`（`cachedCount` 3 / 转场 1） | `ThreadList.USE_LIST_MODE` |
| 首页推荐流 | `List + LazyForEach`（`cachedCount` 3） | `HomeTab.USE_LIST_MODE` |
| 首页关注流 | `List + LazyForEach`（`cachedCount` 3） | `HomeTab.USE_LIST_MODE` |
| 图片落地 | 全站分批泵（每 16ms 2 张） | — |
| 卡片瘦身 | `ThreadCard` 操作栏/头像/图片 seed 延后 | — |

## 十九、已知问题汇总
<a id="sec19"></a>

1. 吧主页快速滚动中偶发 100~186ms（`dec0/img0/win0`、应用侧无日志）——需给 `List` item 创建加耗时探针；
2. 搜索/进吧场景一次性尖峰（128 张图集中下载，并发峰值 17）——可降低图片预载并发；
3. 详情页加载更多落地帧偶发 150~200ms——楼层卡未瘦身（操作栏与头部行耦合，延后风险高）。


---

## 二十、整层消失专题（沉浸 + 虚拟容器 + 悬浮底栏）
<a id="sec20"></a>

> 本章即原 `楼层整层消失（List 虚拟滚动视口剔除）排查与修复 — 维护文档.md` 全文；小节编号改为 20.x，自引用已同步改写。**§20.4 是已废弃的 Scroll 全量渲染方案，仅作历史存档，当前实现见 §十八 与 §20.9。**
> **适用工程**：TiebaPura（HarmonyOS，ArkTS / ArkUI 原生）。
> **方案版本**：v1.0（2026-09-03 落地 Scroll 全量渲染）→ v1.1（2026-12-07 改回 `List + LazyForEach`）→ v1.2（2026-12-08 根因定位并回填）。
> **用途**：「沉浸页面 + 虚拟滚动容器 + 悬浮底栏」场景下，列表项滚到某条横线后**整层消失、滚不回来**的定位思路与已验证结论，供同类现象直接套用。**结论基于实证，不含对系统内部机制的臆测。**

### 20.1 现象特征（如何识别同类问题）
<a id="sec20-1"></a>

复现场景为「帖子详情页」：楼层用 `List` 平铺在页面内，页面底部还有**悬浮回复栏**（覆盖在列表之上，列表需沉浸到屏幕底）。

典型症状：

- 楼层内容向下滚动时，滚过屏幕中部"正序栏 / 回复栏顶部"那条横线后**整层不渲染**（屏幕上是背景，不是空白卡片占位）；
- 内容其实还在 UI 树里（滚动位置正确、高度占位正常），只是不画出来；
- 上滑回滚、再次下滑，**反复消失**，没有稳定恢复规律；
- 楼层消失与"数据是否加载成功"无关（数据在，渲染不出来）。

**识别关键词**：`List` / `WaterFlow` + `clip(false)` + `expandSafeArea`（底部沉浸）+ 页面底部另有悬浮控件压在列表上方 → 疑似同源问题。

**根因速记（2026-12-08 定位）**：让位被容器当成了视口边界 —— 底部/顶部让位若用容器 `padding`（虚拟容器的 padding 是**裁剪区**），那条让位线就成了容器判定的屏幕边缘，滚过它的项被剔除。规避 = 让位改用首/末空白 item、容器不挂任何 padding。详见 §20.3.1 核心教训 2/3。

### 20.2 涉及文件与改动点
<a id="sec20-2"></a>

| 文件 | 位置 | 说明 |
|---|---|---|
| `entry/src/main/ets/pages/ThreadDetail.ets` | `build()` 楼层容器（约 589–659 行） | `List` 改 `Scroll` + `Column` + 全量 `ForEach` |
| `entry/src/main/ets/pages/ThreadDetail.ets` | `loadMoreFloors()`、哨兵 UI | 加载下一页触发改为 `Scroll.onReachEnd` |

### 20.3 排查过程（排除法，结论可复用）
<a id="sec20-3"></a>

> 每条改动都必须**保留沉浸外观**（底栏在、`clip(false)`+`expandSafeArea` 在），否则页面"退出沉浸"后现象失去复现价值（会得到"不消失但也不沉浸"的假阴性）。

| # | 假设 | 做法 | 结果 |
|---|---|---|---|
| 1 | 悬浮底栏遮挡 / 把楼层顶出可视区 | 移除底部悬浮回复栏 Column | **仍消失** → ~~排除遮挡~~ **实验不成立**（2026-12-08 更正：只移除了悬浮控件，**底部让位方式未改**——容器仍以让位区为视口边界，现象照旧；不能据此排除遮挡/让位因素） |
| 2 | `LazyForEach` 可视区回收判定有误 | 楼层循环 `LazyForEach` → `ForEach`（全量构建，无懒回收） | **仍消失** → 关键结论：**剔除与懒加载无关**。`ForEach` 在 `List` 容器内时，`List` 仍会按自身视口把窗口外的项剔除，`ForEach` 只是"把节点造出来"，不代表"会画出来" |
| 3 | `List` 高度计算有歧义（父级是 `Stack`，`layoutWeight` 在 Stack 布局中不可靠） | `.layoutWeight(1)` → `.height('100%')` | **仍消失** → 显式高度不能修复，问题不在高度设置方式 |
| 4 | **`List` 容器的视口（cull）本身出错** | 整个滚动容器换成 `Scroll` + `Column`，楼层 100% 全量真实布局，**没有任何视口剔除机制存在** | **不再消失** → 根因收敛到 `List` 虚拟滚动容器的视口剔除 |

#### 20.3.1 核心教训

1. **`ForEach` 只解决"构建"，不解决"绘制"**。只要还在 `List` 里，列表项可视与否由 `List` 自身的视口窗口决定。
2. **根因（2026-12-08 定位，替代原「错位」推断）**：**底部/顶部让位被容器当成了视口边界**——"底栏上缘那条横线"就是容器判定的屏幕底边，滚过它的项被判为出视口而剔除（现象与 §1 完全一致）。机制上：`List` / `WaterFlow` 的 `padding` 是**裁剪区**（`Scroll` 的 `padding` 是内容外边距），把底栏让位写成 `padding({ bottom: 160 })` 会把可见区缩短为「屏幕高 − 让位高」；顶部让位同理（见 `../02-immersive/通用-沉浸顶栏三件套.md` §7「顶栏让位线处内容整层消失/吞内容」）。
3. 因此**可操作结论不是"必须换 Scroll"**，而是三条规避规则（缺一不可）：
   - 底部/顶部让位一律用**末尾/首部空白 item**（`ListItem` / `FlowItem`），**不用容器 `padding`**；
   - 容器**不挂任何 padding**（左右 padding 同样会裁掉卡片圆角边缘，见改造文档坑 11），边距与间距放到 item 内部（`padding` / `margin`）；
   - 悬浮底栏**不得参与容器高度/视口计算**；`clip(false)` + `expandSafeArea` 可原样保留，沉浸外观不动。
   换 `Scroll` 全量渲染之所以"必然绕过"，只是因为它没有视口剔除机制——属绕开而非修复，代价是失去懒加载（§20.6）。

### 20.4 修复方案（历史存档：Scroll 全量渲染）
<a id="sec20-4"></a>

> **本节是 2026-09-03 的初版方案，2026-12-07 已改回 `List + LazyForEach`（见 §20.9），切勿照此回退。**
> 保留本节只为记录「当时为什么必须换 Scroll」与 `onReachEnd` 等连带改动的前因；现行实现见 §十八 与 §20.9。

楼层列表区域核心结构（`ThreadDetail.ets`）：

```
Scroll() {
  Column({ space: Spacing.md }) {
    Column().width('100%').height(98)        // 顶栏占位
    this.PostHeader()
    this.ReplySectionHeader()
    ForEach(this.floors, (floor) => {        // 全量渲染，不做任何可视区回收
      this.FloorCard(floor)
    }, (floor) => `${floor.floorId}_${floor.floor}`)
    // 触底哨兵：仅展示状态/手动重试，自动加载由 onReachEnd 驱动
    if (this.hasMoreFloors) { /* loading spinner / 手动按钮 */ }
    else { Text('— 已经到底啦 —') }
  }
  .width('100%')
}
.width('100%')
.height('100%')
.scrollBar(BarState.Off)
.padding({ left: Spacing.lg, right: Spacing.lg, top: 0, bottom: 160 })  // 为悬浮栏留滚动空间
.align(Alignment.TopStart)
.edgeEffect(EdgeEffect.Spring)
.onReachEnd(() => {                        // ★ 触底自动加载下一页
  if (!this.loadingMore && this.hasMoreFloors) {
    this.loadMoreFloors();
  }
})
.clip(false)
.expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])  // 保持沉浸
.backgroundColor(Theme.bg(this.isDark))
.opacity(this.contentOpacity)
```

数据与刷新：楼层数据在 `@State floors` 中，`loadMoreFloors` / 点赞乐观更新 / 回滚均通过整体赋值 `this.floors = nextFloors` 驱动 `ForEach` 重渲染。原 `FloorDataSource`（LazyForEach 数据提供器）保留但已无 UI 监听，仅随 `floors` 冗余同步，避免大范围删改。

### 20.5 修复后必须注意的连带变化
<a id="sec20-5"></a>

1. **哨兵 `onAppear` 自动加载失效**：原实现里"滚到底自动加载下一页"依赖 `List` 懒回收——哨兵滚出视口被销毁、再滚回重新 `onAppear`。`Scroll` + `Column` 全量渲染下哨兵常驻，`onAppear` 只触发一次，**多页数据会卡住不加载**。必须改用 `Scroll.onReachEnd` 触发（`loadingMore`/`hasMoreFloors` 双防重），保留手动按钮兜底。
2. **点赞等局部刷新成本上升**：`this.floors` 整体赋值会让 `ForEach` 对全部楼层做 diff。楼层为高频小对象时可按 key 复用，但 itemBuilder 仍会整体重执行。点赞属于低频操作，可接受。
3. **失去懒加载性能**：详见 §20.6。

### 20.6 取舍与后续优化方向
<a id="sec20-6"></a>

| 维度 | 原 `List` 方案 | 现 `Scroll` + `Column` 方案 |
|---|---|---|
| 楼层消失 bug | 触发 | 不存在（无视口剔除） |
| 长帖（数百楼以上）首帧构建 | 快（只建可视项） | 慢（全量构建已加载楼层） |
| 滚动内存 | 低 | 高 |
| 自动加载下一页 | 哨兵 + 懒回收联动 | `onReachEnd` |

后续若长帖卡顿，可按需优化（均保留 Scroll 结构）：

- **分段渲染窗口**：只渲染 `[start, start + window)` 区间楼层，滚动到窗口边界平移窗口；
- 楼层卡片 `@Builder` 拆独立 `@Component` + `@Prop`/`@ObjectLink`，把 itemBuilder 重建范围缩小到单楼；
- 图片九宫格维持现有懒加载，避免离屏图片全量下载。
  - 现状（2026-09-19 更新）：全量渲染带来的「进帖瞬间上百张图并发下载」已另行治理 —— 图片专用 `rcp.Session`（与接口请求解耦连接池）+ 全局 8 并发 FIFO 闸门（`ThreadDetail` 楼层宫格 / 头像已接入），详见 `../03-performance/图片加载治理.md`。

### 20.7 类似问题的快速排查清单（下次直接用）
<a id="sec20-7"></a>

若再次出现"内容滚到某条线后整层消失 / 不绘制"：

1. **先确认是否在 `List`（或其它虚拟滚动容器）内**；若是，直接把该区域改用 `Scroll` + `Column` 全量渲染做 A/B——消失即消失，不消失即实锤容器视口问题（可在 5 分钟内完成验证，别先猜其它原因）。
2. 若必须保留虚拟容器（`List` / `WaterFlow`）懒加载，**先查让位方式**：底部/顶部让位是否用了容器 `padding`、容器是否挂了任何 padding —— 是则改成首/末空白 item（2026-12-08 定位的根因，见 §20.3.1 核心教训 2/3）。只有在改完让位仍复现时，才考虑移除容器上的 `clip(false)` + `expandSafeArea`（代价是失去沉浸，需用外层容器承担背景）。
3. 若移除后仍消失，再排查遮挡层（悬浮控件 `zIndex`/布局是否压在列表视口上）。
4. 修复容器类型后，**检查原依赖懒回收的隐式机制是否失效**（哨兵 `onAppear` 触发、`onVisibleAreaChange` 可见性回调等），改用滚动容器自身的触底回调（`onReachEnd`）或显式坐标判断。

### 20.8 版本记录
<a id="sec20-8"></a>

| 版本 | 变更 |
|---|---|
| v1.0 | 首次落地：`ThreadDetail` 楼层容器 `List` → `Scroll`+`Column` 全量渲染；加载下一页改 `onReachEnd` 驱动；实测楼层不再消失、多页可连续加载。副作用：长帖失去懒加载性能，待 §6 优化 |
| v1.1（2026-12-07） | **重新启用 `List`**（`List` + `LazyForEach` + `cachedCount(12)`）作为单列楼层容器。原因：`Scroll`+`Column` 手写窗口化在真机是死结——滚动时窗口内 18~24 层全量参与绘制（持续 50~120ms），窗口调小又会在快滑时露连续灰块。规避方式见 §20.9；改造细节与全部踩坑点见本文 §一~§十九 |
| v1.2（2026-12-08） | **根因定位并回填**：整层消失的根因是「**底部/顶部让位被容器当作视口边界**」（`List`/`WaterFlow` 的 `padding` 是裁剪区），不是原 §20.3 推断的「沉浸绘制扩展与视口错位」。据此：① §20.3.1 核心教训 2/3 改写为已定位结论 + 三条规避规则（让位用空白 item、容器不挂 padding、悬浮底栏不参与视口计算）；② 排查表 #1「移除悬浮回复栏 → 排除遮挡」更正为**实验不成立**（未改让位方式）；③ §20.7 排查清单第 2 条改为「先查让位方式」。**影响**：`WaterFlow` / `List` 不再因本问题被禁用，派生文档中「禁止回归虚拟容器」的约束需按新结论重新评估（见 `TiebaPura设备形态适配总篇.md` §4.3 / §4.4 注记） |

### 20.9 2026-12-07 重新启用 List 的规避方式
<a id="sec20-9"></a>

本次重新启用 `List` 时，针对「整层消失」历史坑做了四条约束，缺一不可：

1. **`cachedCount` 不得低于 10**（当前 12，约 4~5 屏）。可见区上下各有数屏缓冲，滚动中不会把「即将进入视口」的项剔到重建阶段；
2. **楼层卡高度由内容决定**，不写死、不估算——List 按实测高度布局，不存在「按估算高度剔除导致错位」；
3. **保留每层锚点 `id('floor_' + floorId)`**，定位/高亮逻辑不变；但需注意离屏项被回收后 `getRectangleById` 取不到几何（坑 6，见改造文档）；
4. **旧的手写窗口化必须整体停用**（`floorWinCheck()` 首行 `if (USE_LIST_MODE) return;`），否则会用无效几何反复改 `@State`。

另外本次确认了两个 List 语义差异，改动时务必注意：

- **`List` 的 `padding` 是裁剪区**（`Scroll` 的是内容外边距）：底部让位不能用 `padding({ bottom })`，必须用一个空白 `ListItem`；
- **`LazyForEach` 的 key 不变时框架复用节点且不重跑 item builder**：任何「同楼层内数值变化」（点赞、赞数、楼中楼数）都必须进入 key，或整表 `setData` 强制刷新。

回退：`ThreadDetail.ets` 顶部 `USE_LIST_MODE = false`，或安装 `backup/detail_scroll_conservative_20261207/app-scroll-conservative-20261207.hap`。


---

## 附录、旧文档映射与引用变更
<a id="appX"></a>

| 旧文档 | 去向 |
|---|---|
| `帖子详细页楼层虚拟化（List + LazyForEach）— 改造与踩坑记录.md` | 本文 §一~§十九 |
| `楼层整层消失（List 虚拟滚动视口剔除）排查与修复 — 维护文档.md` | 本文 §二十 |
| `docs/floor-vanish-viewport-fix.md`（旧名） | 本文 §二十 |

外部引用已同步（路径相对本文件所在 `01-layout/`）：`../README.md`（文档总索引）、`../03-performance/图片加载治理.md`、`../03-performance/TiebaPura v1.0.8首页信息流掉帧问题和空白问题修复.md`、`../02-immersive/渐显带不满宽（右缘缺一条竖带）排查与修复.md`、`../02-immersive/通用-沉浸顶栏三件套.md`、`TiebaPura设备形态适配总篇.md`（同目录；§4.3 / §4.4 的「禁止回归虚拟容器」注记指向本文 §二十）、`../tools/发布记录.md`。

**跳转说明**：章级与 §二十 各小节均带显式锚点（`<a id="sec20-3">` 形式），顶部目录可点击跳转；新增章节沿用同一规则（标题下紧跟 `<a id="...">`，目录项 `[标题](#id)`）。