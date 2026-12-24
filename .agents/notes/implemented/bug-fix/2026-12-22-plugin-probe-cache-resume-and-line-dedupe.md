# Agent Note: JS 插件多线路去重、画质失效探测、AES-128 HLS 磁盘缓存与续播遮罩修复

Status: implemented

Related: extends [2026-12-19-source-line-persistence-slow-probe-and-mobile-logs.md](2026-12-19-source-line-persistence-slow-probe-and-mobile-logs.md) and [2026-11-24-playback-cache-hls-kind.md](2026-11-24-playback-cache-hls-kind.md).

## Problem

1. 独立 JS 插件未实现自定义 `episodes(id, code)` 时，宿主桥接层直接回退返回 `detail().episodes` 全集且未按 `source_code` 过滤，导致详情页同时渲染内容完全重叠的「播放源」与「播放线路」两行选择器，并重复触发网络请求。
2. `JsPluginProvider` 与 `JsCspAdapter` 未实现 `probe_candidate_outcome`，且 `media_resolution` 跳过所有标准 `AES-128` 加密单层 HLS、`source_check` 仅凭非空分类表判可用、`PluginSpeedTestRunner` 未先走详情获取剧集标识并拒测直链 MP4 与加密分片，导致切换至独立插件后画质检测、速度检测与失效判定大面积缺失。
3. 播放磁盘缓存将普通 `AES-128` 点播 HLS 与商业 DRM 一并拒绝，且拒绝无强 ETag 的完整 `206` 分片响应；同时在线播放 `vod_hls` 不读取已落盘分片，仅当整集 100% 落盘且签名不变时才能经 `reopen` 生效。此外，桌面端 Rust 日志未优先对齐核心当前活跃 `data_dir`，Dart `AppLog` 跨天落盘时未按日期刷新目标文件句柄。
4. 续播确认状态机要求位置严格不低于目标秒数再推进满 1 秒，且 `_seekAfterReady` 在原生 `duration` 事件未重发时会等待满 12 秒，导致 HLS 关键帧前向落点或已出首帧正常推进时仍长时间覆盖「正在恢复播放位置…」半透明遮罩。

## Decision

- **插件剧集过滤与前端去重**：`MediaProvider` 新增 `episodes_from_detail()`，`JsPluginProvider` 在 `hydrate_capabilities` 记录是否自定义 `episodes`，未自定义时 `detail()` 符合单层同 `flag` 条件即标 `episode_catalogue_in_detail: true`，`episodes()` 与 `playback::get_episodes_with_health_opts` 复用详情缓存按 `source_code` 过滤（保留单源无 `flag` 旧插件兼容）；`DetailPage` 在两行选项集合冗余时隐藏重复的「播放线路」行。
- **插件画质、测速与失效检测闭环**：为 `JsPluginProvider` 与 `JsCspAdapter` 实现 `probe_candidate_outcome`（自动跳过网盘类型、需登录、榜单及直播专属源；优先调用可选 `plugin.probe`，否则复用 `plugin.resolve`）；`media_resolution` 对无 `#EXT-X-SESSION-KEY` 且 `KEYFORMAT` 为空或 `identity` 的标准 `AES-128` 单层 HLS 在内存中解密首片前缀提取真实分辨率，商业 DRM 仍保持未知；`source_check` 对非空分类的点播源补做首页/首分类列表实测；`PluginSpeedTestRunner` 优先通过 `getDetail` 获取剧集标识解析流，补全相对路径并支持直链 MP4 与加密分片直接计速。同步在 `docs/PLUGINS.md` 增补多线路、稳定集标识与无副作用探测契约。
- **标准 AES-128 点播 HLS 磁盘缓存与在线命中**：`playback_disk_cache` 区分普通 `AES-128`（仅允许 `identity` `KEYFORMAT`、无 `#EXT-X-SESSION-KEY`）与商业 DRM（`SAMPLE-AES` / 非 `identity` 继续禁止），以 `SavedLine::Key` 原样缓存密文分片与 16 字节 key（不落盘明文，兼容无 `Content-Length` 的 `chunked` key 响应）；允许白名单完整分片的无 ETag `206` 响应及伪装媒体后缀分片入盘；在线 `vod_hls` 播放对白名单分片与 key 通过精确键及同 `content_key` 路径定位命中本地磁盘缓存，`reopen` 对同 `content_key` 下指向相同底层资源序列的等价刷新签名绑定自动去重；`ts_resolution` 在首包存在前导偏移或 CBC 首块 IV 差异时按 188 字节步长自动重同步，非限定策略的 HLS 分片支持剥头公网单跳 302，准确识别 4K HEVC/AVC 分辨率。
- **续播遮罩与日志一致性**：`PlaybackAttemptStatus` 为续播到达判定引入有界关键帧前向容差 `min(10s, target / 2)`（仍拒绝距目标过远的从头播放）；`_seekAfterReady` 同步采样 `_player.state.duration` 并在首帧与有效时长就绪后提前结束等待；桌面端 `applog.rs` 优先使用 `ffi_data_dir()`，Dart `AppLog` 按写入日期自动轮转文件。

## Alternatives considered

- 不要求批量修改外部插件脚本实现 `episodes()` 或新增必填钩子，改为在宿主层向后兼容兜底并在规范文档中约束新插件。
- 不将解密后的明文分片写入磁盘缓存，避免扩大明文介质留存面；`media_resolution` 的 AES-128 解密仅在有界内存前缀中完成。
- 保留多集慢源后台单集预探测失败不直接误标整条线路「无效」的防误判契约，确保既有回归边界不回退。

## Consequences

- 多线路独立插件在详情页只展示单一清晰的线路行，切线命中详情缓存不再重复请求详情接口。
- 独立免登录点播插件在聚合选源页、换源弹窗、详情页与源管理页均恢复真实画质、延迟、测速与失效判定；高风控网盘与需登录源不受后台探测影响。
- 标准 `AES-128` 点播 HLS 即使只观看部分片段，二次打开或回拖（含签名 query 刷新）也能直接命中已缓存分片，整集缓存完成后支持离线 `reopen` 播放。
- 续播时视频出帧并推进后遮罩及时撤除；Rust 与 Dart 日志统一落在当前实例数据目录且跨天自动切分。真实公网站点仍受上游限流与网络波动影响，需在本地实测复核。
