# Agent Note: 播放尝试阶段与无进展终态

Status: implemented

日期：2026-11-21。适用基线：74a3b6e 后的第 08 项播放器局部改动；本笔记记录源码决定，不表示同包实机验收通过。

## Problem

mpv 的 5 秒 network-timeout 仅约束媒体传输，不覆盖详情、解析、非媒体预检或异步 open 等待。已有 30 秒首帧观察主要用于诊断，既不形成产品错误终态，也没有处理有真实数据进展的慢缓冲。单个 loading/buffering 布尔值缺少本集、本线和阶段身份。

## Decision

播放器用 player/playback_attempt_status.dart 的纯状态模型记录详情、解析、连接、等待首帧、缓冲、播放、失败和取消。宿主以 Stopwatch 单调时间供给模型；元数据无进展边界为 45 秒，媒体无进展边界为 60 秒，集中为命名常量。它们是可恢复 UX 等待边界，不是上游原因或性能承诺。

每次解析/候选开流建立单调 attempt token，并复用现有 session/generation/candidate 守卫。关键 Future 与该 attempt 的取消/超时信号竞争；旧完成不更新新界面。取消不宣称撤销已经发生的底层 I/O 或存储操作。旧定时器即使已经排队，也只忽略自身，不取消新 attempt。

watchdog 仅在活跃等待/缓冲时以一秒间隔检查。播放、明确暂停、失败、切换和销毁会取消它。没有每秒全页 setState；阶段/实际缓冲读数通过局部 ValueNotifier 展示。原有 native buffer poller 提供经过范围校验的真实缓冲前沿；只有前沿增加或合格连续位置推进才算进展，重复 buffering=true、重复/倒退的缓存样本和 seek 大跳不续期。有进展的慢缓冲没有强行按总时长失败。音频-only 必须有真实轨道事实与连续位置推进；视频轨仅音频时间推进不当作视频首帧。

超时保留原阶段，明确原因尚未确定；不把它塞成 HTTP、权限、解码或整源故障。既有原始 error/kind/login facts、HTTP 优先分类和地址隐私处理继续生效。起播失败使用错误卡，已有画面后的中断仍非阻断；只有原先连续位置恢复规则确认真实恢复后才清中断。重试闭包绑定原操作/原候选；换线、换源和返回使用既有入口，不改 seek 提交或自动跳过优先级。

与第 11 项的接线只消费宿主持有的真实绑定快照与 teammate 的 binding control：搜索 Modal 的单绑/批绑不主动关闭；用户关闭时才恢复控制条/scrim 守卫。既有全局来源开关先决定 route 是否参与，再 AND 本绑定开关；单绑定不重新打开全局关闭的来源。旧设置的 onChanged 也从同一份保留 raw inputs 触发真实重合并，而不仅改变预览。用户 offset 在未经用户 offset 的原始 primary 输入上只应用一次，再与原生插件输入合并；原始 inputs 留存以供再次编辑，原生来源不禁用、不偏移。绑定身份、偏好模型及其门禁由对应核心模块拥有。

第 17 项批准的 PlaybackDiskCache.wrap 接在非媒体预检后、Media 前并纳入同一 attempt。仅明确 VOD hls/mp4 类型且有真实 source/content/episode/line 身份时调用；live、DRM、本地文件、未知类型/缺身份绕过。URL/签名不充当稳定身份，Range/HLS 支持与真正缓存命中仍由缓存服务验证，不把注册成功当命中。

### 后继真实事件边界

原生 width 进入宿主时先核当前 native-open 边界：尚未发起新 open 的正宽度不改变首帧、loading 或错误；open 未完成期间的宽度只暂存，在本次成功 open 结束且 attempt 仍当前时消费。状态机未建立 hasFrame 的观察不再引起首帧 UI 副作用。重复有效帧仍可清除已有可恢复错误。底层 width 事件本身仍不带来源 epoch，这只保证已观测的打开顺序边界，不宣称区分所有 open 发起后的旧广播。

用户 seek 在既有唯一提交入口调用 native seek 前登记独立 ticket。同步位置回报、命令在途以及完成后的首个基线样本不续期媒体 watchdog；小到 250ms、1s、2s 的跳转也按真实来源而非只按距离判断。ticket 完成与 attempt 配对，不改变 seek 提交、自动跳过和位置展示。代价是 seek 后保守地跳过一个基线样本，之后普通连续推进继续续期。

