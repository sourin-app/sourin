# Agent Note: 追更页三标签页卡片统一复用首页 CompactShelfCard 组件

Status: implemented

Related: [2026-12-23-shelf-card-progress-unification-and-blurred-backdrop.md](./2026-12-23-shelf-card-progress-unification-and-blurred-backdrop.md)

## Problem

首页「我的」紧凑书架（`MyShelf`）与独立追更页（`FollowPage` 的「追更」「收藏」「历史」三个标签页）原本分别维护了三套卡片实现：
- 首页 `MyShelf` 使用带封面高斯模糊氛围背景、圆角内嵌海报、底部进度条与内描边的 `CompactShelfCard`；
- 追更页「追更」「收藏」使用裸 `PosterCard` 加自定义底部进度条 `_FollowProgressLine`；
- 追更页「历史」使用私有 `_ContinueCard` + `_FollowTapSurface` + 透明直角 `MiuixCard`。

导致首页与追更页以及追更页三个标签页之间的卡片视觉语言（背景氛围、圆角、边框、阴影、进度条和文案排版）不统一，且交互与无障碍维护分散在三处。

## Decision

将 `CompactShelfCard`（`lib/ui/widgets/compact_shelf_card.dart`）作为首页 `MyShelf` 与追更页 `FollowPage`（追更 / 收藏 / 历史）的唯一共享卡片组件：

1. **自适应列宽支持**：为 `CompactShelfCard` 新增可选 `cardWidth` 参数（默认沿用 `CompactShelfCard.width = 132`），内部海报宽由 `_posterWidthFor(cardWidth ?? width)` 计算；新增 `CompactShelfCard.defaultHeightForWidth(cardWidth, ...)` 与支持 `cardWidth` 的 `CompactShelfCard.heightOf(context, ...)`，同时满足首页定宽横向轨道与追更页多列自适应网格。
2. **统一语义与键盘激活**：在 `CompactShelfCard` 外层补齐 `MergeSemantics`，确保标题、副标题、未看角标与 `MiuixCard` 按钮语义合并为同一可激活按钮节点，兼容桌面鼠标点击与 `Enter` / `Select` 键盘激活。
3. **追更页全面接入并去重**：
   - `followGridAspect([context, width])` 改由 `CompactShelfCard.defaultHeightForWidth` / `CompactShelfCard.heightOf` 计算，保持追更、收藏、历史与加载骨架四者网格几何一致。
   - `_FavGrid`（追更与收藏 tab）与 `_ContinueCard`（历史 tab）全部改用 `CompactShelfCard`，移除 `lib/ui/follow_page.dart` 中重复的 `_FollowTapSurface`、`_FollowProgressLine` 以及未使用的 `flutter_miuix` 导入。
4. **同步测试与新增回归断言**：更新 `test/t65_follow_cards_test.dart`、`test/poster_hover_and_follow_caption_clip_test.dart`、`test/t74_cover_image_test.dart`、`test/work_cover_disk_cache_test.dart` 中针对旧透明卡片/旧单 `Image` 结构的断言，并在 `test/shelf_progress_and_backdrop_test.dart` 增加断言确认追更页「追更」「收藏」「历史」三个 tab 均实际渲染 `CompactShelfCard`。

## Alternatives considered

1. **在 `follow_page.dart` 内复制模糊背景与内描边样式**：会导致首页与追更页继续维护两份近似组件，后续调优卡片间距、圆角或配色时再次分叉。
2. **把 `PosterCard` 整体改造成氛围毛玻璃卡片**：会影响发现页瀑布流/网格中普通海报卡片的轻量样式与既有布局契约，波及面过大。

## Consequences

- 首页 `MyShelf` 与追更页「追更」「收藏」「历史」四个入口共享唯一的 `CompactShelfCard` 组件，视觉与交互完全一致。
- 追更页网格宽高比由 `CompactShelfCard` 统一定标，卡片海报解码尺寸仍随网格响应宽度动态缩放（由 `t74_cover_image_test.dart` 守护）。
