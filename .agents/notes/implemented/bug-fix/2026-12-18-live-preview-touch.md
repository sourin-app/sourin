# Agent Note: 触屏唤回直播预览控制栏

Status: implemented

## Problem

Independent: 自动隐藏后仅鼠标悬停和键盘可以恢复预览控件，手机无法再点全屏。

## Decision

触屏单击调用原有控制栏唤起逻辑，隐藏时首次点击不穿透，显示后按钮自行处理点击。

## Alternatives considered

长期显示按钮会遮住画面。

## Consequences

自动隐藏、触屏和直播交接共 10 项通过。
