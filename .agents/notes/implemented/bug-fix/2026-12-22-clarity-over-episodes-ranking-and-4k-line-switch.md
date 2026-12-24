# Agent Note: 清晰度优先于集数三端统一排序与多线路换源高画质线路贯通

Status: implemented

Related: extends [2026-12-22-detail-best-line-aggregate-groups-and-switch-quality.md](2026-12-22-detail-best-line-aggregate-groups-and-switch-quality.md) and [2026-12-22-playback-cache-resume-sort-desktop-ui-and-live.md](2026-12-22-playback-cache-resume-sort-desktop-ui-and-live.md).

## Problem

1. 既有 `rankedMediaScore` 将画质仅作为微小加分项（`<= 0.14`），导致同作品下 200+ 集的普通/720P 源压过 4K 源，且搜索页、换源弹窗、影视详情页三处各自维护部分可用性与画质排序分支，排序体验不一致。
2. 详情区跨源换源路径（`MediaPage._onDetailSwitchSource` -> `MediaSourceSession.switchSource` -> `PlayerPage.switchSource`）未透传 `SwitchPick.preferredSourceCode`，同时多线路候选源（如含 10+ 条线路且高画质线路位于列表后半段）在弹窗预检 `take(6)`、详情页预检 `take(4)` 与播放器 `_applySwitch` 默认线路顺序中容易截断或回落至首条低清线路（720P/1080P）。

## Decision

- **统一三端排序规则（清晰度优先于集数）**：
  - 在 `SourceQualityCache`（`lib/core/source_origin_display.dart`）公开 `playabilityRank`（0=直连可播、1=未探分享、2=需登录、3=仅网页/目录/示例、4=失效），在 `lib/core/title_match.dart` 新增 `isSameWorkTitleScore` 并为 `rankedMediaScore` 增加可选 `provider` 参数以精准命中 `EntryQualityCache`。
  - 在同名正片档（`similarity >= _sameWorkFloor`）内将 `rankedMediaScore` 调整为 `qualityRank * 2.0 + score`：任意高一档清晰度严格高于低一档清晰度全集，同清晰度档位内继续按集数覆盖度与标题相似度排序；非同名衍生标题仍压制在 `< 0.45`，绝不越过同名正片档。
  - 搜索页（`lib/ui/search_page.dart`）、换源弹窗（`lib/ui/widgets/source_switch_dialog.dart`）与影视详情页（`lib/ui/widgets/work_source_detail_page.dart`）三处统一按「内容类型 -> 同名正片档 -> `playabilityRank` -> `rankedMediaScore` -> `SourceQualityCache.compareRankedSource`」排序。
- **高画质提示线路置顶与 `preferredSourceCode` 全链路透传**：
  - 新增 `prioritizeLinesByQualityHint`（`lib/core/source_origin_display.dart`）：置顶 `preferredCode`，其余线路按名称/代码画质提示（4K > 2K > 1080P/蓝光 > 720P/HD > 普通）稳定降序排列。
  - 换源弹窗（`_probe`）、影视详情页（`_preprobeCandidate`）与播放器 `_applySwitch` 均先经 `prioritizeLinesByQualityHint` 排序再截断或探测（`_applySwitch` 的 `inspectLimit` 放宽至 8），防止位于后半段的自建 4K 线路被截断漏测或在 5 秒超时时回落低清线。
  - 打通 `SwitchPick.preferredSourceCode` -> `MediaPage._onDetailSwitchSource` -> `MediaSourceSession.switchSource` -> `PlayerPage.switchSource` -> `PlayerPage._applySwitch`。

## Alternatives considered

- 保留旧版「清晰度仅作微小加分、不可抵消大量缺集」的权重公式：与用户明确要求的「清晰度大于集数、三端一致」冲突，因此改为同作品档位内按清晰度分桶、桶内按集数排序。
- 仅在 `PlayerPage._applySwitch` 中放开全量线路串行探测：多线路源下会显著拉长切源等待时间，改为先按画质提示置顶再限额探测兼顾命中率与响应速度。

## Consequences

- 搜索页、影视详情页、换源弹窗三处的候选源排序完全一致：同名正片直连可播源中，清晰度严格优先于集数，同清晰度按集数与延迟排序；需登录/仅网页/失效源及非同名衍生标题不会越级。
- 换源至多线路源时，排在后半段的 4K 线路会被优先探测并透传 `preferredSourceCode`，即便无缓存或测速超时也优先落到高画质提示线路。
