# Agent Note: Windows danmaku preview visibility and binding controls

Status: implemented

历史状态说明：implemented; v68 actual scoped successor passed, overall item remains open

## Problem

The v67 Windows run `w24-danmaku-v90` found 30 search results, kept the
modal open, bound episodes 8801/8802 and preserved the paused position at
400 seconds. Switching to episode 1 correctly invalidated the completed
search. However, the actual mapping preview stayed below all 30 candidates,
the stale explanation was clipped below the bindings, and keyword/offset
editors and binding switches lacked independent accessible names.
The original overall failure and screenshots remain unchanged.

## Change

The existing preview action now scrolls its summary into view after layout.
The stale explanation stays below the query bar and above the scrolling
content. The existing keyword editor, per-route offset editor and enable
switch expose descriptive names; their actions and persistence are unchanged.

## Verification

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `danmaku-player-actual-v90/result.json`: partial actual Windows results;
  overall false. Natural exit 0, 115 consecutive empty Job observations,
  unchanged plugins and five of seven business tables, and restored original
  preferences. Only isolated playback progress/history changed. The 845
  product sources, 67 runtime members and v67 ZIP matched at that checkpoint.
- `danmaku-preview-controls-red-v91`: actual component preview below viewport
  and missing offset name, two functional failures.
- `danmaku-stale-explanation-red-v91`: stale explanation below the viewport
  start, one functional failure.
- `danmaku-preview-controls-green-v91`: 19 pass; the new semantics test left
  its handle active until teardown. The fixture now disposes it immediately.
- `danmaku-preview-controls-green-v91-r2`: all three new cases pass. Combined
  with the preceding run this covers 21 distinct passing scenarios, not a
  fresh full run of all 21. Original failures remain intact.
- `danmaku-preview-narrow-v91`: the affected narrow, enlarged-text layout
  passes with reachable actions.
- `danmaku-preview-analyze-v91-r2.log`: no errors or warnings; seven existing
  info diagnostics. The preceding unused-test-import warning log is retained.

## Relations

The actual v68 successor is recorded in
[route status and mapping labels](2026-11-27-windows-danmaku-feed-status.md).
It confirms the preview, control names and fixed stale guidance, while preserving
the additional route-status and picker-label failures as an overall false.

Continues [completed-search ownership](2026-11-26-windows-danmaku-completed-search-session.md)
and item 16 of [the Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md).
The complete binding matrix, item 16 and the full 18-item plan remain open.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
