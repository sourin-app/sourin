# Agent Note: 修复弹幕自动匹配跨类误绑、支持解绑持久化抑制、弹幕能力插件化并预留短剧类型

Status: implemented

Independent: 本轮同时落地 4 项独立演进：(1) 强化 `danmakuPickVerifiedMatch` / `ExternalDanmakuClient` 的媒体类别、年份与总集数防错绑校验；(2) 新增弹幕绑定/自动匹配后的一键解绑与持久化抑制记录（含错误候选黑名单与缓存精准清理）；(3) 彻底移除内置外部视频站直连弹幕代码、旧 UI 入口与老用户遗留数据，并将跨片源独立弹幕提供能力抽象为通用插件协议（`@type danmaku` + `danmakuSearch`/`danmakuMatch`/`danmakuList`）；(4) 在 Rust、Flutter 与插件模板仓中预留 `@type short-drama` 与 `Capabilities.short_drama`（JS `shortDrama`）供后续短剧拓展。不推翻既有 `sourceNative`（本片源自带弹幕）与 `dan-api` 聚合架构。

## 问题

1. **自动匹配跨类与集数错绑**：长篇动漫（如 205 集《凡人修仙传》）在自动匹配时未将当前播放条目的媒体类别（动漫/剧集/电影）、年份与总集数作为硬约束传入，容易被错误绑定到同名 2025 年电视剧条目。
2. **错误绑定后缺少解绑与持久化抑制**：无论是自动匹配还是手动绑定，一旦命中错误条目后无法在界面直接解绑并拉黑该错误候选，刷新或重播时仍会重复命中同一错误结果。
3. **内置外部视频站直连弹幕耦合**：主仓长期硬编码了一套特定外部视频站的弹幕拉取与导入弹窗（`lib/core/bili/*`、`lib/ui/widgets/bili_import_dialog.dart`），既违背核心零站名与插件化边界，又无法通用扩展到其他独立弹幕源。
4. **插件类型缺少短剧预留**：`@type` 与 `Capabilities` 仅区分 `vod` / `live` / `pan` / `mixed`，未给未来短剧源与独立弹幕源预留类型与能力位。

## 决策

1. **Rust 核心协议扩展（`rust/sourin_core/src/{model.rs,provider.rs,commands_backup.rs,ffi.rs,plugins/mod.rs,plugins/csp_adapter.rs,plugins/github.rs,providers/http.rs,providers/declarative.rs}`）**：
   - `@type` 规范透传新增 `danmaku` 与 `short-drama`；`Capabilities` 新增 `short_drama: bool`（兼容 JS `shortDrama`/`short_drama` 与 HTTP `RemoteCapabilities`）。
   - `DanmakuRequest` 新增 `work_id: Option<String>`；新增 `DanmakuSearchRequest`、`DanmakuMatchRequest`、`DanmakuCandidate`、`DanmakuSearchResult` 及 `MediaProvider::danmaku_search` / `danmaku_match` 默认返回 `Unsupported`，并经 `commands_backup.rs` 与 `ffi.rs` 暴露 `provider_danmaku_search` / `provider_danmaku_match`（桥接层同步剥离 `{provider}:` 前缀）。
