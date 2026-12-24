# Agent Note: 修复源健康状态残留标红与 list_plugins 残留示例插件误报

Status: implemented

Related: [../feature/2026-12-23-per-plugin-proxy-default-direct.md](../feature/2026-12-23-per-plugin-proxy-default-direct.md) — extends `SourceHealthStore` and `list_plugins` so stale historical request failures and legacy demo files do not mislead users on source management cards.

## Problem

1. **历史失败残留导致源卡片长期标红**：
   - `SourceManagerPage._sourceHealth` 此前只要 `snapshot.latestFailure != null` 就将整个源卡片摘要标红，即使该源在更晚的时间已通过其他操作（如搜索、首页或分类）成功响应，或该失败发生在数天前；
   - `SourinApi.setProxyConfig` / `clearProxyConfig` / `setProxyPassword` 切换单源代理或全局代理后未失效受影响源的健康快照，导致旧网络环境下产生的错误持续残留；
   - 请求记录弹窗缺少用户手动清除历史记录的入口。
2. **`list_plugins` 将历史残留 `demo.js` 误报为未注册插件**：
   - `AppState::bootstrap` 与 `reload_plugins` 均已跳过历史残留的 `demo.js`，但 `commands_provider::list_plugins` 扫描磁盘 `.js` 时未跳过 `DEMO_PROVIDER_ID`，导致插件列表将其展示为「已解析但未注册」。

## Decision

1. **区分活跃失败与历史失败，同时保持同批次与同操作契约**：
   - 在 `lib/core/source_health.dart` 的 `SourceHealthSnapshot` 新增 `latestRequest` 与 `activeFailure`：当更新的成功请求属于**不同操作**且晚于最近失败超过 5 分钟（`crossOperationRecoveryWindow`）时，`activeFailure` 返回 `null`，不再把源卡片染红；同一批次内的并发失败或同一操作不同资源的失败仍继续显示。
   - 在 `SourceHealthStore` 新增 `staleFailureThreshold`（24 小时）与 `isFailureStale`，`lib/ui/settings/source_manager_page.dart` 对超过 24 小时的较早失败降级为中性色并标注「（较早）」，同时在「请求记录」弹窗提供「清除记录」按钮（调用新增的 `clearProvider`）。
2. **代理配置变更联动失效健康记录**：
   - 在 `SourceHealthStore` 新增 `invalidateAll()`；`lib/core/sourin_api.dart` 在 `setProxyConfig` / `clearProxyConfig` / `setProxyPassword` 写后对单源调用 `invalidateProvider(provider)`，对全局代理（`__global__`）调用 `invalidateAll()`。
3. **统一 `list_plugins` 对历史残留 `demo.js` 的过滤**：
   - 在 `rust/sourin_core/src/commands_provider.rs` 的 `list_plugins` 扫描逻辑中跳过 `meta.id == crate::registry::DEMO_PROVIDER_ID`，并在 `rust/sourin_core/src/state.rs` 补充回归断言。

## Alternatives considered

- **在 `SourceHealthStore.load()` 中直接丢弃超过 24 小时的记录**：会破坏已有持久化单测中固定旧时间戳记录的加载契约，且用户点开「请求记录」弹窗时无法回顾较早记录。改为模型层保留历史、UI 展示层区分活跃/陈旧失败并提供手动清除按钮。

## Consequences

- 已恢复正常的源卡片不再被数天前的旧操作失败持续标红；切换代理后旧网络报错立即清除；用户可在请求记录弹窗中一键清空历史记录。
- 旧数据目录若残留 `demo.js`，不再在插件列表中出现「已解析但未注册」的误报提示。
