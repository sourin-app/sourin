# Agent Note: Touch right-center lock button, segmented tab focus cleanup, and cross-source history merge

Status: implemented

Related: [2026-12-19-mobile-system-av-lock-and-danmaku-font.md](./2026-12-19-mobile-system-av-lock-and-danmaku-font.md)

Applies: 2026-12-19, Flutter mobile player controls, Miuix segmented tabs, and watch history preview.

## Problem

1. Touch screen-lock entry previously sat in `PlayerBottomBar` while the unlock button sat on the left edge, cluttering the bottom bar and splitting lock/unlock ergonomics across different screen regions.
2. Switching from 「追更」 to 「历史」 via pointer or touch left a blue focus border (`theme.colors.primary`) on the previously focused 「追更」 segment because `MiuixSegmentedTabs._select` did not release or move focus and `GlassInteractive` retained `_focused = true` outside keyboard focus highlight mode.
3. Watching the same title across multiple online sources produced duplicate cards in the history tab and inflated the 「历史 N」 badge count.

## Decision

1. **Right-center touch lock/unlock button**:
   - Removed `onLockControls`, `lockControlsKey`, and the lock action from `PlayerBottomBar` and `_BottomBar`.
   - Added `TouchPlayerLockButton` in `lib/ui/player_page.dart`, mounted only when `widget.isTouchOnly` at `Positioned(right: 16, top: 0, bottom: 0)` wrapped in `SafeArea` + `Center`.
   - Unlocked state renders `ValueKey('player_lock_controls_button')` synced with `_controlsLive` and `_controlsFade` while controls are visible and no sheet/occupied state is active. Locked state renders `ValueKey('player_unlock_controls_button')` at the same right-center coordinates controlled by `_unlockButtonVisible` with 3-second auto-hide.
2. **Segmented tab focus highlight hygiene**:
   - Updated `MiuixSegmentedTabs._select` in `lib/ui/widgets/shelf_tabs.dart` to move focus to `items[index]` when `FocusManager.instance.highlightMode == FocusHighlightMode.traditional`, and to unfocus stale primary-focused tab children in `_group` when in touch/pointer mode.
   - Updated `GlassInteractive` in `third_party/flutter_miuix/lib/src/theme/miuix/glass/internal/interactive.dart` to listen to `FocusManager.instance.addHighlightModeListener`, gate focus highlight on `FocusHighlightMode.traditional`, and clear stale `_focused` state on pointer tap.
3. **Cross-source watch history deduplication**:
   - Added `normalizeHistoryWorkTitle` in `lib/ui/widgets/watch_history.dart` to fold full-width ASCII, trim whitespace, lowercase, and strip trailing bracketed/token year and quality/edition tags (`[2011]`, `(2024)`, `4K`, `1080P`, `蓝光`, etc.).
   - Updated `watchHistoryPreview` to group online items by normalized work title (keeping the highest `updatedAt` entry as primary and backfilling missing `cover` / `episodeTitle` from older duplicates), while keeping local files (`provider == 'local'`), empty titles, and bare video filenames keyed by `(provider, nativeId)` to prevent false merges.
   - Returned `merged.length` as `count` so the 「历史 N」 tab counter matches the deduplicated work list.

## Alternatives considered

- Keeping lock in `PlayerBottomBar` and only moving unlock to the right edge: rejected because users expect lock and unlock to share the same ergonomic thumb anchor on the right-center edge and keep the bottom bar uncluttered.
- Disabling `FocusableActionDetector` focus ring globally on `GlassInteractive`: rejected because desktop keyboard and TV D-pad navigation rely on `FocusHighlightMode.traditional` focus borders.
- Merging history rows in SQLite / Rust storage directly: rejected because per-source progress rows must stay intact for resume and source-specific playback; merging in `watchHistoryPreview` is non-destructive and immediately unifies both homepage shelf and follow page.

## Consequences

- Touch players present a single consistent right-center circular lock/unlock anchor without crowding `PlayerBottomBar`.
- Clicking between segmented tabs in pointer/touch mode never leaves a stale blue focus border on previous tabs, while keyboard/TV arrow navigation continues to show focus rings accurately.
- Duplicate online history entries for the same work across sources collapse into a single most-recent card with backfilled metadata and an accurate deduplicated history count; local file history remains strictly path-isolated.
