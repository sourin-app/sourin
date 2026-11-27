# Windows danmaku unbinding and stale controls

Status: implemented; actual successor pending

Related: continues [route status and mapping labels](2026-11-27-windows-danmaku-feed-status.md)
and [session ownership](2026-11-26-windows-danmaku-completed-search-session.md).
It preserves those results and adds the actual unbind failure and repair.

## Actual failure

The v69 Windows run `w24-danmaku-v95` loaded the selected dan-api episode
8802 (120 comments). Only the actual supplier claimed to supply comments;
the local dropdown labels were complete and no fake episode/ID 0 appeared.
Removing the binding deleted its stored mapping and stopped its comments,
but the cached identity left the old episode and controls visible.

The later original Close action timed out in its accessibility helper.
The owned Job required cleanup, so the full run remains false and normal exit
was not accepted. The pause was observed at 499 seconds before configuration;
the after-close pause was not observed. Original preferences were restored,
both plugins and five unrelated tables were unchanged. At the time of audit,
845 sources and 67 runtime/ZIP members matched v69.

## Change

Unbinding now clears the removed route's cached identity and raw feed and
invalidates pending load responses. It remerges the remaining loaded feeds
without initiating a new automatic match. Detached controls cannot revive
the removed feed. Clearing dan-api also clears its one-use episode pin.

## Verification

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `danmaku-player-actual-v95/result.json` preserves the actual partial failure.
  The old missing-tool preflight is separately retained as v94; its four
  pinned Python tools were recovered byte-for-byte and the successor inventory
  covers the helpers used by the existing driver.
- `danmaku-unbind-stale-red-v96` reproduces the stale bound row through the
  production batch and unbind callbacks.
- The first green run passed business assertions but retained a Toast timer;
  r2 inspected the reopened popup too early. Both original failures remain.
- r3 passed both empty/native-present unbind scenarios, but its pending-request
  fixture replaced a factory after the player had already created its client.
  The corrected fixture gates the same client's second response.
- `danmaku-unbind-regression-v96-r4`: 41 Windows scenarios passed, including
  removal, retained native data, detached controls, close/reopen, delayed reload,
  session replacement and existing external aggregation cases.
- `danmaku-unbind-analyze-v96.json`: the player's 29 existing diagnostics
  (16 warnings) are unchanged; one pre-existing test info, no errors.

## Remaining acceptance

Build a matching successor and validate actual unbind, reopen, original close
and natural application exit. Full item 16 and the 18-item Windows plan remain
open. External-video binding ownership is a separate next repair.
