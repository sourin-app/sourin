# Agent Note: 补齐 JS 插件宿主通用 HTTP/编解码原语与插件类型透传

Status: implemented

Related: [源管理页自动分为网盘、需要登录与免登录三组](2026-12-20-source-manager-pan-and-login-groups.md), [源管理与协议边界](2026-12-20-configured-player-source-boundary.md)

## Problem

主仓移除商业网盘私有协议后，外部独立 JS 插件需要自行处理通用 HTTP 方法、3xx 重定向响应头（如 `Location`）以及常见编码与哈希；同时客户端「源」页面需要识别插件头声明的 `@type`（例如 `@type pan`）以完成自动分组，而不硬编码具体品牌名。

## Decision

1. **增强 `host.http.raw`**（`rust/sourin_core/src/plugins/mod.rs`、`rust/sourin_core/src/proxy.rs`）：支持 `GET/POST/PUT/DELETE/HEAD`、可选 `body`、`headers`、`followRedirects`（默认 `true`，设为 `false` 时禁止自动跳转并继续严格走站点代理与 `.no_proxy()`），返回值保留 `status/body/setCookie` 并新增小写键名 `headers`。
2. **补充 `host.util` 纯通用原语**：复用现有 `ring`、`md-5` 与共享 Base64 实现，注入 `base64Encode/Decode`、`md5`、`sha1`、`sha256`、`hmacSha256`，不新增依赖、不含任何站点特定逻辑。
3. **透传 `ProviderManifest.source_type`**（`rust/sourin_core/src/model.rs` 及各构造点）：将插件头 `@type` 归一化小写透传至 `source_type`，未声明时省略该字段以保持既有序列化兼容性。
4. 同步更新 `docs/PLUGINS.md`，并补充本地回环与标准向量单元测试。

## Alternatives considered

- 引入独立 WASM 运行时承载外部插件：WASM 仍需同一套宿主网络/存储桥接，却会增加跨端构建复杂度、包体与调试成本，不适合当前 I/O 调度为主的场景，已否决。
- 在宿主侧按插件名称猜测网盘分类：易误判且违背零硬编码规则，已否决。

## Consequences

- 外部独立插件可仅依赖通用 QuickJS 宿主接口完成复杂 HTTP 调度、重定向探测与自动分组标记。
- 不改变既有插件 `host.http.get/post/raw` 契约及未声明 `@type` 的清单序列化字节。
