# Agent Note: Windows 沉浸顶栏与播放页侧栏详情优化

Status: implemented

## Problem

Independent: Windows 顶栏仍为独立实体条且播放页右侧「上次看到」位置偏下、侧栏封面与氛围模糊背景偏弱。

## Decision

将 Windows/Linux `_TitleBarHost` 改为与 macOS 一致的透明 `Stack` 叠加并注入 `MediaQuery.padding.top`，保持拖拽、全屏隐藏与深浅前景色切换，为顶栏右上角三键预留宽度并补齐相关页面安全区；将「上次看到」胶囊迁入播放页详情头部徽章 `Wrap` 紧跟片源标签；放宽 `compactDetail` 阈值至 640，放大侧栏封面至 116/96 并抬高氛围模糊背景至 280/340。

## Alternatives considered

仅隐藏原生边框而不注入安全区会造成非沉浸页面顶部控件与窗口三键重叠。

## Consequences

10 个顶栏与详情测试文件 134/134 通过，包含 860×475.2 堆叠尺寸无溢出校验。Windows 实机观感与原生安装体验待 Windows 设备复核。
