# Agent Note: Android TV 单包合一壳层、识别增强与确定性焦点底座（M1）

Status: implemented

## Problem

Independent: Android TV 端原先复用底部悬浮导航栏（`BottomBarShellLayout`），焦点路径长且易遮挡末行海报；部分国产电视盒子/投影仪未声明 `FEATURE_LEANBACK` 且误报触摸屏导致落回手机触屏模式；`AndroidManifest.xml` 的 `android:banner` 复用方形启动图标；空间导航在内容区与侧栏之间缺少确定性边界交接，部分弹窗打开后未自动落焦或关闭后失焦；低配 `armv7` 盒子缺少封面解码物理像素上限。

## Decision

维持 Android 手机与 TV 单包合一（继续交付 `arm64` / `armv7` APK），将 TV 专属组件收敛在 `lib/ui/tv/` 与 `lib/ui/shell_layouts/tv_side_rail_layout.dart`：

1. **左侧可展开导航栏**：新增 `TvRailController`、`TvFocusSurface` 与 `TvSideRailShellLayout`，扩展 `MiuixShellNavigation` 支持 `expanded` / `tvController` / `onExitToContent`。右侧内容区固定预留 `76dp` 左留白避免展开抖动，左侧 `76↔212dp` 叠层平滑展开并附渐变暗罩；侧栏内 `↑/↓` 仅移焦、`OK/Enter/Select` 确认切页、`→` 返回内容区记忆焦点。TV 端 `Sp.bottomBarInset` 收敛为 `Sp.x6`。
2. **确定性焦点与返回键层次**：在 `lib/ui/spatial_nav.dart` 新增 `SpatialNavMoveResult`、`moveFocusWithResult`、边界回调 `registerSpatialNavBoundaryHooks`、`SideRailMarker`、`isNodeInSideRail`、`primeFocusInScope` 与 `ensureDialogInitialFocus`；在 `app_dialog_shell.dart` 新增 `TvDialogFocusGuard` 并接入 `AppGlassDialog` 与选源/换源/扫码弹窗实现首焦点落位与关闭恢复。在 `lib/shell.dart` 对 `Device.isTv` 挂载 `TvSideRailShellLayout`，接入 `PopScope` 与根路由 `Back` 键分层（内容区 → 侧栏展开 → 非首页回首页 → 首页 2 秒内二次按提示退出），并协调 `LivePage` 抽屉与方向键优先级。
3. **识别增强、Banner 与性能克制**：`MainActivity.kt` 补充上报 `uiModeTelevision` 与 `dpad` 并透传遥控键码；`lib/core/device.dart` 与 `lib/core/ui_prefs.dart` 增加 `resolveAndroidDeviceKind`、`UiModePreference`（`auto` / `touch` / `tv`）与 `Device.kindNotifier` 无重启切换；新增 320×180px `android/app/src/main/res/drawable-xhdpi/tv_banner.png` 并更新 `AndroidManifest.xml`；`lib/ui/widgets/cover_image.dart` 在 TV 端限制封面解码上限为 `420×630`。

## Alternatives considered

拆分为独立 TV APK 会使发布产物翻倍为四个包并增加用户下载选择与自更新维护成本；单包合一可复用全部 Flutter 引擎与 `libsourin_core.so`，并通过独立模块目录保留未来按 Gradle `productFlavors` 拆包的边界。

## Consequences

M1-A、M1-B、M1-C 及 `tv_shell_integration_test.dart` 与 `spatial_nav_realpath_test.dart` 等 7 份 TV 导航测试（61/61）全部通过；桌面端与手机端继续沿用 `BottomBarShellLayout`，无回归。
