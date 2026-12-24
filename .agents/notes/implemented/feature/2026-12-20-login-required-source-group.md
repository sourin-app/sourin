# Agent Note: 源管理页自动将需要登录的源/插件独立成组

Status: implemented

Related: [源管理与协议边界](2026-12-20-configured-player-source-boundary.md), [源管理布局与文案优化](2026-12-19-settings-page-layout-and-copy-polish.md)

## Problem

在「源」管理页中，声明了 `loginRequired` 或可用性检测为需登录的插件与其他免登录源混在一起展示，用户难以快速集中管理与登录这类来源。

## Decision

在 `lib/ui/settings/source_manager_page.dart` 中新增 `isLoginRequiredManagedSource`（综合 `capabilities.loginRequired` 与 `SourceAvailabilityStore` 的 `loginRequired` 状态），在「源」页面内自动将需要登录的来源独立归入「需要登录」分组（`groupKey = login-required`），同时兼容平铺视图与按聚合分组视图，支持折叠、展开及组内批量启停，并在卡片上展示「需登录」角标。

## Alternatives considered

- 单独新增一个顶级设置页：不符合“仍在源页面内集中管理”的要求，且割裂了筛选与启停操作。
- 仅在按聚合分组视图下生效：默认平铺视图下用户进入源页看不到独立分组，已否决。

## Consequences

- 当存在需要登录的源/插件时，「源」页面自动呈现独立的「需要登录」分组；不存在时不额外占位。
- 不改变后端路由与持久化身份，已有聚合订阅分组和独立源分组测试继续通过。
