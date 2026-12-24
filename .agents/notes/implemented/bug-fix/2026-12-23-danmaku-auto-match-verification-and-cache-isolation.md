# Agent Note: 修复弹幕自动匹配错配错集、易失 episodeId 跨作品缓存串台与未绑定态误报

Status: implemented

Related: [../bug-fix/2026-12-23-auto-switch-line-sync-and-progress-line-match.md](../bug-fix/2026-12-23-auto-switch-line-sync-and-progress-line-match.md) — extends `PlayerPage` playback/danmaku session isolation so automatic danmaku lookup, disk cache reuse, and binding status reporting stay strictly scoped to the current work and episode.

## Problem

1. **自动匹配文件名丢失集号且未校验候选相关性与集号**：
   - `PlayerPage` 自动匹配 `dan-api` 时仅传入纯作品名或未规范化集号的标题，导致服务端默认落回第 1 集或返回风马牛不相及的候选作品。
   - `ExternalDanmakuClient.loadFor` 此前盲信 `/api/v2/match` 第一条或 `/api/v2/search/episodes` 首选结果，既不校验作品名相关性与季号，也不校验候选集号是否匹配目标集，从而静默加载并展示不相干作品或错集的弹幕。
2. **易失 `episodeId` 跨作品共享磁盘缓存导致串台**：
   - 部分公开聚合 `dan-api` 实例的 `episodeId` 并非全局稳定唯一，不同作品可返回相同 `episodeId`（例如 `10002`）。
   - `_loadDanApiWithCache` 此前既读写全局共享键 `v1:danapi:ep:<scope>:<episodeId>...`，在在线查询失败或未命中时还会回退读取该共享键或未校验作品/集一致性的旧自动缓存，导致 A 作品（或旧版错配）的弹幕缓存串台到 B 作品。
3. **自动匹配与未匹配状态被面板误报为「已绑定」**：
   - 自动匹配成功路径此前将临时 `episodeId` 作为 `bindingIdentity` 写入 `_danmakuControlIdentity`，但实际并未持久化绑定记录；同时 `DanmakuInfoData` 未正确回填 `match` 与 `title`，且 `DanmakuNoMatch` 分支未清理旧控制输入/绑定态。
   - 结果用户在弹幕面板看到「未匹配/未持久化却显示已绑定或供弹中」，无法区分临时自动匹配与用户显式绑定。

## Decision

1. **规范 `SxxExx` 匹配名与双重候选校验（`lib/core/danmaku.dart`）**：
   - 新增纯函数 `danmakuExtractSeasonNumber`、`danmakuExtractEpisodeNumber`、`danmakuStripEpisodeSuffix`、`danmakuBuildMatchFileName`、`danmakuNormalizeMatchTitle`、`danmakuIsTitleRelevant`、`danmakuIsEpisodeMatch`、`danmakuPickVerifiedMatch`。
   - 为 `ExternalDanmakuClient.loadFor` 增加可选参数 `bool verifyMatch = false`（保持旧单测夹具向后兼容），在生产自动匹配调用点开启 `verifyMatch: true`：对 `/match` 与 `/search/episodes` 的候选同时执行作品名相关性（含季号冲突拦截）与集号一致性校验，无合规候选则抛出 `DanmakuNoMatch`。
2. **按作品与集隔离 `dan-api` 磁盘缓存（`lib/core/danmaku_cache.dart`、`lib/ui/player_page.dart`）**：
   - 在 `DanmakuDiskCache` 新增作品/集作用域键 `danApiPinnedKey`（`v1:danapi:pin:<scope>:<provider>:<contentId>:<episodeKey>:<episodeId>...`），供手选/已绑定拉取使用。
   - `_loadDanApiWithCache` 移除跨作品共享键 `danApiEpisodeKey` 的读写与兜底，仅读写当前作品/集的 `danApiAutoKey`，并用 `_matchesAutoCacheEntry` 校验缓存 `meta['match']` 与当前作品/集一致；收到 `DanmakuNoMatch` 时直接向上抛出，不回退旧缓存。
3. **区分显式绑定与临时自动匹配（`lib/ui/player_page.dart`）**：
   - 自动匹配构造 `作品名 SxxExx` 作为匹配名，成功时向 `_aggregateDanmaku` 传递 `bindingIdentity: null` 并在 `_setDanmakuInfo` 如实写入 `match: DanmakuPairKind.autoSearch` 与 `title`；`_danmakuBindings` 在未持久化绑定但 `dan-api` 自动供弹时保持 `bound: false` 并以 `note: '自动匹配（未绑定）'` 区分。
   - `DanmakuNoMatch` 分支显式清空 `_danmakuControlInputs`、`_danmakuControlIdentity` 与 `_danmakuFeedSamples`，确保未匹配时不显示错误弹幕、也不残留绑定状态。

## Alternatives considered

- **直接禁用 `dan-api` 磁盘缓存或仅靠清理旧缓存文件缓解**：会牺牲正常同作品同集的离线回退与首开速度，且无法阻止后续再次发生易失 `episodeId` 串台或服务端错配。按 `(provider, contentId, episodeKey)` 隔离缓存并在入口校验相关性与集号，兼顾缓存收益与数据正确性。
- **在 `loadFor` 中无条件强开 `verifyMatch`**：会破坏历史测试夹具中刻意使用占位标题验证协议流程的用例；以 `verifyMatch = false` 默认参数保留向后兼容、由生产调用点显式开启 `verifyMatch: true` 更稳妥。

## Consequences

- 自动匹配会携带准确季/集号（如 `S01E11`）请求服务端，且服务端返回错配作品、错季或错集时会被客户端拦截并归入未匹配态，不再静默展示不相干弹幕。
- 不同作品即使在聚合 `dan-api` 返回相同 `episodeId` 也不会互相串台缓存；同作品同集的合规缓存与手选绑定缓存仍可正常命中。
- 弹幕信息面板与绑定状态严格区分「已绑定」「自动匹配（未绑定）」与「未绑定」，未匹配时弹幕列表与绑定态均保持干净。
