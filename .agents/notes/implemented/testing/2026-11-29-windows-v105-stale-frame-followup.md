# Agent Note: Windows v105 render and exit follow-up

Status: implemented

## Problem

历史状态说明：actual stale-frame failure preserved; normal exit passed for this run

Related: [render lock fix](../bug-fix/2026-11-28-windows-video-render-lock-cycle.md), [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md), items 14 and 18.

Evidence root: `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

The v105 ZIP and all 67 deployed files matched their manifest. Launch command 137 started PID 2332. The real fixture video reopened episode a2 at the saved 94 seconds. The log explicitly reported `hwdec-current = no`; it still reported the initial hardware allocation error, then position recovery. The visible image remained at 00:01:39.708. Dart processed Tab, changed focus and rebuilt the fullscreen layout while the visible UI remained stale. This run is false and does not close item 14.

`guest-player-v272-r2/result.json` records the failure, original Alt+F4 quit handler, natural exit 0 (command 141), released video texture, detached FFI callbacks and read-only profile integrity (command 142). No forced termination was used. This is limited normal-exit evidence, not the full item 18 matrix. The first pixel comparison included the old pointer inside the video; its failed audit remains in `guest-player-v272/failure.json`.

The read-only process snapshot is `render-stale-v272.dmp`, SHA256 `6901F4EC195E7D2B830D60C9B270DCAEC1442DB145679FEDABE59B64AD95873E`. `render-stale-v272-stacks-v273.txt` shows the render worker and Flutter loops waiting for tasks, without the old texture/ANGLE/mpv three-way lock cycle. This does not establish the remaining stale-frame root cause. The video has no audio track and does not validate Quark.

`recovery-audit-v272.json` independently confirms that the preceding guest shutdown was initiated by `wlms.exe` because the Windows evaluation license expired. Command 133 was processed by the new agent after restart and is not evidence of the old product's normal exit. The original interruption record remains unchanged. Database integrity passed, with expected history/progress and fixture-source changes; no full byte-for-byte profile restoration is claimed.

The opt-in keyboard diagnostic now includes scheduler lifecycle, pending-frame state, transient callbacks, raster-frame count and time since the last timing report. It does not request frames, change focus or log text. `frame-diagnostic-v274/result.json` verifies control-key dispatch and privacy remain intact. Actual successor diagnosis remains pending; no product behavior fix is claimed for this diagnostic change.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
