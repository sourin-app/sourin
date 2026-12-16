# Agent Note: Windows 关闭选择弹窗的 Esc 取消

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)15、18；[信息弹窗初始焦点](2026-11-26-windows-dialog-initial-focus.md)。

## Problem

v62 实际关闭选择弹窗已经取得焦点，Tab、Shift+Tab 和 Enter 可以取消，但 Esc 没有关闭。原路由设置 barrierDismissible=false，同时阻止了默认 Esc；点击遮罩不应关闭的原规则需要保留。

## Decision

只在 AppTray 的关闭选择弹窗添加 Esc 快捷键，调用与原“取消”相同的 Navigator.pop，不记忆关闭选择，也不隐藏或退出窗口。保留遮罩不可关闭。

## Verification

证据根为 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `dialog-actual-v79/result.json` 保留 v62 两项真实失败，正常退出码 0；七张业务表不变。偏好文件字节有变化，UI 已恢复 system/quit，不能表述为偏好逐字不变。
- `dialog-navigation-red-v79` 的明暗真实应用壳用例复现 Esc 无效。
- `dialog-close-green-v79` 首测有 RemoteBridge 单例计时器残留，原失败保留；后继清理单例轮询。
- `dialog-source-production-v79` 共 13 项通过：明暗关闭弹窗 Esc 取消、遮罩不关闭、关闭行为保持 ask，以及真实应用壳→切深色→关闭弹窗键盘取消→源管理页→请求记录反复打开的键盘流程，相邻关闭设置、焦点与播放器关闭回归。
- 静态分析与已冻结的 v62 源码相比，均为两条既有 notifyListeners 可见性警告，未新增；格式和 diff 检查通过。测试通过后仅删除三个未使用 import。

## Consequences

v63 实际首次浅色关闭弹窗 Esc 取消通过；切深色后 Esc/Tab 失败，切回 system 浅色仍失败，因此问题不能归为深色专属。`dialog-actual-v80/result.json` 与全部截图/守卫拒绝原件保留。只读原生诊断确认前台属于产品、焦点为 FLUTTERVIEW、原生子窗口收到按键，但尚未证明 Dart 的焦点链收到。鼠标取消、恢复 system/quit、原 X 正常退出码 0，七张业务表及本轮 ui-prefs.json 字节不变。

`dialog-repeat-sequence-v80` 首轮未模拟原生 window_manager 关闭回调，是夹具失败；补齐后 `dialog-repeat-sequence-v80-r2` 四项通过，仍未复现实际失败。后继增加默认关闭的 Windows 控制键诊断开关 `SOURIN_KEYBOARD_DIAGNOSTICS=1`，只记录控制键阶段、匿名焦点节点和 widget 类型，不记录字母、文本值或标签，不修改焦点，最多 400 行。完整 15、18 继续开放。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
