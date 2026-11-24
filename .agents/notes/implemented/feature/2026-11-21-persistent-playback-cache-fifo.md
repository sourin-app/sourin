# Agent Note: 播放媒体块以独立有界 FIFO 索引持久化

Status: implemented

日期：2026-11-21。适用：客户端反馈第 17 项，自 74a3b6e 基线后的本域改动。
实现状态不代表正式包、真实解码、进程重启或整项目标验收通过。

## Problem

播放器会话缓冲、主动下载与跨重启复用的媒体字节不是同一份数据。
只增加缓冲时间或容量既不形成持久媒体索引，也没有完成块、异常退出、内容身份和活动文件的生命周期保证。
缓存如果直接以删掉签名参数的 URL 合并，会把不同版本、剧集、线路或授权头下的数据串在一起；直接复用通用 Range 转发解析器还可能把未知总长当完整资源。

### 既有笔记审计

检索覆盖 proposed、implemented、rejected，按本决定边界分类：

- [17 项反馈计划](../../proposed/feature/2026-11-21-client-feedback-17-items.md)：本实现承接第 17 项，保留总计划的待验证要求，不改其余 16 项或总验收记录。
- [header FIFO 所有权](../bug-fix/2026-11-12-stream-header-fifo-ownership.md)：沿用其 token/header 同步生命周期。磁盘块 FIFO 是另一套按入库顺序的所有权，不取代注册表的最旧半数淘汰。
- [不透明 HLS 转发](../bug-fix/2026-11-16-opaque-hls-forwarding.md)、[子路径 query 转发](../bug-fix/2026-11-10-stream-child-query-forwarding.md)：沿用原请求头、实际重定向基址、query 字节与 HLS 重写；新层只旁路保存验证完成的数据。
- [未复现的缓存转圈假设](../../rejected/bug-fix/2026-10-18-buffering-spinner-despite-cached-range.md)：不同问题，保留否定结论；本实现不隐藏 spinner，也不以进度、缓冲条或注册成功代替媒体命中。
- [GLPB 引擎缓存提案](../../proposed/architecture/2026-11-19-glpb-exact-engine-aot-cache.md)：不同机制；不缓存或重建引擎/AOT，不重跑历史性能任务。

## Decision

### 落点与真实调用链

[streamproxy](../../../../rust/sourin_core/src/streamproxy.rs) 挂接独立的
[playback_disk_cache](../../../../rust/sourin_core/src/playback_disk_cache.rs)。
媒体仍使用已有 reqwest、axum、连接策略、token/header、Range 透传与 HLS 重写。
原始未登记路径、封面、已声明直播/DRM、本批未覆盖的响应均保留原网络行为。
新缓存的内容身份、配置、索引、命中和清理不借用下载目录或历史数据库。

真实起播调用位于播放器非媒体预检后、构造 Media 前，经
[Dart 适配器](../../../../lib/core/playback_disk_cache.dart) 调用原生缓存命令；后继增加解析前的可选身份重开。
播放器保留自己的 45/60 秒阶段 deadline、取消和当前 attempt 检查；注册成功只表示拿到代理地址，回包明确不声称 cache hit。
Dart 仅对可选的 register 等待设置命名 2 秒本地预算；超时回原 URL，不让缓存注册耗尽媒体连接阶段。
迟到成功或异常不改变已经返回的播放 URL，Future.timeout 消费原 Future 的迟到完成；stats/configure/clear 不使用这个短预算。
这不是原生取消：payload 不含 play_consumer/generation，已经派发的原生注册仍可能完成；后续 Media 能否起播由宿主 attempt/epoch 守卫决定。
实际 FFI 分派位于 [ffi](../../../../rust/sourin_core/src/ffi.rs)，通过已有 Arc AppState 下发固定的核心数据目录，不增加 ABI。

配置、统计、单项/全部清理由
[共用管理组件](../../../../lib/ui/settings/data_manage_page.dart) 在数据管理和
[播放设置](../../../../lib/ui/settings/playback_page.dart) 两个入口实际使用。
确认操作走 AppDialogShell 和 Miuix 控件。管理页使用原生回读作为权威值，不自行递归删除目录，不修改 mpv 的会话缓冲属性。

### 身份与允许范围

逻辑内容键是带长度分隔的 source/content/episode/line/variant 身份 SHA-256；实际来源策略范围也参与隔离。
临时完整 URL、完整请求头和最终 origin/path 用摘要建立额外资源边界。
即使逻辑内容相同，签名或头变化也不直接合并缓存。
本批对不同完整 URL 采用冷的独立资源版本：收到新的真实响应并通过校验后才保存其块，不把旧签名下的字节移植过去。
这优先保证不会因更新签名而串片，代价是签名频繁轮换时复用率降低；跨签名的已验证字节去重不属于本批已完成能力。

Range 文件只保存真实 206、强 ETag、受支持媒体 MIME、精确 Content-Length，以及满足十进制正总长、start ≤ end < total 的 Content-Range。
缓存使用专用严格解析，原转发解析器的未知总长兼容行为保持不变；total 为星号的响应照常透传，但不入库。
强 ETag 原值不写索引，只存摘要。带条件的请求、无强版本信息或本批未支持的响应回源，不拼接未知版本的数据。

