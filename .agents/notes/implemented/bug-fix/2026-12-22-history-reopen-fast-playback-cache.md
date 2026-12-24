# Agent Note: 历史重进偏好线路消歧、已验证清单跳过冗余预检与同会话清单复用

Status: implemented

Related: extends [2026-12-22-playback-cache-resume-sort-desktop-ui-and-live.md](2026-12-22-playback-cache-resume-sort-desktop-ui-and-live.md) and [2026-12-22-plugin-probe-cache-resume-and-line-dedupe.md](2026-12-22-plugin-probe-cache-resume-and-line-dedupe.md).

## Problem

用户从历史记录或作品入口点播剧集、观看一段时间后返回并重新进入同一剧集时，实际起播仍耗时十余秒且存在多段可消除的冗余阻塞：

1. **多线路偏好未参与本地续播索引消歧**：同一作品在本地 `playback-resume-metadata.json` 中存在多条线路记录时，`PlaybackResumeMetadata.lookup` 即使调用方已从 `UiPrefs.sourcePref` 取得明确偏好线路，仍直接返回 `null`，迫使 `shell.dart` 阻塞等待完整 `getDetail` 网络请求。
2. **动态脚本后缀清单重复触发 3 秒 `precheckNonMedia` 超时阻塞**：部分点播源的 HLS 清单 URL 以非 `.m3u8` 后缀（如动态脚本路径）提供，虽然 Rust `hls_facts` 已完成清单解析并回填大于 0 的 `playlistTotalMs`（已实证为有效点播 HLS 而非 HTML/JSON），`PlayerPage` 仍同步执行 `precheckNonMedia` 并在不支持额外直连探测的上游上撞满 3000ms 超时。
3. **短时解析缓存窗口过短且同会话重复回源拉取清单**：`playback.rs` 的 `RESOLVE_CACHE_TTL` 仅 90 秒，观看超过 90 秒后返回重进即完全穿透触发 4–8 秒上游重解析与探测；同时 mpv 打开同一 `/s/{token}` 会话时会连续发出两次相同清单 GET（普通请求与 `Range: bytes=0-`），在 `playback_disk_cache` 中均直接穿透上游造成双倍清单延迟。

## Decision

- **透传显式偏好线路做消歧（保留既有歧义护栏）**：为 `PlaybackResumeMetadata.lookup` 与 `PlaybackDiskCache.lookupResumeIdentity` 增加可选参数 `preferredLineId`，`shell.dart` 将非空 `UiPrefs.sourcePref(provider, id)` 透传给查找接口。仅当调用方提供明确偏好线路时才按该线路消歧（涵盖作品级多线路与同剧集多线路场景）；未传偏好线路时维持原有保守歧义返回 `null` 契约不变。
- **已验证点播清单跳过冗余非媒体预检，并短时记忆已证实可播地址**：为 `precheckNonMedia` 新增可选参数 `playlistVerified`（默认 `false`），`PlayerPage` 当 `st.playlistTotalMs != null && st.playlistTotalMs! > 0` 时传入 `playlistVerified: true`，零网络直接返回 `keep`；同时在 `nonmedia_guard.dart` 增加 5 分钟 TTL、128 条 LRU 上限的已验证媒体地址内存缓存（键包含 URL 与规范化请求头），仅对实测 2xx 有效媒体 MIME / `#EXTM3U` 正文或未经信封替换且已实际出首帧的直通候选记录缓存，绝不缓存超时、网络错误、非 2xx、HTML 页或 JSON 信封，消除 `playlistTotalMs` 为空的动态脚本后缀清单（如 `.php`）二次重进时再次耗时约 1.9 秒的重复探测。
- **放宽点播解析缓存窗口并复用同会话已验证清单**：将 `rust/sourin_core/src/playback.rs` 的 `RESOLVE_CACHE_TTL` 从 90 秒放宽至 300 秒（保留既有的播放失败 / 403 / 404 / 代理失效自动淘汰与 `force_refresh` 机制）；在 `rust/sourin_core/src/playback_disk_cache.rs` 的 `CacheSession` 内增加 30 秒有效期的同会话改写清单内存缓存 `session_playlists`，对同一已建立的 `vod_hls` 会话内的重复清单请求（如 mpv 紧随其后的 `Range: bytes=0-` 二次拉取）直接命中返回 `x-playback-cache: hit`，同时保持跨会话新打开时首次清单仍回源刷新上游签名与不放宽离线 `/b/` 整集完整度契约。

## Alternatives considered

- 不放宽 `/b/` 离线 `cache_only` 重开的整集 100% 分片完整度要求，防止不完整剧集在无上游兜底时播放到一半中断，并严格保持 `streamproxy_disk_cache_tests.rs` 的既有契约。
- 不在 `PlaybackResumeMetadata.lookup` 无偏好线路时按时间戳或集序猜测线路，避免多线路同名作品串线。
- 不跨会话直接缓存未刷新签名的上游清单，确保过期签名在每次新打开会话的首个清单请求时可由上游刷新，仅在同 `/s/{token}` 活跃会话内去重 mpv 双发请求。

## Consequences

- 携带记忆偏好线路返回重进时可直接命中本地续播索引跳过 `getDetail` 阻塞；未指定偏好线路的多线路歧义护栏与单测完全保持不变。
- Rust `hls_facts` 已证实的点播 HLS 动态脚本地址不再浪费 3 秒 `precheckNonMedia` 超时。
- 5 分钟内返回重进同一剧集可直接复用解析结果，且同一播放会话内不再因 mpv 连续双发清单请求产生两次上游清单往返，叠加既有磁盘分片缓存显著缩短重进起播耗时。
