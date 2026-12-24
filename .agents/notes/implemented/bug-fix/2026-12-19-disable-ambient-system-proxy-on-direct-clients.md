# Agent Note: 直连 HTTP 客户端统一显式关闭隐式系统代理

Status: implemented

Related:
- [CSP 全局路由保留引擎配方](../architecture/2026-11-09-csp-global-routing-retains-engine-recipes.md)
- [兜底 Client::new() 绕过 .no_proxy() 门禁](../testing/2026-10-28-no-proxy-gate-can-be-bypassed-by-fallback-client.md)
- [插件 HTTP 按真实 provider id 读取代理配置](./2026-10-17-plugin-http-ignored-per-source-proxy.md)
- [raw-deflate 回退重发判据与代理配置继承](./2026-10-21-deflate-fallback-retry-and-proxy.md)

## Problem

在应用内代理模式为默认直连（`ProxyMode::Direct`）时，用户在开启系统代理的设备上执行搜索、导入探测、远程源握手或取流，部分请求仍会经由系统代理或 `HTTP_PROXY`/`HTTPS_PROXY` 环境变量转发，导致直连可达的源出现超时或连接失败。

根因是 `reqwest::Client::builder()` 默认启用 `auto_sys_proxy`。尽管 `ProxyStore` 在 `ProxyMode::Direct` 下和 `CspHttpContext` 在未绑定策略时都调用了 `.no_proxy()`，但仍有 5 个核心模块里的 7 处直连或回退 `reqwest::Client::builder()` 构造点遗漏了 `.no_proxy()`：

- `rust/sourin_core/src/plugins/mod.rs`：`default_client()` 与 `raw_decompress_off_client()`（当 `ProxyStore` 未注入时，`do_http` / `do_http_full` / `probe_url` / `try_raw_deflate_fallback` 均回落至此）。
- `rust/sourin_core/src/providers/declarative.rs`：`DeclarativeProvider::new()` 的直连客户端。
- `rust/sourin_core/src/providers/http.rs`：`HttpProvider::connect()` 握手及未绑定/回退客户端。
- `rust/sourin_core/src/streamproxy.rs`：`StreamProxy::new()` 中的 `proxied` 客户端。
- `rust/sourin_core/src/tvbox.rs`：`probe_client()` 与 `TvboxAppleCmsProvider::new()` 的默认客户端。

## Decision

1. 在上述 5 个模块的全部 7 处直连/回退 `reqwest::Client::builder()` 构造链中，于 `.build()` 之前显式追加 `.no_proxy()`，确保未配置应用内代理或应用内选择直连模式时绝不隐式读取系统环境代理。
2. 保留既有经由 `ProxyStore::client_for` / `client_for_ex` / `client_builder_for` 及 `CspHttpContext` 的代理路由接线不变，使显式配置的系统代理或自定义代理仍由应用内策略统一控制。
3. 同步更新 `streamproxy.rs` 中 `default_client_is_direct_no_proxy` 的源码断言（要求 `StreamProxy::new()` 的两个默认客户端均显式带 `.no_proxy()`），并在 `plugins/mod.rs`、`tvbox.rs`、`providers/declarative.rs`、`providers/http.rs` 中补充不依赖外网的源码守卫测试（其中 `plugins/mod.rs` 额外补充本地环回直连测试），防止后续改动再次引入隐式系统代理。
4. 审计 `rust/sourin_core/src/` 下其余非测试生产模块（含 `src/csp/` 中除 `all_live.rs` 外的全部源码）：直接 `.build()` 的生产路径均已显式带 `.no_proxy()` 或已由 `CspHttpContext` / `ProxyStore` 接管（`sync/webdav.rs` 使用自建 `Proxy::custom` 且本地/内网强制直连），无需扩大改动面。

## Alternatives considered

1. **在全局进程启动时清空 `HTTP_PROXY` / `HTTPS_PROXY` 环境变量**
   放弃。清空环境变量会破坏用户显式选择 `ProxyMode::System` 时对系统代理地址的读取，也无法屏蔽平台上非环境变量来源的系统代理探测器，且在多线程环境下修改进程环境变量存在并发安全风险。
2. **将所有直连构造点统一强制要求传入 `Arc<ProxyStore>`**
   放弃。`probe_client()`、`DeclarativeProvider::new()`、`HttpProvider::connect()` 以及离线测试入口均存在无 `ProxyStore` 的合法调用路径；改动公开签名影响面过大。先在所有直连与回退构造点显式加 `.no_proxy()` 即可消除直连模式被系统代理劫持的根因，改动最小且向后兼容。

## Consequences

- 正面影响：在默认直连模式或未绑定 `ProxyStore` 的路径下，JS 插件、声明式源、HTTP 远程源、TVBox 探测/苹果 CMS 源与本地流代理均不再隐式受系统代理或代理环境变量干扰；需要走代理的路径继续由 `ProxyStore` 统一接管。
- 兼容与行为边界：`StreamProxy::new()` 在未绑定 `ProxyStore` 的纯独立构造场景下不再静默回退系统环境代理（生产入口 `AppState` 均通过 `StreamProxy::with_proxy_store` 绑定策略，原有回退测试通过 `new_with_proxy_for_test` 显式注入代理，不受影响）。
- 验证边界：本批次按并行协作约束未运行 `cargo check` / `cargo test`，需由主控在合并后统一执行编译与单测验收。
