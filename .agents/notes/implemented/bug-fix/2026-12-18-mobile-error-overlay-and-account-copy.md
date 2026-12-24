# Agent Note: 优化手机端错误层与详情按钮尺寸并同步账号中心文案

Status: implemented

## Problem

Independent: 手机竖屏播放区错误层沿用默认 40px 胶囊按钮且未预留常驻顶栏高度，导致按钮肥大挤行及标题与顶栏返回行重叠；详情页移动端 `AppOutlinedButton` 最小高度 48px 视觉偏高；网盘登录错误提示仍指向已更名的「配置中心」。

## Decision

在 `player_page.dart` 为 `_TopBar` 增加 `clearanceHeight`，在错误层挂载处监听 `_controlsLive` 并于顶栏可见时传入 `topBarInset`；`_ErrorOverlay` 在紧凑高度（`< 320`）或触摸窄屏下为所有操作按钮传入紧凑样式（最小高 32、图标 15、间距 6），非紧凑桌面端维持原样，并同步透传至 `PlayerErrorCardForProbe`。将 `app_outlined_button.dart` 移动端 `padded` 最小高度由 48 下调至 36、垂直内边距 6（桌面维持 32）。将 `tvbox_source_panel.dart` 与 11 个 Rust CSP 模块面向用户的登录提示由「配置中心」更新为「账号中心」（前端匹配同时兼容旧文案），保留 `csp_Config` 工具源名称。

## Alternatives considered

在错误态隐藏顶栏会破坏手机端顶栏返回入口约定；仅修改 Flutter 展示层替换文本会遗漏直接消费 Rust 错误信息的调用点与单测一致性。

## Consequences

Flutter 错误层、iOS 布局、详情按钮与文案测试（119/119）及 `t27_w3_download_button_style_test.dart`（8/8）全部通过；Rust `quark_pick_degrade`（7/7）与目标模块 304 项通过（受沙箱拒绝写系统钥匙串影响，6 条 `pan_xunlei_play` 钥匙串写入用例未在沙箱内通过）。