HLS 首批仅接纳明文 ENDLIST 叶子媒体清单及其普通媒体/初始化资源。
普通一层 muxed master 只记录经现有重写后、实际被请求的叶清单摘要关联。独立音轨/字幕组、加密/DRM、直播、byte-range HLS、不认识的必要标签均保守不进入该恢复路径。
清单持久化为安全静态标签和子资源摘要，不保存源 URL、签名 query、原请求头或原始清单。
正常联网仍先获取清单；连接失败时才以同一完整 URL/头作用域的已存模板恢复。
离线子路由只读取当前 header-owner 会话明确宣告的 opaque ID，并再次限制到同内容的已完成媒体资源；它不接受可转成任意源地址的输入。

### 无上游身份重开

新增可选 playback_cache_reopen：参数仅为 source/content/episode/line 精确四元组及可选 variant。register 在独立有界 SQLite 索引记录四元组摘要、原 variant 摘要、已包含策略范围的 content key 和完整 URL/header 的 root alias 摘要，不保存原地址、头或旧端口。旧索引没有可信关联时自然 miss，不清库也不反解旧 content key。

只有唯一合格的已验证表示才返回 cache_hit:true / stage:cache_only；候选歧义、关闭、缺块及旧核心均回原网络路径。HLS 要求已保存的 ENDLIST 叶清单及所有分片/初始化资源均完整且逐块 SHA 校验；Range 要求强版本资源从 0 连续覆盖真实 total。校验期间临时 pin，HTTP body 仍持逐请求 pin，不用长寿命全片 pin 阻止 FIFO。 nested ambiguity 后继修复保留内部 Missing/Unique/Ambiguous 三种事实：同一绑定第二个完整 leaf 通过内部 Err 中止外层选取，而非折成 None 后继续命中另一绑定；对外仍是 miss 且无 URL，不增加 wire 字段或改缓存格式。

新 /b/<64hex-token>/<64hex-alias> 能力只存在于独立上限 64 个会话的表中，不能借此进入 /p 上游转发；资源版本快照固定，未知资源、清理后的 epoch、后续缺块返回本地错误，不回源。muxed master 的 root→leaf 关联只来自实际在线访问；成功重新读取 root 会撤销旧关联，不能在新结构不支持时沿用旧叶清单。

Dart 严格核对 stage、hit、两种媒体 kind、127.0.0.1、有效显式端口和完整 /b 路径，500ms 本地预算到期返回 null，迟到结果不替换已返回分支。播放器在解析前按当前选集/线路尝试，命中候选用私有对象标记沿既有续播、attempt/session/candidate 及原生 open 守卫打开，不带上游头，不再预检或重新 register；未命中保留原解析链。已失败缓存候选的重试保留联网取址入口。

### 原子索引、容量与 pin

固定子目录为核心数据目录下的 playback-cache-v1；索引是独立 SQLite，媒体块以严格摘要文件名保存在其 blocks 子目录。
每块最多 1 MiB：临时文件写完并同步、原子 rename 后，SQLite FULL 事务才提交完成块记录和可见别名。
没有索引的临时/孤立文件不算命中。启动只检查索引、严格路径和文件长度，不全盘哈希媒体；实际读取每块时才核验 SHA。

索引采用保留的 SQLite EXCLUSIVE 连接，避免两个进程以独立内存 pin 表同时改同一个缓存。
另一实例锁冲突时缓存回退网络；这不是读取用户其他进程或其凭据。

默认总上限 5 GiB，管理页可调整或关闭。媒体数据预算扣除固定 20 MiB 的索引/回滚日志预留；SQLite 的页数上限为 2048 个 4096 字节页。
持久层不新增自主预读或整集下载，只旁路保存播放器已请求的数据；既有会话预读时间和 mpv 缓冲设置不变。
容量预留计入并发写入。FIFO 使用完成块首次入库的单调序号，读命中不刷新顺序。
HTTP body 和块字节的所有权持有读 pin，写入用有界 reservation；驱逐/清理跳过活动块，空间不足时停止新缓存入库，网络字节继续转发。
调小容量且存在 pin 时可暂时超过新目标，UI 如实回读使用量；不强删活动文件。

已知长度的可缓存响应保留最后一个字节，等上游 EOF/长度验证和本次块及索引入库尝试结束后才交给 HTTP body；前面的字节仍流式透传。客户端凭 Content-Length 收齐即结束，不依赖其额外读取 body EOF，避免客户端成功返回与尾块提交之间的竞态。缓存容量不足或写入失败仍交付已验证网络字节，不把入库成功当播放成功的前提；截断/传输失败不交付成功终态，取消继续丢弃未完成捕获。代价是成功响应的最后一个字节等待尾块同步 IO；不用任意 sleep 或在命中测试中轮询来掩盖完成边界。

