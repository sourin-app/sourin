# Agent Note: 历史卡片打开上游换址或换画质作品时免误阻断续播

Status: implemented

Independent: 针对非 `tvbox-line:` 直链源在「发现 → 历史」重开时上游轮换 URL 或画质标签导致误阻断的新增修复，不取代既有 `tvbox-line:` 换址与多集缺集拦截决策。

## Problem

在「发现 → 历史」页点击观看记录打开部分第三方源作品（尤其是单集电影或直接以播放 URL 作为 `episode_id` 的源）时，容易弹出「这条观看记录对应的剧集已不存在，请从作品卡片重新选择。」并彻底阻断进入播放/详情页。

根因在于 `lib/ui/player_page.dart` 中的 `refreshedHistoryEpisode` 仅支持 `tvbox-line:<n>:` 前缀且要求新旧 URL 的 `path`/`query`/`fragment` 完全一致并带有明确集号：
1. 上游 CDN 轮换单集电影的播放直链并变更画质标签（如 `HD中字` 变为 `4K`）时，既无 `tvbox-line:` 前缀也无集号，被直接判定为剧集不存在；而历史页并无独立“作品卡片”入口，导致用户陷入死胡同。
2. 非 `tvbox-line:` 直链 URL 源的连续剧在上游整体轮换 CDN 路径时，同样无法通过旧逻辑找回原线路同集号剧集。

## Decision

在 `lib/ui/player_page.dart` 的 `refreshedHistoryEpisode` 中保留既有 `tvbox-line:` 严格同资源换域名校验不变，并为非 `tvbox-line:` 源补充两类无歧义续播匹配：

1. **单集无集号作品换址/换画质续播**：当该作品仅存在单条历史记录、历史标题无集号（`_resumeEpisodeNumber == null`），且在记住线路（若该线路仍存在）或全目录中恰好仅剩 1 条有效无集号且 ID 唯一的剧集时，允许自动续播到该唯一剧集并沿用未完结且未临近片尾 10 秒的有效播放进度。
2. **直链 URL 连续剧同线路同集号换址续播**：当历史 `episode_id` 为 HTTP(S) 直链且带有明确集号时，按记住线路（或全目录唯一匹配该集号的线路）调用 `refreshedCacheEpisode(..., requireUniqueNumber: true)` 唯一匹配目标集，并经 `refreshedCachePosition` 恢复有效进度。
3. **严格守住缺集/歧义拒绝边界**：多条历史记录、带明确集号却无法唯一匹配（如 `Episode 14` 面对 `Actual Episode B`）、无记住线路时的多候选线路、以及非 HTTP 固定符号 ID 均继续返回 `null`，保持 `test/zz_feedback_cached_entry_reopen_test.dart` 与 `test/player_cache_episode_refresh_test.dart` 既有契约不变。

## Alternatives considered

1. **在 `shell.dart` 找不到历史剧集时无条件回退到第一集播放**：会违背既有明确分集历史不得静默播错集的保护契约（导致 `selected-missing` 场景回归）。
2. **放宽 `tvbox-line:` 路径与前缀校验**：会破坏 `player_cache_episode_refresh_test.dart` 中防跨线/防降画质的既有回归断言。

## Consequences

- 单集电影上游换链或画质标签变更后，点击历史卡片可直接打开并从上次进度续播，不再被死胡同提示阻断。
- 直链 URL 连续剧上游轮换 CDN 地址后，只要原线路同集号唯一即可直接续播；真正的缺集、多集歧义与 `tvbox-line:` 异常换线仍受原有严格拦截保护。
