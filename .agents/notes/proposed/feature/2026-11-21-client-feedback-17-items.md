# Agent Note: 客户端 17 项反馈实施计划

Status: proposed

日期：2026-11-21  
文档基线：74a3b6e（只标识制定计划时的工作树，不代替运行包身份）  
执行状态：实施中、尚待整体验证。用户已要求按本计划设置持续目标并尽可能并发推进；稳定性优先于速度。正常开发按互斥模块进行，当前正在使用的客户端保持不动。

## Problem

本计划承接用户 2026-11-21 的 17 项截图反馈。用户认可当前整体流畅性与基本交互，本轮以局部修复和能力补齐为主，不重做全站布局，不删既有效果换取表面流畅。

需要分别处理三类问题：

- 启动与界面：默认焦点框、任务栏缺席、刷新入口、骨架屏、标题裁切、播放器间距与悬浮层、Miuix 样式和弹窗组织。
- 源与播放：参考应用行为对齐、失败与空结果区分、源级错误可见、播放长时间没有结果。
- 持久缓存：把当前播放缓冲与跨重启可复用的视频缓存分开，提供容量、先进先出淘汰和管理入口。

### 已知事实与待核对事项

1. 上次为用户启动时注入了任务专用防激活参数；该路径是任务栏问题的优先排查项，不先断言普通产品路径也有同样故障。
2. 首页存在刷新回调，但用户实际桌面操作不可用或不可发现；代码存在不算体验通过。
3. Toast 已接入 Miuix Snackbar；本轮处理实际视觉和入口一致性，不以“已经用了 Miuix”驳回反馈。
4. 播放器已有缓存目录和容量下发入口，但不据此声明已实现跨重启的持久媒体块复用。
5. 尚未用用户反馈的相同案例实跑参考应用；HTTP 444、403、业务码 100002、搜索无结果均不足以单独认定整个源已失效或退役。

### 与既有决定的关系

制定时检索了 proposed、implemented、rejected 三类笔记；相关命中按下列边界保留，不归档、不覆盖其原决定：

- [任务窗口与同包验收](../../implemented/bug-fix/2026-11-18-task-window-safety-and-package-acceptance.md)：部分重叠；继续约束无干扰测试。本计划区分正常用户启动与任务窗口，不删除任务守卫。
- [一屏源编排器](../../implemented/feature/2026-10-17-source-composer-one-screen.md)与[声明式源 UI 退役](../../implemented/simplification/2026-11-09-declarative-source-ui-retirement.md)：部分重叠；复用仍受支持的 JS/HTTP/订阅配置能力，不借卡片化重新开放已退役的声明式导入或编辑。
- [HTTP 原始事实优先归因](../../implemented/bug-fix/2026-10-18-playback-failure-classify-http-first.md)：部分重叠；本计划继续保留状态码与原始阶段事实，不用展示文案反推原因。
- [统一提示入口](../../implemented/feature/2026-10-18-settings-direct-entry-and-unified-toast.md)与[弹幕面板](../../implemented/feature/2026-10-19-danmaku-panel-seven-items.md)：部分重叠；沿用已有业务能力，调整展示与操作组织。
- [未复现的缓存转圈假设](../../rejected/bug-fix/2026-10-18-buffering-spinner-despite-cached-range.md)：不同范围，继续保留其否定证据。本计划不把“隐藏转圈”当作播放恢复或缓存命中。
- [GLPB 引擎缓存提案](../architecture/2026-11-19-glpb-exact-engine-aot-cache.md)：不同机制；第 17 项是媒体视频缓存，不复跑或改写历史 GLPB 诊断。
- [原验收台账](../../../../FINAL_ACCEPTANCE_20261118.md)：既有完整目标与未通过项仍有效；本计划不替代其验收结果。

## Proposal

以下定义本轮目标行为与验收标准。实现和验证按任务归属推进；源码已修改、组件通过或队友交付均不自动提升为产品验收通过。

### 01. 启动时最小化按钮出现蓝色框

- 核查首帧默认焦点与输入方式识别，不预先把截图中的框认定为 hover 或键盘焦点。
- 鼠标启动时不默认框住最小化按钮；键盘 Tab、方向键与遥控器操作保留可见焦点。
- 验收：冷启动无默认蓝框；键盘遍历及实际窗口按钮操作仍可用。

### 02. 只有托盘图标，没有任务栏图标

- 分开正常用户启动与防激活任务启动；不再默认把体验客户端套进测试窗口策略。
- 正常启动即显示主窗口和任务栏项，托盘作为补充；首次显示不主动抢焦点。
- 保留用户选择的最小化、关闭到托盘行为；已有实例处理不制造第二个隐藏窗口。
- 验收：不点托盘也能从任务栏找到窗口；冷启动、最小化、托盘恢复、已有实例各按约定工作。

### 03. 分类请求 HTTP 444：实现还是站点问题

- 核对参考应用版本、订阅地址、插件修订和源身份，再比较相同分类及页码。
- 对齐请求方法、请求头、重定向、地址更新、备用地址和响应解析，记录原始响应事实与各层耗时。
- 参考应用同条件成功而源影失败，作为兼容缺陷处理；两边均失败，按本次上游失败呈现。
- 验收：保留可复核的对照结果；未能完成对照的案例标待确认，不标通过、不直接归咎站点。

### 04. 参考应用搜不到对应源或作品，是否过滤或退役

- 与第 03 项共用对照数据，区分源被隐藏、禁止参与搜索、上游退役、插件失效、作品本身无结果。
- 按参考订阅和实现的明确规则处理，不凭名称猜测，也不在产品代码中硬编码具体站名。
- 远端默认状态、退役标记与用户手动开关分开记录；同步不能无提示覆盖用户选择或删除历史数据。
- 验收：正常参与搜索、明确不参与、退役、成功零结果、请求失败均能区分，并符合参考规则。

### 05. 桌面刷新入口、错误文案和源可用状态

