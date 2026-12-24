# Agent Note: 移除内置豆瓣源并建立只读信息源（`@type catalog` / `catalogOnly`）插件规范

Status: implemented

Related: [2026-12-24-stage3-security-hardening-proxy-plugins-and-crossplatform.md](2026-12-24-stage3-security-hardening-proxy-plugins-and-crossplatform.md) — builds on the Stage 3 security and plugin isolation baseline by removing hardcoded third-party catalog code from the core engine.
Related: [../feature/2026-12-18-tvbox-dedup-and-douban-home.md](../feature/2026-12-18-tvbox-dedup-and-douban-home.md) — replaces hardcoded Douban home/dedup rules with generic `catalogOnly` metadata-driven behavior.
Related: [../bug-fix/2026-12-18-home-daily-rotation.md](../bug-fix/2026-12-18-home-daily-rotation.md) — removes the hardcoded `clear_douban_cache` hook from home daily rotation and manual refresh.

## Problem

1. **内核与客户端残留硬编码第三方榜单源**：Rust 核心内置了 `csp_Douban` 模块以及 `douban_backdrop`、`clear_douban_cache`、`library_covers` 搜索回退、`streamproxy` / `cover_image` 域名防盗链头和降级链等硬编码逻辑；Flutter 端也通过 `isDoubanProviderId`、`isDoubanCatalogProvider`、`ProviderDisplay` 名称映射等方式按 ID/名称猜测榜单源。
2. **插件体系缺少「仅信息/目录来源、无播放能力」的一等类型区分**：此前缺少与 `@type catalog` 联动的标准能力约束，无法在加载期自动关闭 `vod`/`live` 播放位，也无法让源管理、可用性检测、首页置顶与选源排重完全基于插件元数据而非第三方名称硬编码运转。

## Decision

1. **彻底移除 Rust 核心内置 `csp_Douban` 及所有硬编码域名与命令**：
   - 删除 `rust/sourin_core/src/csp/douban.rs` 与 `rust/sourin_core/src/csp/douban_proxy_tests.rs`。
   - 清理 `rust/sourin_core/src/csp/mod.rs`、`rust/sourin_core/src/csp/reference_script.rs`、`rust/sourin_core/src/csp/http_context_factory_tests.rs`、`rust/sourin_core/src/commands.rs`、`rust/sourin_core/src/commands_backup.rs`、`rust/sourin_core/src/commands_provider.rs`、`rust/sourin_core/src/ffi.rs`、`rust/sourin_core/src/library_covers.rs`、`rust/sourin_core/src/live_search_probe.rs`、`rust/sourin_core/src/provider_migration.rs`、`rust/sourin_core/src/registry.rs`、`rust/sourin_core/src/source_check.rs`、`rust/sourin_core/src/source_discovery.rs`、`rust/sourin_core/src/source_discovery_coverage_tests.rs`、`rust/sourin_core/src/state.rs`、`rust/sourin_core/src/streamproxy.rs`、`rust/sourin_core/src/tvbox.rs` 及 `rust/sourin_core/src/feedback_search_policy_tests.rs` 中的全部 `csp_Douban` 与第三方封面/域名特判。
