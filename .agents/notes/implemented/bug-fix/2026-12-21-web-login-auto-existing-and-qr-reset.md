# Agent Note: 网页登录自动复用已有会话与登出后重置二维码状态

Status: implemented

Related: [provider_web_login.dart](../../../../lib/ui/widgets/provider_web_login.dart), [provider_login_panel.dart](../../../../lib/ui/widgets/provider_login_panel.dart), [provider_web_login_test.dart](../../../../test/provider_web_login_test.dart), [网页登录基座](../feature/2026-10-31-pan-webview-login.md), [扫码入口](../feature/2026-10-28-pan-login-shows-qr-not-blank-panel.md)

## Problem

桌面端声明式网页登录在检测到浏览器已存在目标域登录态时，只展示「使用当前登录态」提示，必须用户手动点击才会提交，已登录场景表现为点击网页登录后无反应。扫码登录面板在登出或表单/网页登录成功后未清理二维码状态与轮询，退出后再次打开扫码页签会复用已消费或已过期的旧二维码，扫描后无响应。

## Decision

网页登录等待弹窗在首次检测到完整目标域 Cookie 时自动提交一次已有会话，不再等待用户点击；自动提交失败后停止自动重试并保留「使用当前登录态」「重新检测」按钮供用户手动重试。扫码登录面板新增统一的二维码状态清理逻辑，在登出、表单登录成功、网页登录成功时停止轮询并清空二维码数据；切回扫码页签时若旧码已完成、已过期或失败则重新申请新码。

## Alternatives considered

保留手动确认可避免误用旧会话，但用户已明确要求自动获取当前登录态；若每次轮询都自动提交，会在凭据失效时每 2 秒重复请求，因此限定只自动提交一次。仅在页面打开时刷新二维码无法覆盖登出后停留在同页面的场景。

## Consequences

已登录用户点击网页登录即可自动完成验证并关闭窗口；自动验证失败时不会重复请求，用户可手动重试或切换其它方式。登出后重新进入扫码页签必定申请新二维码，不再展示旧二维码或遗留的「登录成功」状态。