第 17 项的严格缓存重开在点播 load/reload 解析前使用精确 source/content/episode/line 身份；500ms 本地等待纳入同一 attempt 取消竞争，命中对象的私有标记沿已有续播、session/generation/candidate 与原生 open 守卫执行，不带上游头，不再预检或 register。未命中、旧核心、本地预算耗尽或过期请求保留原解析分支；已失败的缓存候选重试回联网取址入口。此接线不改变 45/60 秒无进展阈值，也不宣称取消已派发的原生缓存工作；真实媒体解码验收独立记录。

## Alternatives considered

- 只调 mpv network-timeout：范围最小且原生可直接执行；但它没有覆盖详情/解析/open 的 Future 和首帧等待，所以保留该值，另加宿主无进展边界。
- 到固定总时长就失败：实现直接、终态容易测试；但会错杀缓冲仍持续增长的慢媒体，所以只对无进展时间设边界。
- 隐藏 spinner 或把任何 buffering=false 当成功：视觉切换快；但不证明有帧/播放进展，因此只展示真实阶段/读数并在失败时提供原恢复入口。
- 在 Timer 中读取更多 native 属性并全页重建：容易拿到新读数；但增加重复轮询和重建，所以复用既有串行 poller，并局部通知状态。

## Consequences

收益是无结果等待有可解释的阶段与可恢复终态；代价是保守阈值仍需同包实机评估。底层媒体事件没有额外的 source ID，宿主沿用已有事件契约，不把纯 token 单测外推为所有 native 迟到事件的实机证明。无可信缓冲读数时保守地按无进展处理，并保持原因未知。

独立纯 Dart 行为 harness 已覆盖 36 个状态断言；撤销 deadline 与撤销 token 守卫两变体分别在明确行为断言处退出非零。root 的当前组件队列已执行本轮 17 个 attempt 测试并报告退出 0；这只证明组件。其余当前宿主路径回归与同包原反馈案例、正常慢缓冲/暂停/切集/切线实机检查交由 root 串行排队；未执行项不标通过。若实机显示可信新数据进展未进入现有 poller，或存在更精确的首帧/字节信号，应在保留代次和错误事实的前提下重访进展采样，不靠隐藏 spinner 收束。

2026-11-22 后继验证：外置 resume-current/player-events-red-v3.log 的 pre-open width 用例在真实页面首帧副作用断言处失败；player-events-red-v2.log 的三个同步 user-seek 回报用例在原 60 秒停滞边界处失败，初始化和清场失败原件单独保留、不计行为通过。player-events-green-v2.log 显式运行 native-media，六项通过；第一次未显式启用的 green-v1 日志跳过 native suite，仅十八个模型用例通过，不算宿主通过。最新 cache-player-green-v1.log 显式运行三套，共 29 项（16 个适配器、7 个缓存宿主、6 个原事件宿主），退出 0，包括真实 NativePlayer 初始化与传输配置读回、缓存优先且无上游头、普通 miss、换集/新请求/销毁后迟到命中隔离。最终 native open 回调和纹理平台适配器在夹具中受控，该证据不是实际解码、UI 视觉或正式包验收。

