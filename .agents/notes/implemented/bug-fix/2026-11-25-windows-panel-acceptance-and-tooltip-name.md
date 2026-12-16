# Agent Note: Windows 面板实际验收与提示重复名称修复

Status: implemented

日期：2026-11-25

## Problem

[剧集源标题与按钮动作修复](2026-11-25-windows-episode-titles-and-icon-actions.md)的 v13 包仍需实际 Windows 验收。本记录接续该文与 [v15 关闭失败](../testing/2026-11-25-windows-line-failure-modal-and-pending-close.md)，保留所有原件。

## Decision

沿用带 lease、身份、Job 与原 Ask/Quit 守卫的独立 Windows desktop；fresh `w24-panel-v16` 资料与唯一凭据命名空间，宿主锁屏期间运行，不注入宿主输入、抢焦点、切桌面或恢复窗口。本机合成媒体仅用于页面与线路行为，不代替真实网盘/声音验收。

## Verification

v13 实际 15 步通过：A 初始播放 → B 断连终态 → 原线路面板打开 → B 第2/1/3集源标题正确、原第1集高亮 → 原 Close 按钮关闭 → 原线路入口重新打开 → 原 A 按钮恢复实际媒体 → 播放中原 Close 再次关闭。三张实际图已查看，末图媒体时间 87.833 秒；失败页与播放页面板均真实消失。app/driver exit0、原 Ask/Quit、稳定 Job 零成员、wrapper 完成，本机服务自然退出；1350 次宿主锁屏观察。

汇总 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-panel-title-close-v16.json`。原 v15 role20 “关闭” S_OK 但面板不消失的失败保持 false，不因后继通过改写。

实际 v13 按钮已是 role43，但名称为“关闭. 关闭”。Windows 把语义 label 和 tooltip 串在一起。新 `icon-tooltip-duplicate-red-v17` 用例确实因 tooltip 重复失败；IconButton 现在保留自己的完整 label，Tooltip 只在此入口不重复输出提示语义，视觉悬浮/焦点提示仍保留。公共 Tooltip 其他入口默认语义不变。

`icon-tooltip-duplicate-green-v17` 四项 Windows 回归通过，含唯一名称、启用 tap/指针各一次、禁用不激活、乱序/长/空剧集标题身份与关闭。没有重复已通过 JS 全文/保存/重开/取消与源排序。新提示修正还需新 AOT 与实际名称读回，当前不把 v13 包当最新源码包。

## Consequences

09/15 原关闭和源标题子项实际通过；重复名称源码修正通过，新包实际验收继续。快速切线、候选地址及其余展示矩阵、18 项整体与真实数据普通启动仍开放。不 push/发布，不测试 Android/TV，不派子代理。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
