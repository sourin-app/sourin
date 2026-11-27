# Windows danmaku result actions

Status: implemented; rebuilt Windows acceptance pending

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

Actual Windows menu/dropdown operation and complete item 16/18 remain open.
