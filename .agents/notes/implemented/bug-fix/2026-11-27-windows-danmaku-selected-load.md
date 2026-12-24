# Agent Note: Windows selected danmaku loading and retry

Status: implemented

历史状态说明：implemented; selected failure and retry accepted on Windows v76

Relations: extends [search states](2026-11-27-windows-danmaku-search-states.md)
and the cancellation tests accompanying [binding ownership](2026-11-27-windows-bili-binding-ownership.md).

## Problem

Actual v75 Windows assignment of episode 8801 received HTTP 503. The player
then silently tried automatic matching and replaced the original error with
the fixture's unsupported-POST HTTP 501. This also risks replacing an explicit
choice with a different episode. After the original reload action recovered
120 comments, the panel still said it was loading and kept reload disabled.

## Change

A selected fetch now uses the common failure handler without automatic
matching. Its temporary selected id survives a failure for retry and is
consumed on success; generation/token guards still reject canceled work.
Success updates both the player and the live settings state. Request details
name an actual loading failure, separately from the search result.
Unbound requests retain their established matching/search behavior.

## Verification

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `danmaku-search-actual-v105/result.json` preserves the overall false.
  Its fixture records comment 8801 responses 503 then 200; the app log records
  the automatic fallback. Step 45 contains its replacement HTTP 501, and step
  51 plus `binding-retried.png` shows 120 comments with the loading request
  state and disabled original reload control. Cancellation and original
  Ask/Quit cleanup passed independently.
- `danmaku-selected-load-red-v106` has three business failures: selected
  failure is swallowed, successful selected fetch leaves loading true, and
  failed unsaved selection loses its identity. Three existing cancellation
  controls already pass.
- `danmaku-selected-load-green-v106`: 21 tests pass with native suites
  explicitly enabled. They cover saved and temporary selections, exact-id
  retry, successful terminal state, unbound matching, canceled requests and
  delayed external aggregation across sessions, plus six search-page states.
  This is not actual decoded-media or desktop performance acceptance.
- `danmaku-selected-load-analysis-comparison-v106.json`: no new diagnostics
  against the immediately preceding commit. Both have 16 existing warnings
  and 17 infos, zero errors. The saved baseline procedure restores all working
  source bytes and keeps both analysis logs.

The earlier current-request fallback test was deliberately changed to require
the selected-id error and exact-id retry. A separate unbound positive control
protects automatic matching where no explicit selection exists. No existing
cancellation assertion was removed.

## Actual Windows follow-up

`danmaku-selected-actual-v107/result.json` passes the scoped v76 acceptance.
The original search, selection, preview and confirmation bound episode 8802.
Its HTTP 503 remains visible as a failed fetch, with no automatic match request
after selection. The original reload action then fetched the same 8802 with
HTTP 200 and 120 comments. The panel says loaded, clears the error and enables
reload. Closing preserves the 302-second pause. Failure and recovery PNGs were
visually inspected.

All 29 native steps and original Ask/Quit completed; app/driver exit 0, no
forced cleanup, and Job membership stayed zero for 8.041 seconds. Only test
history/progress changed among the seven audited tables; both JS files were
unchanged and original preferences/disabled providers restored byte-for-byte.
845 source inputs and 67 runtime/ZIP members match the v76 build.

`danmaku-selected-actual-v106/result.json` keeps the preceding transport false:
a literal backtick-n failed to match the observed newline and no action was
invoked. The existing guard refused further actions, and original Ask/Quit
exited 0 before restoration. It is not a product failure or a passing run.

The result-row dropdown and more menu still merge into the checkbox's native
accessible node; they were not claimed as independently tested. Their follow-up
and the full item 16/18 coverage remain open.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
