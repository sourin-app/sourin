# Agent Note: Search Content-Kind Filtering and Settings Card Spacing Alignment

Status: implemented

Related: builds on [2026-12-19-settings-page-layout-and-copy-polish.md](2026-12-19-settings-page-layout-and-copy-polish.md), [2026-12-18-android-tv-search-remote-multidevice-m3.md](2026-12-18-android-tv-search-remote-multidevice-m3.md), and [2026-11-08-miuix-source-discovery-and-search-controls.md](2026-11-08-miuix-source-discovery-and-search-controls.md).

Applies: 2026-12-19, `lib/ui/search_page.dart`, `lib/ui/widgets/settings_kit.dart`, and `lib/ui/settings_page.dart`.

## Problem

1. **Mixed content types in aggregated search**: Searching titles such as「罗小黑」surfaced single-source music compilations and short UGC clips in the first row ahead of multi-source film/TV titles, and the search summary bar offered no way to filter film/TV entries from video/music entries.
2. **Inconsistent settings card widths and spacing**:
   - `_RemoteBlock` (`SettingsDisclosure`) sat directly on top of the「全局代理」`SettingsEntryRow` with 0px gap.
   - Inside「外观与数据」, redundant `SizedBox(height: Sp.x3)` spacers stacked on top of `SettingsBlock`'s `bottom: Sp.x8` (creating 44px gaps), while「界面模式」was interleaved between entry rows and its `MiuixCard` shrank to intrinsic content width instead of filling the row width.

## Decision

1. **Search content classification, ranking, and filter segment (`lib/ui/search_page.dart`)**:
   - Add `enum SearchContentKind { all, filmTv, videoMusic }` and top-level classifier `classifySearchEntryKind({required String provider, required String sourceName, required MediaItem item})` using generic source/category/duration/creator heuristics without hardcoding specific video site names.
   - Tag each `AggregatedSearchWork` with `contentKind` during `aggregateSearchHits`: any work matched by at least one film/TV source is classified as `filmTv`; works matched exclusively by video/music sources are classified as `videoMusic`.
   - Rank aggregated works so film/TV works (with multi-source titles favored over single-source titles when both match the query) appear ahead of `videoMusic` entries, preserving title similarity descending and arrival order stability within each tier.
   - Add `_ContentKindSegment`（「全部」「影视」「视频/音乐」with work counts）inside `_SearchResultSummaryBar` alongside「按作品 / 按源」. Render it only when viewing「全部」sources and at least one `videoMusic` work exists; selecting a specific source in the left rail / chips hides the content filter and shows that source's complete items. Reset `_contentKind` back to `all` on new search, clear, and provider reload.
2. **Settings full-width block cards and uniform spacing (`lib/ui/widgets/settings_kit.dart`, `lib/ui/settings_page.dart`)**:
   - In `SettingsBlock.build`, stretch the outer `Column` (`CrossAxisAlignment.stretch`) and wrap boxed `miuix.MiuixCard` in `SizedBox(width: double.infinity, ...)`, keeping narrow-screen `header` `CrossAxisAlignment.start` and preserving `EdgeInsets.only(bottom: Sp.x8)` (top=0) so `task44_header_spacing_test.dart` invariants remain intact.
   - Wrap `_RemoteBlock`'s `SettingsDisclosure` in `Padding(padding: EdgeInsets.only(bottom: Sp.x2))` to match `SettingsEntryRow` rhythm before「全局代理」.
   - In「外观与数据」, remove redundant `SizedBox(height: Sp.x3)` spacers after `SettingsHomeModePanel` and `SettingsMotionPanel`, place the three card blocks (`SettingsHomeModePanel`, `SettingsMotionPanel`,「界面模式」) contiguously, and group the five `SettingsEntryRow` entries（「外观」「自定义 HTML 首页」「备份与恢复」「数据管理」「关于」）contiguously beneath them.

## Alternatives considered

- Adding bottom padding directly inside `SettingsDisclosure` (`lib/ui/widgets/settings_disclosure.dart`): outside file ownership and unnecessary since `_RemoteBlock` is its sole caller; wrapping at `_RemoteBlock` achieves the exact 8px rhythm without modifying out-of-scope widgets.
- Filtering out `videoMusic` hits permanently during stream ingestion: would break user expectations when intentionally searching for music compilations or clips, and would obscure what specific sources returned when inspecting a single source in the left rail.
- Changing `SettingsBlock` top padding to fix inter-widget spacing: explicitly forbidden by `test/task44_header_spacing_test.dart` because it doubles stacked block gaps.

## Consequences

- Aggregated search prioritizes multi-source film/TV works ahead of music compilations and short UGC clips, while exposing a lightweight content-kind filter only when mixed results occur.
- Settings cards (including「界面模式」) stretch uniformly to full row width,「局域网遥控」and「全局代理」keep `Sp.x2` spacing, and「外观与数据」eliminates 0px/44px spacing jumps without regressing existing header/block spacing gates.
