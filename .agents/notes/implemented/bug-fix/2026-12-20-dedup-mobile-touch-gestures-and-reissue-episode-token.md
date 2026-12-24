# Agent Note: 移除手机设置页重复播放手势入口并自动重签过期剧集令牌

Status: implemented

Related: [设置页四分组布局](../feature/2026-12-19-settings-page-layout-and-copy-polish.md), [来源与线路恢复](2026-12-19-source-line-persistence-slow-probe-and-mobile-logs.md)

## Problem

1. 手机端设置页「播放与操作」分组中同时渲染了「触摸手势」二级页入口和一整块内联「播放手势 · 触摸操作」卡片，造成同一功能两处重复。
2. `app_drama_protocol` 将签发的剧集令牌保存在纯内存账本中，应用重启后直接从历史/续播入口调用 `resolve` 会触发「所选剧集未由当前来源签发，请刷新详情」，无法直接起播。

## Decision

1. 删除 `lib/ui/settings_page.dart` 中手机端重复的内联「播放手势」区块及因此未引用的 `_GestureToggle` 别名，统一保留「触摸手势」二级页入口。
2. 在 `lib/ui/player_page.dart` 的三处 `resolveStream` 调用处接入 `_resolveStreamReissuingIfNeeded`：保持 Rust 侧严格签发校验不变，仅当 Dart 侧收到未签发/过期剧集令牌错误时，自动静默拉取一次详情并用 `matchingEpisodeOnLine` 匹配同线路同集的新令牌后重试一次起播。

## Alternatives considered

- 放宽 Rust `app_drama_protocol` 签发账本校验允许未签发令牌直接发上游请求：违背既有安全契约并破坏负向单测，已否决。
- 保留设置页内联播放手势并删除「触摸手势」入口：与同组「播放与下载」「片头片尾」的二级页规范不一致，已否决。

3. 在 `_resolveStreamReissuingIfNeeded` 中补充 `generation` 与 `sessionGen` 校验，仅在第二次 `resolveStream` 成功返回后再更新 `_episodes` / `_epIndex` / `_selectedFlag`，避免快速切集/切线竞态与失败污染。
4. 将「GitHub 安装」按钮提到 `lib/ui/settings/source_manager_page.dart` 顶部主按钮栏（与「安装 JS」并列），并补充 `test/reissue_episode_token_and_touch_gestures_test.dart` 回归。

## Consequences

- 手机端设置页仅保留「触摸手势」单入口。
- 跨重启从历史/续播直接起播 `app_drama` 来源时，可自动静默刷新详情并续播，不再卡在未签发报错。
