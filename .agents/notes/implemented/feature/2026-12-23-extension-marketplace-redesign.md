# Agent Note: 扩展市场大号宽屏弹窗重构与统一改名

Status: implemented

Related: extends [2026-12-22-unified-marketplace-index-and-private-registries.md](2026-12-22-unified-marketplace-index-and-private-registries.md), [2026-12-20-multi-repo-plugin-marketplace-and-updates.md](2026-12-20-multi-repo-plugin-marketplace-and-updates.md).

## Problem

1. 统一清单接入插件、聚合点播源、直播源与多仓索引后，全仓入口仍称「插件市场」，无法准确概括覆盖范围；同时既有对话框把操作按钮、市场源管理、搜索框、分类栏与分区标签堆叠为 6 层头部，挤占浏览空间。
2. 卡片列表采用 `CheckboxListTile` 样式，单装也必须先勾选再点底栏按钮，已装与示例项整行置灰、信息截断严重且无详情视图；聚合源与直播源未同步本机已有配置，重新打开市场仍显示「导入」；公开加速镜像缺乏生效态展示，缺失能力横幅也不能一键补齐。

## Decision

1. **全仓统一改名为「扩展市场」**：同步更新 `source_manager_page.dart`、`source_discovery_page.dart`、`tvbox_source_panel.dart`、`provider_import_dialog.dart` 与市场主弹窗标题及副标题文案。
2. **大号宽屏商店弹窗与两层瘦身头部**：在 `lib/ui/widgets/github_plugin_install_dialog.dart` 将弹窗升级为 `920px` 宽（高 `86%` 视口）双列卡片网格（窄屏自动单列）；顶部仅保留标题与右侧紧凑工具区（`一键更新全部`、`市场源 (N) · 镜像` 管理入口、刷新），内容首行融合分区导航与搜索框，次行放置轻量分类/状态/来源筛选条与「批量选择」开关。
3. **独立详情与市场源管理弹窗**：新增 `lib/ui/widgets/marketplace_sheets.dart`，封装类型视觉徽章、`MarketplaceDetailDialog`（展示完整描述、全部 `@csp` 能力、依赖插件、来源仓库/清单路径/下载地址/SHA-256 及一键复制与直达安装/更新）、`MarketplaceRegistryManagerDialog`（集中展示公开加速镜像生效状态、快速加入公开仓库、市场源启停/仅看此源/移除及私有源入口），并迁移增强 `PrivateRegistryDialog` 与 `MirrorSettingsDialog`（支持「恢复直连」）。
4. **六项交互与状态闭环**：
   - 默认单卡直装/更新，按需切换批量选择模式；保留 `isDemoProvider` 示例源「示例 · 仅查看」锁定态不可安装。
   - 新增状态筛选（插件 `全部状态 / 未安装 / 可更新 / 已安装`；聚合源/直播源 `全部状态 / 未导入 / 已导入`）与 `可更新 → 未安装 → 已安装 → 异源 → 示例` 稳定排序。
   - 点击卡片打开详情弹窗查看完整信息与技术元数据。
   - 加载市场时并行拉取 `SourinApi.sourceCatalogGet()` 归一化比对本机聚合源与直播源 URL，自动标记「已导入」并避免重复导入。
   - 启动与保存后同步 `SourinApi.pluginMarketplaceMirrorGet()`，在顶栏按钮与市场源管理弹窗中明确展示当前加速镜像或直连状态。
   - 缺失 `@csp` 能力横幅新增「一键补齐 (N)」直达安装当前可见的可装缺失插件。

## Alternatives considered

1. **改为独立二级路由页面**：拒绝；从聚合源导入结果弹窗跳转补装缺失 `@csp` 能力时需要叠加在当前导入上下文之上，大号宽屏弹窗既释放了桌面双列浏览空间，又保持全入口体验一致。
2. **仅保留批量勾选模式**：拒绝；日常多数操作是安装或更新单个插件/源，默认单卡直装显著降低点击成本，批量选择按需展开即可覆盖多选场景。

## Consequences

- `lib/ui/widgets/marketplace_sheets.dart` 与 `lib/ui/widgets/github_plugin_install_dialog.dart` 均仅依赖 `package:material_ui/material_ui.dart` 与既有 `AppIcons` / `miuix_controls.dart`，未引入新第三方依赖。
- 示例源锁定、同 ID 跨源归属防护、私有源钥匙串隔离及公开加速镜像不经过私有源等既有安全契约完全保持不变。
- `test/github_plugin_install_dialog_test.dart` 与全仓入口测试已覆盖单卡直装、批量模式、详情弹窗、状态筛选与排序、本机已导入源同步、加速镜像状态展示及缺失能力一键补齐。
