# Agent Note: Windows 播放页详情区操作反馈

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)06、15；[Toast 入口覆盖](../testing/2026-11-28-windows-toast-entry-coverage.md)。

## Problem

播放页嵌入的 DetailPage 收藏和追更失败时直接拼接异常，SQLite 占用会显示类名和 database is locked。退出动画或被另一页覆盖期间详情区仍 mounted，成功和失败提示会串到下一页。生产调用点是 MediaPage 内的详情区，不存在另一个待验的独立详情入口；v50 正常收藏证据继续沿用。

## Decision

收藏、追更使用统一错误显示入口，未知错误分别给出原按钮可重试的短提示。已确认的本地“写入收藏失败: database is locked”映射为“数据暂时忙，请稍后重试”，完整异常保留日志。详情区仅在所在路由仍为当前页时显示 Toast；后台结果仍按原规则同步或回滚按钮状态，不改变收藏与追更的独立存储语义。

## Verification

- `windows_detail_action_feedback_test.dart` 使用真实嵌入详情区、原按钮、Navigator 和 ToastHost，只替换异步核心传输。修改前14个业务 RED：四个开启/关闭数据库忙、八个离页/覆盖时成功/失败，以及两个未知异常。
- 修复后14项全部通过；失败回滚、另一状态保持、原按钮同参数重试成功，覆盖页返回后能看到实际结果。数据库错误2项、详情线路同步18项和 Toast 接线/真实弹窗15项通过，共49个不同场景；源码接线检查不当作实际页面验收。
- 首轮后继因漏导入而编译失败，r2 为48通过/1旧 mounted 文本扫描失败，均保留。mounted 和路由检查分成两条后，r3 的29项通过。分析首轮新测试缺少花括号，修正后与基线均5条既有诊断，无新增。
- 旧全局文案扫描仍在未改的 backup_panel.dart 报“期待4次、实际3次”；本次详情区异常拼接预算按实际从2降至0，不能把该全局扫描称为通过。
- 新 Windows AOT 与实际数据库忙/原重试、离页反馈仍待后继包验证；本条实现记录不关闭完整06/15。

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。记录 `detail-action-feedback-red-v203`、`detail-action-feedback-green-v204`、`detail-action-feedback-green-v204-r2`、`detail-action-feedback-green-v204-r3`、`detail-feedback-analysis-v204-r2/result.json`、`detail-error-gate-v204`。

## Alternatives considered

只检查 mounted 无法阻止退出动画中的串页。停止后台结果同步会使返回详情区后状态不准确；因此仅限制提示显示，并保持原同步/回滚和重试行为。

## Consequences

源码修复和针对性验证完成；实际 Windows 后继继续。正常收藏不重复验收，原失败记录保持，不涉及 Android/TV、个人资料、推送或发布。
