# Agent Note: 修复播放页空剧集起播报错、JS 插件播放预算、HLS 429 清单抖动、直播误标与订阅缺配隔离

Status: implemented

Related: extends [2026-12-22-detail-best-line-aggregate-groups-and-switch-quality.md](2026-12-22-detail-best-line-aggregate-groups-and-switch-quality.md) and [2026-12-22-playback-cache-resume-sort-desktop-ui-and-live.md](2026-12-22-playback-cache-resume-sort-desktop-ui-and-live.md).

## Problem

1. **宿主播放页空剧集参数直接取流导致 1–6 ms 瞬间报错**：从首页/书架/无历史记录的合页入口或无剧集目录的 `applySession` 进入 `PlayerPage` 时，初始 `_episodes` 为空且 `episodeId`/`flag` 为空（或仅有 `sourceCode` 无 `episodeId`）。首帧 `_load()` 直接发起 `SourinApi.resolveStream`，将条目 ID 传给依赖显式剧集标识的多线路外部插件，触发 `not_found: 剧集参数不完整`、`not_found: 无效播放地址`、`parse: 解析器未返回可播地址` 等错误；随后详情页拉取完毕回填 `updateEpisodes` 仍残留首次空参失败状态。
2. **JS 插件播放链路 10 秒强杀预算低于单次 HTTP 15 秒超时**：`JsPluginProvider` 的 `detail`、`episodes`、`resolve`、`live_channels`、`live_stream` 共用 10 秒的 `SCRIPT_BUDGET_MS`，但插件内部单次 HTTP 默认超时为 15 秒且多线路换线/重定向探测常需多次往返，导致慢站正常取流在单次请求完成前就被脚本中断强杀。
3. **mpv 短时间双击同一 m3u8 触发上游 429 限流并陷入格式报错**：部分反代 HLS 上游对数毫秒内连续两次清单请求（一次不带 Range、一次带 `Range: bytes=0-`）返回 `429 Too Many Requests`，`StreamProxy` 直接透传 429 后导致播放器持续报 `Failed to recognize file format.`。
4. **点播插件误标 `capabilities.live: true` 导致直播页 1 ms 全败**：部分体育赛事点播插件声明了 `capabilities: { vod: true, live: true }` 却未实现 `liveChannels()`/`liveStream()`，被注册表接入直播页后 1 ms 即因函数不存在报错。
5. **TVBox 聚合订阅中未配置 `ext` 的内置模板 CSP 拖垮整份订阅刷新**：内置强依赖 `ext` 配置的 CSP 模板类（如 `AppYQK`、`AppLY`、`XpgApp` 等）在聚合订阅中缺 `ext` 或 `ext` 非法时，仍进入联网探测并失败，将整个父订阅标记为更新失败。

## Decision

- **起播前缺参自动补齐详情剧集与线路（`lib/ui/player_page.dart`）**：新增 `_bootstrapMissingEpisodeRequest` 与 `_adoptBootstrappedEpisode`，在 `_load()`、`_reload()`、`_resolveAndPlay()`（`sourceSnapshot == null` 时）发起 `resolveStream` 前，若 `request.episodeId` 为空，先调用 `SourinApi.getDetail`（复用 Rust 侧 `detail_cache` 的 singleflight 去重与 TTL 缓存，不与详情页重复打上游）；若详情未内联剧集则按选定线路补调 `SourinApi.getEpisodes`。线路优先级依次为：请求显式 `flag/sourceCode` → 作品/条目记住的线路偏好 → `EntryQualityCache.bestLineCode` → 详情首条线路首集。若 `getDetail` 失败或目录为空，则平滑回退到原 `resolveStream` 调用，保持对无目录来源与既有隔离测试的兼容。
- **播放链路 JS 插件预算独立放宽至 25 秒（`rust/sourin_core/src/plugins/mod.rs`）**：保留 `SCRIPT_BUDGET_MS = 10_000` 守卫常规浏览/元数据与死循环熔断，新增 `PLAYBACK_SCRIPT_BUDGET_MS = 25_000` 专用于 `detail`、`episodes`、`resolve`、`live_channels`、`live_stream`，避免慢站与多跳解析在 HTTP 15 秒超时前被误杀；后台 `probe` 维持 6 秒预算不变。
- **JS 插件直播能力按方法存在性校准（`rust/sourin_core/src/plugins/mod.rs`）**：在 `hydrate_capabilities` 一并检查 `typeof plugin.liveChannels === 'function'` 与 `typeof plugin.liveStream === 'function'`。当插件同时声明 `vod: true` 与 `live: true` 但缺少这两个直播接口时，将 `capabilities.live` 校准为 `false` 并记 warn 日志，避免其进入直播页 1 ms 报错；纯直播声明（`vod: false, live: true`）保持既有兼容。
- **流代理短时已改写 m3u8 清单 429/503 兜底复用（`rust/sourin_core/src/streamproxy.rs`）**：在 `StreamProxy` 增加有界（上限 64 条、单条上限 2 MiB、TTL 15 秒）的 `recent_playlists` 内存表，记录每次 `ForwardKind::Media` 成功改写后的清单；仅当上游随后在 15 秒内对同一 `(hdr_token, upstream_url)` 返回 `429` 或 `503` 时复用刚成功改写的清单返回 200，正常 200 与其他状态码路径保持原样。
- **TVBox 聚合订阅前置校验内置 `needs_ext` CSP 配置（`rust/sourin_core/src/tvbox.rs`）**：在 `collect_registered_sites` 中，对于未被外部 JS 插件接管且 `site.needs_ext()` 为真的内置 CSP，若订阅条目未提供 `ext` 或 `site.validate_config(&ext)` 失败（远程 HTTP XBPQ 规则 URL 除外），提前归入 `stage = "config"`（`needsConfiguration`），不进入探测失败桶，避免单条未配置模板拖累整份订阅刷新状态。

## Alternatives considered

- 不在 `PlayerPage.updateEpisodes` 中事后重启流，也不在 `MediaPage._onDetailLoaded` 调用 `applySession`，避免违反正常播放期不无故重启流的既有约束。
- 不直接全局放大 `SCRIPT_BUDGET_MS` 到 25 秒，确保常规首页/搜索及死循环中断门禁（`< 20s`）继续保持紧边界。
- 不对所有 200 清单直接短路命中内存缓存，而是仅在遇到上游 `429`/`503` 限流抖动时回退复用，避免影响直播动态滑动窗口清单刷新。

## Consequences

- 从仅传作品 ID 的入口进入点播或换会话时，所有依赖有效剧集标识的外部插件均可直接拿到首集与优选线路起播，消除 1–6 ms 空参报错及残留失败界面。
- 慢站详情与多跳解析不再被 10 秒预算误杀；点播体育插件不再污染直播页；反代 m3u8 双击 429 抖动可无缝兜底；TVBox 订阅中缺 `ext` 的模板站明确落入「待配置」而不污染整份订阅更新结果。
