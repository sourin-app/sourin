# Agent Note: 按窗口能力选择圆角和阴影

Status: implemented

## Problem

Independent: Windows 使用二值区域并叠加 Flutter 裁剪，分数缩放下边缘错位。

## Decision

系统支持时由 DWM 绘制窗口圆角和阴影。其余系统使用物理像素区域与一像素描边，最大化和全屏保留矩形。保留显式调试选项。

## Alternatives considered

按系统版本判断会受到清单影响，同时保留两层圆角会引入色差。

## Consequences

窗口和跨平台回归 59 项通过，已补原生 CTest，Windows 实机待验。
