# Agent Note: 阶段 2——内核与缓存治理、全链路错误透出、首页未上映过滤与片头片尾重构

Status: implemented

Related: [../bug-fix/2026-12-24-stage1-player-danmaku-backup-hotfix.md](../bug-fix/2026-12-24-stage1-player-danmaku-backup-hotfix.md) — follows Stage 1 hotfixes with core Rust/Flutter caching, playback failure transparency, upcoming-release filtering, and skip-marker UI/mobile polish.
Related: [../bug-fix/2026-12-23-streamproxy-tls-cert-attribution.md](../bug-fix/2026-12-23-streamproxy-tls-cert-attribution.md) — extends structured `UpstreamFailure` telemetry with optional reason codes, sanitized body hints, and pure hostnames while preserving legacy copy and timeout-tier guarantees.
Related: [../bug-fix/2026-12-23-end-to-end-playback-cache-protocol-sync-and-focus-border-removal.md](../bug-fix/2026-12-23-end-to-end-playback-cache-protocol-sync-and-focus-border-removal.md) — hardens `playback_disk_cache` memory bounds, SQLite WAL concurrency, and sharded block storage while staying backward compatible with legacy flat blobs.

## Problem

1. **Rust 流代理与缓存内核高负载缺陷（P0-3、P0-4、P0-5、P1-5、P1-6、P1-9、P2-4）**：
   - `streamproxy.rs` 并发预取在回退串行拉取时重复写入已发送字节，且 `WindowTask` 缺少 `Drop::abort()` 导致 Seek 取消后在飞任务继续占用带宽；封面转发共用 5s/20s 默认客户端且无死域名熔断；热路径每次请求重复查环境变量并同步写盘日志。
   - `playback_disk_cache.rs` 将纯后台预取整片驻留堆内存，使用 SQLite `DELETE` + `FULL` + `EXCLUSIVE` + `max_page_count=4096`（16 MiB 硬顶），在 Tokio worker 线程同步执行 `Drop` 清理，且 `blocks/` 扁平存放数千个 `.blob` 文件。
   - `store.rs` 的 `dsh-media.db` 缺少 `wal_autocheckpoint`、`journal_size_limit` 与退出 `TRUNCATE` 截断导致 WAL 膨胀；`continue_watching` 相同时间戳可能重复；`commands_backup.rs` 逐条写库事务；`proxy.rs` 客户端表与封面映射无容量 LRU 上限；`persist.rs` / `backup.rs` / `state.rs` 存在非原子写，且删源/插件变更未清理对应首页缓存。
2. **全链路三类播放错误缺少具体原因与结构化反馈闭环（需求 A + P1-13）**：
   - `streamproxy.rs` 上报的非 2xx 失败仅带状态码与阶段，未提取上游地域限制/防盗链等文本原因及脱敏纯域名；
   - `plugins/mod.rs` 将除 `SyntaxError` 外的所有 QuickJS 异常一律谎报为 `10000 ms` 超时（忽略真实 `budget_ms` 及 OOM/顶层运行时异常），且 `map_js_error` 与 `ffi.rs::classify_error` 对裸 `401`/`404` 子串误判普通剧集号或视频 ID；
   - `nonmedia_guard.dart`、`sourin_api.dart` 与 `player_page.dart` 未集中展示具体原因明细（归属、源/线路、状态码/阶段、域名、清洗后原因）、代理直连绕过提示、复制域名按钮及升级版脱敏诊断摘要。
3. **首页顶部 Hero 与分类条展示「即将上映 / 未上映」条目（需求 B）**：
   - 豆瓣源仍拉取 `movie_soon` 分区，且旧磁盘缓存与单条未来年份/预告条目在首页 Hero 轮播和分类条中未被兜底过滤。
4. **Flutter 侧冷启动击穿缓存、主线程同步 I/O、高频查询缺缓存及交互状态缺陷（P1-6、P1-7、P1-8、P1-10、P1-16、P2-1、P2-3）**：
   - `HomePage.initState` 传 `force: true` 击穿已预热缓存；`home-cache-*.json` 堆积孤儿文件；`live-availability.json` 与 `UiPrefs` 作品偏好无淘汰上限；`source_health.dart` 每次单条记录全量写盘；`CoverDiskCache` 同步扫描删盘、`DiskCache` 在主线程编解码大 JSON；
   - 浏览页分类/分页、影院背景图、详情页热快照、追更巡检冷却、字幕搜索缺少合理缓存；`DetailPage._pickSource` 切线失败不回滚；`LivePage` 后台刷新将空结果源误删；`SearchPage` 缓存命中逐条重排 `setState` 且 `_forceRefreshNext` 存在源变更竞态；`shell.dart` 冷启动缓存预热串行执行。
