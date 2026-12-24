# Agent Note: Windows danmaku route status and local mapping labels

Status: implemented

历史状态说明：implemented; successor actual validation pending

## Problem

Actual v68 run `w24-danmaku-v92` proved the preview, named controls and stale
explanation fix. It also showed unrelated native/local rows claiming to supply
comments, with fake episode 0 / ID 0 details, while only dan-api supplied data.
The local mapping dropdown clipped the short labels `不绑定` and `第1集`.

## Change

Each route now derives its active state from the current playback generation's
actual comment samples after controls are applied. Native/plugin contributions
remain independent of the dan-api switch. Unknown episode numbers and IDs are
omitted. The local picker uses its content width instead of a fixed 100 pixels.

## Verification

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `danmaku-player-actual-v92/result.json`: preview summary plus both mappings
  actually visible; invalid offset rejected; -1.5 saved, disable/reopen/enable
  yielded 119/0/119 comments, and episode 1 retained offset 0. The original
  466-second pause stayed unchanged throughout the configuration actions.
  Stale guidance was fully visible after switching to episode 1. The original
  overall false remains because of the route status and clipped picker labels.
- This actual run naturally exited 0 with 142 empty Job observations over
  eight seconds. Original preferences were restored, both plugins and five
  unaffected tables remained unchanged. Progress/history changes follow actual
  playback. 845 sources and 67 runtime/ZIP members matched v68.
- `danmaku-feed-display-red-v93`: two functional failures, both native-empty
  and native-present cases mislabeled routes. Both pass in the green successor,
  including disable/enable and in-place session replacement.
- `danmaku-picker-display-red-v93`: wide and narrow labels both clipped.
  The green run passed 18 scenarios; its narrow selected-state test clicked the
  row center, which landed on the now-wider dropdown. The fixture now clicks
  the actual checkbox. Both widths pass in `...green-v93-r2`. Original failure
  logs are retained.
- `danmaku-feed-display-analyze-baseline-v93.json`: player diagnostics exactly
  match HEAD: 29 total, including 16 existing warnings, no errors or additions.
  The combined initial log is retained; it is not described as warning-free.
- `danmaku-feed-session-regression-v93`: 30 cases passed, including active
  session ownership, per-binding controls, persistence and feed composition.

## Relations

Continues [preview visibility](2026-11-26-windows-danmaku-preview-visibility.md)
and [completed search ownership](2026-11-26-windows-danmaku-completed-search-session.md).
Item 16 and the [18-item Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)
remain open until their complete actual matrix is covered.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
