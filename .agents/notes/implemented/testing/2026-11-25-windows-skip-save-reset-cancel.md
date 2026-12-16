# Agent Note: Windows 片头片尾保存与重置取消

Status: implemented

日期：2026-11-25

本记录继续[非法时间后恢复编辑焦点](../bug-fix/2026-11-25-windows-skip-invalid-input-focus.md)的实际包验收；保留其原失败与组件证据，补齐保存/取消/新进程读回，并记录新发现的重置取消失败，不取代完整17项。

## Problem

本篇历史笔记的背景与问题见下文各节。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `windows-skip-save-cancel-v31.json`：v24 包原非法输入纠正、取消不写、取消后重新打开空草稿、四点输入与预览、确认保存通过。70 个实际步骤、1984 次锁定观察、原 Ask/Quit 退出 0、150 次连续 Job 零成员观察通过，无强制清理。四点为 10/50/500/550 秒；独立预览两次关闭，暂停的主播放器 34→34 秒，漂移 0ms。该记录的一个旧失败引用标签写错，`skip-save-audit-v31-erratum.json` 单独修正，原记录保留。
- `windows-skip-reset-cancel-red-v31.json`：同一隔离资料、新 PID、不 reseed，四点原弹窗读回通过；实际续播到 34 秒后自动跳片头至 50 秒。但原重置立即清掉 SQLite，取消也未恢复，业务 false 保留。17 个实际步骤、976 次锁定观察、原退出 0 和 Job 排空通过，不替代重置取消的失败。
- `skip-reset-cancel-red-v31`：真实 Windows 平台组件的原重置→取消，clearer 已被调用 1 次而应为 0，RED 原件保留。

## Remaining

重置应为草稿，确认前不写库；确认时必须支持完整四点快照中的空值，不能继续使用部分更新的 COALESCE 保留被清除的旧点。需要保留原部分更新调用语义，并验证完整保存、清空、保存失败、关闭未保存、新进程读回。其他主题/尺寸、片尾跳过和完整 17/18 项仍开放。

只测试 Windows，不 push/发布、不派代理；不操作宿主输入、焦点、安全桌面或个人资料。已通过的 JS 全文与排序不重测。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
