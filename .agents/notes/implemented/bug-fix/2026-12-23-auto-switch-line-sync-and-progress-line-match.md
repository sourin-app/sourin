# Agent Note: 修复上游自动换线后线路/进度不同步与详情页进度恢复被首线同名集截胡

Status: implemented

Related: [../bug-fix/2026-12-19-cache-reopen-fallback-episode-sync-and-source-dedupe.md](../bug-fix/2026-12-19-cache-reopen-fallback-episode-sync-and-source-dedupe.md) — extends `PlayerPage` stream-open handling and `DetailPage._maybeSelectLineCoveringProgress` so auto-switched playback lines persist accurately to watch history and resume on the real line instead of silently falling back to a lower-quality default line.

## Problem

1. **上游自动换线后，播放器未同步当前线路与落盘进度**：
   - 当原请求线路暂时不可用、上游插件自动换线返回带「（自动换线）」后缀标签的高画质备线时，`PlayerPage` 此前仅弹出提示文案并写日志，未同步更新 `_selectedFlag`、`_sourceCode`、`_epIndex`、线路偏好以及磁盘缓存元数据。
   - 结果 `_saveProgress()` 落盘 `progress` 表时仍写入原失效线路的 `episode_id`，连播下一集也继续沿用原线路反复触发失败换线；待原线路后续恢复（但实际画质较低）后，用户从追更重新打开就会直接回退到低画质原线路。
2. **详情页按观看进度恢复线路时被默认首线的同名集截胡**：
   - 打开详情页且未命中本地线路偏好时，`_activeSource` 先落到首条线路；待异步 `progress` 返回后调用 `_maybeSelectLineCoveringProgress`，此前只要默认首线里存在同名集（如「第10集」）就直接返回，跳过了用 `progress.episodeId` 在其他源或其他线路精确匹配上次真正观看线路的逻辑。

## Decision

1. **上游自动换线后同步播放器当前集、线路与偏好**：
   - 在 `lib/ui/player_page.dart` 新增 `@visibleForTesting extractAutoSwitchedLineFlag(String? label)`，提取 `（自动换线）` / `(自动换线)` 前的实际线路名。
   - 收到带自动换线标签的候选流且能在当前 `_episodes` 中通过 `pickEpisodeForLineSwitch` 匹配到同集时，在写入磁盘缓存和落盘进度前同步更新 `_epIndex`、`_selectedFlag`、`_sourceCode`、`_markAttemptTarget`、`UiPrefs` 线路偏好并调用 `_reportEpisodeChanged()`，使落盘 `progress`、磁盘缓存、详情页高亮与后续连播都保持在真实播放线路上。
2. **详情页进度恢复优先精确匹配 `progress.episodeId`**：
   - 在 `lib/ui/detail_page.dart` 的 `_maybeSelectLineCoveringProgress` 中，先通过 `_findExactEpisodePlaySource` 与多线路 `_episodes` 查找 `e.id == progress.episodeId` 的精确命中并切到对应源/线路；仅在所有源与线路都找不到精确 `episodeId` 时，才退回按集名匹配的兜底判断。

## Alternatives considered

- **在插件侧隐藏原线路或修改 `progress` 表结构**：会破坏跨插件的通用协议，且无法解决详情页在多线路同名集下被默认首线截胡的问题。直接在宿主播放器和详情页修复状态同步与精确匹配，对所有插件生效且保持数据结构完全向后兼容。

## Consequences

- 上游触发自动换线后，进度记录、线路记忆和连播都会保持在真实生效的高画质备线上，不再因原低画质线路恢复而静默降级。
- 从追更或历史重新打开多线路剧集时，即使没有本地线路偏好，只要 `progress.episodeId` 精确属于某条线路，详情页会直接恢复到该线路而非停留在首条默认线路。
