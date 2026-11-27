# Agent Note: Saved danmaku connection changes retire old requests

Status: implemented; actual Windows acceptance pending

Relations: extends [item 16 coverage](../testing/2026-11-27-windows-danmaku-coverage-audit.md)
and the [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md).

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
