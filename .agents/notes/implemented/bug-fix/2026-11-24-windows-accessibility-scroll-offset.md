# Agent Note: Windows 无障碍滚动位置转发

Status: implemented

## Problem

Windows 设置页面下方的备份入口无法通过无障碍操作到达。UIA 的 ScrollIntoView 返回成功，但页面没有移动；定向滚轮消息也不移动页面，因为当前 Windows 引擎读取系统鼠标位置来确定滚动目标。宿主输入保持不变时，这两种回执不能证明页面滚动成功。

## Decision

[引擎补丁](../../../../third_party/flutter_engine/patches/0001-windows-accessibility-text-and-scroll.patch)基于 Flutter 提交 `6a19cca56475dbfba1478ee68d7bd0c2ef891da1`，包含此前 SetText 修复及本次 ScrollToOffset 转发。旁边的 manifest 记录补丁和四个源码文件的 SHA256；构建工具链环境改动不进入产品补丁。

公共桥根据当前节点的方向动作识别横向或纵向范围。只有支持 ScrollToOffset、轴明确、未禁用且范围有限有效的节点，才提供原生滚动位置和范围。Windows delegate 把 UIA SetScrollOffset 编码为 StandardMessageCodec 的 typed Float64List，并发送到当前 view 和节点的 Flutter ScrollToOffset。目标位置限制在有效范围内；无动作、轴不明确、无效范围或失去桥接时拒绝。

该修复支持 Windows 原生 UIA ScrollPattern，不改变鼠标焦点，不制造 AX 位置成功回显。真实页面是否移动仍由运行包截图和新的语义位置确认。

`windows/runner/main.cpp` 在创建项目时启用引擎的 IAccessibleEx 模式。原来的默认模式只通过 MSAA 代理暴露界面，实际 UIA 客户端对所有祖先节点查询 ScrollPattern 都返回空；直接调用原生 provider 的通过不能覆盖这个启动接线缺口。

## Alternatives considered

- UIA ScrollIntoView：实际返回成功但没有移动，原失败证据保留；不能用接口成功代替页面结果。
- 向目标窗口发送滚轮：当前引擎依赖系统鼠标位置，实际未滚动；用户要求不移动宿主鼠标，因此采用标准 UIA 滚动位置指令。
- 放大窗口：系统仍限制实际窗口高度，没有显示备份入口；不作为验收通路。

## Consequences

有明确有限范围的单轴滚动节点可以接收无障碍滚动位置。无限范围、混合轴和整数范围不足的节点不提供百分比滚动，避免构造无意义位置。现有 SetText 转发保留。

本修复是 [Windows 18 项计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)的实际验收通路补齐；不代表备份、WebDAV 或整份计划通过。

## Verification

外置证据在 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/native-scroll-v1`。修改前的三份源码和可运行原生产物保留。新增两项原生回归：实际 UIA provider 百分比滚动及 typed payload/view 检查，和无效范围/禁用/不支持节点拒绝。横向、纵向、implicit view、view 71、边界限制及不触发 Focus 均覆盖。

`scroll-red-v1` 的第一项在旧实现下失败，第二项通过；修复后 `scroll-green-v1` 两项通过。Windows 桥接 22 项、公共桥接 23 项通过；新增两项及现有 SetText 两项包含在 22 项中，不重复计数。首次编译的私有类型引用错误保留在 `debug-green-v1`，后继 `debug-green-v2` 正常退出 0。

`release-green-v1` 增量重建 Windows 引擎及档案，自然退出 0。匹配的新应用 AOT、完整包来源核对和实际窗口滚动仍待后继验收，不沿用旧 AOT 宣称新引擎通过。

Windows v4 后继重新执行 gen_snapshot，59 个包文件和 9 个资源通过来源核对。AOT 字节与 v3 一致，但有新的实际生成记录；首次沿用缓存的构建验收失败保留在 `app-build-v4`，通过记录是 `app-build-v4-rebuild-v2`。两个真实窗口分别经过控件视图、完整 UIA 层级查询，均未取得 ScrollPattern，因此滚动未通过。`w24-backup-uia-v4` 后来观察到最小化，守卫停止且发生强制清理，不算生命周期通过；`w24-backup-uia-raw-v4` 经原 Ask/Quit 正常退出、Job 排空，没有强制清理，但操作失败仍保留。启动模式接线的后继实际验收仍待完成。

Windows v5 包包含 `b318707` 的原生 UIA 启动接线，核心、匹配 AOT、引擎与 9 个资源完成来源核对，共 59 个文件。`w24-backup-uia-native-v5` 在截图前被最小化，守卫停止且发生强制清理；原件保留，没有恢复窗口或记为通过。

独立 Windows 桌面不切换到宿主前台，现有 PID、出生时间、模块、窗口和 Job 守卫保持。系统截图在非输入桌面得到一致空白，因此截图和整轮 `passed` 保持失败。UIA ScrollPattern 已实际存在；首版工具因 GetCursorPos 在该桌面失败而拒绝动作。后继只在确认线程桌面为独立 `SourinAcceptance_` 且与输入桌面不同的情况下允许没有鼠标读数；没有加入 SwitchDesktop、SetCursorPos、SendInput、键盘消息或焦点操作。

`w24-private-scroll-v5` 两次原生百分比滚动后，实际语义树中的“备份与恢复”入口从首屏不可见变为客户区内 `[664,746,1896,804]`。`w24-private-backup-v5` 从该入口打开真实备份页，出现“导出”“选择文件”和“查看插件清单（1 个 · 合计 5.9 KB）”，全树未发现“期望对象”或“实际收到 null”。两个进程都经原 Ask/Quit 自然退出，Job 排空、没有强制清理，宿主输入桌面仍为 Default。

此结果只通过滚动和备份初始化的语义行为，不通过视觉验收或整个 05。选择文件/取消、ZIP 预览与合并、WebDAV Toast 仍待完成。证据在外置 `backup-initial-partial-v5.json`、对应 smoke-runs、`private-desktop-v2` 和 `private-desktop-v3`。最新工具为 `interactive_acceptance_parent_text_v21.py`，名称文字的动作必须转发到相同边界的唯一直接按钮父节点；六项正反资格检查通过，避免把静态文本 Tap 回执误认成页面进入。
