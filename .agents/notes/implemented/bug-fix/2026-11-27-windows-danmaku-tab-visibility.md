# Agent Note: Windows danmaku settings tab visibility

Status: implemented

历史状态说明：implemented; actual editor draft and cancellation acceptance passed

Related: extends the retained settings navigation in
[player progress and danmaku modal workflow](2026-11-04-player-progress-and-danmaku-modal-workflow.md).
Only the content transition changes; its binding and scroll ownership remain.

## Problem

本篇历史笔记的背景与问题见下文各节。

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

The matching v73 package built successfully in 84.1 seconds. Its 845 product
inputs and 67 runtime/archive members matched. Actual `w24-tabs-v103` opened
Display, Advanced and Sources and retained the same 147-second pause after
closing. It then exposed two unnamed native editable controls: service address
and Token. Draft editing was not attempted against an ambiguous target, and
`danmaku-tabs-actual-v103/result.json` remains false. Original Ask/Quit exited 0;
only progress/history changed and original isolated preferences were restored.

Both original editors now expose distinct labels through the existing Miuix
semanticLabel property. `danmaku-editor-names-red-v104` reproduces the absent
name in the real semantics tree. `danmaku-editor-names-green-v104` passes all
six direct cases; `danmaku-editor-names-analyze-v104.log` has no diagnostics.

The v74 successor `w24-tabs-v104` verified both named native editors. An
unsaved endpoint survived Advanced -> Display -> Advanced and was discarded
on close: reopening showed the original endpoint. Playback remained paused
at 191 seconds throughout. The 845 product inputs and 67 runtime/archive
members matched; original Ask/Quit exited 0 and the Job drained for at least
eight seconds. Only progress/history changed, both JS files were unchanged,
and the original preferences and disabled-provider bytes were restored.

The overall `danmaku-tabs-actual-v104/result.json` remains false because a
separate search attempt displayed HTTP 503 and a successful empty-result
message together. Retrying the original action after recovery returned two
matches and cleared the error. See [search result states](2026-11-27-windows-danmaku-search-states.md).
The initial audit expected a nonexistent tree receipt for the finish command;
its failure was preserved and the successor audited the 43 tree steps plus
finish sequence 44 using the actual normal-exit receipt.

Actual frame cadence, remaining binding retry cases and full items 16/18 remain
open. No personal profile or host input was used.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
