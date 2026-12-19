# Agent Note: Live Platform-A FLV stream signing, cover card persistence/UI, and scroll stability

Status: implemented

Related: extends [../feature/2026-12-19-live-cover-grid-and-portrait-layout.md](../feature/2026-12-19-live-cover-grid-and-portrait-layout.md).

Applies: 2026-12-19, `rust/sourin_core/src/csp/all_live.rs`, `lib/ui/live_page.dart`, and `lib/ui/widgets/live_embedded_player.dart`.

## Problem

1. **Platform-A live playback failed or stalled right after the first frame**:
   - `parse_platform_a_detail` listed `hls` before `flv` even though upstream HLS endpoints currently reject playback with HTTP 403.
   - The Platform-A stream signing helper synthesized a large pseudo-random `uid` (`1_460_000_000_000 + ...`) with legacy `ctype`/`t` defaults and injected `ratio` onto FLV streams, causing CDN anti-abuse enforcement to send only the initial GOP (~0.8–1.2 MB) and terminate with EOF around 0.16 s.
2. **Live channel cards lost covers after cache reload and showed oversized empty footer space**:
   - `_persistCache` in `lib/ui/live_page.dart` omitted `cover` when writing the disk snapshot, so restoring cached channels dropped every 16:9 preview image and forced cards into the 48×48 centered logo fallback.
   - Some live providers populate 16:9 room preview artwork in `channel.logo` instead of `channel.cover`, and the previous card layout used a tall `coverHeight + 76` footer with a tinted fallback backdrop and opaque corner pills.
3. **Channel list scrollbar flickered and jumped during live loading/playback**:
   - The cache snapshot hint text rendered directly above the `Expanded` main layout and toggled visibility with `_streamLoadingActive`, shifting viewport height on every refresh/switch cycle.
   - Repeated `onPlaybackProgress` / `playing` / `buffering` emissions triggered redundant rebuilds and tiny reveal adjustments even when the selected card was already fully visible.

## Decision

1. **Platform-A FLV-first line ordering & signing (`rust/sourin_core/src/csp/all_live.rs`)**:
   - Reordered `parse_platform_a_detail` to collect `["flv", "hls"]` so stable FLV lines are selected first.
   - Updated the Platform-A stream signing helpers to sign with anonymous `uid = 0`, default `ctype = "tars_mp"` and `t = "102"` when absent or legacy, preserve CDN parameters (`fs`, `txyp`, `sphdcdn`, `sphdDC`, `sphd`, `exsphd`), and only attach `ratio` to HLS (`.m3u8`) URLs rather than forcing `ratio` onto FLV original-quality streams.
   - Updated Platform-A `play()` request headers to use the standard browser `User-Agent` and site `Referer`, and synced the Rust unit tests in `all_live.rs`.
2. **Cover persistence, smart cover fallback, and compact 16:9 cards (`lib/ui/live_page.dart`)**:
   - Added `if (c.cover != null) 'cover': c.cover,` in `_persistCache`.
   - Added `_logoLooksLikeLiveCover` in `_ChannelTileState` so non-IPTV room preview URLs (or non-logo/non-icon preview images) stored in `channel.logo` fill the 16:9 cover with `BoxFit.cover`, while IPTV/station logos remain centered `42x42` `BoxFit.contain` inside a neutral rounded badge.
   - Refined the 16:9 card top artwork with a bottom dark gradient scrim, lightweight bottom-left group label, translucent circular top-right pin control, and a tighter `coverHeight + 54` single-line title + compact metadata footer while keeping all existing widget keys, focus nodes, and selection layering guarantees.
3. **Layout and scroll stability (`lib/ui/live_page.dart`, `lib/ui/widgets/live_embedded_player.dart`)**:
   - Folded cache-snapshot and probe status hints into the single-line `_PageHead` subtitle row so the `Expanded` body height no longer changes when `_streamLoadingActive` toggles.
   - Hardened `LiveChannelListState._scheduleReveal` to skip scroll calls when the selected tile is already fully inside the viewport (with a 1 px tolerance) and skipped redundant `setState` in `onPlaybackProgress` when health is already `playable`.
   - Guarded `playing` and `buffering` stream listeners in `LiveEmbeddedPlayer` against no-op duplicate state updates while preserving automatic line failover via `tryNextLine`.

## Alternatives considered

- Keeping the cache/probe notice as a separate vertical block with a fixed reserved height: rejected because it wastes vertical space permanently even when no hint is active; folding it into `_PageHead` keeps the header compact and height-invariant.
- Keeping `ratio` on FLV URLs for Platform-A: rejected because live network verification showed FLV CDN streams with forced `ratio` or fabricated large `uid` trigger immediate post-GOP EOF termination, whereas `uid = 0`, `tars_mp`, `t = 102`, and unforced FLV `ratio` sustained continuous playback across AL/TX/HS CDNs.

## Consequences

- Platform-A rooms prioritize FLV streams signed with anonymous `uid = 0` and browser headers, avoiding 403 HLS failures and first-frame FLV disconnects.
- Cached live channels retain their 16:9 room covers across restarts, non-IPTV logo previews render full-bleed, and cards display denser information without layout overflow.
- Live page height and channel list scroll position remain stable across background refreshes and playback progress updates.
