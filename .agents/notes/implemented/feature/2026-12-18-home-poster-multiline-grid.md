# Agent Note: 收敛窄屏 3 列海报尺寸并将首页分区改为多行静态网格

Status: implemented

## Problem

Independent: `Layout.minCellNarrow = 112` 在 360–390dp 常规手机上仅排 2 列，单张海报偏大；首页影院模式与经典模式分区均采用单行横向滚动列表，无法直接预览 2–3 行卡片网格。

## Decision

将 `lib/ui/tokens.dart` 中 `Layout.minCellNarrow` 由 112 调整为 98（保持 `padding = 16`、`gap = 12`），使 360/390/430dp 稳定排 3 列且 <= 320dp 回退 2 列。在 `HomeCinemaView._CinemaPosterRail` 与 `HomePage._Rail` 的非 TV 端改为基于 `LayoutBuilder` 实际可用宽度的静态 `Column` + `Row` 多行网格（窄屏最多 3 行、宽屏最多 2 行，按条目数截断，配合分区头查看全部入口），窄屏收敛内层冗余 16dp 缩进以对齐网格列宽；TV 端继续保留 `SourinHorizontalRail` 横向轨道，其余分类栏、渠道条、直播条与我的书架维持原样。

## Alternatives considered

在滚动分区内嵌套 `SliverGrid` 或 `GridView` 会破坏现有单分类 `SliverGrid` 区分断言并增加高度计算溢出风险。

## Consequences

首页影院与布局核心回归（42/42）及联动回归（117/117、21/21）全部通过。`poster_card.dart` 经 360/390dp 3 列实测无溢出，未做额外改动。
