# Agent Note: 普通首显任务栏与标题栏焦点意图分离

Status: implemented

适用：2026-11-21，基线 74a3b6e 的反馈 01/02 源码候选；新原生包与普通启动实机验收仍由集成方持有。

## Problem

ShellPage 的 primeFocusSoon 和路由 FocusPrimingObserver 依几何为真实控件种焦点；标题栏最小化按钮是最上方的第一个候选。兼容层 IconButton 的 FocusableActionDetector 在 traditional 模式下画 primary 色边框，且该模式包含桌面鼠标，不代表用户已进行键盘选择。这是源码可重建的默认焦点链，不把当前运行客户端的截图或焦点归因冒充本次实测。

普通启动还有三条激活路径：Dart show/focus、runner 首帧 Show，以及隐藏阶段 SetChildContent 的 SetFocus。window_manager 0.5.2 虽接受 Dart show(inactive:) 参数，Windows Show 实现仍固定 SW_SHOW 和 SetForegroundWindow，单改参数不足以实现非激活首显。任务窗口的 NO_ACTIVATE 样式与普通任务栏入口也需要分开。

## Decision

- 桌面根 `/` 的 PageRouteBuilder 显式 requestFocus:false，由既有 primeFocusSoon/FocusPrimingObserver 为真实叶子设置初始焦点；其它路由与非桌面仍走框架默认 requestFocus。根 Route.didAdd 的延后回调不会再把已经种好的 Navigator 外标题栏焦点重新停到空 ModalScope。primeFocusSoon 在既有首帧回调中先通过框架公开的 applyFocusChangesIfNeeded 结清 WidgetsApp/Navigator 独立排队的 autofocus，再使用原几何候选播种。叶子判据保持原样，已被用户选中的真实叶子仍走原守卫。不新增计时器、排帧重试或 SDK 修改。标题栏三按钮保持真实焦点与空间导航 seed，局部观察 HardwareKeyboard 与 pointer router；桌面首个输入前不画焦点框，键盘/方向/Select 恢复可见提示，指针输入隐藏提示而不取消焦点。TV 保留初始键盘意图。原 Miuix 按钮、hover/按压、尺寸、点击回调及 Enter/Space/Select 保留；每按钮只有一个可达焦点与快捷键所有者，两个观察器配对注销。其它控件和全局 highlightStrategy 不变。
- Windows 的启动调用在 bounds restore 后走 runner 自有 sourin/window_startup / showInactive（无参数）。通道 handler 与原首帧回调共用 Win32Window::Show：SW_SHOWNOACTIVATE 且 iconic 时不恢复。普通新建主 HWND 显式 WS_EX_APPWINDOW；任务分支保留零基础扩展样式，由原包装层添加 NO_ACTIVATE。插件 setBounds 在尺寸/居中/还原阶段使用不带 NOACTIVATE 的 SetWindowPos，故 WndProc 在分派插件前只给首次显示准备期的 WM_WINDOWPOSCHANGING 补 SWP_NOACTIVATE，不改坐标/尺寸/z-order；Show 尝试结束或用户 WA_ACTIVE 后释放该阶段，Create 重置。隐藏阶段仅在主 HWND 已为前台时传递 child focus；WM_ACTIVATE 仅在 WA_ACTIVE/WA_CLICKACTIVE 且 child 为本进程合法子窗时传递，WA_INACTIVE 不回夺焦点，任务守卫仍拦截 task 的 SetFocus。
- 非 Windows 的原 show/focus 和异常传播契约保留，托盘及已有实例的用户恢复入口保持原语义。Windows 通道失败只记录原显示错误，不回退到会激活的插件。
- run_client 普通与 Dev 启动在实际子启动范围内暂清 SOURIN_TASK_NO_ACTIVATE，finally 还原调用方原值；不读取或改动其它环境策略。普通入口不按进程名关客户端，由既有 mutex 处理 handoff；自然 exit 0 不被当成启动崩溃，非零早退仍报错。Dev 的隔离目录与播种契约保持原样，本次未执行它。

## Existing decisions audited

- proposed：[17 项计划](../../proposed/feature/2026-11-21-client-feedback-17-items.md)的 01/02 为本次归属；03–17 不在此决定内。计划、总验收文档不由本任务改写。
- implemented：[任务非激活显示](2026-11-16-task-noactivate-window-show.md)中普通首次显示继续 SW_SHOWNORMAL 的旧默认，被本次明确的普通首次非激活需求替换；任务 guard 本身继续有效。
- implemented：[已有实例边界](2026-11-18-task-noactivate-existing-instance.md)与[窗口安全/同包边界](2026-11-18-task-window-safety-and-package-acceptance.md)部分重叠，保留任务碰到已有 mutex 的早退、所有权/last-error、iconic、插件守卫与历史证据；不删除、归档或覆盖它们。
- rejected：在该生命周期按 NO_ACTIVATE、任务栏、默认焦点、正常启动检索无同一决定命中。GLPB 与历史 seek 的验证范围不转移到本候选。

