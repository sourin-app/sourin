# Agent Note: 全链路播放缓存、协议解析、历史同步修复与全局控件去蓝框

Status: implemented

Related: extends [2026-12-23-history-reopen-wrap-and-vod-hls-takeover-lookahead.md](2026-12-23-history-reopen-wrap-and-vod-hls-takeover-lookahead.md).

## Problem

在端到端全链路审计与实机使用中发现四类叠加问题：

1. **播放磁盘缓存与代理并发/边界缺陷**：
   - `playback_disk_cache.rs` 在持锁状态下执行部分文件校验与清理，`reopen` 损坏检测与清理耦合在同一锁临界区，且 SQLite 孤儿资源回收、清单观测与 HTTP 416 / 强 ETag 校验存在边界漏洞。
2. **协议解析、示例源边界与历史/追更同步缺陷**：
   - 通用剧集协议客户端在遇到上游瞬态空响应或超时时直接跳过当前线路降级至备线，缺少短退避重试与换线原因记录，易导致高画质线路被误降级。
   - `store.rs` 与 `sync/mod.rs` 在历史清空（`clear_history`）、墓碑（tombstone）与摘要签名计算中存在 SQLite `ON CONFLICT` 语法歧义及同步遗漏；共享播放代理路径未携带最新策略版本 `policy_revision()`。
   - 示例源与部分内置协议解析缺少严格隔离或缓存失效联动。
3. **播放器起播阻塞、句柄泄漏、切集残留与自动换线静默**：
   - 起播路径同步等待 `mpvCacheBytes()` 统计，延长首帧耗时；预检未直接放行非声明播放页的本机 `/s/` 代理流；起播超时、首帧前报错或包装后取消时未完整回收本地缓存句柄并停止底层播放器。
   - 切集、换会话与单集循环未清理中插跳过集合、旧时长及外挂字幕状态；自动切换备线时缺少对用户的可见轻提示。
   - `SourinApi` 缺少强制刷新流解析与主动清缓存入口，修改代理密码未清理直播流缓存，清空历史未联动失效本地续播元数据缓存；`NativeMediaTransport` 对同一已确认策略的播放器实例重复执行属性往返。
4. **全局选中/聚焦态蓝色描边外框过重**：
   - `third_party/flutter_miuix` 与 `lib/` 下多类按钮、分段条、输入框、选集格、卡片与弹窗项在选中或聚焦时绘制 `primary` / `accent` 蓝色 `border`，视觉干扰明显。

## Decision

- **Rust 播放磁盘缓存与流代理（Batch 1）**：
  - 在 `rust/sourin_core/src/playback_disk_cache.rs` 将 `reopen` 拆分为两阶段并把磁盘校验/清理移至锁外执行，补齐 SQLite 孤儿资源回收与 `observe_playlist` 边界处理。
  - 在 `rust/sourin_core/src/streamproxy.rs` 补强 HTTP 416 与强 ETag 校验及代理边界处理，保持 `reopen` 损坏检测、同摘要损坏修复与有界链式滑动预读（12 片 / 75s / 4 并发）契约不变。
- **Rust 协议解析、示例源与历史/追更同步（Batch 2）**：
  - 在 `rust/sourin_core/src/csp/app_drama_protocol.rs` 与 `rust/sourin_core/src/playback.rs` 为上游瞬态空响应/错误增加有界重试、高画质优先排序与换线诊断上下文；同步完善 `app_ys_v2.rs`、`registry.rs`、`tvbox_aggregate.rs`、`plugin_editor.rs`、`plugins/mod.rs`、`follow.rs`、`commands*.rs` 及 `playback/share.rs` 的 `policy_revision()` 传递与示例源只读隔离。
  - 在 `rust/sourin_core/src/store.rs` 修正 `clear_history` 的 `FROM progress WHERE true ON CONFLICT` 写法并完善 `FollowCheckUpdate` / `SyncTombstone`；在 `rust/sourin_core/src/sync/mod.rs` 将 tombstones 与 `progress_cleared_at` 纳入 `ProgressSyncRecord` 与 `data_signature`。
- **Dart 播放器、预检、传输与 API 联动（Batch 3）**：
  - 在 `lib/ui/player_page.dart` 将 `mpvCacheBytes()` 改为非阻塞打点；在起播超时、首帧前失败（保留 `if (_sawFirstFrame) {` 结构）与取消/异常路径补齐 `_retireNativeOpen()`、缓存句柄释放与底层 `stop()`；新增 `_effectivePlayUrl` 对齐预检替换后的流类型判定；切集/换会话/单集循环重置 `_midrollSkippedStarts`、时长与字幕状态，并统一使用 `_contentId` / `_isLocalSession`；自动换线起播时展示轻提示并记录日志。
  - 在 `lib/ui/player/nonmedia_guard.dart` 对非声明播放页的本机 `/s/` 代理路径直接返回 `keep`；在 `lib/core/native_media_transport.dart` 以 `Expando<bool>` 对已确认策略的同一播放器实例幂等跳过重复属性往返；在 `lib/core/sourin_api.dart` 增加 `forceRefresh` 与 `invalidateResolveStreamCache()`，并在 `setProxyPassword`、`clearHistory` 中联动清理直播缓存与续播元数据缓存。
- **全局移除选中/聚焦蓝色描边外框（Batch 4）**：
  - 统一清理 `third_party/flutter_miuix`（6 个组件）与 `lib/`（22 个界面与控件文件）中选中/聚焦态绘制的蓝色/主色 `border`，改为柔和半透明填充、字重/图标颜色或内置勾选图标区分；保留静态容器的中性弱边与完整键盘/遥控器焦点导航链路。

## Alternatives considered

- 不擅自收窄 `ClipDownloader.kMpvCacheSecs = 600` 缓冲窗口（受 `test/zz_t66_cache_window_test.dart` 契约保护），保持 10 分钟窗口并向用户说明其在大缓存与短剧集下的进度条表现。
- 不修改用户数据目录下的第三方外部脚本，只在主仓协议层、播放层与轻提示层加固，避免覆盖用户私有扩展并保证主仓链路可诊断、可回切。
- 不通过移除 `Focus` 节点来去掉蓝框，而是仅替换焦点/选中视觉表现，确保桌面键盘与 TV 遥控器方向导航、确认激活及无障碍语义不退化。

## Consequences

- 播放磁盘缓存与代理在高并发重进、异常清理与 Range/ETag 场景下更稳健；历史清空与墓碑同步在多端一致性上无遗漏。
- 起播路径减少冗余同步 I/O 与属性往返，切集与自动换线状态清晰可感知。
- 全仓控件在浅色/深色及桌面/TV 模式下均不再出现突兀的选中/聚焦蓝色外框；新增并更新 Rust 与 Flutter 回归测试覆盖上述全部链路。
