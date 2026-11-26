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

关闭选择 Esc 的源码修复与组件回归通过，新 Windows 包实际验收继续。v62 深色请求记录 Esc/Tab 无响应在真实源页组件测试中未复现，根因未定，不能声称本修复已经解决；完整 15、18 继续开放。