当前缓存宿主 RED 原件 [cache-player-red-v1.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-player-red-v1.log>)（[exit 1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-player-red-v1.exit>)）明确运行 load/reload 两例：真实 NativePlayer 初始化已完成，旧生产入口转入上游解析/open，随后在 [一次 reopen 调用断言](../../../../test/zz_feedback_cache_player_reopen_test.dart#L334-L348) 处得到空列表，两项为行为失败。最新 [cache-player-green-v1.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-player-green-v1.log>)（[exit 0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-player-green-v1.exit>)）为 16 个适配器 + 7 个缓存宿主 + 6 个原事件宿主，共 29 项；缓存命中 load/reload 均只打开一次，普通 miss 各解析/注册一次，并覆盖新请求、真实换集、销毁后的迟到命中隔离。受控缓存回复、最终 open 和纹理适配器仍是夹具边界，不将生产宿主被调用等同于真实解码。

原生缓存证据由 [缓存 FIFO 笔记](../feature/2026-11-21-persistent-playback-cache-fifo.md#L136) 记录完整 RED/GREEN 谱系：原始 HLS identity 的 195/7 暖缓存断言和 v3 三个同类夹具失败不算业务 RED；strong Range/variant 歧义到未知操作及 master 真实 502 算业务 RED；v1 原件明确记录 `rustc-LLVM ERROR: out of memory` / `Allocation failed`，编译器进程退出 0xc0000409（STATUS_STACK_BUFFER_OVERRUN）、外层退出 101，只记工具失败、不推论具体代码的内存耗尽原因，v2 中断无 exit，v3 实际 18 passed / 3 fixture failed，v4 在纠正模板+segment 统计且强化精确字节/范围断言后 21 passed、退出 0。以上只证明缓存组件，与此处宿主 29 项分层，未合并成实机验收数。

同包实机仍待 root 串行验证：真实 UI 起播/首帧、正常慢缓冲、暂停、切集/切线、缓存候选失败后重试及自然退出跨进程/受控缺网下音视频推进。当前组件记录不代替正式包解码、视觉或跨进程媒体见证；本次仅更新既有决定的事实，未运行测试、构建、GUI 或全局门禁。

### nested ambiguity 的原生后继证据（同一缓存决定）

先前 21 项原生通过后，[新增组合回归](../../../../rust/sourin_core/src/streamproxy_disk_cache_tests.rs#L1303-L1389) 发现“多叶绑定 A 歧义被当作 Missing，另一单叶绑定 B 被误选中”的缺陷。[cache-nested-ambiguity-red.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-red.log>)（[exit 101](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-red.exit>)）已完成 7 次真实 HTTP 暖缓存和停源重开，并先通过显式 A miss/B hit 及无新增上游请求正控，最终在第 1384 行 combined cache_hit:true vs false 处失败，属业务 RED。

root 的 [最小原生修复](../../../../rust/sourin_core/src/playback_disk_cache.rs#L1092-L1148) 将第二个完整 leaf 的歧义以内部 Err 经外层 ? 保守中止选择，最终 wire 仍为 miss 无 URL，避免 None 吞掉歧义后误选 B；不改变本宿主 500ms 本地预算、attempt/取消守卫或 45/60 秒无进展阈值。[cache-nested-ambiguity-green-v2.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-green-v2.log>)（[exit 0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-green-v2.exit>)）完整原生 22 passed，14.73s；首个 [cache-nested-ambiguity-green.log](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-green.log>)（[exit 101](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-nested-ambiguity-green.exit>)）是 LLVM out of memory / Allocation failed 工具失败，tests 未执行。v2 仅使用 root 命令的 CLI `--config profile.test.package.sourin_core.debug=0` 覆盖，没有 Cargo 配置文件变更；不是新的产品决定或宿主解码证据。

[缓存笔记的构建边界](<../feature/2026-11-21-persistent-playback-cache-fifo.md#L158>) 保留首轮 Rust/Flutter 两份 exit 0 仅覆盖缺陷发现前构建的事实；本次回读时修复后新核心仍重编、暂无成功完成回执，不将前一包或 22 项原生 GREEN 标成当前修复包/实机验收。当前宿主 29 项仍为既有受控夹具证据，同包 UI、真实首帧/音视频推进、跨进程与受控缺网继续待 root 验证。



## Relations

### 2026-11-24 续播请求拒绝后保持失败终态

适用于 Release 8 后的续播等待改动。续播等待不能被 width、seek 完成或位置回显单独解除；它需要目标之后的合格连续进展。真实增加的缓存前沿只续期既有无进展预算，仍不绘制未通过范围校验的缓存区间。用户主动 seek 退休旧等待，原12秒就绪兜底和seek目标保持。

新增反证确认：native resume seek 抛错后，迟到 width 会触发旧首帧恢复分支，清掉“恢复播放位置失败”并将 failed 改为 playing。失败请求现绑定当前 attempt；其 native width、位置和 stream error 不能确认该请求成功或清掉错误。显式重试、重新开流、切集/切线建立新 attempt 后清理绑定。普通媒体中断的连续位置恢复规则不变。

外置 `advance-20261123/takeover-resume-error-red-v1.log` 在首帧前/后两例均于 failed 实际变 playing 处真实失败；`takeover-resume-error-green-v1.log` 的60项通过覆盖事件、阶段和原seek入口。后续 `takeover-resume-recovery-green-v1.log` 两例补证显式新open可重新续播并解除提示。所有native open/seek/texture边界受控，这些结果不能关闭 Release 8 的实机等待提示失败；须用合批新包实跑慢输入切线、恢复两帧与终态。

- [17 项提案](../../proposed/feature/2026-11-21-client-feedback-17-items.md)：部分重叠；本笔记只落实第 08 项及播放器宿主接线，不修改总验收结论。
- [HTTP 原始事实优先](2026-10-18-playback-failure-classify-http-first.md)与[错误显示隐私及会话身份](2026-11-05-selected-file-session-handoff-and-playback-error-privacy.md)：部分重叠，继续保留原始错误事实、结构化登录类别与新会话迟到守卫。
- [缓存转圈假设的否定证据](../../rejected/bug-fix/2026-10-18-buffering-spinner-despite-cached-range.md)：不同范围，保留原结论；本次不以缓冲条范围推定播放成功，也不改 seek 规则。
