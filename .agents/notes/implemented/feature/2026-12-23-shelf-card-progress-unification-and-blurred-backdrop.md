# Agent Note: 追更/收藏影视卡片观看进度统一与首页氛围模糊背景美化

Status: implemented

Related: extends [2026-11-10-compact-rail-empty-caption.md](../bug-fix/2026-11-10-compact-rail-empty-caption.md).

## Problem

1. **信息不一致**：历史卡片同时展示「看到第几集」「剩余未看时长」与底部进度条，而首页「我的」（`MyShelf`）及独立追更页（`FollowPage`）的追更、收藏卡片仅展示更新至第几集或「剧集/影片」类型，用户在追更/收藏视图无法直接判断某部作品当前看到哪一集以及本集还剩多少未看。
2. **首页卡片观感偏平**：首页「我的」使用的 `CompactShelfCard` 长期采用纯白/纯色容器底（`MiuixCard(color: colors.surfaceContainer)`），在亮色主题下呈纯白块状、层次单一，缺乏影视海报卡片的视觉氛围感。

## Decision

- **共享观看进度匹配与副标题格式化（`lib/ui/widgets/watch_history.dart`）**：
  - 新增 `watchProgressSubtitle` 与 `favoriteProgressSubtitle`，将「集名 · 剩余时长 / 已看完」格式化逻辑统一抽取为历史、追更、收藏三类卡片的唯一来源；无观看记录时保持既有兜底（不回退「追更中」）。
  - 新增追更/收藏进度匹配函数与 `sameProgressMap`：优先按 `(provider, nativeId)` 精确匹配最新 `updatedAt` 进度，在线作品跨源同名时按 `normalizeHistoryWorkTitle` 兜底（本地记录不跨源合并），并在全量进度未返回时支持回退使用历史列表。
- **首页 `MyShelf` 与独立追更页 `FollowPage` 全面接入（`lib/ui/widgets/my_shelf.dart`、`lib/ui/follow_page.dart`）**：
  - `MyShelfState` 维护 `_progressByKey`，在冷启动磁盘预载、常规 `load()`、`_refreshRemaining()`、`debugSetData()` 以及 `_shelfSignature` / `_writeFavs` 渲染指纹中同步更新与比对。追更与收藏卡片均透传 `subtitle`、`pct`（底部进度条）与 `progress`，`compactSubtitle` 在追更卡存在观看进度时不再因有更新胶囊而隐藏副标题；`_openCardDetail` 仅在历史 tab 触发本地直达，追更与收藏点击保持进入详情页。
  - `FollowPageState` 维护 `_progressByKey` 并传入追更与收藏两个 `_FavGrid`；`_FavGrid` 卡片在存在观看进度时展示统一副标题，并在海报底部叠加与 `_ContinueCard` 同款圆角裁切 `_FollowProgressLine` 进度条。
- **首页 `CompactShelfCard` 氛围模糊背景升级（`lib/ui/widgets/compact_shelf_card.dart`）**：
  - 保留外层 `MiuixCard(color: colors.surfaceContainer, cornerRadius: Radii.sm)` 以兼容既有容器与圆角契约；在内部通过 `ClipRRect(borderRadius: Radii.rSm)` 叠加封面图低分辨率解码（`layoutWidth: 48`）+ `Transform.scale(1.24)` + `ImageFiltered(ImageFilter.blur(sigmaX: 16, sigmaY: 16))` 氛围背景层。
  - 叠加亮/暗色自适应四段渐变可读遮罩，使底部文字区域具备高对比度，同时保留顶部与中部的海报色调氛围；为海报容器增加柔和投影与卡片 1px 精致内描边；无封面时自动回退至轻主题色渐变，不渲染模糊层。

## Alternatives considered

- **直接在 `PosterCard` 内置 `Progress` 模型与进度条**：被否定；`PosterCard` 定位为领域无关底座组件，由外层 `CompactShelfCard` 与 `FollowPage` 按场景组合底部进度条，不破坏既有职责边界。
- **用全尺寸原图做实时模糊或使用 `BackdropFilter`**：被否定；卡片网格/横轨中同时存在多张卡片，低像素解码（`48dp`）配合 `ImageFiltered` 仅模糊卡片自有背景层，兼顾细腻光晕效果与滚动帧率，避免 `BackdropFilter` 跨层重绘开销。

## Consequences

- 首页「我的」与独立追更页的追更、收藏卡片现在与历史卡片信息结构一致：有观看记录时直观显示「第 N 集 · 剩 M 分钟 / 已看完」与底部进度条，无记录时平滑保持原兜底文案。
- 首页 `CompactShelfCard` 告别纯白块状底色，呈现封面驱动的柔和磨砂氛围效果，亮/暗色主题下文字均保持清晰可读。
- 新增 `test/shelf_progress_and_backdrop_test.dart` 覆盖进度匹配、首页/追更页卡片进度渲染以及亮/暗色封面模糊背景与无封面兜底。
