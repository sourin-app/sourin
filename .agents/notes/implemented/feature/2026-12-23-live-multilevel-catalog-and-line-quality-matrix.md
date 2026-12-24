# Agent Note: 直播多级目录、线路与清晰度二维独立切换、无分类分区及自定义分组扩展

Status: implemented

Related: extends [2026-10-18-live-channel-groups-and-cold-start.md](2026-10-18-live-channel-groups-and-cold-start.md), [2026-12-19-live-cover-grid-and-portrait-layout.md](2026-12-19-live-cover-grid-and-portrait-layout.md).

## Problem

1. 既有直播源模型仅支持单层扁平分类（`LiveChannel.group`），无法表达聚合类直播插件的多级层级结构（插件 → 平台 → 分类[→子分类] → 分页直播间），也不支持动态目录懒加载与分页拉取。
2. 既有直播流切换逻辑将不同线路与不同清晰度混为一维列表展示，无法在保持当前线路的前提下切换清晰度，也无法在保持当前清晰度的前提下切换线路，起播失败回退亦未区分「先同清晰度换线、再降画质」。
3. 未提供分类的直播源或频道与已提供分类项混排在同一列表，缺少「已分类在上、未提供分类在下并明确分区」的视觉区分。
4. 直播自定义分组仅支持勾选具体源或具体频道，无法按平台或平台下指定分类整组收录，面对多平台动态直播插件维护成本高。

## Decision

1. **Rust 核心多级目录与流维度模型扩展（向后兼容）**：
   - `rust/sourin_core/src/model.rs`：扩展 `StreamCandidate` 增加可选字段 `quality_id`、`line`、`line_id`（均带 `#[serde(default, skip_serializing_if = "Option::is_none")]` 与驼峰 `serde(alias)`）；扩展 `LiveChannel` 增加 `platform`、`platform_id`、`category`、`category_id`、`category_path`；新增 `LiveCatalogNodeKind`、`LiveCatalogNode` 与 `LiveStreamRequest`。
   - `rust/sourin_core/src/provider.rs`、`plugins/mod.rs`、`plugins/csp_adapter.rs`、`registry.rs`、`commands.rs`、`ffi.rs`：新增 `has_live_catalog`、`live_catalog`、`live_category_channels`、`live_stream_with_options` 及 `prioritize_live_stream_selection`，通过 FFI 暴露 `get_live_catalog` 与 `get_live_category_channels`，同时扩展 `get_live_stream` 接收可选 `line` / `quality` 参数；纯动态目录插件通过 `has_catalog: true` 在直播源列表中保留可见。
2. **Flutter 侧线路与清晰度二维独立矩阵**：
   - `lib/core/live_quality.dart`：在保留既有 `formatLiveQualityLabel`、`buildLiveQualityEntries`、`LiveQualityEntry` 与 `buildLiveQualityOptions` 公开签名的前提下，新增 `LiveLineTier`、`LiveQualityTier`、`LiveMatrixSelection` 与 `LiveStreamMatrix`。
   - 新插件显式提供 `line`/`lineId` 与 `quality`/`qualityId` 时按二维独立建模；老插件未提供 `line` 字段时按同清晰度候选序号自动归纳为「线路 1 / 线路 2 ...」；单线路隐藏线路按钮、单清晰度隐藏清晰度按钮；交叉切换优先保活另一维度（缺失时回落并提示）；起播失败通过 `pickNextFallback` 优先同清晰度换线再降画质。
   - `lib/core/live_stream_loader.dart`、`lib/ui/widgets/live_embedded_player.dart`、`lib/ui/player_page.dart`、`lib/ui/live_page.dart` 接入二维矩阵、独立线路/清晰度菜单及选线重解析透传。
3. **多级直播目录、缓存分页与无分类分区展示**：
   - `lib/core/sourin_api.dart`：新增 `getLiveCatalog`（5 分钟 TTL 内存缓存）与 `getLiveCategoryChannels`（60 秒 TTL 内存缓存），并扩展 `getLiveStream` 支持 `line`/`quality` 维度缓存键与失效。
   - `lib/ui/live_page.dart`：新增顶层纯函数 `liveChannelHasCategory`、`liveProviderHasCategories`、`sortLiveProvidersByCategorization`、`partitionLiveChannelsByCategory`。未提供分类的源默认排在有分类源下方；频道列表同时存在已分类与未提供分类频道时，以「已分类频道」（`live-section-categorized`）在上、「未提供分类」（`live-section-uncategorized`）在下分区渲染。选中具体动态目录源后支持面包屑逐级下钻（平台 → 分类/子分类 → 分页直播间与「加载更多」），静态字段模式提供平台/分类快捷筛选条。
4. **自定义分组扩展支持平台与分类规则**：
   - `lib/core/ui_prefs.dart`：保留 `live_channel_groups`（v2）与 `live_source_groups`（v1）完全兼容，新增 `LiveCatalogGroupRule` 与 `live_catalog_group_rules`（v3）持久化接口，支持按「整个平台」或「平台下指定分类」收录频道。
   - `lib/ui/live_page.dart` 与 `lib/ui/settings/live_groups_page.dart`：扩展 `liveGroupAllowsChannel`、直播页分组管理弹窗与设置页直播分组管理，支持混合勾选、改名同步与删除清理。

## Alternatives considered

1. **直接替换 `live_channel_groups` 存储结构**：拒绝；会破坏旧版本用户已配置的频道分组数据，独立新增 `live_catalog_group_rules`（v3）并与 v1/v2 合并求值可保证零迁移风险。
2. **用单维扁平列表拼接「线路 · 清晰度」文案**：拒绝；当存在多线路与多清晰度笛卡尔积时选项数量膨胀且无法保活另一维度，拆分为二维 `LiveStreamMatrix` 更清晰且向下兼容老插件。
3. **只支持动态目录接口而放弃静态字段**：拒绝；大量轻量直播源仅通过单次列表返回 `platform`/`category`/`group` 字段，双轨兼容静态字段与动态分页接口可同时覆盖两类插件。

## Consequences

- 零新增第三方 Rust crate 或 Flutter/Dart 依赖，旧版插件、旧版 M3U 源与旧版分组配置完全向后兼容。
- Rust 单元测试（`commands::tests`、`plugins::tests::live_catalog`）与 Flutter 单元测试（含新增 `test/live_multilevel_catalog_and_matrix_test.dart` 及既有核心直播测试共 123 项）全部覆盖上述四项能力与向后兼容契约。
