# Agent Note: 动态缓冲时长与弱网按需并发（带上游限流熔断）

Status: implemented

Related: extends [2026-12-23-history-reopen-wrap-and-vod-hls-takeover-lookahead.md](../bug-fix/2026-12-23-history-reopen-wrap-and-vod-hls-takeover-lookahead.md).

## Problem

既有播放缓存策略把 mpv `cache-secs` 静态固定为 `600s`（10 分钟），同时在单文件直链场景默认关闭 `streamproxy` Range 预取、在点播 HLS 场景固定 4 路后台预拉，带来两方面体验问题：

1. **短片与试看换集过度预拉**：起播 20 秒内便按 10 分钟窗口持续往前拉片，20 分钟左右的剧集刚开播就拉掉一半以上流量；常规暂停期间也会继续顶着 10 分钟窗口拉取。
2. **弱网下职责错位**：弱网真正卡顿的根因是单 TCP 连接吞吐跌破码率，而非缓冲时长不够长；拉长 `cache-secs` 无法提升下载速度，反而应在检测到真实卡顿或低水位后按需提升并发拉取能力，并在上游限流时自动熔断回落，避免反噬首帧或触发封禁。

## Decision

将**缓冲时长控制**与**弱网吞吐提速**职责分离：

- **Dart 侧动态缓冲时长与弱网状态机（`lib/ui/player/adaptive_buffer_controller.dart`、`lib/core/clip_download.dart`、`lib/ui/player_page.dart`、`lib/ui/settings/playback_page.dart`）**：
  - 将 mpv 起播默认 `cache-secs` 调整为 `60s`，保持 `demuxer-max-bytes == demuxer-max-back-bytes == 256MB` 字节上界不变（保障 4K 回看）。
  - 起播、切集、Seek 后前 `15s` 维持 `cache-secs = 60s`；进入稳态后按片长 20% 钳位至 `120s..240s`（2–4 分钟），直播始终维持 `60s`。
  - 常规网络下暂停超过 `10s` 自动将 `cache-secs` 收紧回 `60s`（不丢已缓存数据），恢复播放即恢复稳态窗口；弱网模式暂停不收紧。
  - 起播/Seek 前 `10s` 宽限期内绝不开启弱网并发，保护 `<1s` 首字节；稳态期出现持续卡顿 `>=1.5s`、`120s` 内 2 次卡顿或非片尾连续 2 次前向余量 `<15s` 时调用 `SourinApi.setWeakNetworkBoost(true)`；连续 `180s` 零卡顿且前向余量 `>=30s` 后自动回落。
- **Rust 侧按需并发提速与上游限流熔断（`rust/sourin_core/src/streamproxy.rs`、`rust/sourin_core/src/playback_disk_cache.rs`、`rust/sourin_core/src/ffi.rs`）**：
  - 在 `StreamProxy` 新增 `weak_network_boost` 开关及 120s 限流冷却熔断状态，暴露 FFI 命令 `set_weak_network_boost` 与 `weak_network_boost_status`。
  - 开启弱网提速且不在 seek 让路与限流冷却期时：单文件 Range 代理在默认禁预取模式下按需放行最多 3 路有界并发预取（保留 scoped `hls_query_policy` 禁预取约束）；点播 HLS 链式预读并发槽由常规 4 路动态放宽至 6 路（保持 12 片 / 75 秒窗口上界不变）。
  - 上游返回 HTTP `429/502/503` 立即熔断进入 `120s` 冷却期，连续 2 次预拉超时同样触发熔断；冷却期内暂停后台 HLS 预拉与 Range 并发，仅保留前台主请求，并在预拉成功时清零连续超时计数。

## Alternatives considered

- **继续把 `cache-secs` 固定在 `600s` 或弱网拉长到 10 分钟**：被否定；弱网单连接吞吐不足时，拉长目标缓冲时长只会让起播和试看换集白拉大量流量，并不能解决播放中卡顿。
- **在弱网开启时新建第二套 HLS 下载引擎或取消 12 片 / 75 秒窗口**：被否定；复用现有 `playback_disk_cache` 的 `SegmentFlight` 与链式预读仅需动态调整并发槽（4 → 6），风险最小且完整保留在途共享、慢流接管与退场毫秒级取消。

## Consequences

- 常规观影起播轻量（前 `15s` 仅 `60s` 窗口），稳态平滑停在 2–4 分钟，常规暂停 10 秒后自动收紧不白耗流量，同时 4K 256MB 前后等宽字节上限不受影响。
- 弱网下无需手动切换配置即可按需提升 Range（3 路）与 HLS（4→6 路）并发，并在遭遇上游 `429/502/503` 或连续超时时自动熔断 120s 回落，避免触发限流死循环。
- 补齐 Rust 回归（弱网并发、seek 让路、限流熔断、429 暂停 HLS 预拉）与 Dart 单测（`adaptive_buffer_controller_test.dart`、`zz_t66_cache_window_test.dart`）。