5. **片头片尾设置样式、未设态对齐、拖动预览反馈与手机端布局待完善（需求 C）**：
   - `skip_timeline.dart` 未设态起止幽灵箭头存在多余右移与 29px 间距，锐角三角手柄视觉粗糙且拖拽无跟随时间气泡；`skip_marker_dialog.dart` 拖动/跳转预览缺少防黑屏 loading 浮层，且手机竖屏/横屏窄屏控件拥挤、桌面端底部自动跳过开关偶发被裁切。

## Decision

1. **Rust 流代理、磁盘缓存与存储治理（`streamproxy.rs`、`proxy.rs`、`playback_disk_cache.rs`、`store.rs`、`persist.rs`、`applog.rs`、`backup.rs`、`commands_backup.rs`、`commands_provider.rs`、`provider_migration.rs`、`state.rs`）**：
   - `WindowTask` 实现 `Drop` 中止在飞任务，`run_prefetch` 维护 `sent_cursor` 消除回退重复字节；新增独立封面短超时客户端（2s 建连 / 6s 总超时）与域名级熔断负缓存。
   - `playback_disk_cache.rs` 将纯后台预取流式落盘零整片堆滞留，`PendingCapture`/`RangeLease` 的 `Drop` 卸载到后台清理线程，SQLite 切为 WAL + NORMAL + 提升页数上限，块文件采用 2 位哈希分桶并兼容读取旧扁平 `.blob`。
   - `store.rs` 增加 WAL 自动检查点、大小限制、Drop 阶段 `TRUNCATE` 截断及窗口函数去重；`commands_backup.rs` 合并单事务批量导入；`proxy.rs` 改用 O(1) LRU 上限；`applog.rs` 改为有界 1024 异步日志线程并缓存 `streamproxy` 日志开关；`persist.rs` 引入原子写与源/插件变更清理首页缓存。
2. **全链路三类错误具体原因透出与 P1-13 真实错误归因（`streamproxy.rs`、`plugins/mod.rs`、`ffi.rs`、`sourin_api.dart`、`nonmedia_guard.dart`、`player_page.dart`）**：
   - `UpstreamFailure` 新增向后兼容可选字段 `reason_code` / `upstream_hint` / `upstream_host`（非 2xx 文本有界读取 ≤8 KiB、800ms 超时、剔除标签/凭据/IP 并识别中英文地域限制与防盗链特征）。
   - `plugins/mod.rs` 用共享 `Arc<AtomicBool>` 精确判定墙钟超时中断并使用真实 `budget_ms`，分别透出语法错误、内存超限（OOM）与真实 JS 运行时异常；提取 `contains_http_status_code`（词边界 + HTTP 状态码语境）供 `map_js_error` 与 `ffi.rs::classify_error` 共享，兼容 `HTTP 401`/`HTTP 404` 同时消除普通编号误判。
   - `nonmedia_guard.dart` 提供 `decideDetailFromFetch` / `precheckNonMediaDetailed` 透出预检具体拦截原因；`sourin_api.dart` 与 `player_page.dart` 扩展 `StreamProxyFailure` / `PlaybackFailure` 脱敏字段、`buildFeedbackSummary` 与失败覆盖层「具体原因」明细区、地域限制/403 代理直连绕过提示及「复制域名」按钮，无新字段时保持既有文案与 `timeout` 档零「代理」字样兼容。
3. **首页全面过滤「即将上映 / 未上映」（`csp/douban.rs`、`home_cinema_view.dart`、`home_page.dart`）**：
   - Rust 豆瓣源移除 `movie_soon` 分类并同步更新单测；Flutter 侧在 `HomeSnapshot.fromJson`、影院模式分区/Hero 候选池与经典模式条目列表中双层过滤未上映分区、未来年份与未上映标签条目，兼容已落盘旧缓存。
