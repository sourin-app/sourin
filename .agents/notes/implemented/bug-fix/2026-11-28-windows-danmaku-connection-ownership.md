# Agent Note: Saved danmaku connection changes retire old requests

Status: implemented

历史状态说明：implemented; actual search and binding configuration changes accepted

Relations: extends [item 16 coverage](../testing/2026-11-27-windows-danmaku-coverage-audit.md)
and the [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md).

## Problem

本篇历史笔记的背景与问题见下文各节。

## Behavior

Saving an endpoint, token, proxy or API credential change now invalidates old
service requests, search results and probe cache immediately. A monotonic
connection revision rejects A -> B -> A as well. Unsaved editor drafts and
identical saved values do not change the revision. The next probe uses the
configured endpoint, and an obsolete match cannot fetch its old episode ID
from the newly selected endpoint.

The player listens only while mounted. It cancels its pending service load,
clears pending selection metadata and preserves the search keyword. Loaded
feeds and independent external-video imports remain intact. No media open,
pause, seek or playback-session change is introduced.

## Verification and preserved failures

Evidence root: `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `danmaku-connection-red-v126`: test helper name typo, compilation failure;
  not product evidence.
- `danmaku-connection-red-v127`: nine observed business failures, followed by
  test cleanup hanging outside its widget callback. The exact owned tester
  was stopped; the original log and interruption record remain. Later cases
  were not completed in this run.
- `danmaku-connection-green-v128`: invalid const exception construction;
  compilation failure retained and corrected.
- `danmaku-connection-green-v129`: 12 targeted cases pass.
- `danmaku-connection-regression-v130`: test cleanup refactor syntax failure;
  88 adjacent cases pass, but the overall run remains failed.
- `danmaku-connection-red-v131`: corrected cleanup runs against original
  HEAD product bytes: 12 business failures and two positive controls pass.
  Source bytes are restored and hashed in `danmaku-connection-red-source-v131`.
- `danmaku-connection-regression-v132`: all 113 cases pass, including endpoint,
  token, proxy and ABA late success/failure, search retry, multi-keyword
  cancellation, match follow-up, probe cache, identical-value/appearance
  controls, four independent external-video import cases, editor drafts,
  preference flush and real loopback proxy regression.
- `danmaku-connection-analysis-v132`: five new test-only brace lint findings
  retained. `danmaku-connection-analysis-v133` has no added diagnostics after
  braces are corrected: baseline/current 0 errors, 16 warnings, 16/15 infos.

The native-media cases mount the production player and use its real state
and request paths with isolated transports. Media open is disabled. They do
not establish decoded video, GUI operation or normal-desktop performance.
Actual Windows config-change acceptance and the complete 18-item plan remain
open; earlier accepted JS, cover, sorting and equal-height checks are unchanged.

## Actual v81 execution and state correction

`w24-connection-v134` missed the quick-popover Advanced Settings entry;
`w24-connection-v135` chose Sources instead of the Advanced tab containing
service configuration. Both stop at step 10, perform original Ask/Quit exit 0,
drain their Jobs for at least eight seconds, restore all seven tables and
preferences, and retain overall false. Neither reaches the Clear action.

`danmaku-connection-actual-v136` runs all 45 steps and exits naturally. Original
search to original Clear takes 1.376/1.322 seconds; delayed 200/503 arrive
3.634/3.687 seconds later. Both are rejected, the keyword remains, and original
Test Connection plus search restores two dan-api results. Video remains paused
at 69 seconds with exactly one resolve. Runtime/source/ZIP verification and
full isolated-profile restoration pass. Screenshots were visually inspected.

The overall result remains false: the notice wrongly calls a configuration
change a playback-session change, and the settings panel retains the completed
old service failure. The successor tracks the service-state token separately
from pending work, clears only an obsolete service failure, and preserves
completed comments. The notice now covers playback content or service changes.

`danmaku-connection-state-red-v137` reproduces the retained HTTP 500.
`danmaku-connection-state-green-v138` passes 56 adjacent cases but a new test
incorrectly expects an empty string rather than null for a cleared info error.
That failed receipt remains; `danmaku-connection-state-green-v139` corrects the
assertion and passes the targeted case. The product bytes are unchanged
between those two green runs. Actual successor acceptance remains required.

## Search cancellation ownership

`danmaku-connection-actual-v140` still retains the obsolete completed failure
after original Search -> Back -> Advanced -> Clear. All tool actions pass;
step 11 is a business failure. Original Quit exits 0, the Job stays empty for
8.020 seconds, all seven tables and preferences are restored, and the fixture
exits naturally. This failed acceptance remains unchanged.

Returning from search used the shared panel `loading` flag to cancel the global
comment fetch. A pending video search therefore invalidated an unrelated
service load and its failure ownership. Import/update now track their own
pending fetch token, including the aggregation phase. Closing the panel only
retires a mutation that still owns the current fetch; search cancellation uses
its own serial.

`danmaku-search-ownership-red-v141` reproduces three business failures through
production gear/search/back callbacks: retained completed HTTP 500, lost
pending success, and loading stuck after a saved connection change.
`danmaku-search-ownership-green-v142` passes all 80 cases across the pinned
service, external aggregation and binding/session suites, including closing an
unfinished import aggregate. Static baseline/current comparison has no new
diagnostics (0 errors, 16 existing warnings and 13 infos). Actual new-package
acceptance remains pending.

## Actual v83 search successor

`w24-connection-v143` passes a literal slash-n instead of the observed newline
in the search entry name. Step 8 is not invoked; overall false is retained.
Original Quit exits 0, the Job stays empty 8.031 seconds, all seven tables and
preferences are restored, and the fixture exits naturally. The initial restore
attempt ran before the final receipt existed and changed no profile data; the
successful restore follows the wrapper's observed exit.

`danmaku-connection-actual-v144` uses the observed control name and passes all
45 steps. Original Search -> Back -> Advanced -> Clear takes 1.270/1.258
seconds; old 200/503 arrive 3.739/3.750 seconds after Clear and never repopulate
results or errors. The old completed service failure is cleared, the keyword
remains, and the notice identifies playback content or service changes.
Original Test Connection and Search restore two current dan-api episodes.
Screenshots confirm the clean settings and stale search states.

Video remains paused at 60 seconds with one resolve. Original Quit exits 0,
the Job drains, all seven tables/preferences are restored, plugins are
unchanged, and the fixture exits naturally. All 845 product inputs and 67
runtime/ZIP members match v83. In-flight binding/configuration and remaining
item 16 coverage stay open; this does not establish full-plan acceptance.

## Actual v83 binding successor

`danmaku-connection-actual-v145` passes 55 steps. The original result menu binds
episode 8802, then Back -> Advanced -> Clear runs in 1.685/1.698 seconds.
The pending comment 200/503 arrive 3.503/3.486 seconds after Clear; both leave
zero comments, no obsolete failure and the configuration-updated status.
Reopening search retains the keyword and requires a fresh search.

Original Test Connection -> Search -> result menu -> Bind Current Episode
then restores 120 comments for episode 8802. The information panel and rendered
frame confirm current manual binding and comments, and the paused position
remains 61 seconds. Original Quit exits 0, the Job drains normally, all seven
tables/preferences are restored, plugins remain unchanged, and the fixture
exits naturally. All 845 product inputs and 67 runtime/ZIP members match v83.
Screenshots and delayed-request timestamps remain with the acceptance record.
The synthetic clip has no audio track; this does not establish Quark playback,
audio or ordinary-desktop performance. Remaining item 16 animation coverage and
the full 18-item plan stay open.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
