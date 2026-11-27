# Windows isolated capture phase diagnostics

Status: implemented; packaged Windows follow-up pending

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
the late frame. Actual v78 acceptance remains pending; this instrumentation
does not count as fixing or passing the original playback or window cases.

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current`.

## Consequences

The next actual Windows capture failure can be assigned to a concrete stage.
Rebuild the application AOT before using the new diagnostics. Continue the
[18-item plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)
without repeating previously completed JS, source-card, sorting or cover tests.