- 桌面增加明显的刷新按钮，空态和失败态提供重试；不再只要求“下拉刷新”。触摸端保留有效刷新交互。
- 成功零结果、请求失败、有旧缓存但刷新失败使用不同状态。
- 简短 Toast 只提示一次；持续失败在内容区常驻。显示缓存时明确“正在显示上次缓存，本次刷新失败”。
- 源卡片显示最近一次失败的操作、时间、状态码或业务码，并提供重试、更新、配置、禁用和详情入口。
- 分类、搜索、详情、播放错误按操作归属记录；不能因单集或单线路失败自动宣告整源不可用。
- 验收：正常空结果不被当错误；报错不伪装空结果；错误能在源页找回；成功后的状态更新正确；取消/旧请求不覆盖新结果。

### 06. 移除整排骨架占位

- 首次加载和切源加载改为内容区居中的单个 Miuix 加载指示器，源栏和导航保持可用。
- 同源已有缓存时保留缓存内容并提示刷新，不先清空再铺灰块。
- 切到不同源时不把旧源数据当作新源展示；失败后结束 loading 并进入对应错误态。
- 验收：截图中的大排灰块不再出现，加载、缓存展示、成功、失败四种状态转换正确。

### 07. 卡片标题左侧被圆角遮挡

- 定位海报、整卡点击容器、外层轨道的实际裁切范围；圆角只裁海报，标题和副标题独立排版。
- 同步检查首尾卡片留白、hover/按压缩放和长标题省略，不通过缩小正常字号掩盖裁字。
- 验收：首卡、尾卡、长短标题和缩放态均不被切字；保留卡片点击与焦点反馈。

### 08. 指定剧集长期转圈且没有明确结果

- 将过程区分为获取剧集信息、解析地址、连接媒体、等待首帧、缓冲、播放、失败。
- 各阶段采用有界超时或无进展判据；阈值实施时结合真实路径确定，不以单个网络超时参数冒充全链路超时。
- 有真实缓冲读数时展示必要进展，不伪造百分比；失败后结束无期限转圈。
- 错误指向本作品、本集、当前线路，区分无播放地址、HTTP 拒绝、连接超时、首帧超时和格式/解码失败。
- 提供重试本集、换线路、换源。切换内容后取消旧工作，迟到回调不得覆盖新会话。
- 验收：原反馈案例有明确阶段和终态；同源不同集、同集不同线可区分；正常慢缓冲不被误判；未知原因保留未知。

### 09. 进度小圆点、底栏间距和鼠标离开后悬浮层不消失

- 放大进度圆点及可点击热区，区分普通、悬停、拖动状态；具体尺寸统一用 token。
- 底栏分为播放/音量、线路/字幕/弹幕、设置/更多等组；组内与组间有间距，窄窗合理收纳。
- 鼠标离开按钮和面板的共同交互区后收起；移入面板内部不误关。
- 区分鼠标与键盘交互意图，不让一次鼠标点击留下的焦点永久钉住菜单；拖动或调节时不突然隐藏。
- 不重写既有 seek 提交规则；只有事件路由或热区变化触及其所属输入时才做针对性回归。
- 验收：圆点清楚、操作不拥挤、进出菜单关闭正确；已修复的单击/拖动/取消语义不回退。

### 10. 播放页右侧按钮统一 Miuix

- 标题下集数、播放源数、来源标签与收藏、追更、换源、下载的样式统一。
- 信息标签与可点击按钮视觉和语义分开，不制造“看起来可点却无动作”的控件。
- 验收：明暗主题、长文案和窄侧栏均清楚，原按钮行为和选中态保持。

### 11. 弹幕搜索、绑定操作太小且弹窗消失

- 快速悬浮层仅放弹幕开关和简单调节；搜索、选集、多绑定放进稳定的大 Miuix Modal。
- 搜索框、结果、已选内容、已绑定列表在同一弹窗完成；搜索后不自动关闭。
- 保留关键词、结果与滚动位置；多绑定支持逐项查看来源、偏移、启停和移除。
- 复用现有绑定业务，不引入两套相互漂移的状态；避免反复关闭弹窗再悬浮找入口。
- 验收：单绑、多绑、改偏移、解绑、取消、失败重试与再打开均可操作；不打断正在播放的视频。

### 12. 弹幕设置 Tab 切换生硬

- 增加选中指示器与内容切换动效，复用现有动效 token，并尊重关闭/减少动画的偏好。
- 保留每个 Tab 的输入和滚动位置；切换不重复请求，不触发整张播放页高频重建。
- 验收：动画连贯、内容不闪空、不重置输入；快速连续切换和窄窗均可用。

### 13. Toast 视觉统一

- 统一实际 Miuix Snackbar 的外观、位置、宽度、图标、层级、进出场动效与去重策略。
- 普通消息一两行，可恢复操作配明确按钮；原始异常、完整播放地址与长诊断进入详情，不直接铺在 Toast 中。
- 持续源错误保留内容区/源卡片入口，不只显示转瞬即逝的消息。
- 验收：明暗主题、长文案、多次重复失败、播放页覆盖位置和可读性均真实查看。

### 14. 源页面卡片化，配置改 Modal

- 采用随可用宽度变化的紧凑卡片网格，展示名称、类型、启用状态、最近请求结果与更新时间。
- 配置、更新、更多操作可发现；压缩留白但不牺牲长名称、错误信息或键盘可达性。
- 支持的配置直接进入统一 Miuix Modal，不再跳转二级配置页；复用当前有效编辑能力，不恢复已退役入口。
- 保存后局部更新卡片并保持列表位置；取消不写入，未保存关闭有明确处理。
- 验收：各支持源类型的配置/取消/保存、排序位置、窄屏与明暗主题均通过真实入口检查。

### 15. JS 与链接模式切换不可逆

- 两种模式保留独立草稿，来回切换不丢文本和选择，不因输入链接自动锁死模式。
- 只在保存时提交当前模式；取消恢复原配置。类型变更的核心支持边界先核对，不用 UI 假装可保存。
- 既有源身份、偏好与排序保持，不制造重复源或清空非当前模式草稿。
- 验收：JS→链接→JS、链接→JS→链接、编辑既有源、取消和重开均验证实际保存结果。

### 16. 片头片尾弹窗整理

- 复用统一 Modal 外壳，将片头、片尾分区；时间输入与步进调节配合，清晰显示跳过范围。
- 保留现有应用范围和数据语义，底部固定取消/保存；错误值在输入处说明。
- 不顺带重写自动跳过或用户主动 seek 优先级。
- 验收：回填、修改、清空、无效值、取消与持久化正确；长时长、窄窗与明暗主题可读。