2. **建立通用只读信息源插件规范（`@type catalog` + `capabilities.catalogOnly`）**：
   - `rust/sourin_core/src/plugins/mod.rs`：在 `hydrate_capabilities()` 中支持头部 `@type catalog` 与 `capabilities.catalogOnly` / `capabilities.catalog_only` 双向联动——命中任一条件即自动设置 `catalog_only = true` 并强制关闭 `vod = false`、`live = false` 播放能力位，确保只读信息源不会误入播放/测速链路；封面防盗链头统一由插件自身 `coverHeaders` 声明驱动。
   - `lib/core/models.dart` 与 `lib/core/source_origin_display.dart`：在 `ProviderManifest` 新增 `isCatalogOnly`（`capabilities.catalogOnly || sourceType == 'catalog'`），移除 `isDoubanProviderId` / `isDoubanCatalogProvider`，新增运行期 `CatalogOnlyProviderStore` 缓存并由 `lib/core/sourin_api.dart` 的 `listProviders()` 自动同步。
   - `lib/core/provider_display.dart`、`lib/core/douban_autoplay_resolver.dart`、`lib/shell.dart`、`lib/ui/home_page.dart`、`lib/ui/widgets/home_cinema_view.dart`、`lib/ui/widgets/cover_image.dart`、`lib/ui/widgets/douban_direct_play_page.dart`、`lib/ui/widgets/home_source_picker_dialog.dart`、`lib/ui/widgets/source_switch_dialog.dart`、`lib/ui/widgets/work_source_detail_page.dart`：全部切换为基于 `isCatalogOnlyProvider` / `CatalogOnlyProviderStore` 的通用逻辑，移除 `doubanBackdrop`、`clearDoubanCache` 与硬编码封面头/降级链。
   - `lib/ui/widgets/source_bar.dart`、`lib/ui/settings/source_manager_page.dart`、`lib/ui/settings_page.dart`、`lib/ui/widgets/source_availability_dialog.dart`：在源管理与可用性检测弹窗中将只读信息源显式标注为「仅信息源 · 无播放」/「仅信息源」，说明仅提供视频信息与榜单目录、点击影片后自动匹配可用播放源，并在测速与首页重试中跳过。
3. **豆瓣能力外置为独立本地 JS 插件**：
   - 将原榜单能力完整移植至用户本机插件目录的只读信息源 JS 插件（声明 `@type catalog`、`capabilities.catalogOnly: true` 与二维数组 `coverHeaders`），并同步扩展插件模板仓的 `@type catalog` 校验。

## Alternatives considered

1. **保留内置 `csp_Douban` 并仅在 UI 隐藏**：仍会在开源主仓代码库残留第三方站点域名、特判逻辑与维护负担，违背内核纯净与插件化边界，因此采用彻底移除并外置为本地 JS 插件的方案。
2. **仅靠 `capabilities.catalogOnly` 而不引入 `@type catalog`**：外部插件清单与市场索引在静态扫描头部元信息阶段即可区分源形态，支持 `@type catalog` 并与 `capabilities.catalogOnly` 自动联动可避免声明不一致。

## Consequences

- **正面收益**：主仓 Rust 核心与 Flutter 层完全脱离对单一第三方榜单源的硬编码依赖，任何符合 `@type catalog` 或 `capabilities.catalogOnly: true` 契约的外部信息源插件均可自动获得首页置顶、影院优先、点击跨源寻源播放以及「仅信息源 · 无播放」标识与测速跳过能力。
- **边界与注意**：仅持有 `providerId` 的选源/排重路径依赖运行期 `CatalogOnlyProviderStore`（由 `listProviders()` 自动同步）；测试中若跳过 `listProviders()` 直接构造搜索命中，需按需同步 `CatalogOnlyProviderStore`。

## Verification

- Rust：`cargo test --lib`（受影响模块含 `plugins::tests::catalog_type_and_catalog_only_capability_disable_playback_and_mark_catalog_only`、`provider_migration::tests`、`state::tests`、`source_check::tests`、`library_covers::tests`、`streamproxy::tests`）与集成测试 `zz_parity_builtin_csp_sources`、`stage1_ffi_e2e` 全部通过。
- Flutter：`flutter analyze lib test` 0 error；12 个受影响测试文件（127 条用例）全部通过。
- 零站名门禁：干净快照运行 `test/t98_no_site_names_test.dart` 通过（`offenders=0`、`空豁免条数=0`）。
- 决策笔记门禁：`notes-gate.mjs`、`notes-coverage.mjs --staged`、`notes-supersession.mjs --staged` 全部通过。
