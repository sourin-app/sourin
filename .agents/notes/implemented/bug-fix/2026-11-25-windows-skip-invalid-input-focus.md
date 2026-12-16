# Agent Note: Windows 非法时间后恢复编辑焦点

Status: implemented

日期：2026-11-25

## Problem

[原生拒绝诊断](../testing/2026-11-25-windows-skip-correction-native-rejection.md)的v23实际后继找到了原v22两次E_FAIL的原因。输入前和输入后，同一编辑节点聚焦且提供setText；原应用按钮报错后，Dart实际焦点与setText都变为false。原MSAA树仍显示旧聚焦标记。组件默认移动平台的纯语义点击没有覆盖Windows鼠标点击离开输入框的行为。

## Decision

时间弹窗自己持有并释放输入FocusNode，原应用校验失败时把Flutter内部焦点交回该字段。合法值仍走原弹窗返回，空值和邻居边界语义不变。没有宿主输入、原生窗口激活或测试后门。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `windows-skip-focus-loss-v29.json`保存三份实际Dart编辑动作回执、原15业务步和正常退出/Job排空。诊断整轮工具通过，时间业务仍为false；合法时间、取消、保存与重开没有提前算通过。
- `skip-focus-red-v30`以真实Windows平台、鼠标点击原应用按钮复现焦点false，1项RED原件保留。
- `skip-focus-green-v30`4项通过，含原Windows失败后纠正/应用、语义纠正、命名编辑动作与四预览标签。组件未加载libmpv，明确预览失败日志不是实际首帧证据。

新AOT实际后继与完整17继续推进。原v27/v28失败保留，既有JS保存/重开/取消与排序不重测。

## Consequences

只测试Windows，不push/发布、不派代理。继续沿用隔离资料、唯一凭据命名空间、非输入桌面与原退出守卫。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
