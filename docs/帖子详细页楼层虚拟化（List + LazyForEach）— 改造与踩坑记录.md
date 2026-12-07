# 帖子详细页楼层虚拟化（List + LazyForEach）— 改造与踩坑记录

> 日期：2026-12-07
> 涉及文件：`entry/src/main/ets/pages/ThreadDetail.ets`
> 开关：`USE_LIST_MODE`（文件顶部常量，`true` = List 虚拟化，`false` = 回退旧 Scroll + 手写窗口化）
> 回退备份：`backup/detail_scroll_conservative_20261207/`（源码 + 可直接安装的 HAP）

---

## 一、为什么换（旧方案的死结）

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

### 坑 1：内容在底栏上方 160vp 处就消失，「仿佛那里是屏幕底部」

- **现象**：滚动时内容到屏幕底部上方一段距离就没了，新楼层也在那条线才「跳出来」。
- **根因**：把 `Scroll` 的 `padding({ bottom: 160 })`（给底栏让位）原样搬到了 `List`。
  - `Scroll` 的 `padding` 是**内容外边距**：内容能滚进 padding 区；
  - `List` 的 `padding` 是**裁剪区**：内容一旦滚进 padding 就被裁掉。
  - 结果 List 的可见区变成「屏幕高 − 160vp」。
- **修法**：List 的 `padding` 只保留左右；底部让位改成**末尾一个 160vp 高的空白 `ListItem`**。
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

- **历史**：早期用过 List，出现过「楼层整层消失 / 卡片重叠」，因此退回 Scroll（详见
  `docs/楼层整层消失（List 虚拟滚动视口剔除）排查与修复 — 维护文档.md`）。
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

| 指标 | 旧方案（Scroll + 手写窗口化） | 新方案（List + LazyForEach） |
|---|---|---|
| 滚动帧 | 持续 50~120ms（窗口 19 层时仍 70~80ms） | 待真机多轮验证 |
| 快速滑动灰块 | 会露（窗口追不上 fling） | 系统保证可见项已创建，理论上不露 |
| 退出销毁量 | 依赖停手收紧（2~20 层） | 可见项 + cachedCount，量级相近 |
| 复杂度 | 高（窗口/占位/分帧泵/几何校正/滞回） | 低（一个 LazyForEach + cachedCount） |

> 本节在真机跑完 P0 + 用户体感确认后补全最终数字。

## 五、回归测试清单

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

- 一行回退：`ThreadDetail.ets` 顶部 `const USE_LIST_MODE = false;` → 回到旧 Scroll + 手写窗口化；
- 装包回退：`backup/detail_scroll_conservative_20261207/app-scroll-conservative-20261207.hap`；
- 源码回退：`backup/detail_scroll_conservative_20261207/ThreadDetail.ets`。

## 七、本次保留但暂不启用的资产

- 楼层窗口化全套（`floorWinStart/End`、`mountedFloorCount`、`queueMountFloors`、`floorWinCheck`、
  `idleSlimWindow`、长滑/反向长滑保护）——`USE_LIST_MODE=false` 时仍然是可用的回退实现；
- 调试打点：`[FWIN]`（窗口）、`[TDFILL]`（数据应用）、`[TDMAP]`（楼层映射）、`[HSLOT]`（首页窗口）、
  `[TLSTALL]`（吧主页滚动停顿）。交付正式版前建议统一关闭或降级为按需开启。

---

# 第二阶段：吧主页（ThreadList）List 改造与卡片瘦身

> 日期：2026-12-07（同日续做）
> 开关：`ThreadList.ets` 顶部 `USE_LIST_MODE`（`true` = 单列走 List；多列/搜索态保持 Scroll）
> 回退备份：`backup/threadlist_scroll_20261207/`、`backup/threadcard_before_slim_20261207/`、
> `backup/list_mode_stable_20261207/`（当前稳定版）

## 八、吧主页 List 改造的坑（都在详情页踩过的基础上新增）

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

- **问题**：图片从「直连缩略图」换源到「本地全尺寸图」时，主线程要写 `@State` + `CreatePixelMap` 解码
  （7~9ms/张）。列表卡停手后所有卡的 300ms 定时器同时 flush → 19~33 张同帧 → 180~254ms。
- **修法**：所有换源写入排队，每 16ms 最多落地 2 张；`ThreadCard`（`applyCachedImage` /
  `flushPendingCached`）与详情页共用同一队列。
