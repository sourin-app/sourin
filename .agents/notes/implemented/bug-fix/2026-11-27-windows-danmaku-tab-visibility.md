# Windows danmaku settings tab visibility

Status: implemented; matching Windows package and actual successor pending

Related: extends the retained settings navigation in
[player progress and danmaku modal workflow](2026-11-04-player-progress-and-danmaku-modal-workflow.md).
Only the content transition changes; its binding and scroll ownership remain.

## Problem and change

Selecting a settings tab reset the entire content's opacity to zero. Even
though the widget tree and draft survived, the first painted frame contained
only the panel background. Fast switches repeatedly restarted this blank frame.

Keep the existing 180 ms timing, curve and indicator animation, but move the
selected content slightly into position without hiding it. The retained tab
subtrees, scroll controllers and input controllers are unchanged. System
reduced motion and the app's no-animation preference use the final position
immediately with the same subtree.

## Verification

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `danmaku-tabs-red-v103`: both real painted-frame tests fail on the old code.
  The content crop contains one color on the first switch frame in both light
  and dark themes. Three reduced-motion/draft controls already pass.
- `danmaku-tabs-green-v103`: 27 tests pass, including first and intermediate
  pixels through rapid tab changes, both reduced-motion settings, retained
  unsaved endpoint/controller/scroll, existing binding workflows and narrow
  enlarged-text layouts. The native suite was explicitly skipped in this run.
- `danmaku-tabs-native-v103`: the explicitly enabled four native-media tests
  pass. Font and opacity dragging rebuild the player zero times, compared with
  one full-page control rebuild of 720 elements. They do not measure ordinary
  desktop entry frame rate or close plan item 07.
- `danmaku-tabs-analyze-final-v103.log`: no errors/warnings; four existing
  string-interpolation infos in the workflow fixture remain. The initial new
  test brace lint was corrected, with the first log preserved.

The old workflow test's opacity-specific assertions now check the retained
transition's start/end position. Independent pixel tests check the visible
result and fail against the prior fade implementation.

## Remaining acceptance

Build matching AOT and verify normal settings entries, tab changes, drafts and
reopening in the isolated Windows client. Actual frame cadence, remaining
binding retry cases and full items 16/18 remain open. No personal profile or
host input is used.