### 17. 跨重启可复用的视频播放缓存

- 会话缓冲、持久播放缓存、主动下载成品分开设置、统计和管理。
- 持久缓存总容量建议默认 5 GB，可调整或关闭；这是提案默认值，尚未写入现有偏好。预读同时受时间和容量限制，不默认整集下载。
- 优先评估现有媒体代理与成熟缓存实现，再确定落点；不重复手写已有成熟 HTTP/Range/HLS 基础能力。
- 为已完成且验证过的媒体块建立持久索引。下次从续播位置附近的缓存起播，缺块再走网络；不把进度记录当作媒体缓存。
- 按入库时间先进先出淘汰；保护正在播放、读取和写入的块。容量预留有界，受保护数据占满时暂停预读，不越界扩张或强删活动文件。
- 稳定内容身份与临时播放地址分开；地址更新后校验内容及必要的版本/范围信息，不简单删 URL 参数合并缓存。
- 首批覆盖普通点播 HLS 与支持 Range 的直链文件；直播、DRM 等未覆盖类型明确标注，不宣称已持久缓存。
- 数据管理增加“视频播放缓存”：已用/上限、作品与剧集、缓存区间、单项/全部清理；主动下载文件不参与自动淘汰。
- 验收：真实播放形成缓存→退出→重新打开→已缓存区间在受控缺网条件下仍可播；未缓存区间如实等待/报错；容量满后 FIFO 生效；地址变化不串片，进程中断后不把半写文件当命中。

### 实施批次与依赖

| 批次 | 内容 | 反馈编号 | 前置与边界 |
| --- | --- | --- | --- |
| A：功能闭环 | 启动策略、参考源对照、错误状态、阶段超时、JS 草稿 | 01、02、03、04、05、08、15 | 先取得失败与参考行为的可复核基线；未知不提升为站点退役 |
| B：界面交互 | 首页加载/裁切、底栏、详情、弹幕、Toast、源卡片、跳过弹窗 | 06、07、09、10、11、12、13、14、16 | 复用 A 的错误/状态模型；源配置与 JS 编辑共享文件时串行集成 |
| C：持久媒体缓存 | 真实媒体块复用、容量、FIFO、管理与清理 | 17 | 先确认成熟方案与内容身份/代理集成；独立证明跨重启命中 |

每项完成后可分域本地提交；本轮改动攒齐后统一构建、部署和实机验证一次，不每改一点就构建并重播全部流程。修复验证发现的问题后，再重验受影响范围。

## Acceptance criteria

### 计划文件完成标准（本次）

- 17 项反馈逐项对应，均有待实施方案和验收条件。
- 参考应用对照与源站归因仍明确待实证，没有写成已验证结论。
- 正常窗口、任务窗口、旧 seek 规则及用户资料边界保持清楚。
- 计划写入后完整读回，并执行笔记格式、链接、归档与补丁空白检查。
- 本次不运行产品功能测试，不把文档检查说成产品验证。

### 产品验收要求（实施后）

1. 本轮 diff 影响到的入口逐条真跑，编译/单测/文件哈希只算前置。
2. UI 改动部署到实机，亲眼查看截图；覆盖鼠标、触摸、键盘/遥控器适用分支、明暗主题与窄窗。
3. 源问题保留参考应用与源影的同条件请求/解析/实播证据；未具备环境或未完成对照的条目保留待验证。
4. 新故障门用真实路径的错误输入或撤销变更证明能红；断言被吞、被跳过或仅校验自造输入不算。
5. 播放器验证覆盖切集/切线取消、迟到回调、退出、无限加载终态与正常慢缓冲；不以隐藏 spinner 证明播放恢复。
6. 持久缓存验证实际命中、重启、缺网、范围未命中、容量/FIFO、活动块保护、清理和损坏恢复；观察真实网络请求与磁盘结果。
7. 对旧 seek 只复查本轮实际触及的所属输入，不无条件重播原20、R19 或既有合格 Release。
8. 最终运行使用实际源码、AOT、核心、资源和包清单绑定，禁止源码已改但用户仍体验旧构建。
9. 每项仅允许标记待实施、实施中、待验证、通过、失败或外部条件待确认；文档存在不等于功能通过。

### 2026-11-22 当前实施/验证快照（不替代逐项验收）

本计划保持 proposed/实施中，不以新增实播事实将整17项标通过。第17项已落地实现与原生/宿主组件范围由 [缓存 FIFO 已落地笔记](<../../implemented/feature/2026-11-21-persistent-playback-cache-fifo.md>) 持有；以下只同步当前已取得证据与剩余矩阵，不改变原 Proposal/验收要求。

