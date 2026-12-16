# Agent Note: Windows danmaku search failure and empty results

Status: implemented

历史状态说明：implemented; actual Windows search-state acceptance passed

Relations: [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) item 16;
[settings tabs](2026-11-27-windows-danmaku-tab-visibility.md).

## Problem

The actual v74 Windows client displayed HTTP 503 and `dan-api 未找到匹配剧集`
together. A failed request was described as a successful search with zero
matches. The request details also called the failed search complete. An
expired empty search had no stale warning and could imply that the new
episode had no matches.

## Change

Show the empty-result text only after a successful, current search. Keep
failure, loading, initial and expired states distinct, including the request
details. Show the existing stale warning even when the expired search had
zero matches. The original retry action and keyword ownership remain.

## Verification

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `danmaku-tabs-actual-v104/result.json` preserves the actual overall false.
  `../smoke-runs/w24-tabs-v104/failed-search.png` and step 39 show the
  contradiction. Step 41 proves the same-keyword original retry recovered
  two results; step 43 retains the 191-second pause.
- `danmaku-search-states-red-v105` has two valid business failures: failure
  shown as empty success and no warning for an expired empty result. Initial
  and successful-empty controls pass. A third failure was the test's wrong
  text locator for the existing icon search button; it now uses its actual
  tooltip without changing the product button.
- `danmaku-search-states-green-v105/preflight-failure.json` preserves a
  nonexistent test filename in the first runner invocation; no tests ran.

- `danmaku-search-states-green-v105-r2` passed all four direct state displays
  and 28 adjacent page cases. The retry fixture still used Flutter's Material
  tooltip finder for a Miuix button and failed before interaction; that log is
  retained. Its successor uses the repository's existing Miuix tooltip finder.
- `danmaku-search-states-green-v105-r3` passed all five direct cases, including
  the original retry action, unchanged keyword, loading and recovered match.
  Together the runs cover 33 distinct passing cases. The native session suite
  was skipped by its existing tag and is not counted as passed.
- `danmaku-search-states-analyze-v105.log` has no errors/warnings and three
  existing infos on unchanged code (two brace hints and onReorder deprecation).

The v75 successor `w24-search-v105` actually verified initial, HTTP 503,
successful empty, expired empty after switching episodes, and recovered two
results. The same keyword survived each transition. Previewing one assignment
then closing left preference bytes unchanged; reopening retained selection,
preview and scroll. The second episode stayed paused at 227 seconds and the
first at 32 seconds. Normal exit 0, 149 Job-zero samples over 8.014 seconds,
845 source inputs and 67 runtime/archive members passed. Original preferences
were restored; only test progress/history changed, with both JS files intact.

The overall `danmaku-search-actual-v105/result.json` remains false for two
newly observed selected-comment loading defects: a failed chosen id fell back
to matching and replaced its HTTP 503 with a different HTTP 501; retrying
successfully loaded 120 comments but left the search details loading and the
reload button disabled. See [selected comment loading](2026-11-27-windows-danmaku-selected-load.md).
These do not invalidate the search-state acceptance, and full item 16 remains
open until its remaining cases have evidence.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