- **代价**：图片晚约 80~100ms 上屏，肉眼不可辨。

## 十二、退场瘦身适配 List（`beginExitSlim`）

- **问题**：List 下 `floorCachedCount = 0` **只阻止新增缓存项**，退场前已创建的「可见 5 + 缓存 8」约 13 张
  楼层卡仍要全部销毁，与返回页首帧同帧 → 119ms。
- **修法**：确认退场（`onBackPress`）后延迟 32ms，把 `floorDataSource` 截断到可见区 8 项。
  动画期间视口内楼层仍在（用户看不到变化），finalize 销毁量从 ~13 降到 8。
- **风险控制**：只在 `onBackPress` 里触发，侧滑返回取消 pop 的路径不受影响。

## 十三、已知问题（未定位）

- 吧主页**快速滚动**中仍偶发 100~186ms 的帧（`FSTAT`：`dec0 / img0 / win0`），
  这些时刻应用侧无任何日志，已排除网络、图片落地、窗口推进、解码回退。
  后续定位需要给 `List` 的 item 创建加耗时探针；首页迁 List 时一并处理。

## 十四、回归清单（在第五节基础上补充）

- 置顶卡：一个框包住所有置顶帖、左右留白 + 圆角、与帖子间距一致；
- 切 Tab（热门/最新/精选）：旧页从一侧滑出、新页从对侧滑入、**吧头静止**；
- 左右滑切排序手势；
- 卡片观感：滚动中头像/操作栏晚 1~2 帧出现（应几乎不可辨）、静止时秒出；
- 侧滑返回（手势）后立刻滑动；
- 首页滑动（`ThreadCard` 共用，一并受益）。

---

# 第三阶段：首页（HomeTab）List 改造

> 日期：2026-12-07（同日续做）
> 开关：`HomeTab.ets` 顶部 `USE_LIST_MODE`（`true` = 推荐流与关注流单列都走 List；多列保持 Scroll）
> 回退备份：`backup/home_scroll_20261207/`（Scroll 版）、`backup/home_list_stable_20261207/`（当前稳定版）

## 十五、改动内容

1. `RecommendList()` / `FollowingList()`：`List + LazyForEach(recDataSource / folDataSource)`，`cachedCount(3)`；
   左右边距放 `ListItem` 内 `padding`，底部让位用 150vp 空白 `ListItem`；
2. 手写窗口化在 List 模式下**两个 feed 都停用**（`slotUpdateWindow / slotReset / slotSyncAfterDataChange`
   首行 `if (USE_LIST_MODE) return;`）；`HSLOT` 日志随之静默；
3. 预取阈值：List 模式用 `HOME_PREFETCH_DISTANCE_LIST = 5000`（原 3000）；
4. 刷新成功后 500ms 静默预取下一页。

## 十六、首页特有的坑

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

- 52 个统计窗口，≥60ms 仅 2 处（112ms 首屏/切 feed、70ms 静止）；
- `HSLOT` 无输出（窗口化已停用）、`win0` 全程；
- 历史问题（整屏空白、连续闪烁、回滑空白、预取过频）均未复现。

## 十八、当前全站状态

| 页面 | 渲染方式 | 开关 |
|---|---|---|
| 帖子详情 | `List + LazyForEach`（`cachedCount` 8 / 退场 0） | `ThreadDetail.USE_LIST_MODE` |
| 吧主页 | `List + LazyForEach`（`cachedCount` 3 / 转场 1） | `ThreadList.USE_LIST_MODE` |
| 首页推荐流 | `List + LazyForEach`（`cachedCount` 3） | `HomeTab.USE_LIST_MODE` |
| 首页关注流 | `List + LazyForEach`（`cachedCount` 3） | `HomeTab.USE_LIST_MODE` |
| 图片落地 | 全站分批泵（每 16ms 2 张） | — |
| 卡片瘦身 | `ThreadCard` 操作栏/头像/图片 seed 延后 | — |

## 十九、已知问题汇总

1. 吧主页快速滚动中偶发 100~186ms（`dec0/img0/win0`、应用侧无日志）——需给 `List` item 创建加耗时探针；
2. 搜索/进吧场景一次性尖峰（128 张图集中下载，并发峰值 17）——可降低图片预载并发；
3. 详情页加载更多落地帧偶发 150~200ms——楼层卡未瘦身（操作栏与头部行耦合，延后风险高）。
