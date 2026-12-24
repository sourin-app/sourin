# Agent Note: Windows isolated capture phase diagnostics

Status: implemented

历史状态说明：implemented; startup capture observed, later helper timeout retained

## Problem

The v77 `w24-actions-v109` run failed immediately after its accepted pause action:
the screenshot receipt only reported `CAPTURE_FRAME_TIMEOUT` at 5002 ms. This
did not distinguish waiting for a frame, raster readback or PNG encoding.
The original false receipt and forced-cleanup result remain unchanged.

## Change

The existing opt-in isolated capture records its current phase, elapsed phase
times and scheduler/lifecycle state. It exports no editor values or page labels.
The five-second timeout and process/namespace/desktop guards remain unchanged.
A timed-out operation will not start rasterization after its pending frame
eventually arrives. Ordinary startup keeps this diagnostic path disabled.

## Verification

`windows-feedback-20261124-v1/capture-phase-v110` contains four passing Windows
tests: isolation rejection, actual nonblank PNG with phase timings, production
timeout without a frame followed by zero late raster calls, and rejection of
commands/overwrite/invalid names. The stalled receipt stays byte-identical after
the late frame. This instrumentation does not count as fixing or passing the
original playback or window cases.

Windows v78 `w24-actions-v110` produced a real startup PNG in 100 ms: frame
wait 4 ms, rasterization 13 ms, encoding 77 ms, semantics 1 ms and writing 5 ms.
The next read-only helper exceeded its 15-second natural-exit guard; no product
action ran. Its eventual tree output is retained without accepting the step.
The complete run remains false with forced cleanup. The owned app, driver,
helper and fixture are absent; all seven database tables and JS bytes stayed
unchanged, integrity is OK and original preferences were restored. Source and
package verification covered 845 source files, 67 members and the ZIP.

Evidence: `windows-feedback-20261124-v1/danmaku-actions-actual-v110/result.json`,
`smoke-runs/w24-actions-v110`, and
`windows-feedback-20261124-v1/danmaku-player-fixture-v110/result.json`.
High machine load coincided with the helper delay, but its cause is unproven.
Neither the helper deadline nor its desktop/process guards were relaxed.

The v79 `w24-actions-v112` successor also timed out in a read-only helper after
seven accepted steps. Its false, forced cleanup, process absence, database
integrity, restored preferences and source/package checks are retained in
`windows-feedback-20261124-v1/danmaku-actions-actual-v112/result.json`.

Separate v113 tool copies add QPC phase logging around the helper's COM calls,
output and teardown, preserving GetLastError and original return values. The
driver also retains the primary error before cleanup. `/W4 /WX` compilation
and six no-GUI control groups pass; helper text, provenance and ownership
checks remain enabled. The 15-second deadline is unchanged. v113 then finishes
41 action/read steps and normal exit successfully. The timeout does not recur,
so this establishes neither a root cause nor a timeout fix. Sources, diffs,
hashes and controls are under `windows-feedback-20261124-v1/semantic-phase-v113`.

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current`.

## Consequences

The next actual Windows capture failure can be assigned to a concrete stage.
Rebuild the application AOT before using the new diagnostics. Continue the
[18-item plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)
without repeating previously completed JS, source-card, sorting or cover tests.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
