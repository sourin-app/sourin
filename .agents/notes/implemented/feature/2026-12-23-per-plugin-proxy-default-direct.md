# Agent Note: 插件与视频源默认直连、按插件独立配置代理（直连 / 使用全局代理 / 自定义独立代理）

Status: implemented

Related: updates [2026-11-10-cover-global-proxy-routing.md](../bug-fix/2026-11-10-cover-global-proxy-routing.md) and [2026-10-27-proxy-mode-summary-always-visible.md](2026-10-27-proxy-mode-summary-always-visible.md) so installed plugins and video sources default to direct and configure their own proxy mode.

## Problem

此前代理架构将 `GLOBAL_PROXY`（`"__global__"`）强制应用到所有已安装插件与视频源的接口请求、封面转发和视频流代理上。用户一旦为了访问 GitHub 源发现、插件仓库、应用更新或远程弹幕开启全局代理，所有原本可直连的国内视频源与插件也会被一并路由到代理节点，导致高延迟、出口受限或搜索直接失败。

## Decision

1. **已安装插件与视频源默认直连，支持三态配置**：
   - 在 `rust/sourin_core/src/proxy.rs` 与 `lib/core/models.dart` 中新增 `ProxyMode::Global`（`"global"`，「使用全局代理」），并在全局代理上禁止设为 `ProxyMode::Global`。
   - `ProxyStore::get(provider)` 与 `SourinApi.proxyConfigFor(provider)` 仅返回该插件自身配置，未配置时默认返回 `ProxyMode::Direct`。
   - 新增 `ProxyStore::resolve_effective(provider)` / `effective(provider)` 与 `SourinApi.effectiveProxyConfigFor(provider)`：
     - `Direct`：直连；
     - `Global`：继承当前全局代理配置（地址、认证、绕过列表），但作用范围（`ApiOnly` / `All`）按该插件自身配置生效；
     - `Custom`：使用该插件自身的独立代理配置。
   - 新增同目录 `provider-proxies.json` 持久化非 `Direct` 的插件/源级代理映射，继续使用 `global-proxy.json` 持久化全局代理，保持旧配置向后兼容；代理密码仍只存系统钥匙串，按真实 `provider`（空串回退 `GLOBAL_PROXY`）独立读写。
2. **插件全流量按插件配置路由，系统能力继续走全局代理**：
   - Rust 侧 `streamproxy.rs`、`library_covers.rs`、`playback_disk_cache.rs`、`hls_facts.rs`、`media_resolution.rs`、`line_quality.rs`、`playback.rs`（新增 `prepare_scoped_hls_candidates_for_provider`）与 `commands.rs` 在封面、HLS 预检与视频流代理入口显式透传真实 `provider`；底层无 `provider` 签名保持 `None` 回退 `GLOBAL_PROXY` 以兼容既有底层单测。
   - 系统级能力（GitHub 源发现、插件仓库、应用更新、远程弹幕、订阅/插件导入抓取与导入期探测）在 `plugins/mod.rs`、`commands_remote.rs`、`plugin_editor.rs`、`source_catalog.rs`、`tvbox.rs`、`csp/provider.rs` 中显式路由至 `GLOBAL_PROXY`。
3. **Flutter 插件配置入口与全局代理说明同步更新**：
   - `lib/ui/widgets/proxy_panel.dart` 区分全局模式（直连 / 跟随系统 / 自定义）与插件模式（直连 / 使用全局代理 / 自定义，兼容旧 `system`）；插件选「使用全局代理」时实时展示当前全局代理状态并监听 `ProxyCache.revision`。
   - `lib/ui/settings_page.dart` 在源设置弹窗与卡片展开区嵌入插件级 `ProxyPanel`，折叠态摘要行直接显示该插件自身代理模式并支持点按展开详情。
   - `lib/ui/settings/global_proxy_settings_page.dart` 更新副标题与说明文案，明确全局代理仅作用于系统能力及显式选择「使用全局代理」的插件。

## Alternatives considered

- **维持全局代理默认覆盖所有插件，仅提供黑名单排除列表**：用户每装一个直连插件都要手动加入排除名单，默认行为与绝大多数国内源直连场景相反，且无法为特定插件指定独立代理。否决。
- **把插件代理继续塞进 `global-proxy.json`**：改变既有全局代理文件结构，易与旧版迁移和读取逻辑耦合；单独落盘 `provider-proxies.json` 隔离清晰且天然向后兼容。否决。

## Consequences

- 开启全局代理后，未配置代理的已安装插件与视频源保持直连（接口、封面与视频流均不走全局代理），系统级网络能力仍复用全局代理。
- Rust 代理测试（`cargo test --offline --lib proxy`、`streamproxy::cover_diagnostics_tests`、`tests/zz_t64_proxy_per_provider.rs`）与 Flutter 代理测试（`test/global_proxy_test.dart`、`test/proxy_configs_test.dart`、`test/zz_t1054_proxy_mode_summary_test.dart`）均已更新并新增按 `provider` 路由与插件三态面板回归覆盖。
