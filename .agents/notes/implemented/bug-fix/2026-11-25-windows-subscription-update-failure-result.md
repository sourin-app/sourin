# Agent Note: 聚合订阅更新失败结果显示

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第 03 项；[受管子源更新提示](2026-11-25-windows-managed-source-update-hint.md)保留先前入口与状态证据。

## Problem

v38 实际 Windows 原“应用更新”遇到已有子源分类接口 HTTP 404，父订阅正确记录失败，弹窗却显示“远端与本地一致，没有改动”。`updated` 表示本地有没有变更，不表示请求有没有失败；原结果组件提前返回并隐藏 `failed`。部分成功时标题也只显示“已更新”，接受配置但探测失败的 `probeFailed` 没有穿过 Dart 模型。

## Decision

结果组件同时读取实际变更与失败信息。没有应用任何变更时显示“更新失败”，已应用部分内容时显示“部分更新失败”。未能应用的源与已经保存配置但可用性检查失败的源分开说明，逐项显示名称与现有 `SourceFailure` 提取的安全原因。HTTP 状态保留，原 URL、查询凭据与认证头不进入提示。

成功更新、无变化、直播归属、未持久化配置与更新时间保存警告继续使用原结果路径。父订阅身份、请求、写入和开关规则不变。

## Alternatives considered

- 只改变结果标题仍会在 `updated=false` 时丢失失败列表，也不能显示接受配置后的探测失败。
- 原样展示错误可保留详情，但会把请求地址和凭据带入页面；复用现有安全原因提取。

## Consequences

用户可以分清没有新内容与更新没有成功。模型新增两个可选原因字段以兼容旧返回；此修复不改变源可用性或自动重试策略。

## Verification

v38 隔离资料中两个父订阅同名、同主地址但使用各自备用地址。实际核心更新 Beta，不访问 Alpha 备用地址、不改变 Alpha，Beta 禁用保持；新增一个有效源与一个旧源失败后，父状态失败且新进程保持。证据为外置 `windows-feedback-20261124-v1/parent-isolation-matrix-v38/` 和 `parent-isolation-reopen-v38/`。

原客户端按实际父选项只显示 Beta 两个子源，原更新入口复现上述错误。17 个业务步骤与原 Ask/Quit 自然 exit0、145 次 Job 连续零成员 8.025 秒通过；整体业务 false 保留在 `parent-isolation-actual-v38/result.json`。840 产品源码与67包成员、ZIP SHA核对通过。审计首次误要求失败尝试时间也不变，原脚本及 `parent-isolation-audit-clock-v38.json` 保留；后继只允许 Beta 两个子源的尝试时间推进，其余配置、身份、开关与 Alpha 不变。

3 项真实组件原 RED 保留，修复后连同父订阅入口、clock 与既有订阅回归共34项 Windows 测试通过：`parent-failure-red-v39`、`parent-failure-green-v39`。新包与实际失败/部分失败后继尚待验收，03 与完整18保持开放。

针对性静态分析与原 HEAD 对照均为90条诊断，新增0；笔记总门禁仍有39条既有格式问题，新增0。原日志与对照记录保留，不称全绿。

v40 实际后继通过：同一原隔离资料、相同父身份和地址，没有重置数据。旧源 HTTP404 时原弹窗显示“更新失败”与源名/HTTP404；另加一个有效源后原操作显示“部分更新失败”和“新增1”，关闭后出现第三个 Beta 子源。Alpha 完全不变、原 Beta 禁用保持、失败旧接口没有覆盖可用配置。21业务步、原 Ask/Quit 自然exit0、147次Job零成员持续8.003秒及840源码/67成员/ZIP核对通过。原v38业务false保留，汇总为 `source-cards-parent-actual-v40/result.json`。受管脚本/接受配置后探测失败的实际矩阵及完整03/18继续。

v40 [接受配置后的探测失败后继](../testing/2026-11-25-windows-parent-config-probe-failure.md)已通过：原页面显示已保存配置但可用性检查失败，新进程确认 ext revision 更新与身份/开关/顺序/历史保持。原生 TVBox 更新不生成 JS，独立 JS 文件 SHA 保持；不把不支持的外部脚本记为通过。17步、自然exit0、146次Job零成员及源码/包核对通过。完整03覆盖审计与18继续。