完整闭区间必须已有全部块才作为缓存响应。open-ended Range 可返回从请求起点开始的真实连续已存区间，206 的 Content-Range 和 Content-Length 描述实际返回的区间及真实资源总长，不伪装整文件 EOF。
没有完整数据的区间回源；离线模板缺分片返回明确 502。实际播放器如何继续请求下一段仍需原生解码验证，HTTP 组件结果不代替它。
HLS 只有完成分片才标媒体时间；直链只展示字节区间，不从码率猜时间。

### 命令契约

- configure：可选 enabled 布尔值、limit_bytes 无符号字节数；0 表示关闭。类型、上限在打开目录前验证。
- stats：只回读本缓存的 payload、metadata、reservation、pin、FIFO 项目及实际区间。
- clear：可选 64 位小写十六进制 content_key；只清本缓存，返回释放字节和跳过的活动块。
- register：稳定 identity、完整 url、headers 对象、明确的 vod_hls/range_file 和 is_live/drm 布尔字段。未知类型或缓存不可用回原路径；坏形状是明确错误，不伪装命中。
- reopen：仅精确 identity；唯一完整表示返回 cache_hit:true、stage:cache_only、kind 和新 /b URL，miss 只返回 cache_hit:false、stage:miss，无 URL。

所有命令均经过原生 worker/已有异步 FFI；源地址、头值和原始错误不放进新日志或 Toast。

## Alternatives considered

