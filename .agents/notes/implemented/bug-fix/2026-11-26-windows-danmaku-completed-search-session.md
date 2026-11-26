# Agent Note: Windows completed danmaku search session ownership

Status: implemented

## Problem

Plan item 16 already rejected pending search responses from an old playback
session. Completed candidates remained actionable after an in-place episode or
content switch. A retained batch callback could write the old mapping into the
new content. The quick-panel search entry also supplied an empty initial title.

## Decision

Keep the playback generation alongside the completed search. All three search
surfaces derive their stale flag from the current generation. Their single and
batch callbacks capture the displayed playback generation and search request,
and reject stale callbacks before loading comments or writing preferences.
Binding in the same session may fetch comments without invalidating its completed
search. The modal gets the current work title when no search keyword exists;
the existing draft continues to preserve deliberately cleared input.

## Alternatives considered

Clearing all drafts on every comment fetch would discard the user's selection
after binding. Checking only when the HTTP request completes misses completed
results and retained menu callbacks. Preserve the draft and check ownership at
both presentation and action boundaries.

## Consequences

This changes dan-api candidate ownership and initial search presentation. It does
not complete the external video site's binding matrix or all of plan item 16.
Actual Windows package validation is still pending at this checkpoint.

## Verification

Evidence remains outside the product tree under
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `danmaku-workflow-baseline-v88`: 31 pass, 2 fail because obsolete expectations
  required closing the modal after binding. The current user requirement keeps
  the modal open; those assertions were corrected without changing production.
- `danmaku-completed-session-red-v89`: five functional failures before the fix:
  quick-entry prefill, completed candidates after episode/content switches, and
  retained single/batch actions.
- `danmaku-completed-session-green-v89`: 27 pass, including all five new cases,
  pending-request races, mapping identity, drafts, scroll, bindings and tab motion.
- `danmaku-completed-session-green-v89-r2`: 20 pass; the added reopen test selected
  both keyword and offset editors. The later r3 missed the portal mount frame;
  r4 completed its behavior but left the existing 1.2-second Toast timer pending.
  Original failures remain intact; the fixture scopes the input to the query bar
  and advances the transition and Toast time before teardown.
- `danmaku-session-analyze-v89.log`: no errors or warnings; 30 info diagnostics.
- `danmaku-reopen-green-v89-r5`: the remaining same-session bind/close/reopen case
  passes, including a deliberately empty keyword and no repeated search request.

## Relations

Extends [the Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)
item 16 and [stable modal state](../feature/2026-11-21-danmaku-modal-binding-controls-and-skip-input.md).
The earlier [player workflow](2026-11-04-player-progress-and-danmaku-modal-workflow.md)
description of closing the search after a binding is superseded by the retained
modal requirement; its pending-request protections remain in place.
