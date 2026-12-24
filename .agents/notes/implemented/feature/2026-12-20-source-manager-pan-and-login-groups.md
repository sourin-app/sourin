# Agent Note: 源管理页自动分为网盘、需要登录与免登录三组

Status: implemented

Related: [源管理页自动独立需要登录分组](2026-12-20-login-required-source-group.md), [源管理与协议边界](2026-12-20-configured-player-source-boundary.md)

## Problem

在「源」页面中，网盘类插件与普通需要登录账号的源混在同一个「需要登录」分组或普通列表中，用户难以将网盘插件与其他账号源分开集中管理。

## Decision

1. 在 `lib/core/models.dart` 的 `ProviderManifest` 新增可选字段 `sourceType`（读取 `source_type`），兼容老版本核心与插件清单。
2. 在 `lib/ui/settings/source_manager_page.dart` 新增 `kPanSourceGroupKey = 'pan'` 与 `isPanManagedSource`（仅按 `sourceType == 'pan'` 或 `kind == 'pan'` 判定，零品牌名硬编码），将「源」页面互斥分为三段并置顶高优先级账号源：第 1 段为「网盘」分组（`AppIcons.cloud_outlined` 与中性「网盘」角标），第 2 段为排除网盘后的「需要登录」分组，第 3 段为「免登录源」（平铺视图归入免登录源分组，按聚合分组视图按订阅与独立源分组）；空组不渲染。
3. 在 `test/source_manager_availability_origin_test.dart` 新增平铺与聚合分组双视图的互斥三分组与空组隐藏回归。

## Alternatives considered

- 按插件名称或关键词匹配商业网盘品牌名来归类：违背零站名/零商业品牌硬编码纪律且容易误判，已否决。
- 允许同时声明网盘与需登录的插件在两个组重复显示：会造成重复开关与计数混淆，已否决。

## Consequences

- 声明 `@type pan` 的独立网盘插件会在「源」页面自动归入「网盘」分组，非网盘需登录源归入「需要登录」分组，其余免登录源保持原有视图体验。
- 源管理 4 组测试 68/68 通过，静态分析 0 error / 0 warning。
