# Agent Note: 点播 HLS 中后段持续预缓冲（背压解耦、受控前向并发预读与 mpv 缓存下发时序）

Status: implemented

Related: extends [2026-12-22-history-reopen-fast-playback-cache.md](2026-12-22-history-reopen-fast-playback-cache.md).

## Problem

在点播 HLS（尤其是 4K 高码率点播流）进入未缓存的中后段分片后，播放器会出现缓冲条紧贴播放头、反复转圈且持续停留在 40–60 KB/s 的现象，仅在刚进入已缓存区段时能快速拉出缓冲条。实机块落盘时间线与源码排查确认由三重根因叠加导致：

1. **`tee_response` 2 槽背压冻结预打开分片**：FFmpeg `hls` 解封装器每次最多打开当前分片（`cur_seg`）和下一分片（`next_seg`），并在读完 `cur_seg` 前暂停读取 `next_seg` 的响应体。`playback_disk_cache::tee_response` 原先统一使用 `mpsc::channel(2)` 并在拉取下一块上游字节前 `await tx.send(...)`，导致上游慢速传输 `cur_seg` 期间，`next_seg` 的上游下载被 2 槽背压冻结数十秒，完全失去预加载效果。
2. **缺少 `vod_hls` 多分片并发前向预读**：当 CDN 单连接限速至 40–70 KB/s（远低于 4K 播放码率）时，仅靠播放器单有效连接串行拉片无法提前铺垫后续分片；而 `streamproxy.rs` 既有的 `plan_prefetch` 仅面向单文件 Range 且默认关闭。
3. **`player_page.dart` 中 `_applyMpvCacheSettings()` 与 `_player.open()` 存在时序竞态**：`initState` 中 `_setHwdec()` 未被 `await`，其末尾才异步下发 `demuxer-max-bytes`（默认 256MB）与 `cache-secs`（600s）；`_player.open()` 前未确保该批属性已下发，可能沿用构造期 32MB 默认值。

## Decision

- **解除 `vod_hls` 已知长度分片在 `tee_response` 中的下游背压冻结**：在 `rust/sourin_core/src/playback_disk_cache.rs` 中，对 `vod_hls` 且 `expected <= 32MB` 的 `CaptureMode::KnownLength` 分片，改用有界内存队列（上限单分片体积）与 `tokio::select!`（`tx.reserve()` + `upstream.poll_next`）解耦上游拉取与下游消费，保持首字节零延迟、完整校验后才释放最后 1 字节的防竞态契约，以及客户端断开时立刻取消释放；`range_file` 大文件与超过 32MB 的对象维持原有严格背压路径不变。
- **新增受控 `vod_hls` 窗口并发前向预读**：
  - `CacheSession` 仅在内存中记录当前叶子清单的有序分片列表 `ordered_segments`（不改动磁盘 `SavedLeaf` 格式），至少 4 个分片的点播清单才启用（极短清单与既有 1–3 片测试夹具不受影响）。
  - 在 `rust/sourin_core/src/streamproxy.rs` 的 `forward_request` 中，无论当前分片命中缓存还是回源，均异步触发 `schedule_hls_lookahead`：窗口严格限定为当前分片之后最多 6 个分片且累计时长不超过 40 秒、单会话并发上限 3 路、单分片上限 32MB，不一次性拉完整集。
  - 预读严格服从 seek 让路窗口（`in_yield_window()`）与 `hdr_table` 会话生命周期，seek 或切集/退出时立即中止并清理未完成块；复用 `scoped_forward_client` 代理策略；若播放器请求恰好命中正在预读中的分片，通过 `wait_inflight_prefetch` 短暂等待（上限 4 秒）落盘后直接走 `CACHE HIT`，避免重复拉取。
  - 独立于单文件 Range 预取开关，保持 `SOURIN_PREFETCH_ENABLE` 默认关闭契约不变。
- **消除 mpv 缓存属性下发与 `open()` 竞态**：在 `lib/ui/player_page.dart` 中合流 `_applyMpvCacheSettings()` 的并发调用并新增 `_ensureMpvCacheSettingsApplied()`，在非直播场景 `_player.open()` 之前等待其完成，同时保留 `_setHwdec()` 末尾原有调用以维持既有初始化与测试结构契约。

## Alternatives considered

- 不对 `range_file`（单文件 MP4/MKV）取消背压，避免数 GB 文件在内存中无界堆积。
- 不放宽前向预读窗口去跳过已缓存分片无限向后扫描，也不移除 40s / 6 片上界，防止一次性把整集全部拉完耗尽带宽与磁盘。
- 不开启默认单文件 Range `plan_prefetch`，保持单文件大对象既有的直连透传与测试契约。

## Consequences

- FFmpeg 预打开的 `next_seg` 在 `cur_seg` 慢传期间不再被 2 槽通道冻死，可后台全速落盘。
- 4K 点播进入未缓存中后段时，代理层以最多 3 路并发在 40 秒 / 6 分片窗口内持续提前落盘后续分片，播放器顺序请求时直接毫秒级 `CACHE HIT`，显著提升中后段持续缓冲速度与抗单连接限速能力。
- 非直播起播前确保 mpv 按用户配置（默认 256MB / 600s）初始化解复用缓冲，不再因异步竞态回落到 32MB。
