# Agent Note: Windows danmaku coverage audit

Status: implemented

历史状态说明：implemented; evidence indexed, item 16 remains open

Relations: consolidates [independent result actions](../bug-fix/2026-11-27-windows-danmaku-result-actions.md)
and [settings tab visibility](../bug-fix/2026-11-27-windows-danmaku-tab-visibility.md)
for [plan item 16](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md).

## Problem

本篇历史笔记的背景与问题见下文各节。

## Verified coverage

`audit_danmaku_coverage_v116.py` checks seven existing actual evidence groups
and records each result hash and the exact accepted fields. It does not rerun
completed cases or change a failed result to passing.

| Behavior | Actual evidence | Limit |
| --- | --- | --- |
| Invalid/negative offset, per-episode offset, enable/disable and reopen | `danmaku-player-actual-v92` | Original run false for later display failures; these fields were accepted |
| Unbind controls and rendered comments disappear | `danmaku-player-actual-v99` | Complete run passes |
| Real external-video search/bind, episode cid changes, unbind | `danmaku-player-actual-v102` | Complete run passes |
| Named editors, draft across tabs, cancel restores endpoint | `danmaku-tabs-actual-v104` | Original run false for the separate search-state failure |
| Search failure/empty/stale/retry, keyword/scroll retained, preview cancel does not write | `danmaku-search-actual-v105` | Original run false for the subsequent comment-loading defect |
| Selected 503 preserved, same ID retries 200/120 comments, loading ends | `danmaku-selected-actual-v107` | Complete run passes and closes that loading defect |
| Independent checkbox/dropdown/menu, two-episode mapping/bind, stale search on episode switch | `danmaku-actions-actual-v113` | Complete v79 run passes |

The native slider-rebuild suite and tab visibility/reduced-motion suite have
successful receipts. They remain component/native regression evidence, not
ordinary-desktop frame-rate measurements or actual rapid-switch acceptance.
The older failures have successors in the linked implementation notes.

## Remaining actual coverage

- Sustained playing progress now passes in [v117](2026-11-27-windows-danmaku-playing-continuity.md):
  original settings/search operations keep a2 advancing from 57 to 532 seconds,
  with 90 continuous progress samples and no media reload.
- Consecutive tabs and the app no-animation preference pass in
  [v119/v122](2026-11-27-windows-danmaku-tab-runtime.md). [v89/v184](2026-11-28-windows-danmaku-animation-interruption.md)
  adds twelve original tab actions 57.702–110.138 ms apart, fresh selected
  states, 24 nonblank sampled frames and unchanged pause/network activity.
  Windows system reduced motion remains open; sampling is not every-frame proof.
- In-flight search success/failure across line changes and current-line retry
  pass in [v123](2026-11-27-windows-danmaku-inflight-line.md). v124 binding
  success/failure is rejected across lines, but old match/cid metadata remains:
  its overall false is preserved. The correction passes 57 adjacent component
  cases. v125 on v80 passes actual delayed success/failure, clean current info,
  and current 8802/120-comment recovery with 237-second pause. Configuration
  changes for binding pass in v83/v145: delayed comment 200/503 are rejected
  after original Clear, current 8802/120-comment binding recovers, and the
  information panel/rendered frame confirm current ownership with 61-second
  pause. All 55 steps, natural exit, profile restoration and package audit pass.
  Saved-configuration search cancellation passes
  [v83/v144](../bug-fix/2026-11-28-windows-danmaku-connection-ownership.md): old
  200/503 rejected, old completed failure cleared, current search recovered,
  and 60-second pause preserved. All 45 steps, profile restoration and package
  provenance pass; the earlier v140 business failure stays retained.

At the time of v116 these gaps kept item 16 open. They are now covered by
the successors below. Entry frame timing belongs to item 07. Existing
paused-position, single/multi-bind, selected retry and JS checks need not be
repeated merely to restate their results.

## Completion audit v291

The 15-group read-only audit `danmaku-completion-v291/result.json` accepts
item 16's specified Windows functional scope. It verifies the seven original
per-case groups and v117 continuous playback, v122 app reduced motion,
v123/v125 line changes, v144/v145 configuration changes, v228 sub180ms tab
actions, and [v290 actual system animation-Off tabs and Escape](2026-11-29-windows-motion-seek-v290.md).
The relevant 14 danmaku/motion source files are byte-identical to v96.
Original false runs retain their values and only their named accepted fields
are used. v290 finishes with natural exit0 and system animation restored On.

This does not claim ordinary performance, every-frame motion proof, or that
the older high-resolution guest stale-frame failure is resolved. Those remain
under items07/14, and the full18 plan is not complete. No product code changed.

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.
Index: `danmaku-coverage-v116/result.json`.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
