# Windows danmaku search failure and empty results

Status: implemented; matching package acceptance in progress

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

The actual rebuilt Windows failure/empty/retry successor remains. This change
does not close full item 16 or the complete 18-item plan.
