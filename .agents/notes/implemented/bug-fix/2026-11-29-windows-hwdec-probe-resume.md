# Agent Note: Windows hardware probe failure preserves resume

Status: implemented

历史状态说明：source, focused regressions and actual resume progression passed; full run interrupted by guest shutdown, stale frames remain open.

Related: [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md), items 04, 07, 14 and 18.

Evidence root: `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

The actual v106 run reopened a2 with 177 seconds saved, then logged `Failed to allocate AVHWDeviceContext.`. The generic media error path failed the current attempt and expired its resume waiter. mpv subsequently played the 960 x 540 video from the beginning. The early `hwdec-current = dxva2-copy` observation is not proof of the final decoding mode. `render-slow-v277-app.log` preserves this business failure.

The player now retains the current attempt and its original deadline only for that exact probe message on Windows, in the default automatic decoding mode, while the matching native open is still active. Real media errors still fail normally. No timeout is extended and no failed attempt is revived.

The four tests use the real PlayerPage and resume waiter, replacing only the native seek boundary. The old logic failed two business assertions in `hwdec-fallback-v279-red-r2`; all four and 31 adjacent checks passed in `hwdec-fallback-v279-green`. Three additional keyboard, retry and native-click seek tests passed in `hwdec-fallback-v279-adjacent`. The earlier test-platform teardown failure is preserved separately and is not counted as a business RED.

The same v106 run still had delayed visible updates despite timely Dart key events and increasing raster-frame counts. Its read-only process dump `render-slow-v277.dmp` (SHA256 `F54245E14EF737D88215AB88B14525C9C1C9AD6F12F01D74AC6F50B1DA8DE4A5`) and `render-slow-v277-stacks-v278.txt` did not show the former three-way render lock cycle. Thread waits alone do not prove a deadlock. DWM refresh and three local one-second clock samples were plausible; no clock, license, display or security setting was changed. Host and guest absolute clocks must not be mixed when computing latency.

Original Alt+F4 reached the normal quit handler, released textures and detached callbacks; command 153 reported exit 0. Command 154 found SQLite integrity OK and stable seven-table counts, with expected progress/history changes. This is limited exit/integrity evidence, not byte-for-byte profile restoration or full item 18 acceptance. The guest was paused afterward and contains no running product.

Default-off keyboard diagnostics now also report last build/raster/total frame durations and maximum build/raster durations. They do not request frames, change focus or capture typed text. The fixture has no audio and does not validate Quark.

## Problem

本篇历史笔记的背景与问题见下文各节。

## v107 actual successor

`hwdec-fallback-analysis-comparison-v280.json` found no added diagnostics: both current and baseline had 16 warnings and 12 infos. The new AOT built successfully from commit `3ded15c6`, and all 853 frozen product sources and 67 package/deployed files matched. ZIP SHA256: `5997CA59D6820DDD14DDD3DD6562821145C6D4F51CAA7DE97D2714B8046E8529`; app.so: `9A73B210984CAE8CD149D6230E4D049441B7DF97F131BA4DDCAB8BA7B726ED09`. The core, engine and media plugin were unchanged from v106.

Command 157 launched v107 PID 2328. The existing saved history was still 177 seconds; it was not 36 seconds as inferred from the prior visible paused frame. The new exact warning guard retained the attempt, the real player sent its 177-second seek, and subsequent native positions were 190666 and 197458 milliseconds. Images `guest-v281-005/006/007` show advancing video and eventual removal of the resume overlay. The 600-second fixture repeats a 120-second segment, so its burned-in timestamp wraps and must not be mistaken for the full media position. `hwdec-resume-v281-app-tail.log` and `hwdec-resume-v281-result.json` preserve the evidence.

The overall run remains false. Home raster time reached 9.644457 seconds in the QEMU TCG environment, and later screenshots showed stale or partially black frames. These measurements are not ordinary-host performance. The guest then shut down before normal product-exit and data audits; command 161 had no receipt before restart. Its subsequent receipt, if collected by a new agent, cannot prove the prior product exited normally. Shutdown cause still requires the successor Windows event audit.

## Isolated environment comparison

A read-only host query found an existing usable WHPX interface. A no-disk QEMU probe started virtual CPUs and exited normally, without enabling any host features. Reusing the task guest with WHPX then produced `DRIVER IRQL NOT LESS OR EQUAL` before the product ran; a second run with `kernel-irqchip=off` produced `KMODE EXCEPTION NOT HANDLED`. Screenshots and failures are preserved in `whpx-guest-failure-v282.json` and `whpx-guest-failure-v283.json`. Original ACPI power requests were sent, with no product normal-exit claim. Restore the original TCG configuration before continuing guest acceptance; these failures do not establish a product bug or a performance improvement.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
