# Agent Note: 阶段 1 热修复——起播终态拦截、弹幕性能/日志/匹配/缓存治理与备份锁死修复

Status: implemented

Related: [../bug-fix/2026-12-23-danmaku-auto-match-verification-and-cache-isolation.md](../bug-fix/2026-12-23-danmaku-auto-match-verification-and-cache-isolation.md) — extends `PlayerPage` playback and danmaku session safety, matching accuracy, disk/memory caching, and panel resilience across playback, danmaku, and backup flows.

## Problem

1. **起播失败终态重入风暴与非媒体预检漏洞（P0-1）**：
   - `nonmedia_guard.dart` 的 `decideFromFetch` 此前未拦截显式错误 JSON 信封、非媒体纯文本与多数 `status >= 400` 非媒体响应；同时 `PlayerPage` 在点播预检失败或首帧前收到 `stream.error` 后，未统一降级下一候选，且写终态时未清零 `_loadStartedAt` 或拦截晚到的二次 `stream.error`（如 `Failed to recognize file format.`），导致错误归因被覆写与出现虚假长耗时。
2. **Release 模式弹幕画布逐帧 O(V²) 统计常开（P0-2）**：
   - `DanmakuOverlay` 的 `_DanmakuPainter.paint` 在生产路径下每帧无条件计算全量活跃弹幕统计与两两重叠检测，造成高频帧开销。
3. **弹幕可观测性缺失、面板文案与来源时间串台（P1-1、P1-2）**：
   - 弹幕自动匹配拒绝、空命中、网络/鉴权/解析异常及外部视频站查询路径缺少脱敏 `AppLog` 记录；首次联网拉取未回填 `savedAt`；`danmaku_info_panel.dart` 空时间提示暴露内部措辞且绑定行单行过早截断；`_danmakuInfoUpdatedAt` 在非外部站来源下仍回退外部站同步时间。
4. **弹幕自动匹配四类边界失误与切集竞态（P1-3、P1-4）**：
   - 罗马数字/`Part`/上下篇季号、OVA/SP/番外/剧场版/预告特殊篇、中文小整数集号及倒序/偏移/前置预告列表容易误匹配或误推集号；`_gotoEpisode` 中 `unawaited(_biliAutoRefresh())` 与 `await _reload()` 并行触发，快切集时易发生旧集回包覆写新集弹幕。
5. **高频弹幕/封面/外部站元数据与探活缺少缓存，写盘与流订阅存在泄漏风险（P1-10、P2-2）**：
   - `dan-api` 封面拉取、外部视频站查询与本地弹幕服务探活缺少内存 TTL/LRU 缓存与并发收敛；`DanmakuDiskCache` 存在同步目录遍历、0 字节坏文件残留、并发写覆盖新数据与 `Isolate.run` 捕获 `this` 风险；`PlayerPage` 13 个 `_player.stream.*` 订阅未集中回收。
6. **备份导入取消口令弹窗永久锁死 `_busy`（P0-6）**：
   - `backup_panel.dart` 的 `_doImport()` 在弹出加密口令框前将 `_busy` 置为 `'import'`，用户点击取消时直接 `return` 且未复位 `_busy`，同时多处跨 `await` 缺少 `mounted` 校验，导致面板操作按钮永久置灰或销毁后触发 `setState`。

## Decision

1. **播放器起播终态拦截、点播降级与流订阅统一回收（`lib/ui/player/nonmedia_guard.dart`、`lib/ui/player_page.dart`）**：
   - 在 `nonmedia_guard.dart` 中统一小写化 `contentType`，拦截 `status >= 400` 非严格媒体响应、显式错误 JSON 信封与非媒体纯文本，同时保留 `#EXTM3U`、超大文本与 `403 + video/mp4` 等合法边界。
   - 在 `player_page.dart` 中对点播预检失败与首帧前 `stream.error` 优先降级至下一候选；写入终态时清零 `_loadStartedAt` 并拦截晚到二次错误；以 `_playerStreamSubs` 集中管理并回收全部 13 个播放器流订阅。
2. **关闭生产态弹幕逐帧重叠探针（`lib/ui/widgets/danmaku_overlay.dart`）**：
   - 新增开关使 `_DanmakuPainter.paint` 在默认生产路径跳过逐帧 `O(N)`/`O(V²)` 统计与帧采样，保留 `debugDanmakuResetProbeStats({bool enable = true})` 供测试与性能探测显式开启。
