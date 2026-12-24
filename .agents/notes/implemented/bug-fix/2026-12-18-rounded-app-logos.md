# Agent Note: 统一生成圆角 Logo 与 Android 自适应图标

Status: implemented

## Problem

Independent: `assets/logos/*.png` 为直角 RGB 图，macOS/Linux 托盘与 README 展示呈直角，Android 缺少自适应图标与圆角回退。

## Decision

将三张 1254×1254 直角原图放入 `tools/logo_masters/` 作为统一输入母版；由 `tools/generate_app_logos.dart` 生成 512×512 透明 superellipse 圆角 PNG、Windows ICO、macOS AppIcon、iOS 1024×1024 不透明 RGB AppIcon，以及 Android `mipmap-anydpi-v26` 自适应配置、前景图和圆角/圆形回退图标，并在清单中声明 `android:roundIcon`。

## Alternatives considered

继续直接从 `assets/logos/*.png` 派生会导致无法同时满足透明圆角展示与 iOS 不透明审核要求。

## Consequences

`test/app_logo_test.dart` 8/8 通过，`dart analyze` 无问题。
