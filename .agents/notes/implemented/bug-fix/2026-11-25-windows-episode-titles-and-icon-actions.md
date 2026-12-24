# Agent Note: Windows 剧集源标题与图标按钮动作

Status: implemented

日期：2026-11-25

## Problem

[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 09/15 的 [v15 实际失败](../testing/2026-11-25-windows-line-failure-modal-and-pending-close.md)保留：播放器面板只显示数组序号；“关闭”提示节点 role20 的调用成功但面板仍在。

## Decision

播放器面板显示源返回的完整剧集标题，空白标题才用本线路位置兜底。长标题在正常字号下最多两行并省略，完整标题保留于唯一按钮语义节点。点击和无障碍动作都提交该格对应的 Episode，选中身份和懒构建不变。

公共 IconButton 将提示、名称、按钮角色、启用状态和 tap 动作合并为一个可访问按钮。原提示在外层、原按钮在内层，外层提示有 longPress 而没有按钮角色；新用例修复前对此失败。保留提示、指针及键盘行为，不用工具模拟关闭或删除面板。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `panel-actions-red-v16` 三个预期断言失败，保留原始日志。
- `panel-actions-green-v16` 业务断言已通过，但测试句柄在测试尾检查之后释放，最终仍 false；原件保留。修正测试用 finally 释放。
- `panel-actions-green-v16-r2` 三项 Windows 回归通过：命名按钮唯一节点及 tap/指针各一次、禁用按钮不暴露动作、乱序/长/空标题与选中集身份、原关闭回调实际卸载面板。
- `panel-controls-adjacent-v16` 27 项 Windows 本机组件相邻回归通过，含控件颜色/尺寸/禁用/焦点/指针/键盘、选择语义和剧集线路隔离。没有启动 Android/TV。

本记录是源码与组件验证；新 AOT、实际 Windows 面板关闭、标题画面验收尚待后继，不以组件卸载代替实际包结果。已完成 JS 全文保存/重开/取消和排序未重测。

## Consequences

只推进 09/15 的两个缺口。18 项整体、快速切线/解析候选、其余展示矩阵、最终真实数据普通启动继续开放；无 push/发布。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