3. **弹幕日志脱敏、面板可读性与来源时间隔离（`lib/ui/widgets/danmaku_info_panel.dart`、`lib/core/danmaku.dart`、`lib/core/bili/bili_api.dart`、`lib/ui/player_page.dart`）**：
   - 为 `ExternalDanmakuClient`、`BiliApi` 与 `PlayerPage` 弹幕主链路补齐脱敏单行 `AppLog.write('DMK', ...)` 摘要（不记录明文 token、Cookie 或完整带参 URI）。
   - 首次联网拉取写入 `savedAt`；`_danmakuInfoUpdatedAt` 仅在外部视频站来源下回退 `biliLastSyncAt()`；信息面板空时间文案改为「暂未记录」并放宽绑定行至 `maxLines: 2`。
4. **增强自动匹配四类边界与切集单路径防竞态（`lib/core/danmaku.dart`、`lib/ui/player_page.dart`、`test/t73_bili_wiring_test.dart`）**：
   - 扩展季号提取（罗马数字、`Part`、第 N 部、上下篇、单边季号拦截）、新增特殊篇识别与正片隔离、支持中文小整数集号解析、新增 `danmakuCanInferEpisodeIndex` 拦截倒序/偏移/前置预告误推集号。
   - 移除 `_gotoEpisode` 中与 `_reload()` 并行的 `unawaited(_biliAutoRefresh())`，切集统一经 `_reload() -> _loadDanmakuNamed()` 单令牌推进，同步更新 `test/t73_bili_wiring_test.dart` 契约断言（保留 `updateEpisodes` 集列表回填刷新）。
5. **补齐弹幕封面、外部站接口与本地探活缓存，加固磁盘缓存并发安全（`lib/core/danmaku.dart`、`lib/core/bili/bili_api.dart`、`lib/core/danmaku_cache.dart`、`lib/ui/player_page.dart`）**：
   - `ExternalDanmakuClient` 增加按端点隔离的 512 容量 LRU 封面缓存与并发上限 4 的批量去重拉取；`BiliApi` 增加 8 分钟 TTL / 128 容量 LRU 缓存（默认客户端共享、自定义测试客户端隔离、失败不入缓存）；`PlayerPage` 为本地弹幕探活增加按 `danmakuConnectionRevision` + 配置签名隔离的 5 分钟进程级缓存。
   - `DanmakuDiskCache` 将目录初始化改为异步 singleflight 并清理 0 字节坏文件，新增按 `key` 串行写盘队列与 `savedAt` 防旧覆新守卫，并将 `Isolate.run` 编解码抽离为静态方法避免捕获实例状态。
6. **修复备份面板取消口令锁死与 `mounted` 守卫（`lib/ui/widgets/backup_panel.dart`）**：
   - 为 `_doImport()`、`_doExport()`、`_doPick()` 增加防重入与 `try/finally` 复位 `_busy`，确保口令取消、异常或完成均恢复按钮可用，并补齐所有跨 `await` `mounted` 检查。

## Alternatives considered

- **继续在 `_gotoEpisode` 中并发触发 `_biliAutoRefresh()` 并靠后置比对忽略旧结果**：仍会产生双倍重复请求且无法消除写入状态时的时序窗口；改为统一由 `_reload()` 单令牌推进更简洁且根治竞态。
- **通过扩大全局防抖窗口掩盖起播二次报错**：会拖慢真实起播失败反馈并遗留 `_loadStartedAt` 虚假耗时；直接按尝试终态与原生打开代次拦截才能彻底止血。
- **直接取消 `DanmakuOverlay` 探针结构体**：会破坏既有性能压测与重叠率回归单测；保留显式开关（生产默认关闭、测试按需开启）兼顾性能与可测性。

## Consequences

- 点播非媒体响应与首帧前异常优先降级，起播终态不再被晚到次生错误覆写，线上弹幕链路具备脱敏可追踪日志，Release 帧渲染不再承担 O(V²) 弹幕探针开销。
- 自动匹配对季号、特殊篇、中文集号和非常规集列表更稳健；快切集不再出现新旧弹幕竞态覆写；重复搜索、封面、外部站接口与探活请求显著减少，磁盘缓存不再阻塞 UI 线程或发生旧写覆盖新写。
- 备份面板在任意弹窗取消或页面提前销毁后都不会永久锁死或抛 `setState after dispose`。
- `test/t73_bili_wiring_test.dart` 的切集自动刷新契约随之更新为断言单路径 `_reload()`，不再要求并行 `_biliAutoRefresh()`。
