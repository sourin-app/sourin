# Agent Note: 消除遥控端口探测绑定竞态并同步 TV 详情豆瓣目录源判据

Status: implemented

## Problem

相关笔记：[../feature/2026-12-18-android-tv-search-remote-multidevice-m3.md](../feature/2026-12-18-android-tv-search-remote-multidevice-m3.md)、[../feature/2026-12-18-android-tv-cinema-player-live-m2.md](../feature/2026-12-18-android-tv-cinema-player-live-m2.md)。

变基复核发现两处边界缺陷：
1. `commands_remote::spawn_remote_server_with_options` 通过 `probe_remote_port` 试绑后立即释放 `TcpListener`，后台 `tokio::spawn` 内的 `remote::server::serve` 再二次 `bind`，同机多实例或高频启停存在 TOCTOU 竞态窗口。
2. `lib/ui/home_page.dart` 中 `_openCinemaDetail` 仍仅判断 `isBuiltinDoubanProviderId`，未同步第二十四节新增的 `isDoubanProviderId` 与 `isDoubanCatalogProvider(manifest)` 目录源判据。

## Decision

1. 在 `rust/sourin_core/src/remote/server.rs` 新增 `serve_with_listener` 复用已绑定套接字；在 `commands_remote.rs` 抽取 `bind_remote_port`，`spawn_remote_server_with_options` 直接将已绑定 `TcpListener` 移交后台服务，彻底消除探测与监听之间的释放窗口（保留 `probe_remote_port` 与 `serve` 原签名）。
2. 将 `lib/ui/home_page.dart` 的 `_openCinemaDetail` 目录源判据对齐为 `isDoubanProviderId(effectiveProvider) || isDoubanCatalogProvider(manifest) || (manifest != null && isCatalogOnlyProvider(manifest))`。

## Alternatives considered

在后台 `serve` 失败时重试顺延端口会引入异步端口漂移，无法在 `spawn_remote_server_with_options` 返回前给出唯一绑定端口；直接移交已绑定 `TcpListener` 可在返回前确定端口并保证无竞态。

## Consequences

消除了端口探测与服务监听之间的 TOCTOU 竞态窗口，并使 TV Hero「查看详情」对第三方豆瓣目录源的识别与 `_openCinemaPickSource` 保持一致；`remote::` 与 `commands_remote::` Rust 单测、`tv_home_cinema_and_detail_test` 及三道 notes 门禁全部通过。
