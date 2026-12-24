# Agent Note: 代理拦截与 403/451 起播失败不标无效并开放重试

Status: implemented

Related: [../architecture/2026-12-24-stage2-core-cache-error-transparency-and-ui-polish.md](../architecture/2026-12-24-stage2-core-cache-error-transparency-and-ui-polish.md)

## Problem

实机验收中发现，即使单源未开启外部代理、且客户端媒体请求以 `Direct` + `.no_proxy()` 发出，本机系统级代理或 VPN（含 TUN 虚拟网卡）仍可能接管出站流量，导致上游媒体地址返回 HTTP 403 或地域限制错误。此时客户端存在三处体验缺陷：

1. `shouldRecordLineQualityFailure` 仅豁免了登录失效、`source_changed` 与 `missing_episode`，未豁免代理拦截、HTTP 403/451、地域限制、防盗链及超时错误，导致本来可用的线路被错误记录并标注为「无效」。
2. `PlaybackErrorText.fromStreamProxyFailure` 与 `classify` 将 HTTP 403、451 及 `geo_blocked` / `forbidden` / `hotlink_blocked` / `link_expired` 的 `canRetry` 固定设为 `false`，使得错误浮层在上方黄色提示用户“加入大陆直连/绕过规则后重试”的同时，下方按钮栏却隐藏了「重试」按钮。
3. 黄色直连提示仅写“如开启代理/VPN”，用户未在客户端内配置源代理时会误以为客户端私自启用了外部代理。

## Decision

1. **放开可恢复拦截场景的重试入口（`lib/core/sourin_api.dart`、`lib/ui/player_page.dart`）**：
   - `PlaybackErrorText.fromStreamProxyFailure` 对命中 `proxyBypassSuggested` 以及 `HTTP 403/451`、`geo_blocked`、`forbidden`、`hotlink_blocked`、`link_expired` 统一返回 `canRetry: true`；`classify` 中裸 `HTTP 403` 同步允许重试，仍保持 `HTTP 401`、`auth_required`、`policy_blocked` 与会员权限限制为 `canRetry: false`。
   - `_retryCurrentAttempt` 检测到当前失败属于 403/451/代理拦截/防盗链/链接过期时，置位 `_forceBypassCacheNextLoad = true`，经 `_load`/`_reload` 透传 `forceRefresh: networkRetry` 至 `SourinApi.resolveStream`，兼顾调整本机分流规则后直接重试与防盗链签名过期重取。
2. **环境/代理拦截与瞬时超时不标注线路「无效」（`lib/ui/player_page.dart`、`lib/ui/widgets/line_quality_builder.dart`）**：
   - `shouldRecordLineQualityFailure` 新增 `proxyFailure` 与 `failure` 参数，豁免 `proxyBypassSuggested`、HTTP 403/451/504、`geo_blocked`/`forbidden`/`hotlink_blocked`/`connect_failed`/`dns_failed`/`tls_failed`/`upstream_timeout` 以及超时类错误。
   - `LineQualityBuilder` 新增 `clearFailed`，在 `_enrichLoopbackOpenFailure` 异步取回结构化 `StreamProxyFailure` 后，如复核属于上述豁免场景则立即撤销此前因裸错误文本误记的「无效」状态，同时绝不擦除已实测的清晰度记录。
3. **明确本机系统代理/VPN 提示文案（`lib/core/sourin_api.dart`、`lib/ui/player_page.dart`）**：
   - 错误卡片、播中横幅与反馈摘要统一说明“如本机开启了系统代理/VPN（含 TUN 模式），可将该域名加入大陆直连/绕过规则后重试”，消除与客户端内置流转发服务及源代理配置的歧义。

## Alternatives considered

- 方案 A：仅修改 UI 按钮条件让 `_ErrorOverlay` 强制显示「重试」。
  - 放弃原因：模型层 `PlaybackFailure.canRetry` 与 UI 渲染解耦后会导致不同入口行为不一致，且无法在重试时自动触发 `forceRefresh` 绕过失效的解析缓存。
- 方案 B：在 `_onStreamError` 取消同步 `recordFailed`，完全等待 `_enrichLoopbackOpenFailure` 异步回包后再记失败。
  - 放弃原因：可能破坏同步单元测试与非 loopback 场景下即时落标的行为；采用“同步规则拦截 + `clearFailed` 异步纠偏”可同时兼顾零误标与向后兼容。

## Consequences

- 正面影响：本机代理/TUN 拦截或短暂超时不再误伤可用线路的「无效」状态，用户在调整分流规则后可直接点击「重试」并自动刷新失效签名地址，且提示文案明确指向本机系统代理/VPN。
- 权衡与约束：对确实为源站永久 403 拒绝的线路，页面会提供一次重试按钮但不会把该线路永久沉底为「无效」，用户仍可通过「线路」或「换源」快速切换。
- 回归覆盖：更新并补齐 `test/t20261224_stage2_playback_error_transparency_test.dart`、`test/playback_failure_origin_attribution_test.dart`、`test/zz_t66_playback_classify_http_test.dart`、`test/t20261105_playback_error_privacy_test.dart`、`test/player_quality_speed_label_test.dart` 与 `test/line_quality_builder_test.dart`。
