# Agent Note: Windows 连续弹窗键盘取证

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)15、18；[关闭弹窗 Esc](../bug-fix/2026-11-26-windows-close-dialog-escape.md)。

## Problem

v63 首次浅色 Esc 取消成功，切深色后 Esc/Tab 失败，回到浅色仍失败。原生前台、FLUTTERVIEW 焦点及 WM_KEYDOWN 已确认，但四项真实应用壳组件测试未复现。需要区分引擎事件是否到达 Dart，以及焦点链是否收到。

## Decision

`SOURIN_KEYBOARD_DIAGNOSTICS=1` 仅在 Windows 明确开启。观察 HardwareKeyboard、FocusManager 的早期/晚期阶段和焦点变化；只记录 Esc/Tab/Enter/Shift、事件阶段、匿名节点身份、控件类型。所有处理器返回未处理，不改变焦点；不记录输入文字、其他按键、焦点标签或字段值，最多400行。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `keyboard-diagnostics-v81` 五项回归通过，包含私密文字/标签不记录、Esc原处理器仍执行、停止后无日志，以及连续弹窗与明暗导航；三个诊断/测试文件静态分析无问题。
- 本地提交 `d9d12d5`；v64新AOT构建退出0。845个源码、67个包成员及ZIP逐SHA核对，只有app.so与v63不同；诊断默认关闭。
- ZIP `Sourin-Windows-v64-candidate-20261126.zip` SHA256 `CD5A72750B44CF3CFE1D94E6AFFD96A7C8E43DF6156DFDF3929C7B00BDDB1A86`。此候选仍非完整18项通过交付。
- v64第一轮实际PID2612正常进入原设置/外观，将quit改ask后整机进入关机。`keyboard-v64-interruption.json`明确记录未完成和偏好未恢复；未发送Esc/Tab，不归为产品键盘失败或通过。
- `runtime-retention-audit-v81.json`逐文件核对30个旧运行目录与对应ZIP完整一致；`runtime-retention-result-v81.json`确认仅删除重复解压布局，保留v60–v64共5份，原ZIP/日志/失败原件未删除。

## Consequences

继续用同一隔离Windows资料与凭据命名空间读实际键盘记录。源字段、排序与源卡等高已完成场景不重做。原失败和本轮中断均保留，15/18及完整计划继续开放。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
