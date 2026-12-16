# Agent Note: Windows 关闭行为可以从设置改回

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)18；[干净系统实际窗口验收](../testing/2026-11-25-windows-guest-cold-start.md)。本记录区分源码和组件验证，尚未宣称完整窗口矩阵通过。

## Problem

原关闭弹窗告知“在设置页里可以改回来”，但设置页没有关闭行为入口。用户一旦记住“彻底退出”或“最小化到托盘”，无法通过客户端改回询问。实际 guest 已记住 quit，后续完整窗口验收也因此缺少正常修改入口。

## Decision

Windows 的“设置 → 外观”增加“关闭窗口时”：询问并记住选择、最小化到托盘、彻底退出。复用原 `AppTray.rememberCloseAction` 和 `UiPrefs`，原关闭动作及持久化键不变。选项可随设置页滚动，使用已有可键盘操作的设置按钮。

## Verification

`windows-close-settings-red-v1` 在原页面实际找不到“关闭窗口时”，原 RED 保留。后继 `windows-close-settings-green-v3` 通过 Windows 900×600 页面中的三项选择、选中态、实际偏好文件内容与重新加载。第一次夹具在虚拟时钟推进前未 flush 初始偏好，等待写盘不结束，保留中止记录；第二次已完成三项业务断言但平台 override 清理晚于框架检查，整轮仍失败保留，后继改用框架 TargetPlatformVariant。

相邻图标两项和退出生命周期一项在 `windows-close-settings-adjacent-v4` 通过，该轮外观窄窗测试因惰性列表只构建三张卡片而失败。改为实际滚动到控件再验证；v5 错把区块标题当作卡片子项也明确失败保留。`windows-appearance-scroll-v6` 四项全部通过，包括 Windows 360/1280 宽度明暗切换、实际 Miuix 控件和键盘动作。共八项对应检查取得通过证据；不把此前整轮 false 改写为 true。匹配新 AOT、实际 Windows 设置/关闭矩阵继续推进。证据根为 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

## Consequences

用户有正常入口修改已记住的关闭行为。该 Dart 改动需要新 AOT；旧 v29 不含此修复，不能标为当前源码最终包。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
