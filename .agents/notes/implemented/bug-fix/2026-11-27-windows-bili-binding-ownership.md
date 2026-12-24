# Agent Note: Windows external-video binding ownership

Status: implemented

历史状态说明：implemented; matching package and real external-video bind/switch/unbind accepted; full item 16 remains open

Related: continues [completed-search session ownership](2026-11-26-windows-danmaku-completed-search-session.md)
and [unbind cache and empty frame](2026-11-27-windows-danmaku-unbind-cache.md).

## Problem

本篇历史笔记的背景与问题见下文各节。

## Problem and change

After in-place playback replacement, external-video import, selected page and
automatic binding lookup still used the original widget's work key. Import
also persisted inside its async core helper before the player could reject a
stale response. A late older import could overwrite a newer choice; metadata
and manual refresh could survive removal or a session change.

These paths now use the current provider/work, episode and request serial.
The core helper checks the owner's validity before writing preferences.
Session changes clear external metadata; detached controls reject actions;
closing/back/Esc cancels pending work. The loading state remains active through
feed aggregation so closing during that final await also cancels its output.
External-panel removal shares the route unbind path, preserving other feeds.

## Evidence

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `bili-ownership-red-v100` preserves a test compilation mistake (a void probe
  was treated as a boolean), not a product result.
- `bili-ownership-red-v100-r2` preserved seven valid business failures and an
  invalid removal fixture. The latter initially tried to remove a nonexistent
  binding; the corrected fixture starts with a real existing mapping.
- `bili-ownership-green-v100-r2` passed ten mounted-player cases: current work
  import/page, content/episode/remove/close during import, reverse replies,
  detached controls, current binding reload, late metadata and panel removal
  with an in-flight update while retaining the native feed.
- `bili-ownership-adjacent-v100` passed 146 cases but failed two stale source
  assertions: an undersized character slice and the old widget-key removal.
  The successor uses function boundaries and the shared unbind entry, with
  removal behavior covered by the mounted-player test.
- `bili-ownership-adjacent-v100-r2` passed all 148 scenarios. The separate
  `bili-retry-v100` case verifies a failed metadata request can be retried.
- `bili-close-aggregate-red-v100` reproduces one comment published after close
  during aggregation. The loading lifetime was corrected before final checks.
- `bili-ownership-final-v100` passed all 150 affected Windows scenarios,
  including twelve new binding ownership and retry/cancel cases.
- `bili-ownership-analyze-final-v100.json`: no errors or new diagnostics; the
  player's existing 29 diagnostics and one existing test info remain.

## Windows v72 actual successor

- The new application AOT built naturally in 75.6 seconds. All 845 product
  inputs and 67 runtime/archive members match. Candidate archive SHA256:
  `C2455ADED08840006107E8128F479B2BEBF95268CD0F9D967BD1796C849BD1BC`.
- `danmaku-player-actual-v101/result.json` retains a tool failure: SetValue
  was attempted before activating the original search field. No search or
  binding occurred. Original Ask/Quit exited 0 and preferences were restored.
- `danmaku-player-actual-v102/result.json` passes 34 business/read steps:
  the normal search returned 20 real video results; selecting
  `BV1yi7rzDEWc` imported 327 comments for episode two, page title
  `成为老鼠的汤姆`, cid `30291724228`. The original previous-episode button
  switched to episode one, `百万富翁猫`, cid `30290281681`, with 705 comments.
  The keyword remained while old video candidates cleared and the expired
  search notice appeared.
- Original removal cleared the stored binding, count, enabled/offset controls
  and rendered comment text. Before/after screenshots both hold 341 seconds;
  26,730 pixels changed within the upper comment area and the lower video area
  is identical. Both screenshots were visually inspected. This run has no
  pre-bind empty frame for episode one; the separate v99 proof covers exact
  empty-frame equivalence.
- Step 18 and its step 19 capture passed. The issuer briefly failed reading
  the atomically replaced lease (`LEASE_OPEN_NATIVE_ERROR:2`); its original
  transport log is retained and the successful binding was not repeated.
- Original Ask/Quit exited 0 without forced cleanup; Job zero lasted 8.053
  seconds. Only isolated progress/history tables changed; five other tables
  and two JS files did not. Original preferences/disabled providers were
  restored byte-for-byte and the fixture exited naturally.

## Remaining acceptance

Settings Tab/reduced-motion and the remaining multi-bind/retry matrix continue.
This is actual real-network comment retrieval over an isolated silent fixture
video; it does not prove Quark playback, audio, normal desktop window behavior
or the full 18-item plan. All earlier failed runs remain preserved; no personal
profile or host input is used.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
