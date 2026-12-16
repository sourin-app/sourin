# Agent Note: Windows long-duration skip marker layout

Status: implemented

历史状态说明：implemented; actual Windows long-duration layout and outro acceptance passed

## Problem

The production skip dialog truncated both valid-range hints and hour-long
time values at the Windows 900x600 minimum window. Range hints had a fixed
width cap and their padding was deducted twice. Text measurement also omitted
the inherited font fallback and letter spacing: the preserved diagnostic
measured a 113-pixel slot for a time requiring 114 pixels.

## Change

Measure text with the same inherited style, accessibility spacing, bold text,
locale and scaling as the displayed Text. Dispose the measuring painter.
Choose compact preview buttons from the actual label/value/button widths.
Keep full range hints inline when they fit and below their controls otherwise;
the existing scroll area carries the extra height while Confirm stays visible.
Saving, cancellation and automatic skipping retain their existing behavior.

## Verification

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `skip-long-range-red-v111` and `skip-long-range-red-v111-r2` preserve the
  production range truncation. `skip-long-final-v111` and
  `skip-value-width-v111` preserve the long-value failure and width diagnostic.
- Earlier test-harness failures are separate: Enter must be delivered as the
  text input's Done action, the platform override must be cleared before the
  framework invariant check, and Escape needs the exit animation to settle.
  These are not claims of product keyboard defects.
- `skip-long-inherited-width-v112` passes all 15 cases in four suites. Six new
  light/dark cases verify all four full ranges and values for a five-hour
  duration, visible Confirm, Tab/Space access to the scrollable auto-skip
  switch, Escape/reopen restoring its draft, valid time submission and full
  bounds feedback for invalid input. Nine adjacent cases cover short windows,
  named editing/preview controls, correction and reset/save/cancel behavior.
- `skip-long-analysis-v112.log` has no errors or warnings and the four existing
  interpolation/const infos. The test file is formatted; the historically
  formatted product file is kept to the affected changes.

These are Windows-targeted component tests with no native media initialization.
Their expected preview-initialization log is not video playback evidence.
Actual successors are recorded in
[long-duration layout and outro countdown](../testing/2026-11-27-windows-skip-long-native.md).

## Consequences

Continue item 17 of the [18-item plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md).
Retain earlier actual save/reopen/cancel and intro-skip evidence. A matching new
application AOT is in v79; v78 predates this fix. The actual successors verify
845 product inputs and all 67 runtime/ZIP members against v79.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
