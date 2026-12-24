# Agent Note: Cloud drive account-supported stream priority, read-only JS pan host bridge, mobile background QR login keep-alive, and clean toast without close button

Status: implemented

Related: extends [2026-11-04-pan-login-modal-and-local-recognition.md](2026-11-04-pan-login-modal-and-local-recognition.md), [../feature/2026-12-18-personal-pan-play-search-and-quota-guard.md](../feature/2026-12-18-personal-pan-play-search-and-quota-guard.md), and [../feature/2026-10-18-settings-direct-entry-and-unified-toast.md](../feature/2026-10-18-settings-direct-entry-and-unified-toast.md).

Applies: 2026-12-19, `rust/sourin_core/src/csp/pan_drive.rs`, `rust/sourin_core/src/plugins/mod.rs`, `rust/sourin_core/src/state.rs`, `lib/ui/widgets/pan_qr_login_dialog.dart`, `lib/ui/settings/pan_settings_page.dart`, and `lib/ui/widgets/app_toast.dart`.

## Problem

1. **Cloud drive video playback defaulted to throttled `raw` stream instead of account-recommended transcode tier**:
   - `pan_drive::video_play` sorted `trans_status == "raw"` ahead of every ready transcoded tier (`!*is_raw` first). Non-SVIP or free-tier accounts on Quark/UC receive severe CDN bandwidth caps (~100 KB/s) on `raw` links even when the server explicitly recommends an unthrottled 4K/2K transcoded tier via `data.default_resolution`.
2. **External JS cloud-drive plugins lacked a credential-safe capability probe, and zero-builtin-source invariant needed an explicit regression guard**:
   - Production startup must expose zero built-in cloud-drive search sources out of the box (only catalog metadata), while user-imported TVBox configs and external JS plugins need a read-only way to check supported drive kinds and login state without ever exposing raw cookies or tokens to third-party scripts.
3. **Mobile QR login failed when switching to another app to scan the code**:
   - On mobile devices, users open `PanQrLoginDialog` and switch to Quark or another scanner app to authorize. Mobile OSes freeze background network sockets, causing `pan_qr_login_poll` to throw an exception; the `catch` block immediately invoked `_stop(...)`, clearing `_key` and destroying the QR session before the user returned. The 3-minute session timeout was also tight for cross-app scanning.
4. **Toast notifications rendered an unnecessary permanent `×` close button**:
   - `AppToaster` constructed `MiuixSnackbarVisuals` with `withDismissAction: true`, adding visual clutter and asymmetric trailing padding on compact ephemeral notifications.

## Decision

1. **Account-tier stream ordering (`rust/sourin_core/src/csp/pan_drive.rs`)**:
   - Prioritize ready transcoded streams matching the server-supplied `data.default_resolution` (`preferred != "raw"`), followed by remaining accessible transcoded streams ordered by descending effective resolution and rank, and place `raw` streams after ready transcoded tiers unless `preferred == Some("raw")` or no transcoded stream is ready. Users can still manually select original `raw` quality from the player menu.
2. **Zero built-in cloud-drive search sources & read-only `host.pan` JS bridge (`rust/sourin_core/src/state.rs`, `rust/sourin_core/src/plugins/mod.rs`)**:
   - Verified and locked via unit test that production `AppState` initialization without `.dev-enable-builtin-sources` registers zero built-in cloud-drive search providers.
   - Added a read-only `host.pan` bridge in QuickJS (`host.pan.kinds()` returning supported drive kind codes and `host.pan.hasAuth(kind)` returning a boolean login state) without exposing plaintext cookies or tokens, while preserving share-URL expansion across `detail()` / `resolve()`.
3. **Background lifecycle keep-alive and transient poll retry (`lib/ui/widgets/pan_qr_login_dialog.dart`, `lib/ui/settings/pan_settings_page.dart`)**:
   - Mixed `WidgetsBindingObserver` into `_PanQrLoginDialogState` (and `_PanSettingsBodyState` for TV inline QR polling).
   - On `paused` / `hidden` / `detached`, mark `_appInBackground = true` and pause scheduled poll timers; ignore any in-flight poll exception thrown while backgrounded.
   - On `resumed`, clear `_appInBackground`, reset consecutive poll error count, and immediately trigger `_poll()` so authorizations completed in external apps redeem without delay.
   - Tolerate up to 7 consecutive foreground transient poll errors (`< 8`) by rescheduling at normal interval, reset the counter on any successful response, and extend the QR session deadline from 3 minutes to 5 minutes.
4. **Clean toast presentation (`lib/ui/widgets/app_toast.dart`)**:
   - Set `withDismissAction: false` on `MiuixSnackbarVisuals` in `_ToastData` and balanced `insideMargin` right padding (`11` when an action button is present, `14` with a leading semantic icon, `15` for text-only toasts) while retaining `Escape` shortcut and semantics tap dismissal.

## Alternatives considered

- **Exposing `host.pan.getCookie(kind)` to JS plugins**: rejected because third-party JS scripts are untrusted; returning boolean `hasAuth(kind)` and delegating share link resolution to native Rust keeps keyring credentials isolated.
- **Keeping infinite foreground poll retries on QR login**: rejected because persistent local backend or network failure while the user stays in foreground should eventually surface an actionable retry prompt; bounding foreground consecutive failures to 8 while completely exempting backgrounded periods balances mobile app-switching resilience with bounded failure feedback.
- **Removing keyboard/semantics dismissal along with the `×` icon on Toast**: rejected because TV remote `Escape` and screen-reader tap dismissal have zero visual cost and are guarded by existing accessibility tests (`zz_cr_ui_10_esc_dismiss_test.dart`, `miuix_feedback_controls_test.dart`).

## Consequences

- Direct downloads retain the original stream as a manual option without overriding the account recommendation. On a concrete cloud file, the existing first-frame or buffering timeout can step down to a strictly lower playable tier and preserve progress. Manual picks suppress this fallback. Actual bandwidth depends on the service and network.
- Mobile users switching out to external apps to scan or confirm QR login keep their session alive for up to 5 minutes and automatically complete login upon returning to foreground.
- Toasts display a clean, symmetric capsule/card without a trailing `×` button while preserving auto-expiry, action buttons, and `Escape` dismissal.