- **成熟 HTTP cache 中间件**：能复用 HTTP 缓存语义与现成存储后端，是减少协议错误的最强方案。
  稳定的 [http-cache-reqwest 0.16.0](https://docs.rs/crate/http-cache-reqwest/0.16.0) 的 MSRV 是 1.82，而不是主线文档中的 1.89；工具链版本本身不是本批否定稳定版的理由。
  本代理已有自定义实时路由、scoped redirect/header 和流式响应，直接加入 middleware/cacache 仍需改变传输接缝，且不能替代本业务的稳定内容身份、完成块 FIFO 和活动 pin。
  因而本批复用现成 reqwest/axum/rusqlite/ring，不增加依赖或重写 HTTP/HLS 传输基础。
- **只按原 URL 重挂已有缓存**：保留现有 URL/header 隔离，改动最小；但冷启动必须先成功解析上游地址，master 根请求也找不到已缓存的叶清单，因此新增独立摘要关联与唯一完整表示的缓存专用入口，不持久化原凭据或扫描作品下任意清单。
- **只增大 mpv 磁盘/内存缓冲**：最小接线且能增加当前会话的可读窗口；但没有独立完成块索引、跨重启命中或本业务 FIFO，所以不作为第 17 项的实现。
- **删除 URL query 后共享缓存**：签名轮换时命中率高、实现简短；但 query 也可能选择不同资源或版本，头也可能属于不同授权上下文，因此采用完整地址隔离与新响应验证，不做这个合并。
- **复用用户下载/片段缓存目录**：已有扫描与清理 UI，接入成本低；但自动 FIFO 会影响用户主动保留的成品，并与播放器活动读写冲突，所以目录、配额、索引和删除入口全部独立。

## Consequences

收益是缓存存在与否有真实字节、索引、范围、版本和网络请求计数可核对，坏块/半写/缺块有明确失败边界；不会把设置值、进度或代理注册当作媒体命中。

代价是新的私有媒体索引格式、较保守的签名/条件请求复用和有限 HLS 覆盖。
块读和 SHA 在同一个状态互斥区内执行，单块受 1 MiB 限制，仍可能串行化并发读写；这不是启动扫描数 GB，也不据此宣称性能无影响。
如果以后要跨签名复用、支持超出当前一层 muxed 范围的 master 或 byte-range HLS、扩大预读或提高并发，需要新的同内容证明、协议/取消测试与真实原生播放证据，而不是只放宽当前校验。

## Verification

[原生测试](../../../../rust/sourin_core/src/streamproxy_disk_cache_tests.rs) 使用生产 ProxyStore/StreamProxy、真实回环 HTTP 和专属临时目录，包含重开、缺网、缺块、FIFO/pin、签名新版本、损坏和清理边界。
[适配器测试](../../../../test/zz_feedback_cache_service_test.dart) 与
[管理组件测试](../../../../test/zz_feedback_cache_management_test.dart) 分别检验 FFI 形状/回退和实际 Miuix 元素、取消/确认、原生回包权威性、错误/重试。

Rust 根代理复现 CacheReview 原始失败：opaque HLS 自己的缓存 ID 偶发在客户端成功收完响应时尚未发布；Range 强 ETag 的完整尾块亦可能在下一次请求到达时尚未提交，造成缺失 hit header。根因是 HTTP `Content-Length` 允许消费者无需 poll EOF 就停止读取，而 tee 先发送最后字节、之后才保存/完成索引。修复只扣住已知长度响应最后一个字节，待 EOF/长度校验和最后块入库尝试结束后释放；缓存失败仍保留完整网络转发，截断 body 不会成为成功/缓存命中，非完整资源取消继续清理。真实代理回环测试新增 1/7/1024/1MiB/1MiB+1024 长度各三次直接顺序复用，以及截断响应负例；首次紧接下一次请求，不 sleep、不轮询。复验真实生产 ProxyStore/StreamProxy 路径 `streamproxy::disk_cache_tests::` 13 passed、0 failed、0 ignored，耗时 10.29s；包括三项原始审阅例及旧 IO/HTTP case。曾出现的 red 保存于外部批次日志，后续窗口、Dart、GUI/native build/实机验收范围仍独立待跑。
以上旧批次结果不构成正式包、真实播放器解码/进程退出重启/受控缺网、性能与鼠标/触摸/键盘/遥控器完整体验验收；当前适配器及宿主组件证据在下节单独记录。

2026-11-21 后继审查在真实 SQLite/块文件重开中发现：缺失或截短的块被恢复逻辑删除后，所属分片仍保留 complete 标记，剩余块错误显示整段时间。两个真实失败原件保留于外置批次 review-2008/cache-recovery-red-v1.log。恢复现在在同一事务中先撤销所属资源 complete，再删除坏块索引，不清空正常资源，也不触碰不可信路径。resume-current/rust-cache-green.log 复验 15 passed、0 failed，包含缺块、截短与独立无损分片正控；窗口 55 项及 Dart 相关组件 96 项亦已通过。以上不替代当前生产包的真实播放器解码、跨进程受控缺网和界面验收。

### 2026-11-22 身份重开与当前组件证据

本节核对当前 [缓存服务](../../../../rust/sourin_core/src/playback_disk_cache.rs#L883-L1163)、[真实代理回归](../../../../rust/sourin_core/src/streamproxy_disk_cache_tests.rs#L958-L1294) 与 root 已保存的日志，不新增测试运行。已落地的 identity-only reopen、实际 root→leaf 关联、固定资源版本快照及独立有界 /b 会话属于上文同一缓存决定；不将组件结果升格为同包实机结论。

| 原件 | 实际结果与证据归类 |
| --- | --- |
| [cache-reopen-native-red.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-native-red.log>) / [exit](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-native-red.exit>) | 0 passed / 4 failed，退出 101。其中 HLS identity 用例在暖缓存统计 195/7 夹具断言处停止，尚未调用 reopen，不算业务 RED；strong Range 与未知 variant 歧义两例实际进入 reopen 后得到“未知播放缓存操作”，算业务 RED；master 例停源后真实根请求返回 502 而非 200，算业务 RED。 |
| [cache-reopen-native-green-v1.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-native-green-v1.log>) / [exit](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-native-green-v1.exit>) | 原件 505–506 行明确记录 `rustc-LLVM ERROR: out of memory` / `Allocation failed`；编译器进程随后以 0xc0000409（STATUS_STACK_BUFFER_OVERRUN）退出，外层退出 101。只记录编译器原文与进程退出，不推论具体哪段代码耗尽内存；测试未运行，归类为工具失败，不算业务 RED/GREEN。 |
| [cache-reopen-native-green-v2.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-native-green-v2.log>) | 日志停在编译警告阶段，中断且没有对应 .exit 或测试 summary；不标通过，也不推断行为结果。 |
| [cache-reopen-native-green-v3.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-native-green-v3.log>) / [exit](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-native-green-v3.exit>) | 实际 18 passed / 3 failed，退出 101。identity HLS、同尺寸损坏、token/clear 三例均停在共用暖缓存 195/7 夹具断言；相关后续业务断言尚未执行，不算这三项业务 RED，也不算整套 GREEN。 |
| [cache-reopen-native-green-v4.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-native-green-v4.log>) / [exit](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-native-green-v4.exit>) | 21 passed / 0 failed / 0 ignored，退出 0，16.01s；包括上述三项纠正夹具后的完整业务断言。 |
| [cache-player-red-v1.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-player-red-v1.log>) / [exit](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-player-red-v1.exit>) | load/reload 两项均已完成真实 NativePlayer 初始化，在生产入口未调用 reopen 的行为断言处失败（预期一次，实际空列表），退出 1；这两项是宿主业务 RED，不是初始化失败或 native suite 跳过。 |
| [cache-player-green-v1.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-player-green-v1.log>) / [exit](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-player-green-v1.exit>) | 显式运行三套，合计 29 passed：16 个适配器、7 个缓存宿主、6 个原事件宿主，退出 0；不是 29 个解码/实机案例。 |

v4 并非把 195 放宽成任意非零：[warm_reopen_leaf](../../../../rust/sourin_core/src/streamproxy_disk_cache_tests.rs#L994-L1047) 独立构造安全模板并计算序列化长度，精确要求 used_bytes 与 entry.bytes 均为 manifest_bytes + 7，单一 entry、两块、两条范围；逐个要求唯一分片实际字节为 `segment`（7 字节）、segment 区间 [0,7)、媒体时间 [0,5000ms)，manifest 区间 [0,manifest_bytes) 且无媒体时间。它保留 ENDLIST、分片数量、HTTP 状态和实际字节断言，纠正的是“只统计 segment、不计已持久化模板”的夹具假设，不调整生产缓存统计语义。

v4 的真实回环 HTTP/SQLite/块文件证据包含：关闭 origin 后不再 register、只给精确身份重开并读出清单及分片；四元组/variant 不匹配 miss；两种 variant 未指定时 miss、指定后各自命中；强 Range 全量及精确局部 206 字节/总长；缺块、同尺寸坏块 miss；/b token 不进入 /p，未知资源与 clear 后失效，未增加上游请求计数。当前源码另外将 /b 快照会话限制为 64 个，校验 pin 仅存活于选取阶段，HTTP body 另持读 pin；这些实现边界不额外冒充日志中没有独立覆盖的并发/性能结论。

Dart/宿主的当前链路为 [严格适配器](../../../../lib/core/playback_disk_cache.dart#L192-L242) → [解析前本地选取](../../../../lib/ui/player_page.dart#L6681-L6821) → [同一 attempt/session/candidate 原生 open 守卫](../../../../lib/ui/player_page.dart#L7485-L7502)。命中不带上游头、不预检/重新 register；普通 miss 仍解析并注册原候选；新请求、真实换集、销毁后的迟到命中均隔离。最终 open 回调、FFI 缓存回复和桌面纹理适配器受 [宿主夹具](../../../../test/zz_feedback_cache_player_reopen_test.dart#L159-L255) 控制，零纹理尺寸不代表已解码帧。

**保留同包实机待验**：当前生产包真实 UI 起播、自然退出后的跨进程缓存重开、受控缺网下实际媒体解码/音视频推进、缺块后的恢复入口及性能/各输入方式体验仍由 root 串行验证。生产 ProxyStore/StreamProxy 的 HTTP 成功、受控 open 和组件 21/29 项均不替代它。

### 2026-11-22 nested ambiguity 同一决定的后继修复

[组合回归](../../../../rust/sourin_core/src/streamproxy_disk_cache_tests.rs#L1303-L1389) 使用真实生产 ProxyStore/StreamProxy、SQLite 与回环 HTTP：variant A 的普通 master 实际请求两个不同 child leaf 及各自全部 segment，variant B 为独立完整单 leaf，合计 7 次上游请求；停止旧 proxy 和 origin 后，新 proxy 仅凭身份重开。显式 A 的 miss、显式 B 的 hit、重开后上游计数仍为 7 都先通过，未指定 variant 的 combined 回复才在第 1384 行断言得到 cache_hit:true 而非 false。它是唯一性组合的业务 RED，不是前置夹具失败；先前 21 项没有覆盖这个“内层歧义 + 另一唯一绑定”的组合，旧通过记录不抹掉该缺陷。

[complete_route 的最小修复](../../../../rust/sourin_core/src/playback_disk_cache.rs#L1092-L1148) 在同一绑定发现第二个已完整校验 leaf 时返回内部 Err；外层调用上的 ? 使该事实保守终止整个绑定选择，命令再映射为 cache_hit:false / stage:miss 且无 URL。此前 Ok(None) 同时表示 Missing 与 Ambiguous，使外层跳过歧义绑定并选中 B。当前保持既有 Result<Option<_>> 和 wire 契约，不新增序列化格式、媒体事件或宿主状态；收益是歧义不被吞掉，代价是含任一完整多叶歧义的请求保守回联网解析，即使另有单叶缓存也不替用户选取。

| 原件 | 实际结果与归类 |
| --- | --- |
| [cache-nested-ambiguity-red.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-red.log>) / [exit](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-red.exit>) | 0 passed / 1 failed，退出 101；失败在 combined true/false 行为断言，上述完整媒体暖缓存及 A miss/B hit 正控均先执行。 |
| [cache-nested-ambiguity-green.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-green.log>) / [exit](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-green.exit>) | 原文 rustc-LLVM ERROR: out of memory / Allocation failed，编译器进程退出 0xc0000409（STATUS_STACK_BUFFER_OVERRUN），外层退出 101；未执行 tests，归类工具失败，不算业务 RED/GREEN，不推论具体代码耗尽原因。 |
| [cache-nested-ambiguity-green-v2.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-green-v2.log>) / [exit](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-green-v2.exit>) | 完整 streamproxy::disk_cache_tests:: 共 22 passed / 0 failed / 0 ignored，退出 0，14.73s；保留前 21 项并包含新增组合回归。 |

root 的本次命令回执仅以 CLI `--config profile.test.package.sourin_core.debug=0` 覆盖 sourin_core 的测试 debug 信息；[Cargo 配置](../../../../rust/sourin_core/Cargo.toml) 没有因此落盘变更。该调用选项和 LLVM 工具失败单独记录，不充当缓存业务修复。

构建与实机证据分层：首轮 [Rust release 构建](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/rust-release-build.log>)（[exit 0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/rust-release-build.exit>)）和 [Flutter BuildOnly](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-flutter-release.log>)（[exit 0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-reopen-flutter-release.exit>)）发生在发现此组合缺陷前，不代表包含最小修复的包已经验证。该节写入时 [修复后核心重编日志](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-fixed-rust-release.log>) 仍无完成 summary/对应退出回执，仅记录 root 正在重编，不标构建成功；22 项真实组件 GREEN 也不升级为正式包、真实媒体解码、自然退出跨进程或受控缺网实机通过。

### 2026-11-22 真实 HLS 媒体观察与未完成的离线闭环

同一当前包 manifest SHA `00180096F43229C76B0CD8F70BF49F1C1B3CF9BC006C00CDD1D50BC266C8B6F9` 下，[online PID91676](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-online-v1/ready.json>) 与 [offline 新PID85992](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-v1/ready.json>) 使用相同隔离 profile current-hls-profile-v1/runtime；offline 未 reseed。root 已亲眼查看 One 16.417→112.917→119.958 的真实媒体图形/时间推进，以及新进程 Two 24.667(frame592)→35.042(frame841) 的两个真实画面时点。本代理只核原件，不重新启动或把组件模拟 open 当解码。

[online 完整终态](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-online-v1/result.json#L367370-L372861>) 为 passed/lifecycleAccepted/窗口消失=true、自然exit0/forced=false，151个 appDrain 样本完整 assigned=returned=0。Windows 原始 From/Through=134397919719328768→134397919799779445，差80450677个100ns，即8.0450677秒；monotonic 原值8.04506720000063秒，双钟连续≥8s。[只读磁盘检查](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/current-hls-online-cache-inspection.json>) 记录85个实际块/83425080 bytes，逐块长度及 SHA 均核对；内容含 One segment43343588B、Two segment40080472B及4份255B安全模板。该总数不是只属于 One。

[online 自动 next](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-online-v1/app.raw.log#L93-L97>) 和 [受控 fixture 账本](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/acceptance-1455/lease-final/current-hls-cache-20261122-v1/requests.jsonl#L14-L21>) 明确 Two 在 online 阶段已请求并发送40080472B，故 Two 是已暖缓存，不作为真正未缓存集/cold miss 通过。控制offline-restart后账本17–21仅5次/api，各496B（共2480B），受控媒体上游0请求/0 payload；API仍在线，不声称所有网络静默。旧fixture随后quit204/自然exit0，账本冻结21行，SHA `70ADDB0CB00F77954E107E9A5FCCAF5D482FFB998A40D45028317D0AC617FE05`；该账本只覆盖此旧run，不外推未来同端口的新fixture。

[offline 实际 open](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-v1/app.raw.log#L68-L70>) 打开 `/b/<64hex>/<64hex>`，headers={}，已观察到真实 cache-only 地址而不是 online 普通/s/注册地址。结合已落盘块、新PID、媒体上游账本和root亲看 Two 图形推进，记录本场景已暖区间的真实本地媒体读取/解码事实；原件尚无逐条 FFI action/identity payload 独立回执，不补造参数，也不把完整 identity-only 路由矩阵标已验收。

**旧offline-v1整轮失败（原件保留）**：[最终失败原件](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-v1/result.json#L126172-L126179>) 为 passed:false、driver exit1、forcedCleanup:true，没有合格 appDrain。错误从 original-quit helper preExitJobObservations→owner v2 snapshot153 的 handle_identity→RAW_IMAGE_PATH_QUERY_FAILED 传播，[known 原句柄失败证明](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-v1/original-quit/result.json#L538-L625>) 的 known verified conhost PID18896/原handle632 记录 image error5，失败前后两次 Wait均为258/TIMEOUT，后续 terminal proof 未成立。这是外置采集/收尾失败，不抹掉已观测媒体推进，也不把该推进包装成合格自然退出/跨进程全闭环。该段保留当时采集瞬时窗口的失败；后继owner v3新run的合格收尾见下，不改旧数据。

剩余实机矩阵仍待：真正从未暖缓存的集/区间 cold miss；Range直链、master、缺块/同尺寸坏块、clear/disable、FIFO满容量/活动pin、中断半写恢复与相应取消/换线体验。普通 UI/focus/taskbar、全部主题/输入及全17项仍未通过；纯原生22项与宿主29项保持组件范围。已取得的 [同包20步骤 UI证据](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-semantic-target-ui-validation.md>)、JS→链接→JS 的受限4096字同值/PNG且未Save边界继续保留，不扩成持久保存或全UI矩阵。本次仅更新既有决定事实，不改生产、原件、CURRENT_STATE，不运行测试/构建/GUI/门禁。

### 2026-11-22 第3轮：暖重开、独立冷失败恢复与 generic Range

以下原件均绑定同一 runtime manifest `00180096F43229C76B0CD8F70BF49F1C1B3CF9BC006C00CDD1D50BC266C8B6F9`；外置owner v3/driver v5收尾不改该产品包。四个run均有实际原Ask/Quit自然exit0、HWNDgone/lifecycleAccepted=true、forcedCleanup=false、cleanup/monitor/appJobQueryFailures=[]。原始Windows From/Through及逐样本完整性复算见 [第3轮短报告](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/media-round3-validation.md>)，不使用已四舍五入的birth或float时钟替代原整数。

| 自然 appExit0 的实际run | 完整真0/0样本 | Windows秒 | monotonic秒（原精度） |
| --- | --- | --- | --- |
| [current-hls-offline-owner-v3-1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-owner-v3-1/result.json>) | 150 | 8.0207522 | 8.02074839999841 |
| [current-hls-cold-owner-v3-1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-cold-owner-v3-1/result.json>) | 148 | 8.0496146 | 8.049614200004726 |
| [current-range-direct-online-v3-1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-range-direct-online-v3-1/result.json>) | 150 | 8.0131368 | 8.013138399997842 |
| [current-range-direct-offline-v3-1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-range-direct-offline-v3-1/result.json>) | 150 | 8.008789 | 8.00879019999411 |

**HLS暖区间重开闭环**：[实际暖重开日志](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-owner-v3-1/app.raw.log#L39-L77>) 为同profile的Two续播，真实/b/<64hex>/<64hex>、headers={}；root亲看Two63.542/frame1525→73.333/frame1760图形变化。[独立暖窗口](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/hls-warm-reopen-window-v3.json>) 保存7行（2控制+5API），媒体请求/payload均0、API仍在线/2839B。本次自然退出已合格；旧offline-v1强制清场失败原件保持失败，不被新run覆盖。该/b入口不补造未采集的FFI identity JSON/调用次数，也不是全API断连正控。

**独立Three媒体故障→Retry恢复**：[冷负例](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/hls-cold-negative-window-v3.json>) 和 [Three实际原日志](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-cold-owner-v3-1/app.raw.log#L39-L96>) 证明选中独立content/episode/URI，媒体off+APIon且cold门关闭时两次three.m3u8均在headers/body前断连、sentBodyBytes=0，出现明确失败/重试。恢复online+cold-online后实际新attempt /s/取两份137B清单与43343588B three.ts；root亲看17.208/frame413→27.333/frame656。[冻结HLS账本](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/media-boundary-hls-v2-run1/requests.jsonl#L13-L19>) 的失败0与恢复正payload分属不同generation。缓存miss wire未独立instrumented，不补miss原因或identity-only分支；这只覆盖双门关闭条件下的独立冷内容失败恢复，非cold-only门全矩阵。Three复用One编码字节但逻辑身份不同；恢复后Third已暖，和Two一样不可再作“从未缓存”正控。

**第3轮旧包全API+媒体断连入口失败（原件保留）**：[全API离线日志](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-api-offline-owner-v3-1/app.raw.log#L19-L58>) 首页持久cache卡可见，但NAV依赖详情/episodes定位失败，缺可信初始episode/line时按旧默认路线打开，未出现player /b或/s open/真实首帧。[入口身份审核](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/api-offline-cached-entry-review.md>) 的本地Progress/History缺完整line/episode descriptor与route传递是现有结构缺口，不能用title/URL/首线路猜补。[全API阶段](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/media-boundary-hls-v2-run1/requests.jsonl#L22-L29>) 为7次API断连0、0媒体；这个零payload不等于缓存解码。[失败终态](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-api-offline-owner-v3-1/result.json#L175455-L175465>) 另有WINDOW_UNAVAILABLE、forcedCleanup:true/driverexit1，原因未定，不归为产品crash；没有自然退出/双钟通过，不升入口或全API正控。

**generic Range真实跨进程复用，非MP4容器/非identity-only**：fixture的file.mp4仅直接媒体分类别名，真实固定字节仍TS、Content-Type video/mp2t；root亲看online16.417/frame394→25.875/frame621、offline52.500/frame1260→61.958/frame1487。[43块检查](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/range-direct-online-cache-inspection.json>) 是strong1/complete1的Range资源、43blocks/43593588存储字节（含250000重叠）；[独立oracle逐range](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/range-direct-full-coverage.json>) 全块等于原实体各自范围，unique entity=43343588、union=[0,43343588)。存储量不是网络累计：[18行Range账本](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/media-boundary-range-v3-run1/requests.jsonl>) online还含第三次后缀38100708B，三次实际发送共81694296B；offline6API=3363B、0媒体/0payload、unknown=null计数0，fixture quit/OSexit0独立于客户端通过。

[Range离线真实路径](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-range-direct-offline-v3-1/app.raw.log#L39-L84>) 是/s/与原请求头，实际持久Range206复用，不是/b cache-only。raw best=0对应 [Shell默认route](<../../../../lib/shell.dart#L5635-L5638>) / [best边界](<../../../../lib/shell.dart#L5682-L5685>)，未透传已取到的初始episodes/episodeId；Player首次精确ep/line资格不足直接bypass，后续detail updateEpisodes只补列表，非pan不重新起播/重开。这是本run可证最小解释，未记录具体FFI/null-return/耗时，不推测500ms、variant或epoch为已证原因。旧.ts被resolver取数但未打开媒体的run仍为夹具资格诊断，取数不当解码。

**剩余验收**：完整API断连的可信持久身份入口、新包source输入/Save（新命名叶源码尚未建入当前包）、完整identity-only/Range重开矩阵、master、版本变更/缺坏块/clear-disable/FIFO/pin/半写、普通focus/taskbar与其他17项仍待。已过20步骤及受限4096 getter同值且未Save的旧证据保持其有限范围。没有修改失败原件、产品代码或CURRENT_STATE，本代理不运行test/native/GUI/构建/门禁。

### 2026-11-22 入口身份metadata源码修复（新包实机待验）

同归属后继由 [可信续播身份笔记](<../bug-fix/2026-11-22-cached-entry-resume-identity.md>) 记录：已冻结A2/B3在既有DiskCache信封中仅保存scope/episode SHA+真实非URLline/一基order，join原Progress构造private typed hint；FFI前capture根generation/dir/epoch，clear/0关闭/actualdisabled、ABA及旧writer不得复活，真实readback不信DiskCache.write false-ack。Shell在详情API前lookup，合法best0传真实eps/id；Media透传；Player仅empty-list精确初始ep/同scope/current根和首generation/session借line，不伪episodes/第二load。字节注册sourceCode fallback保留，但metadata记录bool=false；2s/500ms和native唯一完整SHA/epoch复验不变。

[writer有效RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-writer-red.log>) 与零关闭/disabled/order0三个真实RED原件保留；[service42 GREEN](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-service-green-v2.log>) exit0（26新+16原）。[完整隔离Shell host RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cached-entry-shell-red-v5.log>) 到reopen0 vs1，[同断言host1 GREEN](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cached-entry-shell-green-v2.log>) exit0，实际从真实writer/reset→原Shell卡→metadata lookup→strict cache_only→one guarded open(headers{})，无providerResolve/重新register，右详情API可独立失败。前置编译/scan隔离/prebody79诊断不升业务RED或GREEN。Native transport/final open/texture仍是组件边界，不称新实机解码。

此批仅源码implemented与42+1组件实证；旧manifest00180096…/旧HLS与Range已过范围不重标新包。新同包全APIoff入口、metadata真实录入与实际媒体零回源/解码/自然退出，以及新命名输入完整Save/新PID仍待root合批build与独立实机回执；不称全17/普通窗口/全部缓存矩阵通过。所有只读路由日志仅hash/stage/schema/elapsed，descriptor_found与native cache_only分别计数，不注入帧/状态。

[最终native回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-entry-native-regression-green-v1.log>) 实际14 passed/exit0（Shell1+cacheHost7+event6）；[metadata/input等整组回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-input-component-regression-green-v1.log>) 实际84 passed/exit0；[vendor archive/6patch及focus-only前驱真门禁](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-input-vendor-gate.log>) exit0。各队列含重叠测试，不累计成产品通过数；新增源与组件前置已具备，新唯一runtime/manifest合批build/部署及全APIoff解码/Save新PID仍待root实际回执，不提前写成功。

同一入口identity ownership后继已由 [身份修复笔记](<../bug-fix/2026-11-22-cached-entry-resume-identity.md>) 追加：旧FFI/真实texture准备两窗口RED各exit1与sameTuple旧正控保留；唯一Player新源码4951EA6F…A565F将同一真实四元组owner携至actualopen，合法connecting token移交、有限取消/当前B retry/旧finally不清新owner/旧progress门，不泛化已播放。[四case实际GREEN](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-entry-owned-tuple-green-v2.log>) exit0/4passed；[新原生回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-entry-native-regression-green-v2.log>) exit0/17passed=4+7+6，重叠不累计产品。首四例GREEN_v1仅1pass后writer cross-FakeAsync IO setup挂起，由test真实flush/pump前置修正，不计未执行2/3/4。旧held60-member BF7CBEED…ECFD18包仍未GUIaccept，正在affected AOT增量build，新MH另起；未收到新GUI/APIoff/Save回执不标通过，旧媒体scope保持。

新包MH2922A5C719CE6E5867657A9B6A57DF283CECAE3C4E547834D37DC84F01A3CCBB/60成员的 [fill](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-resume-hls-fill-v1/result.json>) 已实际APIon暖复用、native287ms与真实metadata writer row(line owned-release/order2)、Two90.958/frame2183→119.958/frame2879、原Ask自然exit0/148完整真0、双钟8.0367784/8.036779200001547。随后 [全API离线新PID](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-resume-hls-full-off-v1/result.json>) 的descriptor_found→native cache_only100ms→真实/b emptyHeaders解码Two7.208/frame173→119.958/frame2879与generation2五API0字节/媒体0已部分证明；主app自然exit0/149真零/双钟8.0023959与8.002396799998678，但driverexit1/passedfalse/monitor RAW_IMAGE错误，完整run未accept。[原false partial proof](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/hls-owner-api-off-media-proof-v1.json>) 保留，不拿后来的drain倒证error同期terminal。详 [同归属身份note](<../bug-fix/2026-11-22-cached-entry-resume-identity.md>)，新MH不混旧BF7；inputSave正进行未through，整体GUI/全17仍待，本代理不运行。







