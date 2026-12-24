# Agent Note: Live cover field passthrough and adaptive 16:9 grid cards

Status: implemented

Related: extends [../bug-fix/2026-11-11-live-keyboard-lazy-channel-reveal.md](../bug-fix/2026-11-11-live-keyboard-lazy-channel-reveal.md) (grid-stride keyboard reveal) and [2026-10-18-live-channel-groups-and-cold-start.md](2026-10-18-live-channel-groups-and-cold-start.md).

Applies: 2026-12-19, Rust live channel schema/providers and Flutter live channel list / portrait layout.

## Problem

Live channel lists (including the related live channel list below the 16:9 portrait player in `_buildNarrowBody`) rendered a single-column list with small `28x28` logos. Live-stream providers that supply room cover/preview images previously folded `CspItem.cover` only into `LiveChannel.logo`, and IPTV channels with only a station logo lacked a clean 16:9 card presentation.

## Decision

1. **Rust model & providers**:
   - Added `#[serde(default, skip_serializing_if = "Option::is_none")] pub cover: Option<String>` to `LiveChannel` in `rust/sourin_core/src/model.rs`.
   - Updated `rust/sourin_core/src/csp/all_live.rs` to extract fallback cover keys (`cover`, `room_src`, `roomSrc`, `poster`) alongside existing screenshot fields into `CspItem.cover`.
   - Updated `rust/sourin_core/src/csp/provider.rs` to forward `CspItem.cover` into `LiveChannel.cover` (while keeping `logo` populated for backward compatibility), and initialized `cover: None` in `m3u.rs`, `registry.rs`, and `source_check.rs` so IPTV station logos render centered without stretching.
2. **Dart model (`lib/core/models.dart`)**:
   - Added optional `cover` to `LiveChannel` with `fromJson` fallback resolution across `cover`, `poster`, and `snapshot`.
3. **Adaptive 16:9 grid (`lib/ui/live_page.dart`)**:
   - Upgraded `LiveChannelListState` from single-column `ListView.builder` to `LayoutBuilder` + `GridView.builder` (2 columns on portrait mobile and compact panes, scaling to 3–4 columns on wider viewports, with 1-column fallback below 260 px) and updated `_scheduleReveal` to compute target row offsets from `_gridCrossAxisCount` and `_gridRowStride`.
   - Upgraded `_ChannelTileState` to a 16:9 cover card: uses `BoxFit.cover` when `channel.cover` is present; otherwise renders a soft gradient surface with a centered `48x48` `BoxFit.contain` logo (or text fallback). Preserves all existing widget keys, focus nodes, tap/pin callbacks, and active primary border highlight.

## Alternatives considered

- Keeping single-column rows with a larger thumbnail: rejected because portrait mobile below the 16:9 player shows fewer channels per screen and wastes horizontal space on 16:9 room previews.
- Reusing `LiveChannel.logo` directly as `BoxFit.cover` full-bleed artwork: rejected because IPTV `tvg-logo` assets are square or transparent station logos that look distorted when stretched across 16:9 cards.

## Consequences

- Live-stream rooms forward their 16:9 preview images via `LiveChannel.cover` and render as 2-column (mobile) to 4-column (wide) 16:9 cards, while logo-only IPTV channels display centered `48x48` logos on a soft gradient card.
- Keyboard/remote channel reveal scrolling uses exact grid row stride (`_gridCrossAxisCount` / `_gridRowStride`) so distant channel selection remains accurate.

## Verification

- `cargo check --manifest-path rust/sourin_core/Cargo.toml --locked` and Rust `m3u` / `all_live` tests.
- Flutter tests: `live_page_test.dart`, `t65d_live_ui_test.dart`, `t1013_live_filter_test.dart`, `live_selection_layering_test.dart`, `live_channel_keyboard_reveal_test.dart`, `live_startup_handoff_test.dart`, `tv_player_and_live_remote_test.dart`.