## Alternatives considered

- 只用成熟插件的 show(inactive:true) 改动最小，但当前 Windows 实现忽略该参数且会 restore iconic，故使用小型自有启动通道，不改共享包或 SDK。
- 删除启动 prime 或让标题栏不可聚焦能直接消除边框，但会破坏键盘/TV seed、Tab 和可达性，故只分离提示意图。全局强制 touch 模式易实现，但会波及其它控件，故限制在标题栏。
- 仅给最小化按钮 autofocus 能复用框架声明式播种，改动局部，但 WidgetsApp/Navigator 在嵌套 scope 中独立排队的 autofocus 仍能覆盖它，原断言实跑仍红，因此不把该声明视为闭环。持续补帧或重复播种可碰到较晚窗口，但扩大启动调度且掩盖结构节点判据；当前在既有回调中先结清队列并校验真实候选。
- 普通入口沿用任务 NO_ACTIVATE 能复用强守卫，但混淆用户任务栏与测试隔离；普通入口明确普通样式，任务守卫保持独立。
- 按名关闭已有客户端能强制新包出现，但丢失当前会话并越过单实例契约，故保留已有窗口；运行旧任务包的实例不会因源码修改自动获得新样式，关闭或换包须由集成方协调用户。

## Verification

新增 test/zz_feedback_window_startup_test.dart 通过真实 SourinApp 错误页、实际 primaryFocus 与 RenderDecoratedBox 观察冷启/Tab/反向 Tab/三种确认键/鼠标与释放；showDesktopWindowForTest 只转调真实私有 helper，两个通道均 mock，不运行 main、真实窗口、核心或用户数据。集成方首轮 headless UI v2 已实跑：两个通道 case 通过，原有明暗标题栏 hover/click 两例通过；新增明暗 caption 两例在首个 primaryFocus 所有权断言失败，后续键盘断言尚未到达。保留首红，不把无默认框或源级检查当成焦点可达性通过。测试的 true 期望不变，并在失败原因中附完整实际焦点树、context 与祖先 keys。重启后窄例 v4 自然 exit 1，实际 primary 是 ModalScope；View Scope 的 focusedChildren 保留了先前可聚焦 caption 叶子，其内层 ExcludeFocus 仅禁后代。这支持待提交 route autofocus 覆盖 post-frame seed 的来源，而非标题栏焦点被删除。v5 仍红，v6 的实际转换明确为 postFrame 中首 caption 已获 PRIMARY、prime 返回 false 正确保留该真实叶子，随后 idle 又变成 ModalScope。SDK Route.didAdd 在异步 gap 后请求导航 scope；这否定了“单次 flush 现有队列即可修复”的候选，该候选与临时生产 assert 日志均撤回。根 requestFocus:false 只消除 Route.didAdd 的延后请求；WidgetsApp 的 Navigator Scope 与 Navigator 本身仍各有独立 autofocus，首帧最小化按钮 autofocus 也没有解决嵌套 scope 的请求顺序。续接阶段重新实跑原窄例 exit 1，实际焦点是 skipTraversal=true 的 Navigator，而非 ModalScope。当前候选保留根路由策略，仅在原 primeFocusSoon 回调中结清排队请求。这个组合与此前单独 flush 的失败条件不同，不据旧失败推断新组合有效。原窗口套件全部 true 断言未改，明暗焦点、Tab/反向 Tab、Enter/Space/Select、鼠标提示与桌面/TV 方向键 4 项通过；连同旧标题栏及真实 TV 回归共 19 项通过、exit 0。另跑空间导航真实路径组合为 23 通过、1 失败：④-D 找不到 shell-nav-home；保留失败并单独对照本阶段起始源码，未改测试或跳过。静态分析 exit 2，报告本文件既有的 _screenHeight unused_element 与 animation unnecessary_import，未清理无关项。隔离源码快照中原明暗 caption 两项通过；撤去 applyFocusChangesIfNeeded 后两项均在真实 Navigator 焦点身份断言变红、exit 1。额外的 skipTraversal 守卫撤销后仍为绿，反证了它对本故障的必要性，因此本阶段去掉该扩展，只保留焦点队列结清；基于阶段起始 spatial_nav 源码重跑④-D 同样因缺 shell-nav-home 失败。故障注入初次夹具缺 package_graph.json 仅是工具错误，不计为红度证明。以上仅为组件及源码分析，不是实机验收；中断的旧组合 job 不算诊断通过。

