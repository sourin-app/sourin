# Agent Note: Windows 侧栏选集焦点下 Esc 返回

Status: implemented

## Problem

历史状态说明：源码修复、14项页面回归和静态分析通过；v111候选最小窗口明暗Esc实际后继通过。

关联 Windows 合并计划15/18，接续[焦点可见性](2026-11-29-windows-sidebar-focus-visibility.md)。证据根为外置 `windows-feedback-20261124-v1`。

v110/v303实际900×600浅色和深色窗口均完成滚轮后Tab将屏幕外选集滚入、Tab再ShiftTab回到同一集、Enter切到a27/a36且没有进入全屏。固定头部保持，真实视频继续推进。但浅色侧栏选集聚焦后Esc未返回，日志确认按键已到应用。`guest-v1/sidebar-v303-result.json`整体保持false，不覆盖旧v302中断。后续原X正常exit0，1280×800窗口、system主题和系统动画On已恢复，SQLite完整性通过，五张非播放业务表摘要不变；进度和历史随播放变化。fixture自然exit0，guest暂停。

原因：详情是PlayerPage的兄弟节点。early键盘兜底正确让位给同路由控件后，未消费的Esc没有进入播放器焦点祖先。现给详情区增加不可聚焦的Focus祖先，只在子控件未处理时，通过可选MediaDetailKeyboardSession交给原播放器Esc链。覆盖路由、输入框和播放器浮层均让位；沿用原_exitPlayer保存/退出/返回播放意图，未另建Navigator出口。布局顺序、PlayerPage GlobalKey与全屏Offstage保持。

- `sidebar-escape-red-v304`：明暗两项业务RED，真实可返回MediaPage收到Esc仍留在原页。
- `sidebar-escape-green-v304`：返回已修复，但测试把未操作时的null暂停意图误期望为false，原失败保留。
- `sidebar-escape-controls-v304`：12项既有页面场景通过；新测试的合成输入框缺少DismissIntent动作导致两项夹具失败，原件保留。
- `sidebar-escape-controls-v304-r2`：两项明暗新增场景通过，覆盖子控件优先消费、真实TextField、覆盖页面保留旧焦点、播放器浮层让位、只返回一次及原返回值。先操作原Space明确播放意图，再验证返回false。
- 以上合计14项不同页面场景通过，既有场景含Enter/Space/小键盘Enter、视频Space/Enter、全屏保留详情焦点下Esc、详情State和9种布局。测试使用原MediaPage/PlayerPage/DetailPage，合成transport并跳过媒体打开，不能代替候选实播。
- `sidebar-escape-analysis-v304`：前后28条既有诊断，无新增；分析后仅挪回原方法文档注释，无语义变化。

`guest-v1/sidebar-escape-v305-result.json`记录v111实际后继通过：900×600浅色与深色分别暂停在132/186秒，Tab使a27完整滚入侧栏，再按Esc均返回首页。v303原失败保留。原X正常exit0，窗口恢复1280×800、主题恢复system、系统动画保持On；SQLite完整性通过、七表计数保持，五张非播放表摘要不变，播放进度与历史按操作变化。fixture自然exit0，guest暂停。

v111新AOT构建通过，67个运行文件与ZIP逐SHA一致，相对v110仅app.so变化。ZIP SHA256为`53A170ECE144550722887D174C7CB9F23EAE0C624A3BB53BF8DDB776D6785B7D`。本地候选未发布。

v303/v305 fixture把500集别名映射到合成无音轨视频，不证明夸克或声音。v305只接续侧栏Esc，不替代完整键盘、性能或高分辨率旧帧矩阵；完整15以及02/07/14/18继续开放。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