| 验证域 | 当前已证事实 | 保留状态/未覆盖 |
| --- | --- | --- |
| 同包有限 UI / JS切换 | [20编号步骤报告](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-semantic-target-ui-validation.md>)：fresh匿名role43/唯一具名祖先动作与下一新树Modal消失、root亲看before/after；JS→链接→JS受限4096字见证同值。原Ask/Quit自然exit0、双钟8s。 | 有限路线已有证据；未编辑/Save，不声称全文JS长度或持久保存。第14/15全类型、保存/取消重开、主题/输入完整矩阵待验。 |
| HLS online 与磁盘形成 | [online PID91676](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-online-v1/result.json>)：root亲看One16.417→112.917→119.958；自然exit0、151完整真0/0样本，Windows8.0450677s/monotonic8.04506720000063s。[只读检查](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/current-hls-online-cache-inspection.json>)85实际块/83425080B全部SHA/长度通过，含One和已暖Two。 | 本场景媒体/落盘/online退出事实已取得，不代替所有缓存边界。 |
| 新进程受控媒体离线 | [新PID85992](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-v1/ready.json>)同profile/manifest、无reseed；实际/b/ cache-only URL及headers={}，root亲看Two24.667(frame592)→35.042(frame841)。[受控 fixture 账本](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/acceptance-1455/lease-final/current-hls-cache-20261122-v1/requests.jsonl#L14-L21>) 控制后仅5次/api/2480B，媒体请求/payload0。 | partial真实媒体观察；[offline最终](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-v1/result.json#L126172-L126179>) exit1/forcedCleanup:true，original-quit采集verified conhost18896 imageerror5、原句柄双TIMEOUT/terminal proof未成立，无合格appDrain。整轮失败不升通过，工具后继修复/新run待验；不补造identity payload。 |
| 第17剩余与其他反馈 | Two online AutoNext已发送40080472B，不作为coldTwo miss正控。 | 真cold集/区间、Range/master、缺/坏块、clear/disable、FIFO/pin/半写恢复、切集切线取消仍待实机；普通focus/taskbar、参考同条件对照与其余逐项全矩阵仍待验。 |

本快照把解码/零媒体账本事实与收尾失败分层，未改失败原件/manifest/CURRENT_STATE。此前同包20步骤及有限JS见证保留，未称whole matrix或全17通过；本代理不运行客户端、测试、构建、GUI或终门禁。

### 2026-11-22 第3轮后继快照（旧失败不改成成功）

| 验证域 | 新增已证范围 | 保留缺口 |
| --- | --- | --- |
| HLS已暖Two、mediaoff/APIon | [新暖run](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-owner-v3-1/result.json>) /b真实解码Two63.542/frame1525→73.333/frame1760、原Askexit0/150真零样本，Windows8.0207522s/mono8.02074839999841s；独立7行窗口媒体0/API2839B。 | 旧offline-v1 forced失败保留；不补FFI字段，不当全API离线成功。 |
| 独立冷Three失败恢复 | [Three新run](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-cold-owner-v3-1/result.json>) 两次清单headers/body前断连0→真实Retry恢复清单/43343588B媒体、17.208/frame413→27.333/frame656；自然exit0/148真零、双钟8.0496146s/8.049614200004726s。 | miss wire未instrument；双门关闭不是cold-only门全覆盖；Third恢复后已暖不可重复当cold。 |
| generic Range（真实TS） | [online](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-range-direct-online-v3-1/result.json>) 与 [offline](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-range-direct-offline-v3-1/result.json>) 均真实帧推进及原Askexit0；43块stored43593588（250k重叠）、unique43343588全oracle逐范围；离线6API3363B/媒体0。 | .mp4仅classifier别名非MP4容器；实际/s持久Range复用，默认第一集route缺初始ep/line而未走/b，不标identity-only。 |
| 全API+mediaoff已缓存入口 | [失败run](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-api-offline-owner-v3-1/result.json>) 首页卡存在，Nav详情/选集网络失败、无playeropen，末windowUnavailable/forced。 | **入口未成功**；可信完整身份descriptor/传递和新包复验待，窗口问题原因未知不称crash。 |
| UI/Save与其余矩阵 | 20步骤、4096字getter同值未Save的有限UI证据保留。 | sourceSave新命名叶尚未进入已验运行包，完整保存/新PID未验；master/坏块/FIFO等与普通focus-taskbar/参考对照/其余17项仍待。 |

精确时钟From/Through与完整分层见 [第3轮短报告](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/media-round3-validation.md>) 及 [缓存note后继](<../../implemented/feature/2026-11-21-persistent-playback-cache-fifo.md>)。状态仍proposed/实施中，不称media all/全17通过，不复跑已过流程；原v1/夹具诊断/全API失败不被新正控覆盖。本代理只写本计划与缓存note/短报告，CURRENT_STATE由root独占。

### 2026-11-23 当前修复与串行验证（产品仍待验收）

本轮继续采用单文件单写者并发开发与独立审查，测试、构建和运行由 root 串行执行。用户已清除持续目标，本轮不重新创建目标；原计划仍为 proposed/实施中。当前完整清单见 [17 项与 diff 验收清单](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/acceptance-diff-inventory.md>)，其截点后的源域结果由下表补充。

| 域 | 本轮改动与已证范围 | 尚未完成 |
| --- | --- | --- |
| 详情与缓存管理 | 详情失败使用安全摘要并提供重试；每个缓存清理按钮具有独立作品/剧集语义归属。[组件回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/cache-owner-detail-green-v2.log>) 14 项通过。保留真正旧行为 RED，以及早期夹具清理/陈旧 tooltip finder 的失败原件，未降低行为断言。 | 新 AOT 实机错误/重试与清理弹窗、取消/确认、开关/清空仍待运行和截图核验。 |
| 源搜索策略 | 远端 searchable 持久化，缺失/null 默认允许，仅 1 参与搜索，和实现能力相交；导入/更新/发现/冷恢复及直接/聚合搜索一致，用户开关独立。另以真实 HTTP 503 复现并修复纯策略更新被分类探测阻止的问题。[新增回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/source-search-policy-green-v3.log>) 7 项与相关既有回归 13 项通过。 | 新包实际入口及参考 APK 同条件运行对照仍待验，不把 loopback 合同通过当第 03/04 项产品通过。 |
| 退出守卫 | 保留旧 cache-management-binding-fixed-v6 实机失败。新守卫只将已获准退出且先前完整存活的正退出时间候选送入原有完整终态证明；10 项原生控制与 v3 三项目标控制均到达预期结果，包含旧真实 RED、新正控及未获准退出负控。 | 这些是 headless 控制；新 driver10 的原 Ask/Quit 实机自然退出和完整 Job 双钟排空仍待。普通窗口/任务栏也未通过。 |
| FIFO 夹具 | 新 26 身份媒体夹具通过独占端口负控、Range/HEAD/416/If-Range、独立 API/媒体断网和传输中断的真实字节检查，自然退出 0。原 v1 保留，新 v2 使用 Windows 独占监听。 | 产品 FIFO、真实响应占用保护、容量拒绝/释放恢复仍未运行。旧缺块重建后的新 PID 双离线播放必须先于清理/禁用操作。 |
| 构建与运行环境 | 私有 SDK、独立应用/工具依赖、真实签名 NuGet、新核心 DLL 暂存与入包比对已准备；源码和依赖正在外置冻结。 | 尚无本轮新 Release 与实机通过；普通会话、MSAA 文本保存、hover/拖动及参考 ARM64 运行环境的具体缺口保留。 |

完整失败原件、请求账本与修正依据位于 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123`。没有推送远端或正式发布；任何组件、原生控制、静态审查和后续构建结果均不自动提升为全 17 项通过。

### 2026-11-23 新 Release 与两条真实运行后继

本节补充前一快照之后的新事实，旧失败原件及旧组合运行的失败结论保持原样。统一应用 Release v6、核心 v2、原生包输入核验 v3 与精确暂存 v3 已完成；运行清单 SHA256 为 `EA9FCC5EAB66B795347AC4C77EFE57D370F68E0A5476E8D7CB776DAACF1F9DC7`。构建中路径过长、Flutter 原生资源路径及过期解包 stamp 的失败记录均外置保留，没有用构建成功替代产品验收。

- 缺块修复的最后一段已补齐：[独立审计](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/missing-replay-independent-audit-v1.md>)核对原缺块、真实重新入库及新 PID 8576 的同一 Two 身份；39 块拼接哈希等于独立媒体原件。API 与媒体均受控断开，实际 `/b` 解码；root 亲眼查看 Two 55.625/frame1335 → 97.542/frame2341。5 次 API 全部结束、0 响应体、0 媒体请求。原 Ask/Quit 自然退出 0，149 次完整零进程采样，Windows 8.0158635 秒与独立聚合单调时钟 8.015863900000113 秒。逐样本未保存单调时钟，不声称可逐条复算。
- [详情恢复实跑](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/detail-retry-api-recovery-20261123-v1/result.json>)在另一新进程先取得真实 API 断网错误，再只恢复 API 并调用原“重试”。root 亲眼查看安全错误及 Two 28.625/frame687，随后标题、两集与当前 Two 恢复，视频推进到 73.500/frame1764；媒体始终离线。原 Ask 可见，随后自然退出 0、149 完整零进程采样及双钟超过 8 秒。此处仅确认这一条详情重试恢复路线，不扩展为详情/播放器全部矩阵。
- 首页真实截图新增 RED：旧缓存两张卡仍显示，但失败区只说“1 个分类暂时无法加载 / 本次网络请求未完成”，未明确说明正在显示上次缓存且本次刷新失败。源卡片缺少重试入口的静态缺口也仍在；旧“重试分类目录”草案因可能只读已缓存分类被拒绝。后继候选正在外置准备与独立审查，尚未进入本运行包。

缓存管理、FIFO/活动块保护、播放器阶段终态与交互、普通焦点/任务栏、参考源同条件实跑，以及剩余主题/尺寸/输入矩阵仍待验证。本计划仍 proposed/实施中；用户此前清除的持续目标未重建。没有远端推送或正式发布。当前状态与构建原件统一见 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/CURRENT_STATE.json`。

### 2026-11-23 源重试、配置归属与截图后继

源卡片缺重试入口已取得实机 RED（`source-card-original-red-20261123-v1`），与首页缓存刷新失败文案一起完成源码修复。配置失效还复现出旧无版本结果、迟到成功/失败以及迟到搜索回调重新成为当前健康的问题；原 RED 日志保留。修复按配置失效时间阻断旧无版本结果，同时保留有明确配置标识的历史和新请求。延迟冷读、实际健康 JSON 持久化与正反控已覆盖。

[源与首页最终组件回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/source-home-health-final-v7.log>)共 77 项通过。此前测试卡在真实写盘收尾，以及回调内断言撞上 Flutter 调度的失败原件均保留；收尾改为绑定关闭前有界排空、读回真实 JSON，回调断言移到回调外检查全部请求，没有删减断言。分析无错误，但仍报告 142 条 warning/info，不称 lint 全净。以上修改尚未进入当前 Release v6，源重试与配置归属仍待新包实际入口验收。

截图 driver11 已经独立审查并串行执行默认不运行、错误哈希、实机正控与黑帧 RED。125% 缩放下实际窗口、位图与 PNG 同为 1600×1000，线程 DPI 已恢复、GDI 资源正常清理；root 亲眼查看完整首页四边、底栏和原 Ask 弹窗。正控自然退出；黑帧场保持 `passed=false`，仅预期负控结果为通过，原 Ask/Quit 仍自然完成。这不代表普通窗口/任务栏或全部 UI 通过。

缓存管理仍只有真实页面基线和自然退出后的磁盘快照，没有清理/取消/开关整套验收。运行中 SQLite 因实际独占锁拒绝只读快照；不得用 immutable 读绕过后冒充新鲜盘账。旧放大截图离屏黑区不能作为按钮已看见的证据。播放器慢/停滞夹具已过控制，但播放器本身三场终态路线仍待运行。全部 17 项仍为 proposed/实施中，未推送、未发布，既有被清除的持续目标未重建。

### 2026-11-23 Release 7 与来源重试实际验收后继

已完成统一应用 Release v7、核心 v3、原生输入核验 v4、暂存 v4；新 AOT 为 `5F8B4B7D7097F1F87C7C9E2767E8C5D3E54E728DFD40077B68DAB6BAAE0DA52D`，运行 manifest 为 `A5FEDC71FBCC318F6AB35D7FBFB9C7C0463C7CB8812388B2BC484CD1A3C225EA`。[独立包审计](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/release7-actual-independent-audit-fresh.md>)重算 59 个运行成员与源码/原生输入，旧 AOT 以非运行 blob 保留，可重建旧包；同类运行交付仍为 5 份。身份清单的旧 `sourceProvenanceAccepted=false` 未改写，谱系由独立构建回执证明。

[来源重试实机审计](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/source7-actual-independent-audit-new.md>)确认加载本包 18 个模块。root 亲看：首页保留两张缓存卡并明确“正在显示上次缓存，本次刷新失败”；目标卡片在 API 仍断开时重试真实失败，再只恢复 API 后从同一卡片重试原分类成功。9 次 GET 全为 API，媒体请求为 0；失败为发响应头前断连，不能改称 503。回首页后的两次详情访问与之前分类重试分开归属。当前分类变成功，历史 detail/resolve 失败及其余 12 条非 home/list 记录完整不变。自然退出后 6 个配置文件字节一致，home 只变更新时间；driver 为重走原 Ask 曾备份并移除 closeAction，不能说全程没有资料变动。

本场原 Ask/Quit 自然退出 0，150 个完整零成员样本，Windows 8.0223950 秒与聚合 monotonic 8.022393699997338 秒；fixture 也自然退出 0。step020 对“返回”role20 调用返回 S_OK 但页面未变，原件保留，实际返回由后继匿名 role43 子项和新读树确认。有限来源重试/提示恢复已验，不扩大为配置 ABA、参考源或全类型保存通过。

受控窗口工作区路线取得新的真实拒绝：[失败审计](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/workarea-real-failure-review-new.md>)确认原窗口左侧跨出所选屏幕 83 像素，`BOUNDED_WHOLE_WINDOW_SAME_MONITOR_REQUIRED` 正确拒绝；没有 SetWindowPos。默认、错误源码哈希、错误 ready 哈希和自然过期观察四项控制按预期，proposal 相关控制、fit/restore 未执行。root 亲看原首页与 Ask，客户端自然退出 0、149 个完整零样本和双钟超过 8 秒。原断言保持，不能把该失败当缓存管理按钮可见或普通焦点通过。

播放器慢输入、停滞终态与在途切集/切线继续串行实跑；缓存管理/FIFO/活动块保护、普通焦点任务栏、参考 APK、保存编辑、主题/尺寸/输入及其余本轮 diff 仍待验。计划仍 proposed/实施中，全部 17 项未完成；用户之前清除的持续目标不重建，未推送或正式发布。

### 2026-11-23 播放器实机 RED 与原生就绪续播修复

Release 7 的三场原始实机记录均已自然退出并完成原句柄、Job 双时钟排空。慢输入截图显示同一集从 11.917s/frame286 经 37.875s/frame909 到 93.042s/frame2233，取样间隔 117.2925524s；只确认所见慢缓冲和恢复，不外推全程内部期限。停滞场在 22.958s/frame551 出现“缓冲长时间没有进展”的非阻断终态，随后同集恢复到 51.417s/frame1234；服务自然 null 序列先结束，19.0701673s 后才执行 stall-off，因此不宣称人为 off 导致恢复，也仍缺同集停滞前/恢复后各连续两帧。完整证据见 [三场实机汇总](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/player-actual-state-preparation-finish-new.md>)。

在途切线实际确认 RED：同集主线 29.500s/frame708 切至 alternate 后回到 12.292s/frame295；日志先写“续播31s已生效”，但发生在新媒体请求和首帧之前。root 已亲看两张原始实机截图。旧 stall/slow 请求以 10053 不完整结束，不能算“迟到成功回调已被拒收”。[独立原件审查](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/player-inflight-actual-independent-audit-new.md>)保留该 RED，不因后来组件通过改绿。

生产修复把 native raw duration 与清单权威总时长分开：新候选退休旧续播 waiter，新的 open 重置 raw 读数；原生零时长不释放等待，完成本次 open 后的正 raw 读数才释放。清单值仍用于显示及目标夹取；seek await 后再核 token，日志改为“已发送续播请求”。原 12 秒兜底、用户主动 seek 优先级未改。原生 duration 广播没有来源 token，因此只声明已观测 open 边界，不声称任意迟到广播均可精确归属。

组件原始 [red-v4](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/resume-native-readiness-red-v4.log>)先通过无清单正控，再在 raw0/清单120s误发42s seek 处真实失败；缺库和 Flutter guarded-callback 仪器失败 v1/v2/v3 原件另存。最终 [原生事件与重试16项](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/resume-native-readiness-green-v2.log>)、[原seek入口16项](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/resume-entry-priority-full-green-v1.log>)均退出0。旧时长 suite 在修改前源码也有 DLL126 与 RemoteBridge 待清定时器失败；原件保留，其两项行为由可靠原生 mount/dispose 夹具等义补验。旧seek suite 保留业务断言，明确隔离 core 取数并先 stop/unmount 再排空；这些受控 open/seek/纹理边界不是实际解码证据。详见[最终独立审查](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/resume-final-fixture-independent-review-new.md>)。

本轮新增 diff 精确为播放器及两个测试文件，已冻结 source-inventory-v4/freeze-v5；280个 Rust 输入未变，core-reuse-v1 明确复用原 core-v3，不伪造新 Rust 构建。Release 8 构建、切线实际续播落点及相关冷/暖重开仍待后继。另发现最早 runtime-1506 使历史交付实际为6份，已提出逐成员保留 blob 再清理旧可运行目录的计划，完成前不声称数量合规。全部17项与本轮diff仍实施中；无推送、无正式发布，既有 goalId=null 不虚构完成。

### 2026-11-24 Release 8 实机后继与两项新 RED

Release 8 已完成统一构建、部署及完整成员绑定，manifest SHA `E97FAFF5864F16AA2B3156F1A467F10829E2B97F31E2D1969099DC6C47A073C2`。原 runtime-1506 的59成员已逐字节归档为可还原 blob 后移除旧可运行布局；当前为5份交付加1处编译输出，旧日志和失败原件均保留。此段更新前节“待后继”状态，不改原始记录。

真实慢源切线使用新隔离 profile `resume-release8-owned-v2`：主线画面5.292s/frame127→23.625s/frame567，切换时原请求仍未完成，新请求与旧请求重叠；alternate 等待后恢复为41.083s/frame986→57.417s/frame1378。root亲看上述原PNG，恢复先于 slow-off，不能归因于解除节流。初次 v1因自动换集且未节流时已完整下载，不能用于关闭切线 RED。见[独立运行审查](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/r8-runtime-evidence-independent-new.md>)。

同 profile自然退出后，闭进程数据库快照记录 alternate 的104/120秒。新PID从历史入口续播，首图111.167s/frame2668且媒体零回源；第二图已自动换集，不能作同集双帧。随后正常选择原集，持久缓存真图7.833s/frame188→38.625s/frame927，退出保存59秒。关闭 origin且29083无监听后再次新PID启动，历史入口却 `resume_lookup none`，继而详情网络失败，无解码；该受控缺网结果保持 RED。各客户端和origin均自然退出0，原Ask、句柄与Job双时钟排空完整。见[重启与离线原件审查](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/r8-offline-followup-audit-new.md>)。

另一个实机 RED 是 alternate 在等待目标数据期间两张画面都停在0秒/frame0且没有等待提示。修复增加按attempt/seek归属的恢复位置等待，首帧或seek回显不算完成；目标后的连续进展才解除，重复位置不续期也不抹掉已有进展，用户seek优先，真实增长的buffer end与绘图区间校验分别处理。原代码组件真实失败为 `resume-wait-ui-red-v1.log`，后继 `resume-wait-ui-green-v2.log` 的60项通过；首次green的旧人工waiter前置不完整失败原件保留，仅补足受控firstFrame/open前置，未改业务断言。seek异常终态与迟到width的审查边界仍在修订，未据组件通过关闭产品 RED。

离线入口根因已定位：历史卡有精确episodeId却只传作品ID；多线路advisory记录因原保护门而拒绝。修复传递真实点选的episode并要求其descriptor唯一，保留未指定选择时多线路拒绝及旧歧义断言。`offline-selected-history-red-v2.log` 已在原代码真实失败，v1缺原生测试环境标记只是仪器失败；`offline-selected-history-green-v1.log` 的35项通过，仍需补足明确选择在网络详情缺失/重复时的拒收边界，然后合批构建实机复验。

文本SetValue的原E_FAIL仍未关闭。固定revision隔离引擎源码已准备在外置目录；首轮换行校验失败原件保留，后继按固定Git对象精确核LF/CRLF表示，不改expected或源码。依赖/原生测试/引擎编译尚未完成。普通窗口任务栏、参考APK、输入保存、其他UI/播放器终态及FIFO活动块保护等仍按原缺口推进。计划保持proposed/实施中，全部17项与本轮diff未完整验收；不推送、不正式发布，不标目标完成。

### 2026-11-24 Release 9 离线续播与慢线路后继

Release 9 统一构建、原生输入核验 v6、暂存 v6 与绑定已完成，运行 manifest SHA `CFFB14223CDC14ABB30590157049D176C4F44C89B8AE70A823B82F3ADFBCEA9F`。本次 root 又按完整相对路径、字节数和 SHA256 核对59个实际运行成员；构建清单与运行清单的排序及额外时间元数据不同，原 audit-v1 格式断言失败另存，后继 audit-v2 比较完整成员身份，未改原清单或降低包身份条件。原 Rust 输入未变，复用既有 core；不声称重新构建 Rust。

在新 PID39244、原隔离 profile `resume-release8-owned-v2` 上，origin 保持关闭且29083无监听，历史卡片明确选择 alternate 的 Owned Slow Valid。原日志取得 `descriptor_found`、严格 `native_reopen cache_only`、59秒续播请求与真实首帧。root亲看同一测试视频65.917秒/frame1582 → 104.375秒/frame2505。右侧详情仍明确显示网络失败，不据视频可播宣称整个详情页或第17项通过。原 Ask/彻底退出自然 exit0，127个完整零成员采样，Windows8.0660301秒与聚合monotonic8.066030900000442秒；无forced cleanup、monitor或cleanup错误。详见[原件审计](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/takeover-r9-offline-and-slow-audit-v2.json>)。旧 Release8 离线 RED 保留，此处只增加精确历史选集的有限实际后继。

此前三次启动变最小化，用户已明确确认“是我最小化的，可继续验证”；原中止记录保持failed，不将它们认定为客户端自动最小化缺陷。后继 slow-v1 使用新资料与新媒体nonce，主线真实5.417秒/frame130 → 37.542秒/frame901；第6步alternate具名按钮返回S_OK，但后续图与日志仍为main，没有alternate open。第8步读取界面的helper超时，原driver保持`passed=false/forcedCleanup=true`，未完成原Ask/自然退出，不能算换线路或等待提示通过。fixture另行按其当前token自然退出0，全部handler和活动请求排空。原因尚未定论，后续须新场重验，不能只凭COM返回S_OK标动作成功。

SetText业务补丁尚未进入产品。依赖同步此前停在CIPD自更新；新诊断日志显示Go工具直接连接持续超时，而Windows启用了本地代理。仅任务进程环境新增HTTP_PROXY/HTTPS_PROXY/NO_PROXY，并只读核对原代理配置，未改变系统设置。相同固定CIPD版本自更新后继exit0，依赖下载进入ensure阶段；nohooks sync尚未完成，SDK、native RED/GREEN、匹配引擎AOT与实际全文保存重启仍待。全部17项与本轮diff继续实施中，不标目标完成，不推送或正式发布。

### 2026-11-24 Windows 工具前置与串行接续

`takeover-sync-nohooks-v4` 已自然退出1，原日志保留缺少 `git.bat` 的错误。随后执行固定版本官方 `bootstrap/win_tools.bat`，任务内 Git 2.41.0、Python 3.11.6 与生成启动器已核验；[工具回执](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/takeover-settext-win-bootstrap-verified-v1.json>) 保留输入、输出摘要及执行范围。未修改 depot 源码或共享 Git 配置。

后继 `takeover-sync-nohooks-v5` 自然退出1，原件保留 Git 创建依赖长路径失败；v6 同样退出1，原件保留半完成 checkout 的本地/未跟踪文件冲突。仅[任务进程启用 Git 长路径](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/takeover-settext-longpaths-v4-reviewed-v1.json>)，不写系统或共享 Git 配置。出错目录已完整移入[独立留档](<D:/WishProject/daidai_scripts/sourin-settext-e1/runs/takeover-packages-checkout-recovery-v1/result.json>)，关键 Git 元数据摘要一致，未执行删除、reset 或 rebase；新 v7 使用已有下载缓存继续同步，尚未完成。

已[准备绑定 v4 环境的调试构建入口](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/takeover-settext-native-debug-prepared-v2.json>)，只完成静态阅读和语法检查，尚未运行。当前测试、构建、部署、GUI 全部串行，不派子代理；同步、递归安装脚本审查与实际安装完成后，才应用任务内 SDK 和 native 测试补丁。Dart 配置生成实际调用可联网的 `pub get`，后续引擎步骤才明确使用 `--offline`，两者均绑定任务缓存；Vulkan 递归 DEPS 无额外 hook 或下一层 recursedeps。SetText RED/GREEN、匹配 AOT、真实全文保存重启及全部17项验收仍未完成。

### 2026-11-24 固定依赖和实际原生构建后继

上述“v7尚未完成”的快照已有后继：同步在03:46:22Z自然退出0。实际审计核对82个Git依赖和11个CIPD实例；harfbuzz固定对象是带注释标签，解引用后与实际提交一致，最初直接比较标签和提交的审计失败原件保留。此前过长Java文件已核对Git过滤后的blob身份，工作文件与Git blob分别外置保存。

五个runhooks步骤自然退出0；后继核对300条package root，均在隔离源码目录内，Dart配置的root均在任务Dart SDK内。DIA拷贝与安装原件SHA一致。任务内SDK常量补丁和native测试补丁已应用，生产SetText补丁仍未应用。git apply产生的测试文件仅CRLF不同，原件留档后只将这个任务文件转为候选LF，正文逐字一致。GN debug生成1476个target并自然退出0，保留一个无效Dart构建参数的原警告；ninja两个测试target正在串行构建，尚无实际COM行为RED/GREEN和新产品包验收。

第一轮ninja停在flatc链接工具读取environment.x64：setup明确写UTF-8，Python默认GBK读取失败。原日志和失败回执保留，这不是SetText行为RED。只在新的任务构建入口v3设置PYTHONUTF8=1，实际同一vpython读取控制通过；GN后继同args SHA自然退出0，新ninja-v2继续串行构建。hooks的v4环境及原回执未改。

全部17项与完整diff仍在实施中；旧失败不改绿，未推送或正式发布。

### 2026-11-24 SetText 原生 RED/GREEN 与隔离环境后继

上述 baseline Ninja 已在05:02:46Z自然退出0，实际两个测试可执行文件已核SHA。Windows注册清单取得397条；两项精确SetText测试实际运行、无跳过且都失败。root读取原XML，确认可编辑节点未公开kSetValue、真实MSAA put_accValue返回E_FAIL、embedder端投递为0。原失败回执与XML保持不变，另写[root原件审查与生产补丁回执](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/takeover-native-red-and-production-apply-v1/root-red-review.json>)。

读取有效RED后才应用生产三个文件的补丁。git apply产生的换行表示与候选不同，逐字确认正文相同并保存apply原件后，只使这三个任务文件匹配候选字节；没有调整测试断言或全局换行。相同SDK26100与PYTHONUTF8环境、完整20成员工具清单下GN和Ninja后继均自然退出0。[SetText两项GREEN](<D:/WishProject/daidai_scripts/sourin-settext-e1/runs/takeover-settext-fixed-green-v1/result.json>)通过，Windows桥接20项与公共桥接23项相邻回归全部通过、无跳过。Windows20项包含上述两项，不能相加为45个不同测试。这里只确认真实COM到原生bridge/engine proc边界，不声称Dart onChanged、原Save或重启读回已经通过。

匹配Release引擎已完成GN生成，args SHA为`9C92A21A54E1B46804540730F9691E18EC08DED2F7C38B6C8B508529F45BE8B1`。当前Ninja在独立host_release目录串行构建，包含Windows DLL、匹配gen_snapshot和local-engine实际需要的platform kernel、sky_engine及编译工具。它仍未结束；新AOT/统一运行包和真实全文保存重启均待后继。原Release9运行包保持原有身份与有限验收边界。

用户明确回复没有专用Windows会话或ARM64设备、可继续准备隔离方案。官方Emulator37.1.11在任务专属AVD下实际拒绝ARM64镜像在x86_64宿主启动，原日志/自然exit1保留，不称guest已运行。现有x86_64 TV镜像实际声明ARM64 ABI与libndk_translation转换层，已准备独立目录的候选，但仍须完成专属ADB/Job/boot及APK库装载核验，尚未执行。[隔离环境准备记录](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/advance-20261123/isolation-prep-v1/README.md>)同时保留Windows系统功能查询需要管理员权限的限制；未提权、未改系统功能、未启动Windowsguest。全部17项及本轮diff仍实施中，无推送、无正式发布或整体通过声明。

## Alternatives considered

- **只修文案与隐藏 loading**：改动小、回归面窄；但无法解决真实超时、不可操作的绑定和跨重启缓存，因此只作为对应 UI 局部工作，不代替功能闭环。
- **只增大 mpv 缓冲容量**：沿用已有接口、集成简单；但不能因此证明跨进程复用或 FIFO 管理，所以第 17 项单独设计和验收持久媒体缓存。
- **一次失败立即禁用整源**：能快速减少重复报错；但会混淆临时网络、单集/线路错误与源级失效，因此源健康与用户开关分离，退役依明确参考规则。
- **全量重写界面和播放器**：统一结构较容易；但破坏用户已认可的流畅性和交互，并扩大不必要的回归面，因此采用局部修复和共享组件收口。

## Risks

- 参考应用、插件和上游内容会变化；对照条件不一致时只报告差异，不能据一次状态码自动退役整源。
- 错误诊断与源状态需要可追溯，但不得在界面、日志或仓库中暴露凭据及完整私有播放地址。
- 缓存涉及临时地址、并发读写和异常退出；内容身份、原子入库、容量预留与活动块保护未验证前，不宣称跨重启可用。
- 新动效和更大的交互面可能扩大重建或输入回归范围；复用 token、局部状态与原 seek 契约，按受影响入口验证。
- 正常启动与防激活测试模式混用会再次造成可见性或焦点问题；两者分别验收，不通过删除任务守卫掩盖差异。

## Consequences

- 收益：17 项反馈有明确落点、顺序与验收条件，源站事实与客户端错误不再混为一谈，缓存有真实可检验的生命周期。
- 代价：持久媒体缓存是独立能力，涉及代理、索引、容量和清理；参考应用差异必须实测，不能靠截图或一次 HTTP 状态码收束。
- 范围：本计划不删除既有配置、历史、偏好或下载成品，不擅自登录、读取/导出凭据、转存、云同步或远端清理。自动化测试使用隔离数据。
- 当前客户端保持不动；任何后续启动仍遵守不动系统鼠标、不抢焦点、不切换输入桌面的要求。
- 用户批准后的实施采用互斥文件并行、公共接口先约定、整合者独立复核、共享构建/部署串行；本地可分域提交，远端推送和正式发布仍等待当次明示。所有尚未实机验证的项目保持待验证。
- 原 18+12 总目标与历史严格性能未通过结果保持原状态；本轮方案不是对完整交付的替代或通过声明。