已执行的轻量脚本只解析 run_client AST，并从真实两个 try/finally 语句块提取源码，用假的 Start-Process/Flutter 函数验证子环境和调用方还原；16 个普通/Dev、空值/0/1/长值、成功/抛错组合通过，完整启动脚本未执行。两个内存撤销对照实际分别触发 CHILD_TASK_FLAG_NOT_CLEARED 与 CALLER_TASK_FLAG_NOT_RESTORED。另对真实 Win32Window::Show、原 task ShowWindow/SetFocus 包装、首显前位置消息、普通扩展样式及 WM_ACTIVATE 合法 child 分支做受限语句块转译，用假的 WinAPI 执行 129 个组合；四种内存撤销（激活 show、恢复 iconic、丢失首显前 NOACTIVATE、WA_INACTIVE 回夺焦点）均触发断言失败。这个门只证明源码控制流，不是 C++ 编译或真实窗口行为。固定 Dart 仅格式化自有两个文件，exit 0；补丁空白检查 exit 0。脚本与日志在任务外部角色目录，非产品运行证据。

## Current integrated regression evidence

The resumed root run confirms the old spatial-navigation ④-D failure is a
retired-rail fixture mismatch: the current Shell renders MiuixGlassNavigationBar,
and the real topmost focus candidate is the core-error retry OutlinedButton.
The fixture now identifies that actual button, preserves the original non-scope,
requestable focus, excluded-descendant leaf checks, exact topmost geometry,
positive dimensions and no-repriming identity assertions, then checks separate
Down to the actual home control and Right to the adjacent live control. No
production navigation code or true expectation is removed to obtain this result.
The targeted case passes; the combined current-feedback, quick-panel, old-window
and full real-path navigation run passes 161 cases serially in an isolated data
directory. The original stale-key failure remains retained, but is not called a
behavioral fault-injection RED. Ordinary startup, physical inputs and current
product UI acceptance remain distinct from these component results.

The current production shell.dart AOT, Windows runner and Rust core are rebuilt
and staged as one 59-member runtime. A first task-mode owned-window probe exits
naturally with an empty Job and reports success, but the root directly inspects
its startup PNG and finds an entirely black frame; the later original Ask/Quit
PNG is legible. The startup image is rejected. Core/tray logs plus HWND visibility
are bootstrap facts, not proof of a rendered UI. The raw success JSON and both
images remain as evidence of this capture-gate defect; ordinary-startup and full
feedback acceptance are not promoted. The next capture gate requires current
named production navigation semantics before capture and rejects exact uniform
RGB while ignoring alpha, with explicit black-frame fault injection.

The first v2 run stops in an owned helper Job-image query before capture; it is
retained as a tool/lifecycle failure, not as the intended RGB RED. The unchanged
fresh-directory retry reaches real nonuniform GDI pixels, explicitly injects
black RGB with alpha 255 into the capture buffer and rejects the image. Its PNG
SHA matches the earlier rejected black startup image. The script exits 1 while
the original Ask/Quit still produces natural application exit 0, the actual Job
remains empty for more than eight seconds and no forced cleanup occurs. Thus
the visual gate, not an unrelated process failure, is demonstrated to turn red.

The unchanged non-injected v2 then passes the same current runtime: exact home
navigation semantics are present, both RGB frames are nonuniform, original
Ask/Quit yields natural exit 0, the Job is observed empty for 8.016 seconds and
there is no forced cleanup or window-monitor error. The root directly inspects
both PNGs: task-mode startup renders the light shell, a readable source-request
failure/retry card, refresh action and bottom navigation without a visible
default blue caption ring; the original Ask/Quit dialog is readable and not
obviously clipped. This accepts only task-mode rendered-window/capture/quit
subpaths. It does not accept ordinary taskbar behavior, real catalog success,
physical input, player controls or persistent media decoding.

## Consequences

收益是普通首显可见性、任务隔离与可访问键盘提示各有独立入口；代价是极小的原生通道及标题栏事件观察器。无新依赖、偏好格式或跨层数据变更；seek、播放取消、真实库、凭据与正在运行的客户端不参与本次修改。

验收边界：源码、格式及提取语句块检查不是 Win32 编译或任务栏/焦点实机通过。新原生 runner 与新 AOT 必须同包部署；普通冷启动/不抢焦点/任务栏、用户最小化、托盘恢复、已有实例，以及显式任务 NO_ACTIVATE 与 iconic 分支均需集成方在授权隔离会话核验。若后续插件提供有证据的 Windows inactive show，可重评移除自有通道；不得以放宽 guard、删断言或跳过测试代替证明。
