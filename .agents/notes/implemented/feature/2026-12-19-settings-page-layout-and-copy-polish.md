# Agent Note: Settings Page Top-Level Layout and Copy Polish

Status: implemented

Related: consolidates settings groups introduced alongside [2026-12-18-android-tv-search-remote-multidevice-m3.md](2026-12-18-android-tv-search-remote-multidevice-m3.md) and [2026-12-18-source-manager-ux-edit-and-menu-polish.md](2026-12-18-source-manager-ux-edit-and-menu-polish.md).

Applies: 2026-12-19, `lib/ui/settings_page.dart` top-level `SettingsPage.build`.

## Problem

The top-level settings page accumulated fragmented sections over time:

- Two adjacent appearance groups (`外观` and `数据与外观`) duplicated section intent.
- `远程` stood alone above content sources while `全局代理` sat inside `内容源与插件`.
- Entry subtitles exposed internal implementation terms (such as `登录态复用`, `片段下载并发`, `安装 / 编辑 / 更新 / 排序 / 代理`) and long slash-separated lists.

## Decision

Consolidate the top-level settings list in `lib/ui/settings_page.dart` into four non-overlapping groups with uniform `Sp.x3` inter-group spacing and concise user-facing subtitles (12-16 characters):

1. **内容与账号**: `源` (`共 N 个源 · 管理与排序`), `SourceDiscoveryEntry`, `账号中心` (`管理网盘与站点登录`), `弹幕源` (retains dynamic status subtitle and optional `dan-api` guide), `直播分组` (`管理直播频道分组与筛选`), `Emby` (`连接个人媒体服务器`).
2. **播放与操作**: `播放与下载` (`缓存大小、下载与反馈`), `片头片尾` (`暂无片头片尾，可在播放器设置` / `已设置 N 部作品的跳过点`), desktop `PC 播放手势` (`键盘方向键与鼠标快捷操作`), `触摸手势` (`单击、双击快进与长按倍速`), and touch-only inline `播放手势` block.
3. **网络与连接**: non-touch `_RemoteBlock` (LAN remote control) and `全局代理` (`统一配置源与弹幕网络代理`).
4. **外观与数据**: `SettingsHomeModePanel`, `SettingsMotionPanel`, `外观` (`当前：… · 切换主题模式`), non-TV `自定义 HTML 首页` (`自定义首页内容与页面模板`), `界面模式` block, `备份与恢复` (`导入导出本机数据与云同步`), `数据管理` (`查看空间占用并按类清理`), and `关于` (retains core version label).

Compatibility anchors remain untouched:

- Header subtitle `'内容源、网络与同步'` and header-to-first-block `Sp.x8` spacing.
- All entry titles, tap callbacks, device/TV visibility gates, and `ValueKey` anchors (`settings-ui-mode-block`, `settings-ui-mode-choice`).

## Alternatives considered

- Keep `远程` as a fifth top-level group: preserves fragmentation across network/connection settings.
- Rename entry titles or header subtitle: breaks existing widget and spacing regression tests.

## Validation

- `flutter analyze --no-pub lib/ui/settings_page.dart`: 0 errors (36 pre-existing warnings/infos outside the modified region).
- `flutter test --no-pub test/account_center_page_test.dart`: 12/12 passed.
- `flutter test --no-pub test/tv_search_and_settings_test.dart test/playback_download_settings_test.dart`: blocked during compilation by an out-of-scope file (`lib/ui/detail_page.dart:1257`, missing required named parameter `currentLineIndex` in `episodeNearPosition`).

## Consequences

- Settings top-level navigation converges to four distinct groups (`内容与账号`、`播放与操作`、`网络与连接`、`外观与数据`) with uniform spacing and non-technical subtitles.
- `tv_search_and_settings_test.dart` scrolls to `remote-scan-peers` under `网络与连接` before tapping, and `player_gestures_test.dart` matches the TV-aware desktop/touch gating syntax.
