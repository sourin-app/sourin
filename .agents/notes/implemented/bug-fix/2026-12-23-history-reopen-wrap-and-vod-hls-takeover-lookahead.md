# Agent Note: 历史重进缓存包装回退与点播 HLS 在途共享、慢流接管及链式滑动预读

Status: implemented

Related: extends [2026-12-22-vod-hls-midstream-buffering-lookahead.md](2026-12-22-vod-hls-midstream-buffering-lookahead.md) and [2026-12-22-history-reopen-fast-playback-cache.md](2026-12-22-history-reopen-fast-playback-cache.md).

## Problem

实机复测仍观察到两项独立但叠加影响播放流畅度的缺陷：

1. **历史首项返回重进在部分缓存场景跳过本地代理直连上游**：当用户只观看了剧集前段（未完播，`playback_cache_reopen` 正常返回 miss）后返回再点击历史记录首项重进时，90s 解析缓存会以 0ms 立即返回上游流地址，早于右侧 `get_detail` 完成返回。此时 `_episodes` 为空、`_selectedFlag` 与 `_sourceCode` 均为 `null`，导致 `player_page.dart` 中 `_startPlayback` 计算 `lineId == null` 并直接跳过 `PlaybackDiskCache.wrap()`，播放器绕过本地代理与磁盘缓存直连上游，无法命中刚刚落盘的分片。
2. **点播 HLS 中后段劣化连接队头阻塞与预读断链**：
   - 既有 `wait_inflight_prefetch` 仅固定等待 4 秒后便放弃并重复回源，在跨网单 TCP 连接劣化至 40–60 KB/s 时无法复用在途已下载字节，反而放大回源竞争。
   - 前向预读每次仅随前台请求触发一次最多 3 片派发，缺少完成后自动续链到窗口上界、慢速劣化流 Range 断点接管以及退场/切集时立即取消后台预读的生命周期联动，导致单条劣化 TCP 流拖死 FFmpeg HLS 队头且中后段缓冲区无法稳定拉开。

## Decision

- **补齐历史首项重进的 `lineId` 回退与退场释放**：
  - 在 `lib/ui/player_page.dart` 的 `_startPlayback` 中提前求值 `initialIdentity = _initialIdentityForRequest(episodeId, generation)`，令 `lineId = episode?.flag ?? _selectedFlag ?? initialIdentity?.lineId ?? _sourceCode`，确保 0ms 解析命中且详情未返回时仍以精确持久化 `lineId` 包装本地代理与磁盘缓存，命中既有已落盘分片；保持多线路无 `preferredLineId` 查询保守返回 `null` 的既有契约。
  - 在 `lib/core/playback_disk_cache.dart` 新增 `PlaybackDiskCache.releaseHandle(String? handle)`，并在 `player_page.dart` 的 `_retireNativeOpen()` 退休旧本地代理句柄时触发，通过 `rust/sourin_core/src/ffi.rs` 新注册的 `playback_cache_release` 命令立即取消旧会话后台预读（测试桩或未加载原生库时静默跳过，不破坏既有单测契约）。
- **重构 `vod_hls` 在途共享、快连重试、慢流 Range 接管与有界链式滑动预读**：
  - 在 `rust/sourin_core/src/playback_disk_cache.rs` 中引入基于 `tokio::sync::watch` 的 `SegmentFlight`（在途分片共享与增量偏移推送，消除唤醒丢失）、`LookaheadState` 与 `CacheSession::cancel_prefetch()`（退出、`playback_cache_release` 或 `hdr_table` 淘汰时毫秒级中止全部纯后台任务，不删除旧句柄以免尾部读取 404）。
  - 在 `rust/sourin_core/src/streamproxy.rs` 移除旧 `wait_inflight_prefetch`，由 `serve_vod_hls_segment` 统一承接前台分片请求：若目标分片已在后台预读中，前台直接附着共享已落盘字节并通过 `ForegroundReaderGuard` 升级为前台优先级免疫 seek 让路窗，零重复回源；非标准或不可缓存上游响应原样交还 `UpstreamFallback` 透传，零重复请求。
  - 为 `vod_hls` 建连/读头引入安全快连重试（3.5s / 4s / 6s 预算，重试携带 `Connection: close`，在 `HeaderFailure` 中沿 `Error::source()` 链排除 `ConnectionRefused`、DNS 与 TLS 证书错误，仅对超时/中途断连重试，严格遵守全局代理策略）。
  - 对已知长度且支持 Range 的 `vod_hls` 劣化慢流（3.5s 空闲超时或 2.5s 滑窗低于 160 KiB/s 且剩余 `>= 256 KiB`）执行 Range 断点接管；剩余 `>= 1 MiB` 时自动拆分为 2 路并发 Range 接管并严格校验 HTTP 206、`Content-Range` 与强 `ETag`，经统一 `SegmentWriter` 按严格偏移写入并保留最后 1 字节至 `finish_resource` 后释放，确保逐字节一致。
  - 将有界链式滑动预读升级为最多前看 12 片 / 75 秒、单会话并发 4 路、单次 `spawn_blocking` 批量查 SQLite，仅成功完成的后台 worker 续链，60 秒无新分片活动自动止损，锚点推进或 seek 时立即取消滑出窗口的纯后台在途下载。

## Alternatives considered

- 不放宽 `playback_cache_reopen` 去对不完整剧集返回 cache-only 命中，避免用户播到未缓存区段时缺乏在线清单与续拉能力；通过在线包装复写清单 + 分片级 `CACHE HIT` 达成部分缓存秒播与无缝续拉。
- 不取消前向预读窗口上界（12 片 / 75 秒）去一次性拉完整集，避免占用多余带宽与磁盘，并维持 mpv 256MB / 600s 缓冲边界与单文件 `range_file` 既有背压及 502 契约不变。
- 不向共享 `reqwest::Client` 增加全局 `.timeout()`，保持长流与大文件持续下载不受固定总超时截断。

## Consequences

- 历史记录首项在仅缓存部分分片后返回重进时，0ms 解析命中不再绕过本地代理，直接通过持久化 `lineId` 包装命中已落盘分片秒播。
- 点播 HLS 中后段遇到单连接限速或卡死时，通过快连重试、2 路 Range 断点接管、在途字节共享与 12 片 / 75 秒有界链式滑动预读消除队头阻塞，且退场与切集时后台预读可毫秒级收敛释放。
- 新增 Rust 回归覆盖 20 片链式滑动预读、前台在途共享零重复请求、1.5 MiB 限速流 2 路 Range 接管逐字节校验、首连挂起 3.5s 快连重试与 `release` 立即取消；新增 Dart 回归覆盖历史首项部分缓存 0ms 重进在详情未返回前通过 `initialCachedIdentity.lineId` 包装本地代理缓存。
