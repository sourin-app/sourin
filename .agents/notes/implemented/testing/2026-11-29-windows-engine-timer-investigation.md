# Agent Note: Windows engine timer investigation

Status: implemented

## Problem

历史状态说明：controlled reproduction did not fail; stale-frame cause remains open.

Relations: [Windows feedback items 14 and 18](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md), [v105 stale-frame evidence](2026-11-29-windows-v105-stale-frame-followup.md).

The local engine still uses the pre-change `TimerThread::TimerThreadMain` predicate corresponding to upstream flutter/flutter pull request 193181. This resemblance is an investigation lead, not proof of the guest failure. `render-stale-v272-timer-v315.txt` shows a timed wait, but the existing mini dump lacks the heap containing the deadline and schedule counter. Their values cannot be inferred from the wait duration.

`tools/test_windows_engine_timer.py` extracts the exact complete TimerThread declaration and implementation from the selected engine. `windows/runner/tests/engine_timer_test.cpp` uses actual standard-library timed waits. It checks three earlier-deadline notifications, a new deadline after parking, preserving an earlier deadline, and stopping without a callback. It also rejects callbacks before the requested deadline.

External evidence is under `windows-feedback-20261124-v1`:

- `engine-timer-v316-red/result.json`: MSVC 14.50 C++17 compiled and all six controls passed. The directory was named before execution; it is not a RED result.
- `engine-timer-v316-clang/result.json`: the engine's own clang-cl, C++20, `/O1`, `/MT`, NDEBUG and disabled exceptions also compiled and passed all six controls. The engine Ninja toolchain and this test both use MSVC 14.50.35717 headers. This library implementation rereads the absolute deadline on a notified wait.

Both runs extracted source SHA256 `5662571A16F58AD4D64E0F7184BC24A23A3020F7F42D0405EE75294F89E7291D`. No timer patch or engine rebuild was performed. The prepared, unapplied patch utility is retained only in external diagnostic evidence. These controls do not establish that every timer interleaving is correct and do not close the actual 960×540 guest stale-frame case.

Run from an MSVC x64 environment with `python tools/test_windows_engine_timer.py --engine-root <engine/src/flutter> --output <new-directory> --engine-toolchain`.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