2. **Flutter 核心防错绑、解绑抑制与静默清理（`lib/core/{danmaku.dart,batch_bind.dart,danmaku_cache.dart,danmaku_binding_controls.dart,models.dart,sourin_api.dart,ui_prefs.dart}`）**：
   - 经 `mavis-trash` 彻底删除 `lib/core/bili/{bili_api.dart,bili_bind.dart,bili_auto_update.dart}` 与 `lib/core/danmaku_mopen.dart`；`DanmakuCacheChannel` 与 `DanmakuBindChannel` 移除旧内置视频站通道（含 `mopen`），扩充 `DanmakuBindChannel.plugin` 与 `DanmakuPluginBindStore`。
   - `DanmakuMatch` 补充 `animeId` / `type` / `typeDescription` / `year` / `episodeCount` / `sourceTag` 并在 `DanmakuDiskCache` 持久化往返；`danmakuPickVerifiedMatch` 与 `ExternalDanmakuClient.loadFor` 引入媒体类别硬隔离（动漫 vs 剧集 vs 电影）、长篇集数（`>= 80`）与电视剧冲突拦截、集数越界/规模冲突拦截（稀疏分集取 `max(eps.length, maxParsedEpisodeNumber)`）与解绑黑名单过滤。
   - 新增 `DanmakuUnbindRecord`（`recordDanmakuUnbind` / `clearDanmakuUnbindSuppression` / `isDanmakuAutoMatchSuppressed`）持久化记录抑制状态与拉黑的错误 `episodeId`/`workKey`，并在解绑时同步调用 `DanmakuDiskCache.instance.remove` 清除对应缓存。
   - 新增幂等静默清理函数 `purgeLegacyExternalVideoDanmakuData()`，在 `lib/shell.dart` 完成 `UiPrefs.load` 与 `DiskCache.init` 后后台静默删除老用户本地遗留绑定键、渠道开关项与旧渠道磁盘缓存，不弹窗不报错。
   - `lib/core/models.dart` 与 `lib/core/sourin_api.dart` 对齐 `Capabilities.shortDrama`、`ProviderManifest.isStandaloneDanmaku`/`isShortDrama` 与 `providerDanmakuSearch`/`providerDanmakuMatch`/`listStandaloneDanmakuProviders`。
3. **Flutter UI 全面插件化与类型预留（`lib/ui/{player_page.dart,danmaku_search_page.dart,home_page.dart,live_page.dart,settings_page.dart,settings/source_manager_page.dart,widgets/{danmaku_info_panel.dart,danmaku_settings_dialog.dart,marketplace_sheets.dart}}`）**：
   - 经 `mavis-trash` 删除 `lib/ui/widgets/bili_import_dialog.dart` 与断链探针 `lib/t64_play_probe.dart`，并移除 `lib/ui/settings/danmaku_source_page.dart` 中的旧直连站源弹幕入口，清理旧 UI 入口与 `t98` 站名豁免。
   - 播放页透传完整媒体上下文（类别/标签/年份/总集数/解绑黑名单），接入独立弹幕插件自动匹配、手动搜索、单集/批量绑定与多源聚合渲染；状态区、设置弹窗与信息面板提供一键解绑及「恢复自动匹配」入口。
   - 插件市场、设置页与来源管理支持「弹幕源」「短剧」文案与徽标，首页与直播源过滤逻辑自动排除独立弹幕插件。
4. **插件模板仓同步（`/Users/wish/Documents/ChatGPT/sourin-plugins-template`）**：
   - 同步更新类型定义 `types/sourin-plugin.d.ts`、校验脚本 `scripts/validate.mjs`、示例模板 `templates/danmaku-provider.js`、文档与索引文件。

## 备选方案

- 方案 A（未采用）：仅在匹配打分中降低电视剧权重、保留内置外部视频站弹幕为隐藏开关。无法彻底消除跨类误绑，且旧内置直连代码仍持续占用站名豁免与维护成本。
- 方案 B（已采用）：类别与集数规模硬拦截 + 解绑持久化抑制与黑名单 + 彻底下线内置直连并抽象为通用弹幕插件协议，同时为短剧预留标准类型与能力位，架构与边界清晰。

## 影响与验证

- 影响范围：涉及 Rust 插件与 FFI 契约、Flutter 弹幕核心与播放页/弹幕弹窗/插件管理 UI、历史遗留数据静默清理及关联测试套；对未安装独立弹幕插件的用户保持 `sourceNative` 与 `dan-api` 完整可用，且老用户遗留键静默无感清理。
- Rust 单测：`plugins::tests`（171 passed）、`ffi::tests`（20 passed）、`provider_danmaku_search_and_match_ffi_routes_validate_args`、`plugins::github`（16 passed）、`plugins::csp_adapter`（2 passed）、`providers::http`（8 passed）全绿，Release `libsourin_core.dylib` 编译通过。
- Flutter 单测与静态分析：`flutter analyze lib/` 0 error；核心弹幕防错绑/解绑/插件单测（`test/t20261224_danmaku_match_unbind_plugin_test.dart`）、契约/缓存/UI 适配测试全绿。
- 零站名门禁：`test/t98_no_site_names_test.dart` 清理已失效旧豁免后在干净快照目录上 9/9 全绿（零命中、零空豁免）。
- 插件模板仓：`node scripts/build-index.mjs && node scripts/validate.mjs && node --check templates/danmaku-provider.js` 全绿。
