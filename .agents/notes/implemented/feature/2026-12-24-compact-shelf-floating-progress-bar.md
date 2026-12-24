# Agent Note: CompactShelfCard 悬浮胶囊进度条与右下角角标自动避让

Status: implemented

Related: [2026-12-24-follow-page-unified-compact-shelf-card.md](./2026-12-24-follow-page-unified-compact-shelf-card.md)

## Problem

`CompactShelfCard`（`lib/ui/widgets/compact_shelf_card.dart`）原本把观看进度条放在海报 `ClipRRect(borderRadius: Radii.rMd)` 内的 `Positioned(left: 0, right: 0, bottom: 0)`：
- 海报圆角半径为 `Radii.md`（18px），贴底全宽绘制会导致进度条左右两端被圆角裁切缺口（低进度时尤为明显）；
- `MiuixLinearProgressIndicator` 默认轨道色在底部偏浅色的封面上对比度不足，难以看出总进度比例。

同时，`PosterCard` 右下角 `_ReleaseStatusBadge` 固定在 `bottom: Sp.x2`（8px），若直接把进度条抬起悬浮到海报底部内侧，会与该角标重叠。

## Decision

采用「海报内悬浮胶囊进度条 + 右下角角标按需上移避让」方案，在保持 `CompactShelfCard` 卡片总高与网格宽高比不变的前提下消除圆角裁切与撞车：

1. **`PosterCard` 新增 `releaseStatusBottomInset` 与 `showBottomScrim` 参数**：在 `lib/ui/widgets/poster_card.dart` 中将 `_ReleaseStatusBadge` 的 `bottom` 位置参数化（默认保持 `Sp.x2`），并支持在封面图与角标之间叠加一层高 `36px` 的柔和底部暗角渐层（`transparent -> black @ 0.16 -> black @ 0.46`，默认关闭），既承托底部进度条又不压暗角标文字。
2. **`CompactShelfCard` 改用海报底部轻暗角渐层 + 纤细单层悬浮胶囊进度条**：
   - 有进度条时开启 `PosterCard.showBottomScrim`，避免进度条在纯白或高杂色封面底图上显得生硬割裂；
   - 进度条内缩至 `left/right: Sp.x3`（12px，与 `Radii.md = 18px` 海报底角自然过渡）、`bottom: 7px`、高 `3px` 单层全圆角胶囊，去掉多余外框与双层叠加发灰，采用 `white @ 0.34` 半透轨道与 `white @ 0.96` 纯白前景并配轻微投影，整体干净克制且全封面高对比；
   - 当 `percent != null && percent! > 0` 时，自动向 `PosterCard` 传入 `releaseStatusBottomInset: _releaseStatusBottomWithProgress`（`16px`），让右下角更新状态角标紧邻进度条上方并留出 `6px` 匀称间距；无进度条时保持原 `Sp.x2`（8px）不变。
3. **补充布局回归测试**：在 `test/shelf_progress_and_backdrop_test.dart` 增加用例验证悬浮进度条位于海报矩形内部、无底边/圆角裁切，且同时存在进度条与 `releaseStatus` 时角标自动位于进度条上方且不重叠。

## Alternatives considered

1. **将进度条移至海报外、标题上方间隙**：虽不遮封面且与角标无冲突，但要么增加卡片整体高度（需同步改动首页与追更页多处高度/宽高比预算），要么造成有无进度条卡片的图文间距不一致。
2. **仅做水平内缩、仍贴海报底边**：依然会削弱悬浮质感，且在浅色封面上缺少底座边界支撑。

## Consequences

- 首页 `MyShelf` 与追更页「追更 / 收藏 / 历史」四处共享的 `CompactShelfCard` 自动同步获得无裁切、全封面可读的悬浮胶囊进度条。
- `CompactShelfCard` 卡片高度与网格比例保持不变，不影响既有轨道与网格尺寸预算。
