# Agent Note: Windows 时间纠正的原生拒绝证据

Status: implemented

日期：2026-11-25

## Problem

[合并计划17](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)的新包v22已实际显示四个单行预览按钮与独立预览首帧。原时间框输入1:60、点击原应用按钮后明确显示“分、秒应介于 00 到 59”；随后原MSAA SetValue被E_FAIL拒绝。v27和不带末尾换行的v28均在step016复现，不能把纠正/保存/取消/重开算作通过。

## Decision

保留两轮原false、步骤、截图与日志。原Ask/Quit均自然退出0，Job排空，无强制清理；两份夹具自然退出。v27退出后的只读skip_markers查询为空，但没有执行取消，不能据此声称取消验收通过。

真实showAppDialog路由、原语义应用按钮、原setText动作的组件后继1项通过，尚不能认定产品焦点丢失。现有默认关闭的隔离截图回执增加有界只读编辑节点元数据：id、聚焦、只读及setText/tap动作；不记录标签或输入内容，不启用语义、不移动焦点。新AOT实际后继将核对Dart动作与原生拒绝的分歧，再决定修复位置。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `windows-skip-invalid-correction-v27.json`：15步通过、16步失败；输入框原生聚焦标记仍存在，正常退出、空Job、空skip表已核对。
- `windows-skip-correction-no-newline-v28.json`：新隔离资料和无换行输入仍同一步E_FAIL；原失败保留。首次读取发生在ready发布前，没有发出命令；工具失败日志另行保留，后继实际读取成功。
- `skip-error-correction-observe-v28`：原路由输入非法时间→原语义应用→纠正→应用返回10秒，1项组件通过，非原生验收。
- `skip-capture-diagnostic-v29`与`r2`：各3项截图回归通过，r2真实EditableText验证聚焦/原setText并确认回执不含输入内容。首轮未覆盖编辑节点，后继补齐，没有追认原生纠正通过。

## Consequences

仅Windows，不push/发布、不派代理。完整17、18与真实数据普通启动继续开放，已通过JS保存/重开/取消与排序不重测。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
