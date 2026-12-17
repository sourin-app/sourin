# Agent Note: Android 直播预览沿用控制器解码策略

Status: implemented

## Problem

Independent: 直播预览强制使用自动硬件解码会覆盖 Android 视频输出为设备选择的配置。

## Decision

Android 不再覆盖控制器解码属性。非 Android 继续使用原来的配置。故障回环通过原生播放器打开三条本机失败流，检查耗尽后的面板和重试行为。

## Alternatives considered

统一强制软件解码会使支持硬件解码的设备失去加速。

## Consequences

直播交接与三线回环 4 项通过。Android 出画另作设备验证。
