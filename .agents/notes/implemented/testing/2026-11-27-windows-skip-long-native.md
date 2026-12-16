# Agent Note: Windows long-duration layout and outro countdown

Status: implemented

历史状态说明：implemented; specified actual cases passed, full item 17 remains open

Relations: [long-duration layout fix](../bug-fix/2026-11-27-windows-skip-long-duration.md),
[Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) item 17.

## Problem

本篇历史笔记的背景与问题见下文各节。

## Scope

Current-source Windows v79, 900x600, light and dark themes. A local five-hour
H.264 MP4 has 18,000 one-second keyframes, visible frame time and no audio.
`prepare_skip_five_hour_media_v114.py` records the installed FFmpeg/FFprobe
hashes, exact invocation, duration, frame count and media hash. It is synthetic
test media, not a real Quark playback or audio acceptance.

The existing isolated `w24-toast-player-v50` profile and its unique credential
namespace are reused. A driver copy changes only the requested window size to
900x600; process, desktop, input and exit guards are unchanged. The supplied
marker fixture is 3601/3670/14430/14490 seconds. Preparation and restoration
are recorded separately from user actions; no personal profile is touched.

## Actual results

- `w24-skip-long-v114`: 27 action/read steps pass. The original dialog shows
  all four hour-long values and complete bounds. Original scroll exposes the
  auto-skip switch above the fixed footer. Entering 01:00:00 for outro end
  preserves the editor and fully displays the allowed 04:00:31–05:00:00 range.
  Correcting it to 04:02:00 updates the draft and dependent bound. Original
  preview seeks to 14520 seconds; the actual video frame and native log agree.
  Cancel leaves the original 14490-second end on disk. The main player stays
  paused at 509 seconds, with logged drift 0 ms.
- `w24-skip-long-v115`: 13 action/read steps pass. The test-only resume fixture
  starts episode a1 at 14410 seconds. Production playback reaches 14430,
  displays the five-second countdown and automatically resolves a2. The next
  resolve occurs 4.930 seconds after the passive observer sees the trigger.
  Eight captured frames include the five/one-second countdown and a2 playing
  at one second. Later original pause confirms a2 has advanced to 70 seconds.
  No next-episode or immediate-play action is issued by the test. Original
  settings show complete dark-theme values and bounds; scroll exposes the
  switch. Cancel keeps the main pause at 70 seconds with drift 0 ms.

Both original Ask/Quit paths exit 0 without forced cleanup. Empty Job samples
span 8.048 and 8.029 seconds respectively. SQLite integrity, JS hashes, all 845
product inputs and 67 runtime/ZIP members pass. The first run restores the
injected marker and preferences; the second restores all seven tables exactly
to its pre-run rows plus original preferences/disabled-provider bytes. Both
fixture servers exit naturally with code 0. No host input or desktop switch.

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current`.
Audit scripts/results are under `windows-feedback-20261124-v1`:
`audit_skip_long_v114.py`, `skip-long-actual-v114/result.json`,
`audit_skip_long_v115.py`, `skip-long-actual-v115/result.json` and
`skip-long-actual-v115/countdown-captures.json`. Actual trees, native logs and
screenshots remain under the two named `smoke-runs` directories.

## Remaining

These runs close the long-duration actual display and automatic outro gap.
The established outro behavior counts down to the next episode; it does not
seek to the configured outro end. No skip behavior was changed for this test.
Full item 17 still needs its keyboard/user-seek coverage audit and any remaining
actual checks. Locked-host input restrictions and the guest authentication
boundary remain. Earlier failed evidence remains false. Full 18-item completion
and real-profile ordinary startup have not been claimed.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
