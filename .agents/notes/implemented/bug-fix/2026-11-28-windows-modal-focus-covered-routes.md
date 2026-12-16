# Agent Note: Windows 弹窗排除被遮挡页面的键盘焦点

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)15、18；接续[连续弹窗键盘取证](../testing/2026-11-26-windows-keyboard-diagnostics.md)。

## Problem

v99 隔离 Windows 从设置进入外观：首次浅色和首次深色关闭弹窗 Esc 成功，再次打开深色弹窗后焦点先落入弹窗，随后移到背后的 SettingsEntryRow。Tab 继续移动背后控件，Esc 到达 Dart 的 early/late 阶段但不能取消。原测试使用核心失败页并直接 push 外观页，没有真实设置页留在后面，因此漏掉该问题。

## Decision

自动导航候选只接纳当前路由里的控件。旧路由即使仍有存活的焦点节点和布局，也不能被延后的自动选焦点逻辑选中。保留既有弹窗作用域、取消快捷键和原生窗口行为。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `keyboard-actual-v240/result.json` 保留 v99 实际失败，包含截图和原生/Dart日志；鼠标取消后恢复 system/quit，经原 X 正常退出0。七张业务表逐摘要不变；健康记录、书架缓存和偏好文件变化，不能声称资料逐字节相同。quit 同时恢复了 v64 中断前原有关闭偏好。
- `dialog-covered-route-red-v241`、r2、r3 是测试定位/核心失败夹具错误，均保留；r4 使用正常应用壳、真实设置和外观入口，四轮焦点结果 `[true,false,false,false]`，确认为业务 RED。
- 修复后同一路径四轮 Esc 通过；`dialog-covered-route-regression-v241` 共29项通过，包括延后帧、Tab/Shift+Tab/Enter取消、信息弹窗、标题栏、路由返回及方向键导航。
- `modal-focus-analysis-v241` 与冻结源码相比均有2条既有诊断，无新增。补丁空白检查通过。

## Consequences

需要 v100 匹配 AOT 在原隔离 Windows 重新走连续弹窗和信息弹窗。组件通过不替代实际键盘验收，完整15、18继续开放。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
