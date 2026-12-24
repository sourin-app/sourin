# Agent Note: 备份预览可选登录态与 WebDAV 连接 Toast

Status: implemented

## Problem

备份页打开时调用 Rust `backup_preview`，该命令没有 `credentials` 字段。Dart 共用检视模型却对它执行必填对象解析，导致用户没有选择文件就看到“期望对象，实际收到 null”。片头片尾数量也误读蛇形键，实际核心输出为 `skipMarkers`，因此已有数据被显示为 0。

WebDAV 测试连接的成功与失败写入面板内联文本，用户不易发现结果，且失败展示原始异常类名。

## Decision

`BackupPreview.fromJson` 仅对明确可选的 `credentials` 使用 `jmapOrNull`，缺失或 null 表示没有登录态；错误类型仍抛出异常，`counts` 仍是必填对象。加密备份的登录态元信息保持原契约。数量摘要优先读取实际 `skipMarkers`，兼容旧 `skip_markers`。

`SyncPanel._testSync` 清除旧面板提示，使用统一 `showAppToast` 显示结果。错误通过 `userErrorText` 取得可读原因；测试中重复点击不再启动第二次请求，面板销毁后的迟到结果不弹提示。

本决定落实[Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)的 05、06 的源码修复，补充[既有 Toast 运行证据](../testing/2026-10-21-cs1-evidence-widget-render.md)，不取代其历史结果。连接按钮以外的同步动作继续保留各自摘要。

## Alternatives considered

- 为整个预览返回补空对象可以避免异常，但会掩盖必填返回故障；仅容忍有明确契约的可选字段。
- 继续内联保留测试结果方便回看，但违背用户要求并改变控件布局；测试结果使用全局 Toast。

## Consequences

未选择文件时可以显示本机实际数据数量，不调用文件检视或导入。连接结果采用既有 Miuix 提示与隐私处理。

组件验证不代表 Windows 新包或真实 WebDAV 服务已完成验收；错误账号、目录、超时、合法 ZIP 导入和取消仍需要新包实测。

## Verification

`test/feedback_backup_preview_and_webdav_toast_test.dart` 8 项覆盖原生字段形状、null 与错误类型、加密信息、实际面板初始化、成功/失败 Toast 位置及迟到结果。原代码 5 项失败；修正可选字段后数量用例继续失败；对应修复后 8 项通过。

相邻 Toast 样式、生命周期和宿主检查合计 18 项通过。旧宿主静态检查对格式化换行误报，调整为允许空白的匹配，产品宿主结构保持原实现。

脱敏证据保存在 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/` 的 `backup-toast-red-v1`、`backup-toast-count-red-v2`、`backup-toast-green-v1`、`backup-toast-adjacent-v1` 和 `backup-toast-adjacent-green-v2`；各运行保留源码摘要、日志和自然终态。
