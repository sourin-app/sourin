# Agent Note: Stable danmaku modal state, binding controls and typed skip ranges

Status: implemented

Applies: client feedback items 11, 12 and 16, November 21, 2026. Code and test fixtures are implemented; integration tests and physical UI acceptance remain pending.

## Problem

The quick player overlay mixes short-lived adjustments with search and binding. Search draft restoration omits scroll position and manual episode assignments, and a cleared keyword is indistinguishable from an untouched draft on reopening. Settings tabs replace their scrolling subtree with no content transition. Skip editing exposes steppers and an independent preview but no explicit typed time entry or fixed cancel action.

The binding views contain supply status, not a user-enabled preference or an editable offset. A checkbox that only affects a preview is not a playback control; service-provided Match.shift has already been applied to parsed comment times and must not be added again.

## Decision

Search stays in the existing wide AppDialogShell. The player remains the sole request/binding owner and supplies a live binding editor through the optional bindingEditor slot. The session draft retains keyword initialization, result scroll, selected channel, episode selections, manual assignments and row order. No new search is triggered by opening, rebuilding or changing settings tabs. Dispatch guards and stale-result rejection remain in their existing owner paths.

The existing settings panel retains each visited tab in a bounded IndexedStack with a separate ScrollController. The active content fades and its selection indicator moves using Motion.medium and Motion.easeOut. System reduced-motion and the explicit no-animation setting both take precedence. Offstage content does not receive pointer/focus traversal or animation ticks; controllers are disposed with the panel.

DanmakuBindingsEditor uses host-supplied route snapshots. A nullable enabled/offset value means that capability is unknown, not false or zero. Native source removal/disable remains unavailable. All actions call the host; the widget does not fetch or persist a second copy of binding state.

The new core binding controls use UiPrefs and a versioned key containing provider, content, episode, channel and bound identifier. Stored values contain only enabled and a finite user offset. No play URL or credential is used. Source-native comments are protected. The pure apply function copies comment metadata, adds only the user delta to the retained original comments and excludes negative timestamps following the existing parser policy. Disabled bindings do not delete binding identities. The host must apply this once before merging and retain pre-user-offset samples for later edits; passing merged/already-adjusted output back as input would accumulate offsets.

Typed skip entry is a child AppDialogShell with local format/bounds errors and explicit cancel/apply. It accepts seconds, minute:second and hour:minute:second; empty means clear. Parent application reuses _applyEdge and its existing preview/debounce/bounds behavior. Four-point storage, independent preview, skip scope, user-seek priority and original autoskip timing are unchanged. Intro/outro range headings and a wrapped fixed cancel/reset/confirm bar stay in the existing shell; the preview height budget reserves the added heading space.

## Alternatives considered

- Keeping search/selection in the transient quick layer avoids an extra modal transition, but ties long editing to hover lifetime and recreates the reported disappearance. The quick layer retains only switches/simple adjustments and a modal entry.
- Duplicating a search controller inside the modal simplifies its constructor, but duplicates cancellation, stale-result and binding ownership. Reuse the existing player callbacks and live snapshots.
- Persisting drafts in UiPrefs survives process restart, but leaks temporary query/mapping work across content. Drafts remain session-owned and in memory.
- Using only the old global feed preview switches is a smaller UI patch, but does not establish per-binding playback effects. The new core identity and host raw-input merge seam are explicit; they need owner-level verification.
- Reusing the main video for skip preview removes a second player, but contradicts the established independent-preview boundary. Typed entry delegates to the existing independent preview and does not rewrite seek sequencing.

## Consequences

The UI gains stable editing state without a second network/binding controller. Controls add a versioned preference record per bound identity; they do not migrate or merge the separate dan-api and external-video binding namespaces. UiPrefs keeps its existing delayed-write/logged-error contract; a successful synchronous setter is not a new disk acknowledgement.

The shared loadDanmakuGlobalFeedAllowed helper reads the existing global feed key for both settings and the player adapter. Global feed participation ANDs per-binding enable; a per-binding switch cannot revive a globally disabled feed. The host reapplies the same raw inputs for either edit rather than shifting already-adjusted output. Rebinding to a different bound ID does not inherit another binding's preference key.

The source has been parsed/formatted with the pinned Dart tool only. New tests cover actual isolated preference-file reload, identity separation, immutable original comments, native-source protection, real Miuix modal callbacks, draft/scroll persistence, tab motion/no-motion and typed input cancellation/errors. The widget tests are submitted to the root's serial Flutter queue and are not claimed as physical mouse/remote/theme acceptance. No GUI, client shutdown, real data access, SDK/cache change, commit or push is performed by this scope.

## Verification

The root's first serial sources/dialogs run executes all seven binding-control tests successfully, including actual isolated preference-file reload and global-feed AND behavior. That combined run exits 1: the workflow file does not load because its custom route harness omitted the import of the real AppThemeHost, and a separately owned shared-slider const assertion also fails compilation. This is not a green UI run or a product red mutation.

The harness imports AppThemeHost from its existing app_scaffold library; no replacement class or shadow theme is added. Its queued rerun remains pending. Local Dart format/parse and scoped git diff --check exit 0; no teammate-started Flutter build, native app or GUI execution occurs. The first full note gate passes tree/archived but fails format on another concurrent proposed note's missing sections; that failure is reported without modifying that note.

## Relations

The proposed [17-item feedback plan](../../proposed/feature/2026-11-21-client-feedback-17-items.md) is the current requested behavior and remains the root-owned acceptance plan.

Audited existing decisions are partial overlaps, retained without archival:

- [Search boundary](../bug-fix/2026-10-23-danmaku-settings-search-boundary.md) and [draft/diagnostics](../bug-fix/2026-10-24-danmaku-search-draft-and-diagnostics.md): keep host ownership, diagnostics and conflict gates; extend draft state only.
- [Player modal workflow](../bug-fix/2026-11-04-player-progress-and-danmaku-modal-workflow.md): the new user request supersedes only close-after-success; existing session cancellation, pinned-load guard and binding identities remain.
- [First-level controls](2026-11-08-player-direct-controls.md): search/selection lives in the stable modal rather than the hover layer; quick display adjustments and its entry remain.
- [Binding snapshots](2026-10-27-danmaku-info-panel-default-expanded-and-bindings.md): keep route identity separation and native-source protection, add capability-specific optional controls.
- [Skip read failures](../bug-fix/2026-10-18-skip-marker-read-timeout.md) and [skip memory](2026-11-01-skip-memory-intro.md): read failure is never an empty setting, and this presentation change does not affect memory or main-player seeking.

The proposed/implemented/rejected trees were searched for danmaku panels, search drafts, binding views, tabs and skip marker editing. No rejected decision for the new scoped controls was found. General tracing/build/performance and source-composer decisions are different mechanisms and are not superseded.
