# Agent Note: Windows danmaku unbinding and stale controls

Status: implemented

历史状态说明：implemented; actual unbind successor passed; full item 16 open

Related: continues [route status and mapping labels](2026-11-27-windows-danmaku-feed-status.md)
and [session ownership](2026-11-26-windows-danmaku-completed-search-session.md).
It preserves those results and adds the actual unbind failure and repair.

## Problem

本篇历史笔记的背景与问题见下文各节。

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

The v70 successor `w24-danmaku-v97` passed 43 actions, unbound controls,
close/reopen, preserved keyword/selection and video/dan-api tab returns.
Only episode 8802 was loaded; reopening/tabs made no new dan-api request.
The 543-second pause stayed unchanged. Both original close actions completed,
and original Ask/Quit exited 0 with 129 zero-member samples across 8 seconds.
All 845 sources and 67 runtime/ZIP members matched; original preferences and
plugins were restored, with only playback history/progress changing.

**The overall run remains false:** `closed.png` and `closed-again.png` visibly
retain old comment pixels after the data list becomes empty. The overlay
skipped layout on empty input and reused its previous nonempty layout.
It now replaces that layout on empty input too. Two pixel-level RED cases
reproduced 6,700 stale pixels, paused and playing; both turn green and also
verify empty remains empty and rebinding paints again.

`danmaku-empty-pixels-green-v98` passed 18 cases; two native suites were
skipped there; `danmaku-empty-native-adjacent-v98` separately passed all seven.
Changed overlay and pixel test static analysis reported no diagnostics.
The first v97 audit incorrectly expected one search HTTP request: the one
search action issues the full keyword and its shortened fallback. The corrected
audit verifies both preceded binding; original tool failure is preserved.

The matching v71 successor `w24-danmaku-v99` passed 27 actions and the original
Ask/Quit exit (0), without forced cleanup; 148 zero-member samples span 8.035
seconds. The same paused frame stayed at 577 seconds throughout binding and
removal. Its video crop gained 7,052 comment pixels after binding and returned
to exactly the pre-bind pixels after removal (zero different pixels). Both
actual screenshots were inspected. The stale bound controls also disappeared.
All 845 source files and 67 runtime/ZIP members matched. Five unrelated tables
and both plugins stayed unchanged; original preferences were restored after
exit, with only progress/history changing. Evidence is
`danmaku-player-actual-v99/result.json` and `pixel-comparison.json` under the
evidence root. The v70 visual failure remains preserved.

Full item 16 and the 18-item Windows plan remain open. External-video binding
ownership is a separate next repair.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
