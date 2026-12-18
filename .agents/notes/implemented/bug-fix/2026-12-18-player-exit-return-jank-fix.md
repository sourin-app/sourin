# Agent Note: 优化播放页返回时的退场卡顿与主线程阻塞

Status: implemented

## Problem

相关笔记：[2026-11-11-route-pop-content-cache.md](2026-11-11-route-pop-content-cache.md)、[2026-11-17-media-players-before-engine-close.md](2026-11-17-media-players-before-engine-close.md)。

从播放页返回上一页时存在 4 条卡顿热路径：
1. `_exitPlayer()` 发起 `Navigator.pop()` 前未停止 `_progressTimer`、`_bufferPoller`、`DanmakuOverlay` 60fps Ticker 与 mpv 后台帧推送，导致 260ms 退场过渡动画期间持续抢占 UI 线程与纹理通道。
2. 全屏状态下返回时，`_exitPlayer()` 调 `_toggleFullscreen` 回调 `MediaPage` 展开原本隐藏的 `DetailPage` 侧栏并重排整页布局，随后立即销毁该路由。
3. 路由退场快照 `_ExitSnapshot` 对含原生视频纹理的播放页开启离屏光栅快照，触发每帧回退重绘。
4. macOS 端 `createAppPlayerPlatform` 返回 `null`，未启用 `BackgroundPropertyNativePlayer`，缓冲轮询在 UI 主线程同步阻塞等待 mpv 属性锁。

## Decision

1. 在 `lib/ui/player_page.dart` 的 `_exitPlayer()` 确认退场时立即设置退场标记、同步停止 `_progressTimer` 与 `_bufferPoller`、通过轻量局部状态关闭 `DanmakuOverlay` 播放态并异步发起非阻塞 `_player.pause()`。
2. 全屏退场时在 `_exitPlayer()` 与 `lib/ui/media_page.dart` 协调跳过侧栏展开重建与退全屏 Toast，直接恢复窗口全屏与标题栏状态并立即 `pop()`。
3. 在 `lib/ui/widgets/page_transition_route.dart` 对播放路由退场跳过无效离屏快照。
4. 在 `lib/core/app_player_platform_native.dart` 为 macOS 同步启用 `BackgroundPropertyNativePlayer`，并在 `lib/core/app_player.dart` 保持同步重入契约的同时优化非关机退出释放时机。

## Alternatives considered

在 `Navigator.pop()` 前 `await _player.stop()` 会把销毁耗时直接前置到点击返回的瞬间，导致明显假死；采用退场前同步冻结定时器/Ticker + 非阻塞 `pause()` 并在退场后异步释放可在零阻塞前提下消除转场掉帧。

## Consequences

播放页退场首帧即可停止高频轮询与弹幕重绘，全屏返回不再触发侧栏重建，macOS 属性轮询脱离 UI 主线程；新增 `test/player_exit_jank_optimization_test.dart` 与既有播放器退出/标题栏/生命周期回归全部通过。
