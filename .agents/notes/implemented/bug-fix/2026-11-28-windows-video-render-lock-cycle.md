# Agent Note: Windows video render callback lock cycle

Status: implemented

历史状态说明：implemented; candidate executable verification pending

Related: [Windows feedback plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md), items 14 and 18; [native disposal ordering](2026-11-12-native-video-disposal-order.md).

## Problem

The isolated v104 executable displayed real fixture video and then stopped repainting after pause. System animations were On. The content rectangle (80,74)-(1360,770) was byte-identical for 350.052 seconds, although Tab reached Dart and changed focus. Minimize/restore did not recover it. The original close action logged a request to quit, but the process remained alive. This is not limited to the earlier system-animation-Off failure.

The process dump SHA256 is `00496FAB99665D33B2DBEB6CFFFFBA1DECC157B3F2050ACB32F08ECB74945804`. Its stacks show thread 3284 in Flutter external-texture population waiting inside ANGLE Read, thread 1872 holding the ANGLE draw lock while waiting inside `mpv_render_context_render`, and mpv/vo thread 1452 waiting for the texture mutex in `VideoOutput::NotifyRender`. The original object-file disassembly identifies the callback lock return at plugin RVA `0xe0a3` (`NotifyRender + 0x23`); export-nearest labels in the stripped DLL must not be treated as function names.

## Decision

Use a separate render-admission mutex for the update callback and the destructor's admission fence. The callback only enqueues work, so it must not wait for the texture mutex held by the Flutter raster callback. Make the destruction flag atomic because texture-release callbacks observe it under the separate texture mutex.

Retain the existing FIFO drain, current-texture unregistration, render-context cleanup, and completion reply ordering. Keep all changes in the project's guarded private dependency copy; the shared Pub cache is unchanged.

## Verification

External evidence root: `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `guest-player-stale-v267-r2/result.json` preserves the executable failure. The first pixel audit excluded too little of the cursor tail and failed; its result remains in `guest-player-stale-v267/failure.json`.
- `windows-full-session-isolation-v1/guest-v1/render-stale-v267-stacks-v269-r7.txt` contains the recovered stacks. Earlier incomplete-symbol and command-reader attempts remain preserved.
- `render-admission-v270-red/result.json`: exact old generated callback/destructor bodies compile, then the controlled render/raster wait fails (exit 1); pending resize and zero-texture cleanup controls pass.
- `render-admission-v270-green-r2/result.json`: CMake generates the current production private sources; their exact callback/destructor bodies pass all three controls (exit 0), including rejection of a late callback while shutdown drains pending resize. External graphics APIs are substituted to control scheduling. This does not replace the real executable check.
- Reproduce from an MSVC x64 developer environment with `python tools/test_media_render_admission.py --output <new-empty-directory> --cmake <cmake.exe>`.

The guest subsequently stopped before command 133 returned. Its shutdown cause and application exit code are unknown. Preserve this as interruption, not normal application exit; post-restart profile integrity audit is pending. A visible video frame after the initial hardware-allocation error does not establish which decoder ultimately ran. The fixture has no audio track and is not a Quark playback acceptance sample.

## Consequences

The native plugin must be rebuilt and bound to the matching candidate manifest. Repeat pause/resume, popup/keyboard repaint, and normal active-player exit in the isolated guest. Items 02, 07, 13–18 remain open until their separate missing conditions are met.

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
