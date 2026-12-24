# Agent Note: 本地流代理上游 TLS 证书错误链识别与播放失败归因

Status: implemented

Independent: 聚焦本地流代理 send_headers 错误链遍历与上游 TLS 证书过期归因，不取代既有播放失败归因总契约。

## Problem

1. 上游媒体站点 TLS 证书过期或校验失败时，`rust/sourin_core/src/streamproxy.rs` 的 `send_headers()` 仅检查顶层 `reqwest::Error::without_url().to_string()`（恒为 `"error sending request"`），未沿 `std::error::Error::source()` 遍历底层 `rustls` 错误链。结果 `tls` 关键词判定恒为 `false`，因 `e.is_connect()` 为 `true` 而被误归为 `transport = "connect"`、`conn = true`，日志也丢失真实证书原因。
2. `lib/core/sourin_api.dart` 的 `PlaybackErrorText._classifyProxyFailure()` 未区分 TLS 证书类 `transport`，导致源站证书过期时在播放器侧落入 `PlaybackFailureKind.unknown`（`无法连接源站媒体地址`）并继续展示无效的「重试」按钮。

## Decision

1. **保持严格 TLS 校验，绝不放宽或跳过证书验证**：不引入任何忽略无效/过期证书的选项，仅修复错误链识别、脱敏日志输出与失败归因。
2. **Rust 侧遍历 `source()` 错误链并细化 `transport`**：
   - 在 `rust/sourin_core/src/streamproxy.rs` 新增 `inspect_header_error_chain()` 与 `redact_urls_in_error_segment()`：遍历最多 16 层 `source()`，汇总去重且已脱敏 URL query 的错误链信息写入 `HeaderFailure.message`（长度封顶 320 字符），并在日志 `UP send FAILED` / `UP scoped request FAILED` 附带 `transport={transport}`。
   - 当错误链命中 TLS/证书上下文且包含证书过期特征时，将 `UpstreamFailure.transport` 标为 `"tls_expired"`；其余 TLS 证书/握手校验错误标为 `"tls"`；同时将 `HeaderFailure.connection` 置为 `false`，避免旧回退分支对 TLS 证书错误做无意义的系统代理重试。
3. **Dart 侧准确归因并隐藏无效重试**：
   - 在 `lib/core/sourin_api.dart` 的 `PlaybackErrorText._classifyProxyFailure()` 中为 `source`、`parser`、`plugin` 三种 `origin` 分别处理 `transport == 'tls_expired'` 与 `'tls'`：源站归入 `PlaybackFailureKind.remoteMediaFailure`（`owner = remote`），展示「源站媒体地址证书已过期」或「源站媒体地址证书校验失败」，并设置 `canRetry: false` 引导用户换线或换源。

## Alternatives considered

1. **为 TLS 证书过期新增独立 `PlaybackFailureKind` 枚举值**：拒绝；既有 `PlaybackFailureKind.remoteMediaFailure` 已明确归属 `PlaybackFailureOwner.remote`（`源站问题`）且具备「换一条线路，或者切换其他来源再试。」提示，复用该档位配合精准 `detail` 与 `canRetry: false` 可避免无谓扩张枚举和破坏既有逐档映射门禁。
2. **全局或按源关闭 TLS 证书校验绕过过期证书**：拒绝；破坏传输安全边界，属于不可接受的安全降级。

## Consequences

- `UpstreamFailure` 仍只包含固定静态字符串 `transport` 与脱敏元数据，不暴露任何 URL、主机名、路径或凭据。
- `rust/sourin_core/src/streamproxy.rs` 与 `test/playback_failure_origin_attribution_test.dart` 已补充覆盖嵌套错误链识别、URL query 脱敏以及三类 `origin` 下 `tls_expired` / `tls` 归因与 `canRetry == false` 的单元测试。
