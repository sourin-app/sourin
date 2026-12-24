# Agent Note: 移除 `StreamPreparer` 对 `/play/<id>/index.m3u8` 的静态误杀摘除规则

Status: implemented

Related: [appget 类源候选摘除判据改造（N1）](../feature/2026-11-01-appget-page-keep-marked.md)

## Problem

`lib/core/stream_prepare.dart` 的 `_whyUnusable` 保留了早期规则④（`guessedSuffix`）：命中 `/(play|video|vodplay)/[a-z0-9]{3,20}/(index|playlist|main)\.(m3u8?|mp4|flv|mpd)$` 即返回 `PrepareVerdict.drop` 并直接摘除候选。

实测中多个上游的真实可播 HLS 清单路径恰好为 `/play/<短id>/index.m3u8`（HTTP 200、`application/vnd.apple.mpegurl`、合法 `#EXTM3U` 与可用分片）。静态正则在起播前将其直接摘除，导致候选清空并向用户报「没有可播放的地址」。

## Decision

- 从 `StreamPreparer._whyUnusable` 移除 `guessedSuffix` 静态摘除规则，仅保留绝对不可用的形态拦截（空地址、无法解析、非 `http(s)`、缺少主机名）。
- 带媒体后缀的 `http(s)` 地址（含 `/play/<id>/index.m3u8`、`/video/<id>/playlist.mp4` 等）一律 `PrepareVerdict.passthrough` 直通，由下游真实网络加载与播放器报错处理实际可用性。
- 纯页面形态（无媒体扩展名的 `/play/<id>` 等）继续维持 N1 的 `PrepareVerdict.keepMarked` 行为不变。

## Alternatives considered

- **在 `StreamPreparer.prepare` 中联网探测响应头再决定摘除**：破坏 `prepare` 纯函数与全直链 `identical` 零副作用契约，且给每条直链引入额外起播延迟。否决。
- **仅白名单放行特定后缀或长度**：仍会误杀同形态的真实媒体 CDN 路径，无法根治按路径猜测有效性的根本缺陷。否决。

## Consequences

- `lib/core/stream_prepare.dart` 不再误杀 `/play/<id>/index.m3u8` 类真实 HLS 地址。
- `test/zz_r65_stream_validation_test.dart` 与 `test/t20261101_n1_three_state_prepare_test.dart` 同步更新为放行断言，并保留对空地址、非 `http(s)`、无主机名与纯页面 `keepMarked` 的既有门禁。
- 极端情况下若某上游真的返回了 404/HTML 的假 `.m3u8`，将不再在候选预处理阶段静默摘除，而是交由起播阶段真实请求报错或切换其他线路。
