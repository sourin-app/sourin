# Agent Note: Windows danmaku settings while video keeps playing

Status: implemented

Relations: extends the [danmaku coverage audit](2026-11-27-windows-danmaku-coverage-audit.md)
and [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) item 16.

## Problem

本篇历史笔记的背景与问题见下文各节。

## Decision

Windows v79, the existing isolated profile/credential namespace, and original
product controls. The main video resumes at 57 seconds, opens the settings
popover and search modal, returns to advanced settings, switches all three
tabs, disables/re-enables comments, tests the local service, and closes the
dialog. Original pause then reports 532 seconds. The native log contains one
media open and the fixture records one resolve for a2, with no media reload.

During the modal operations, 90 read-only database samples span 89.076 seconds.
Saved a2 progress advances from 355 to 440 seconds in five-second increments;
the maximum observed save interval is 5.005 seconds. Actual screenshots show
changing test-video frames behind the panels. The ten-minute fixture repeats
a shorter visual segment, so its burned-in clock is not the full-video clock.
This is synthetic video without audio, not Quark or audio acceptance.

All 29 action/read steps pass. Original Ask/Quit exits 0, without forced
cleanup; the empty Job observations span 8.012 seconds. All seven database
tables are restored to their pre-run rows, preferences/disabled-provider bytes
are restored, and both JS hashes are unchanged. All 845 product inputs and
67 runtime/ZIP members match v79. No host input, desktop switch or personal
profile mutation occurred.

## Tool scope and limits

The existing helper waits eight seconds for process drainage after each action,
while playing controls hide after three seconds. A dedicated helper performs
the original play action, obtains a fresh tree, and invokes the independently
qualified settings button 0.545 seconds later. Fourteen specific qualification
controls and the existing identity/text/provenance controls pass. Lifecycle,
window and host-input guards are retained. No production code changes.

The first preparation attempt used the historical pre-control-fix source hash.
It stopped before building or opening a GUI; that failure receipt is preserved.
The actual existing source differed only in its recorded headless test setup.
The successor pins the verified current source and binary hashes.

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current`.
Results: `windows-feedback-20261124-v1/danmaku-playing-actual-v117/result.json`,
`playing-pair-helper-v117/result.json`, and `smoke-runs/w24-playing-v117`.

The fixture process is absent after the continuation, but has no natural-exit
receipt. Its exit cause remains unconfirmed; the app/driver/wrapper each have
their successful original receipts. The process-absence sidecar records this
distinction instead of inventing a fixture exit code.

## Alternatives considered

- Treating already-paused position preservation as continuous playback would
  leave the user's playing-state behavior untested.
- Extending the product controls timer would change user behavior to suit the
  tool. The dedicated observed action sequence retains production behavior.

## Consequences

This closes sustained-playing modal-operation coverage only. Consecutive tabs
and the app no-animation preference subsequently pass in
[v119/v122](2026-11-27-windows-danmaku-tab-runtime.md). Animation interruption
and in-flight binding/config changes remain; full items 16/18 and final
ordinary real-data startup remain open.
