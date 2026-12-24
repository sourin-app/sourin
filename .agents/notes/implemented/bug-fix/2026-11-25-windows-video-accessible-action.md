# Agent Note: Windows 播放画面的原操作入口

Status: implemented

日期：2026-11-25

## Problem

[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 14/17 实际 v20 隔离窗口已经播放合成媒体，但控制条自动隐藏后，原生无障碍树只剩无名称的播放区域，没有可命名的原播放动作。`windows-skip-entry-v25.json` 保留业务 false：5 步、实际画面 16.667 秒、正常退出/Job 排空；片头片尾弹窗尚未打开，不能据此说保存有缺陷或已经通过。

## Decision

Windows 的视频区域提供“播放画面”按钮语义，调用原 `_togglePlay`；这条原操作同时显示控制条。普通指针手势不改，控制条显隐不改。原播放器面板打开时，底下的视频按钮禁用且不暴露 tap。无需新增测试命令或直接调用弹窗内部方法。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `video-access-red-v26` 挂载真实 PlayerPage，控制条隐藏后没有命名节点，原 RED 保留。
- `video-access-green-v26` 1 项回归通过：隐藏后实际语义节点有按钮/tap/非空尺寸；调用只执行一次原动作并显示控制条；普通指针仍只执行一次；面板打开后无底层 tap。
- `video-access-adjacent-v26` 5 项相邻 Windows 回归通过，覆盖缓冲局部更新、命名按钮、禁用按钮和剧集面板。

组件测试仅证明接线。需要匹配新 AOT 与实际 Windows 原入口后继，完整14/17/18保持开放。已通过JS全文/重开/取消和排序未重测，未push/发布、未派代理。

## Consequences

继续用已授权独立 desktop、资料和唯一凭据命名空间进行原入口验收；不移动宿主鼠标、不注入键盘、不抢焦点、不恢复最小化窗口、不操作安全界面。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
