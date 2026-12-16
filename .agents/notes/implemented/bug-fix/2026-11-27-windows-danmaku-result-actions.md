# Agent Note: Windows danmaku result actions

Status: implemented

历史状态说明：implemented; independent actions accepted on Windows, full item coverage pending

Relations: extends [selected loading and retry](2026-11-27-windows-danmaku-selected-load.md).

## Problem

Actual Windows v75 and v76 trees expose each search result as one button:
the checkbox, local-episode dropdown and more menu are merged. Invoking that
node toggles selection; assistive navigation cannot independently open the
single-bind menu or change the local mapping.

## Change

Custom list tiles can keep child actions independent. Only the danmaku result
opts out of whole-row merging; ordinary checkbox and list tile behavior keeps
its default. The result checkbox retains its title/state and row selection;
the dropdown and menu get their own actions and candidate names. Layout and
pointer callbacks stay the same.

## Verification

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `danmaku-result-actions-red-v108`: two business failures reproduce the merged
  actions on the production page, without directly invoking widget callbacks.
- `danmaku-result-actions-green-v108-r3`: 45 cases pass in seven affected
  suites, including original semantics actions opening the menu, binding the
  intended episode, changing local mapping without selecting the row, and
  selecting the named checkbox separately. Ordinary enabled/disabled toggles,
  stale binding rejection, conflict selection, small windows, draft/scroll,
  visible previews and per-binding controls also pass.
- The same run's older `zz_n4_3_layout_redesign_test.dart` has ten failures
  looking for replaced Material widgets or old text. The previous commit
  fails all ten at identical assertion locations: see
  `danmaku-legacy-layout-baseline-v108` and
  `danmaku-legacy-layout-comparison-v108-r2.json`. These remain failures, not
  passing acceptance. The initial comparison mishandled a subprocess encoding
  issue; its false is retained and the successor compares preserved ASCII case
  IDs and exact assertion locations without rerunning the suite.
- A separate old source-string contract failed because its `final settings`
  anchor no longer exists. It now tests the actual settings tabs, absent inline
  diagnostics and original independent search action; that behavior passes.
- `danmaku-result-actions-analysis-comparison-v108.json`: zero errors/warnings,
  the same three infos as HEAD, no added diagnostics. Saved source bytes were
  restored after baseline checks; Dart formatting and diff whitespace pass.
- The first green attempt retained a test semantics-handle cleanup failure;
  the successor disposes it in `finally`. A later failure showed the dropdown
  lacked its candidate name, now corrected with a local label/action merge.

Windows v77 `w24-actions-v108` observed the separate dropdown and menu through
their original native actions: mapping changed to episode 1 with zero selected,
then the original menu bound current episode 2 to 8802 and loaded 120 comments.
The following tab action timed out in the helper. The full run remains false
with forced cleanup; 19 earlier successful steps do not establish natural exit.
`danmaku-actions-actual-v108/result.json` records all owned processes absent,
database integrity, history/progress-only changes and restored preferences.

The successor `w24-actions-v109` accepted the original pause action, but its
next screenshot failed with `CAPTURE_FRAME_TIMEOUT` after 5002 ms. It is also
false with forced cleanup; paused position and normal exit are not accepted.
`danmaku-actions-actual-v109/result.json` preserves the original capture receipt,
process absence, database integrity, restored preferences and 845 source/67
package-member/ZIP checks. Both fixture processes exited naturally. Screenshot
phase diagnostics are tracked in
[isolated capture timing](../testing/2026-11-27-windows-capture-phase-diagnostics.md).
Complete checkbox follow-through and items 16/18 remain open.

Successor v79 `w24-actions-v113` completes 41 native action/read steps. Two
independent checkbox actions select episodes 1 and 2; the original preview
shows both mappings and 2/2 matched. Batch confirmation keeps the modal open
and loads current episode 8802 with 120 comments. Switching to episode 1 loads
8801, marks the previous search stale and preserves its draft. Searching again
clears stale selection. The first result's dropdown maps to local episode 2
without selecting it, while its separate menu still binds the current episode
1. Requests are exactly 8802, 8801, 8801; persisted mappings are 0→8801 and
1→8802 under `playsource40:source-item`.

The main player remains paused at 478 seconds before/after batch binding and
38 seconds before/after the first-episode operations. Six screenshots were
visually inspected. Original Ask/Quit exits 0, no forced cleanup, 148 empty
Job samples span 8.008 seconds. SQLite integrity passes; only test history and
progress change. Plugin hashes remain identical, preferences and disabled
providers are restored byte-for-byte. All 845 product inputs and 67 runtime/ZIP
members match v79. The fixture exits naturally with code 0.
`danmaku-actions-actual-v113/result.json` and `audit_danmaku_v113.py` retain the
assertions. This synthetic video has no audio and is not Quark evidence.

The preceding v112 read-helper timeout remains false, with process absence,
data restoration and package checks in its own result. v113 adds read-helper
phase logging in separate tool copies, without changing the 15-second timeout
or input/desktop/lifecycle guards. Six no-GUI control groups pass. The timeout
did not recur in this run; its root cause is not established. Full item 16 still
needs its remaining animation/reduced-motion and request-ownership coverage.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
