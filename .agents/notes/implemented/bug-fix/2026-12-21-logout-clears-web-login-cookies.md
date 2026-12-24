# Agent Note: 登出时按插件声明域清理网页登录 Cookie

Status: implemented

Related: [网页登录自动复用与二维码重置](2026-12-21-web-login-auto-existing-and-qr-reset.md), [网页登录基座](../feature/2026-10-31-pan-webview-login.md), [provider_web_login.dart](../../../../lib/ui/widgets/provider_web_login.dart), [provider_login_panel.dart](../../../../lib/ui/widgets/provider_login_panel.dart), [provider_web_login_test.dart](../../../../test/provider_web_login_test.dart)

## Problem

通过应用内网页登录的插件在登出时只清除了插件私有凭据，原生 WebView 中对应域名的 Cookie 仍然保留。再次点击登录并打开网页登录窗口时，页面仍处于已登录状态，会直接复用旧登录态完成登录。

## Decision

主仓提供通用能力 `clearProviderWebLoginCookies(domainSuffix)`：根据插件声明的 `login_web_cookie_domain`，读取 CookieManager 中的 Cookie，仅删除域名匹配目标后缀的条目；不写死任何站点，也不清理其它域名的 Cookie。登录面板在登出或忘记凭据成功后统一调用该能力（带超时保护，失败不阻塞登出）。macOS/iOS/Android 通过 flutter_inappwebview 的 CookieManager 生效；Windows/Linux 桌面 WebView 暂未暴露按域删除接口，安全跳过。

## Alternatives considered

调用 `deleteAllCookies()` 或 `WebviewWindow.clearAll()` 会误清其它站点的网页登录态，不符合针对性要求；仅在插件层清理无法触达原生 WebView Cookie 存储；仅禁止自动提交旧会话不能真正清除已登录网页状态。

## Consequences

登出后重新打开网页登录窗口不再携带该站点的旧 Cookie，需要重新登录；其它站点与插件的登录态不受影响。该能力对所有声明网页登录的插件通用，后续新增站点无需修改主仓代码。
