# Agent Note: Windows in-flight danmaku requests across line changes

Status: implemented

Relations: extends [item 16 coverage](2026-11-27-windows-danmaku-coverage-audit.md)
and the [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md).

## Problem

本篇历史笔记的背景与问题见下文各节。

## Decision

Run the unchanged Windows v79 package in the existing isolated profile and
credential namespace. A loopback fixture delays each search response by four
seconds. Original search is followed by a freshly observed and qualified line
B action, with process/window identity and the existing lifecycle guards.
There is no host input, focus change or personal-profile mutation.

## Actual search results

v123 covers success and failure while switching from A to B:

- For success, the original actions are 0.598 seconds apart. The first 200
  response arrives 3.415 seconds after the line action. The old request's
  second keyword attempt also completes. Both old responses precede the next
  observation by approximately 93.731 seconds. Candidates remain empty and the
  dialog says the playback session changed and requires a new search.
- For failure, the actions are 0.401 seconds apart. The first 503 arrives
  3.620 seconds after the line action. Both failed keyword attempts precede
  the next observation by approximately 41.002 seconds. Neither their candidates
  nor their search error appears in B's search state.
- The keyword remains unchanged. B's three episodes appear in its own order,
  with episode 2 selected. The original search button then returns two current
  dan-api candidates and removes the stale notice. The public video search
  also returns results; it is not the controlled delayed-response fixture.
- No comment request or binding write occurs. The resolve sequence is exactly
  a2/A, b2/B, a2/A, b2/B. Final original pause and saved B progress are both
  377 seconds. The repeated short visual segment is not a full-media clock.

All 21 action/read steps pass. Original Ask/Quit exits 0 without forced
cleanup, with at least eight seconds of empty Job observations. Seven database
tables and original preference/disabled-provider bytes are restored; JS hashes
are unchanged. All 845 product inputs and 67 runtime/ZIP members match v79.
The fixture exits naturally. Four relevant screenshots were visually checked.

The first audit assertion omitted the `source` query parameter and fails before
restoration. The original audit and failure sidecar remain. Its successor
checks both actual episode and source parameters, then completes restoration;
no product behavior or original failed result is changed.

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.
Results: `danmaku-search-line-actual-v123/result.json`,
`danmaku-search-line-actual-v123/audit-original-failure.json`,
`search-line-helper-v123/result.json`. Original receipts, request timestamps
and screenshots: `../smoke-runs/w24-search-line-v123`.

## Alternatives considered

- Changing lines after search completion would repeat existing completed-result
  coverage. Request/action/response timestamps establish the actual overlap.
- Checking only empty candidates could miss an old error or a broken retry.
  The same run checks error absence, retained keyword and original retry.

## In-flight binding failure and correction

v124 on the same v79 package uses the original result menu to bind episode
8802, then changes lines while its comment request is pending. The 200 and
503 responses arrive 3.478 and 3.526 seconds after the respective B/A actions.
Both complete more than five seconds before the next native tree observation.
The search shows stale results and no current binding. A's error is its own
automatic-match HTTP 501, not the old comment HTTP 503.

The overall business result is **false**: the original information panel
still says manual matching and cid 8802 while all routes say unbound. Its
`binding-current-error.png` screenshot was visually checked. New-line retry
was deferred once this mismatch was found. The 29 completed action/read
steps and original Ask/Quit succeed, app exit is 0, and the Job is empty for
8.007 seconds. A is paused at 488 seconds in both UI and saved progress.
All seven tables and original preference/disabled-provider bytes are restored;
JS, 845 source inputs and 67 runtime/ZIP members match. The fixture exits 0.
Evidence: `danmaku-binding-line-actual-v124/result.json`,
`audit_binding_line_v124.py`, and `../smoke-runs/w24-binding-line-v124`.

A capture basename containing `.png` was rejected before command 023 was
created. Action 022 had succeeded; its corrected read 023 was issued once.
The original transport failure remains, and no GUI action was repeated.

The correction advances the playback generation and retires its temporary
comment identity together. All existing generation transitions use this one
operation. It clears the selected id, pending pin and displayed source,
matching method, title, detail and aggregate; stored bindings remain available
to the new loader. Same-session retry retains its selected id.

Four Windows native component cases first reproduce the stale cid for line
and content changes with late success/failure. The corrected three-suite run
passes 57 cases, including exact-id retry, saved bindings, external aggregation,
late imports and search ownership. Receipts are
`danmaku-binding-metadata-red-v125` and `danmaku-binding-metadata-green-v125`.
`danmaku-binding-metadata-analysis-v125/result.json` confirms no new diagnostics:
zero errors and the same 16 warnings/14 infos as HEAD. A rebuilt Windows
package and actual follow-up are recorded below.

## Actual corrected Windows follow-up, 2026-11-28

v125 uses the newly compiled v80 package from source commit `652ae8e`.
Original bind and freshly observed other-line actions are 0.573/0.596 seconds
apart. The old 200/503 replies arrive 3.606/3.585 seconds after switching and
more than five seconds before observation. Neither creates a new-line binding.
The current A information panel now shows unbound/unmatched, with no old cid
or manual-matching text; its HTTP 501 remains the current automatic request's
error. The actual screenshot was visually checked against the failed v124.

Original search and menu selection then fetch current episode 8802 with 200,
render 120 comments and show that route supplying comments. The information
panel has the current manual identity and no failure section. Paused UI and
saved A2 progress stay at 237 seconds throughout recovery. All 43 action/read
steps pass; original Ask/Quit exits 0 without forced cleanup and Job membership
remains zero for 8.033 seconds. Seven tables, preference and disabled-provider
bytes are restored, JS is unchanged, and the fixture exits naturally.

`danmaku-binding-line-actual-v125/result.json` and
`../smoke-runs/w24-binding-line-v125` contain the audit and original evidence.
The audit verifies 845 current product inputs and all 67 runtime/ZIP members.
Candidate: `D:/WishProject/daidai_scripts/sourin-w24-build-v1/Sourin-Windows-v80-candidate-20261128.zip`
(49,309,269 bytes, SHA256
`B2758F01B86C93B051D975123BF8FDFAC30DA241F3D5478F64E2C0F2CBBD386E`).
This package is an isolated-test candidate, not final ordinary-profile delivery.

## Consequences

Late search success/failure across line changes and current-line recovery pass.
In-flight binding now has a preserved business failure and a passing actual
successor. Configuration changes and unfinished animation interruption
remain open. Full item 16 and the complete Windows plan remain
open; this synthetic silent media is not Quark or audio acceptance.
