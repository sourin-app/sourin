# Agent Note: 多聚合源精确指纹去重与豆瓣首页优先绑定

Status: implemented

## Problem

Independent: 跨聚合源导入除豆瓣外直接生成 `-2`/`-3` 独立副本，单配置内部未按指纹去重，旧判重仅按 `name|api` 易误合并不同规则地址；同时聚合导入的 `csp-douban-*` 会屏蔽内置 `csp-douban` 注册，前端多处硬编码内置 ID 且首屏失败会永久停用豆瓣并覆写 `UiPrefs.homeSource`，导致首页回落至普通点播源。

## Decision

在 `tvbox.rs` 新增按协议分流的 `canonical_site_fingerprint` 并统一接入 `tvbox_aggregate::plan_dedupe`；导入前先执行单配置内去重，跨订阅命中同指纹主实例时复用运行实例并追加 `TvboxSourceMeta.origin_memberships` 与 `SourceOrigin.related_provider_ids`，订阅改址自动裂变，下线删除先解绑至归零才卸载并自动顺延主归属。在 `provider_migration.rs` 与 `state.rs` 新增一次性幂等迁移 `dedupe_tvbox_v1` 收敛存量副本与 `csp-douban-*`（写入 `provider-id-aliases.json` 并在 `overrides`/`commands` 回退，不改写 SQLite 历史库），解除 `csp_Douban` 对内置 `csp-douban` 的屏蔽。前端统一导出 `isDoubanProviderId`/`isDoubanCatalogProvider` 替换全仓硬编码，影院模式未手动切源时优先绑定已启用豆瓣源并接入切源按钮，失败仅写入会话内降级集合；`sourin_api.dart` 补充解析 `reusedExisting` 与 `detached`。

## Alternatives considered

沿用 `name|api` 判重会误合并同适配器不同规则站；直接改写 SQLite 历史库中的源 ID 存在无唯一配对时的误写风险。

## Consequences

Rust 迁移与跨订阅回归 238/238 通过，Flutter 来源标识、豆瓣首页与源管理回归全部通过。
