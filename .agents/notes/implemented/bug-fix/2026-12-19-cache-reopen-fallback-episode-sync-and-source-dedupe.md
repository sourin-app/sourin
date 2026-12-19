# Agent Note: 修复缓存重开自动网络回退、跨 4K 渠道集数高亮同步、同源多条目去重与首包响应头超时

Status: implemented

Related: extends [2026-11-22-cached-entry-resume-identity.md](2026-11-22-cached-entry-resume-identity.md) and [../feature/2026-11-21-persistent-playback-cache-fifo.md](../feature/2026-11-21-persistent-playback-cache-fifo.md).

## Problem

在 4K 慢速片源起播、跨渠道切换选集以及聚合选源场景中，存在 4 处紧密关联的体验与稳定性缺陷：
1. `rust/sourin_core/src/streamproxy.rs` 的默认上游响应头等待超时 `UPSTREAM_HEADER_SECS` 为 `3s`，慢速 4K 源刚点开即触发 `502 timeout`。
2. `lib/ui/detail_page.dart` 的 `_sourceForPlayerEpisode` 与 `_activeEpisodeId` 仅按精确 `episode.id` 匹配，跨 4K 渠道切换后不同渠道同集 `id` 格式不一致，导致目标集（如 204 集）无法准确高亮与跟随。
3. `lib/ui/widgets/work_source_detail_page.dart` 以 `provider|mediaId` 为键直接平铺搜索结果，当同一 `provider` 下搜索命中多条不同 `item.id` 时，会出现多个完全同名的「橘汁 · 蓝光秒播」重复条目。
4. `lib/ui/player_page.dart` 在 `cache_only` 候选首次起播失败或提前 EOF 时，仅进入失败态等待用户手动点击重试，未自动触发一次 `bypass: true` 的网络解析回退。

## Decision

1. **放宽首包响应头超时**（`rust/sourin_core/src/streamproxy.rs`）：将 `UPSTREAM_HEADER_SECS` 从 `3` 提升至 `6`，仅作用于 `send_headers` 响应头等待阶段，不影响长流 body 透传。
2. **集号/集名兜底同步**（`lib/ui/detail_page.dart`）：新增 `_findEpisodeByIdAcrossCatalogue` 与 `_fallbackMatchEpisodeIn`，在 `_sourceForPlayerEpisode` 与 `_activeEpisodeId` 精确 `id` 未命中时，复用 `episodeNearPosition` 按集号与集名兜底匹配当前渠道及声明渠道中的对应剧集。
3. **同源多条目收敛与版本区分**（`lib/ui/widgets/work_source_detail_page.dart`）：在 `_seedInitialHits` 与搜索流 `handleEvent` 中统一经 `_upsertCandidate` 入表；同一 `provider` / `availabilityKey` 下命中同版本重复条目时按 `isPreferred`、标题相似度与集数备注完整度择优去重；确属不同版本需要保留时，在 `_displayNameFor` 中追加标题/备注/年份区分后缀。
4. **缓存起播失败/提前 EOF 自动网络回退**（`lib/ui/player_page.dart`）：在 `_reopenCurrentEpisode` / `_load` 附近引入按 `_playSessionGen` 限频一次的 `_shouldAutoFallbackFromCache` 与 `_scheduleAutoFallbackFromCache`，在 `_failAttempt` 检测到 `cache_only` 候选失败或提前 EOF 时静默置位 `_forceBypassCacheNextLoad` 并通过微任务触发 `_retryCurrentAttempt`，使 `_load` / `_reload` 自动以 `bypass: true` 走网络解析回退。

## Alternatives considered

- 在 `work_source_detail_page.dart` 中直接按 `provider` 强行只保留 1 条：会误丢同一源下不同年份或不同版本（如剧场版/国语/粤语）的合法条目，因此采用“同版本收敛去重 + 异版本后缀区分”策略。
- 在 `player_page.dart` 中不限次数自动重试：网络抖动或上游不可用时会陷入死循环，因此按 `_playSessionGen` 严格限制每会话仅静默回退一次。

## Consequences

- 慢速 4K 源首包响应头容忍度提升至 6s，减少 502 timeout 误杀。
- 跨 4K 渠道切换后详情页能够按集号/集名准确同步并高亮当前播放集。
- 聚合选源列表不再出现多个完全同名的重复源卡片，保留的不同版本具备明确区分标识。
- `cache_only` 候选首次起播失败或提前 EOF 时无需用户手动点重试，自动静默回退至网络解析。
