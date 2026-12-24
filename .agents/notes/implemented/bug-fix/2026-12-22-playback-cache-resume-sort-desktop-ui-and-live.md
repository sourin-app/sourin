# Agent Note: 无后缀 HLS 缓存升级、播放快启、续播撤罩护进度、单集换源、详情排序与桌面控件/直播页修复

Status: implemented

Related: extends [2026-12-22-plugin-probe-cache-resume-and-line-dedupe.md](2026-12-22-plugin-probe-cache-resume-and-line-dedupe.md) and [2026-12-19-source-line-persistence-slow-probe-and-mobile-logs.md](2026-12-19-source-line-persistence-slow-probe-and-mobile-logs.md).

## Problem

1. 部分点播源的 HLS 清单地址不带 `.m3u8` 后缀（例如路径含 `/m3u8/` 或动态签名接口），导致 `playback_disk_cache` 在建条时误判为 `range_file` 并在后续返回小体量文本清单时跳过落盘；同时切出播放器短时间内再次打开同一剧集仍反复触发上游解析，延长起播等待。
2. 4K 长分片 HLS 续播时，默认关键帧 seek 落点可能早于原历史位置超过 10 秒，且续播遮罩撤除与进度确认耦合，造成画面已经流畅播放但「正在恢复播放位置…」遮罩迟迟不撤；单集或无集号电影在跨源换源时，若新源存在预告片或多个无集号画质版本（如高码率直链条目），严格标题匹配会误报 `missing_episode`。
3. 详情页在记忆用户偏好线路后同时冻结了内部线路列表顺序，导致实测更高画质的线路无法置顶展示；手动点击「按画质排序」也只重排外层播放源而不同步重排内部线路。此外，从榜单/条目自动寻源起播时仅按单源先到先得或未核验单线真实可达性与画质，容易命中 403 坏源或慢低清源。
4. 桌面非 TV 端沿用触屏大尺寸按钮、开关、列表行与固定 260px 宽弹出菜单，并存在 `SwitchListTile` 非选中态/悬停灰底条及窄窗动作按钮 1px 高度差，缓存页弹出菜单缺少图标。
5. 直播页在用户移除或停用全部/部分直播插件后，后台全源失败时无条件保留旧的磁盘快照，重启后仍持续展示僵尸频道并报错；未选择频道且尚未取得流时，嵌入式播放器仍渲染「正在加载直播画面…」死转圈。

## Decision

- **无后缀 HLS 动态升级缓存与短时解析快启**：在 `hls_facts.rs`、`playback_disk_cache.rs` 与 `streamproxy.rs` 中识别路径片段 `/m3u8/` 及带 `#EXTM3U` 响应体的无后缀点播清单，支持把初始为 `range_file` 的条目原地动态升级为 `vod_hls` 并落盘清单、AES-128 密钥与分片，二次进入（含签名刷新、`Range: bytes=0-` 或无 `Range` 请求）可直接零回源命中 `x-playback-cache: hit`；在 `playback.rs` 新增 90 秒 / 64 条有界 `resolve_stream` 短时内存缓存，并在检测到代理死端口、上游 403/404/429 播放失败或显式 `force_refresh` 时自动失效重解析。
- **精确续播跳转、遮罩撤除与进度保护解耦、单集换源容错**：`PlayerPage._seekAfterReady` 在 `NativePlayer` 非 EOF 状态下优先通过公开 `command(['seek', sec, 'absolute+exact'])` 执行精确跳转（异常或已完成态回退 `_player.seek` 并记录脱敏 `AppLog`）；`PlaybackAttemptStatus.observePosition` 解耦撤罩与确认，出画且正常前向推进满 2 秒即撤除遮罩进入 `playing`，同时保持 `resumePositionUnconfirmed == true` 保护原历史进度不被早期落点覆写，直至推进越过原目标区间或用户主动拖动；`_applySwitch` 新增 `singleWorkFallback()`，仅对单集无集号作品且 `episodeIndex <= 1` 放宽匹配（过滤预告片/花絮取首个正片版本），多集剧集仍严格防串集。
- **详情线路排序解耦与自动寻源多源并发择优**：`WorkSourceDetailPage` 与 `DetailPage` 解耦「锁定当前选中线路不自动抢切」与「按实测清晰度展示排序」，点击「按画质排序」同步重排外层播放源与内部线路；`DoubanAutoPlayResolver` 为单线与多线候选统一执行真实可达性与画质探测（过滤 403/失败源），并引入多源并发择优窗口（`minQualityCandidates = 3`、`selectionGraceWindow = 1.5s`，极速 4K 或单源立即早停）。
- **桌面非 TV 端控件比例重构**：为 `MiuixBasicComponent` 增加可选 `minHeight` 与 `overlayColor`、为 `MiuixSwitch` 增加可选尺寸参数（保持触屏/TV 默认不变）；桌面非 TV 端收敛 `miuix_palette.dart` 字号体系、`_ActionButton`（最小高 32、圆角 8、内边距 12×6，详情页窄窗同步对齐 `vertical: 6` 消除 1px 高度差）、`ui.Switch`（38×22）、`ui.ListTile`/`SwitchListTile`（行高 38/44 并去除悬停灰底条）、`SettingsGesturePill`（高 30）与 `app_menu.dart`（按内容自适应宽 160..224、紧凑行高 30/34），并为 `cache_page.dart` 菜单项补全图标。
- **直播页僵尸快照清理与未选台静默空态**：`live_page.dart` 在后台刷新全源失败或空源返回时核对活跃 provider 集合，剔除已移除/停用的僵尸快照并同步清空/重写 `live-channels-cache.json`；`LiveEmbeddedPlayer` 新增 `hasSelection` 参数，无错误且未选台无流时展示静默空态提示而非持续加载动画。

## Alternatives considered

- 不放宽多集剧集的跨源换源匹配规则，避免单集容错引入串集或误跳预告片风险。
- 不将无后缀响应盲目一律按 HLS 解析，仅在检测到真实 `#EXTM3U` 媒体清单后执行 `range_file -> vod_hls` 升级，避免误伤普通 MP4/直链流。
- 不修改触屏与 TV 端默认控件尺寸和字号，所有紧凑比例仅作用于 `Device.isDesktop && !Device.isTv`，防止移动端和电视端回归。

## Consequences

- 无 `.m3u8` 后缀点播 HLS 现可完整落盘并在换签重进时零回源复用，90 秒内重进同一剧集可跳过重复解析；播放失败后缓存自动失效避免锁死过期地址。
- 4K 长分片续播更精准且画面正常推进 2 秒内撤除遮罩，同时保留用户原有历史进度；单集/无集号电影跨源换源不再因预告片或多画质命名误报缺集。
- 详情页内部线路可直观按清晰度由高到低展示且不抢切用户偏好，自动寻源显著减少命中不可用或低清源的概率。
- 桌面端按钮、开关、列表与弹出菜单回归标准桌面视觉比例，直播页在移除直播源后彻底清除僵尸缓存且未选台不再持续转圈。
