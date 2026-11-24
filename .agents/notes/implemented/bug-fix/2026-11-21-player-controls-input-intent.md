# Agent Note: Player control intent and popover lifetime

Status: implemented

Applies: 2026-11-21, player controls and detail information rows in this worktree. The existing [popover focus lifetime decision](2026-11-08-player-popover-focus-lifetime.md) still owns Escape behavior, active text editing and controller replacement. The [Miuix player controls decision](../feature/2026-11-08-player-miuix-controls.md) still owns the real-slider renderer, axis mapping, seek commit/cancel contract and component boundary.

## Problem

A widget can retain keyboard focus after a mouse click. Treating every focused descendant as keyboard intent lets that stale pointer focus keep a popover mounted after the mouse leaves. Conversely, closing only from either the anchor or surface can race when the pointer moves between them, and a pressed slider may need to remain mounted while its pointer travels outside the panel. The progress affordance also needs a visible knob without changing the 4px rail's value-to-position mapping or the established seek path.

The danmaku search editor and result list in the quick popover are not a stable place for a multi-step search and binding workflow. Search already has a host-owned modal entry; retaining a duplicate inline editor encourages competing drafts and selection lifetimes.

## Decision

PopoverController tracks panel focus, hover regions and active pointers as separate owner-scoped holds. PopoverKeepAlive observes keyboard events before child key handlers and focus traversal, clears keyboard intent on pointer-down, and holds focus only while an actual editable or keyboard-intent session owns focus. Escape and explicit close remain immediate. Anchor and panel hover owners share the controller close timer; an active pointer holds the panel until up or cancel. Pointer kind remains attached to each active pointer: releasing touch or stylus never arms mouse-hover dismissal, while a mouse release outside the surface arms the existing close delay. The existing close delay and panel geometry remain unchanged.

The quick danmaku popover retains its type switches, adjustment sliders and advanced-settings action. Its search row closes the quick panel before invoking the existing onOpenSearch callback; the host continues to own the modal, query, result and binding state. DanmakuQuickPanelData keeps its existing optional fields for source compatibility. The quick panel no longer renders a second inline input or result list.

The progress slider keeps the 4px track and 40px hit area, and requests a 6px visual thumb radius through the existing optional ui.Slider.thumbRadius parameter. Its default-null behavior remains for every other slider. The existing time interpolation, buffer coordinates, pointer preview, seek-on-end, cancel-without-seek and parent double-tap cancellation are unchanged.

The detail information row continues to use the real MiuixBadge for non-interactive metadata. Chip content is width-constrained inside the badge so long provider names remain clipped within a narrow sidebar, and uses token spacing. Favorite/follow remain independent real Miuix actions and expose their selected state semantically; switch-source and download preserve their existing callbacks and menu.

A @visibleForTesting debugBuildDetailControlsForTest seam builds the production _Info subtree with injected values/actions, without starting detail requests or reading application data. It exists only for isolated widget tests and does not substitute for running the real DetailPage in the final app.

## Alternatives considered

- Let every focused descendant pin the panel: simpler, but a mouse click can leave keyboard focus behind and prevent ordinary hover dismissal.
- Close from only the anchor or only the surface: each leaves a timing gap or event-order race at the sibling boundary; both regions must participate in one owner-scoped close decision.
- Close while a drag leaves the panel: a live Miuix adjustment can be unmounted before pointer-up, interrupting the gesture and its existing completion/cancel behavior.
- Increase the close delay or add a geometric hover bridge: neither distinguishes stale focus from keyboard input, while a bridge changes layout/hit-test geometry. The existing delay remains the fallback across the intentional anchor-to-panel gap.
- Draw a second custom thumb or widen the entire rail: either competes with the actual Miuix painter or changes its established axis inset and buffer geometry. A visual-only thumb radius preserves the axis contract.
- Keep search input/results in the quick panel: this duplicates the host-owned workflow and makes panel lifetime control a multi-step operation. The modal entry remains the single path.

## Consequences

Pointer-only focus can dismiss normally after the pointer leaves. Keyboard navigation and editing keep the panel open; Escape, explicit close, or leaving both focus and pointer closes it. Pointer capture protects in-progress adjustment only until release/cancel. Modal search continues through the existing host callback, while quick-panel input and selection state are no longer duplicated.

The added focused widget regressions are test/zz_feedback_controls_popover_test.dart (including touch release), test/zz_feedback_controls_progress_test.dart (including parent-row endpoint overflow pixels), and test/zz_feedback_controls_detail_test.dart; test/t27_w15_danmaku_quick_panel_test.dart now asserts the revised quick-to-modal boundary while retaining the slider, switch and advanced-entry behavior. They must be run serially with the affected existing popover/progress/Miuix suites. Formatting and Dart syntax processing do not establish widget behavior; this delegated work has not run Flutter tests, a build, or final-app verification. Revisit the controller holds if multiple simultaneously open panels are introduced, if pointer IDs can be reused before cancellation, or if the modal ceases to be the sole search/binding owner.
