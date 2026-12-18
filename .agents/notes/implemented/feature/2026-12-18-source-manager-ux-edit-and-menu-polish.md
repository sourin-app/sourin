# Agent Note: 源管理页重构、全源在线编辑、订阅错误去重与菜单/配置弹窗美化

Status: implemented

## Problem

源管理页顶部筛选区与操作栏堆叠杂乱，360px 窄屏软键盘弹起后容易将匹配结果挤出首屏视口；点击「源设置」弹窗时直接复用了带拖拽槽与重复标题的列表项 `_ProviderCard`，层次不清晰；除 HTTP 与 JS 源外，TVBox / M3U 直播等托管源缺少统一的在线配置编辑入口；多订阅同源或更新失败状态在卡片与概览行中存在重复提示；同时右键/更多菜单（`AppMenuButton`）的视觉密度与交互反馈有待统一。

## Decision

1. **源管理页工具栏与窄屏收紧（`lib/ui/settings/source_manager_page.dart`）**：将搜索框、主要导入操作、类型/来源/状态筛选与维护操作分层排布；在 `< 600px` 窄屏视口下保留 `Wrap` 折行并收紧纵向间距，同时将搜索框置于折行控件下方紧邻结果列表，确保软键盘弹起后匹配源卡片保持在视口与懒加载范围内可直接到达。
2. **订阅状态去重与内联展示（`lib/ui/settings/source_manager_page.dart`）**：将订阅更新时间、失败原因与待处理汇总收敛至 `_originInlineStatus`，避免在订阅概览行与来源摘要中重复堆叠错误提示。
3. **源设置弹窗与全源在线编辑（`lib/ui/settings_page.dart`、`lib/core/sourin_api.dart`）**：新增专用于弹窗的分组卡片视图 `_SourceSettingsModalBody` 替代 `_ProviderCard`，保留 `onEdit: () => _editProvider(provider)` 并为非 HTTP / 非示例托管源接入 `openManagedSourceConfigEditor`，实现全源在线编辑与保存后自动刷新。
4. **菜单样式美化（`lib/ui/widgets/app_menu.dart`）**：统一紧凑模式按钮尺寸、描边与弹出卡片样式，保持深浅主题与危险项高亮一致。

## Related notes

- [源卡片弹窗草稿](./2026-11-21-source-cards-modal-drafts.md)
- [Miuix 共享菜单与弹窗](./2026-11-08-miuix-shared-menus-and-dialogs.md)
- [多聚合源精确指纹去重与豆瓣首页优先绑定](./2026-12-18-tvbox-dedup-and-douban-home.md)
- [TVBox 源更新时间](./2026-10-31-tvbox-source-update-time.md)

## Alternatives considered

- 在 360px 窄屏下将操作栏改为横向滚动会破坏窄屏折行测试约束，因此保留 `Wrap` 折行并调整搜索框位于折行控件下方，兼顾折行与软键盘弹起后的结果可达性。
- 继续在源设置弹窗中复用列表项 `_ProviderCard` 虽改动最小，但会保留冗余标题与拖拽语义，不符合弹窗分组结构。

## Consequences

- `provider_import_test.dart`、`source_manager_compact_test.dart`、`source_management_v2_test.dart`、`source_manager_availability_origin_test.dart`、`source_manager_origin_recovery_test.dart`、`tvbox_origin_update_clock_ui_test.dart`、`tvbox_origin_subscription_ui_test.dart`、`t137_app_menu_test.dart` 全部通过（`t138_app_menu_shots_test.dart` 默认按环境变量跳过）。
- 既有提交 `34abb4271` 引入的 `PluginEditDialogBody` 双输入框与 `_installJs` 行为变更导致 `source_mutation_refresh_test.dart`（9 项）与 `task43_plugins_subpage_test.dart`（8 项）存在既有断言失配，需在允许修改对应测试文件时同步更新。