4. **Flutter 全链路缓存治理与核心页状态修复（`home_page.dart`、`home_cinema_view.dart`、`browse_page.dart`、`detail_page.dart`、`search_page.dart`、`live_page.dart`、`live_availability.dart`、`follow_page.dart`、`cover_disk_cache.dart`、`disk_cache.dart`、`source_health.dart`、`ui_prefs.dart`、`assrt_api.dart`、`shell.dart`）**：
   - `HomePage.initState` 改为 `force: false` 恢复冷启动 SWR 并按活跃源清理孤儿首页缓存；`source_health.dart` 与 `UiPrefs` 改用防抖、唯一临时名原子写与前缀 200 条 LRU；`live-availability` 设 14 天硬过期 + ≤1,000 条 LRU + 活跃源裁剪；`CoverDiskCache` 全异步化，`DiskCache` 对 >64 KiB JSON 切入 `Isolate.run`。
   - 补齐浏览页分类/分页缓存（含独立 `_categoriesGen` 后台 SWR 守卫）、影院背景图进程级 LRU + 磁盘持久化、详情页 32 部热缓存、追更 10 分钟巡检冷却持久化、字幕搜索 10m/32 条缓存；修复详情页切线失败回滚、直播后台刷新误清 `provider_empty` 源、搜索合帧节流与 `_forceRefreshNext` 竞态，以及 `shell.dart` 启动并行预热与退出统一刷盘。
5. **片头片尾设置样式美化、对齐修复、拖动 loading 与手机端全面适配（`skip_timeline.dart`、`skip_marker_dialog.dart`）**：
   - 修复未设态幽灵箭头紧贴 `00:00`/总长与 4px 视觉分隔缝（同步更新 `test/skip_pair_grouping_test.dart` 契约）；重绘紧凑圆润实心方向游标（零 `PaintingStyle.stroke`）、6px 轨道与拖拽跟随时间气泡；
   - 新增不卸载底层 `Video` 的半透明磨砂 seek loading 浮层与流订阅全回收；全面适配手机竖屏（预览与时间轴吸顶 + 两行全功能控件）与手机横屏（左右分栏），优化桌面端高度预算避免「自动跳过」被裁切。

## Alternatives considered

- **在 `streamproxy.rs` 直接把完整上游 URL 与原始响应正文回传前端**：存在泄露查询参数 token、回环端口或大段 HTML 的风险，且会触发 `zz_t66_user_error_text_gate_test`；改在 Rust 层做 8 KiB 有界读取、标签/凭据清洗与纯公开域名白名单校验更安全。
- **直接删去 `map_js_error` 的 `401`/`404` 兜底分支**：会导致仅抛 `HTTP 404` 的老插件退化为 `Other` 并破坏兼容性；通过词边界 + HTTP 状态码语境函数可兼顾兼容与零误判。
- **在 `skip_marker_dialog.dart` 拖动跳转时用加载占位替换 `Video` 控件**：会频繁销毁重建原生纹理导致黑屏闪烁；在 `Video` 上方叠加半透明 loading 浮层更平滑。
- **把 `playback_disk_cache.rs` 旧扁平块一次性迁移重命名**：在数千文件场景会阻塞冷启动；写入新块走二级哈希分桶、读取兼容回退旧扁平路径实现平滑无感升级。

## Consequences

- Rust 流代理内存峰值、Seek 取消泄漏、封面死域名阻塞、SQLite 锁冲突/WAL 膨胀与热路径日志 I/O 显著缓解；旧扁平块缓存与既有错误文案保持向后兼容。
- 播放器三类错误均可直显具体归属、清洗后原因与脱敏诊断摘要，上游地域限制/403 提供直连绕过提示与一键复制域名；QuickJS OOM/运行时异常不再谎报 10000ms 超时。
- 首页（含旧缓存）全面过滤未上映条目；首页冷启动、浏览、影院背景、详情、追更、搜索与字幕查询具备完整缓存与无主线程阻塞落盘；详情换源失败自动回滚、直播空源不再被误清。
- 片头片尾设置完成桌面与手机竖屏/横屏适配与拖动预览加载反馈，`test/skip_pair_grouping_test.dart` 同步更新为新的未设态紧贴对齐语义。
