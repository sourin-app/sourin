# Agent Note: Windows 信息弹窗初始键盘焦点

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)15；接续[实际目录与键盘失败](../testing/2026-11-26-windows-home-late-directory.md)。

## Problem

v61实际源请求记录弹窗没有自动聚焦输入框。Esc未关闭，Tab继续选择标题栏最小化/最大化。原组件键盘测试有autofocus输入框，无法覆盖信息弹窗。新的真实路由测试还发现忙碌弹窗未接住Esc时，默认路由关闭行为可绕过closeEnabled。

## Decision

原AppMiuixDialogHost的闭环FocusScope启用autofocus。没有输入控件请求焦点时，作用域接住Esc并让Tab从弹窗内部开始；现有输入框autofocus仍优先选择输入框。没有额外全局键盘钩子或原生窗口激活。

## Verification

证据根为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `dialog-caption-red-v78`保留初次测试清理问题；后继使用TargetPlatformVariant明确Windows。`dialog-caption-red-v78-r2`两项不恰当的标题栏返回期待保留；实际路由应恢复可用焦点，不强求模拟标题栏。
- `dialog-caption-business-red-v78`保留三项业务RED：明暗信息弹窗焦点不在弹窗内、忙碌弹窗被Esc关闭。没有把测试工具问题算成业务复现。
- `dialog-caption-production-v78`共15项通过，包括实际SourinApp标题栏让出焦点/关闭后恢复、明暗Esc/正反Tab/Enter、忙碌阻止关闭、输入autofocus与草稿、忙碌切换不销毁草稿及既有路由布局。
- `dialog-caption-analysis-v78.log`静态分析无诊断；格式与diff检查通过。

## Alternatives considered

不把关闭快捷键移到全局，不靠强制原生窗口聚焦。旧作用域已具备闭环遍历，仅缺进入该作用域的初始焦点。

## Consequences

v62 实际浅色请求记录 Esc、Tab、Shift+Tab、Enter 通过。切深色并经关闭选择弹窗取消返回后，深色请求记录 Esc/Tab 无响应，关闭重开仍复现；实际失败与守卫拒绝全部保留于 `dialog-actual-v79/result.json`。关闭选择的 Esc 也失败，另由[专门修复](2026-11-26-windows-close-dialog-escape.md)处理。

本轮 40 次实际操作，最终原 X 正常退出 0，七表与原 JS 不变；偏好已在 UI 恢复 system/quit，但文件非逐字相同。后继真实应用壳与真实源管理页的连续导航组件测试未复现深色信息弹窗问题，仍需原生输入与焦点核查。不能将浅色有限通过计为完整 15/18 通过。
