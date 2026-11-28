# Windows hardware probe failure preserves resume

Status: source and focused regressions passed; candidate EXE successor pending.

Related: [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md), items 04, 07, 14 and 18.

Evidence root: `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

The actual v106 run reopened a2 with 177 seconds saved, then logged `Failed to allocate AVHWDeviceContext.`. The generic media error path failed the current attempt and expired its resume waiter. mpv subsequently played the 960 x 540 video from the beginning. The early `hwdec-current = dxva2-copy` observation is not proof of the final decoding mode. `render-slow-v277-app.log` preserves this business failure.

The player now retains the current attempt and its original deadline only for that exact probe message on Windows, in the default automatic decoding mode, while the matching native open is still active. Real media errors still fail normally. No timeout is extended and no failed attempt is revived.

The four tests use the real PlayerPage and resume waiter, replacing only the native seek boundary. The old logic failed two business assertions in `hwdec-fallback-v279-red-r2`; all four and 31 adjacent checks passed in `hwdec-fallback-v279-green`. Three additional keyboard, retry and native-click seek tests passed in `hwdec-fallback-v279-adjacent`. The earlier test-platform teardown failure is preserved separately and is not counted as a business RED.

The same v106 run still had delayed visible updates despite timely Dart key events and increasing raster-frame counts. Its read-only process dump `render-slow-v277.dmp` (SHA256 `F54245E14EF737D88215AB88B14525C9C1C9AD6F12F01D74AC6F50B1DA8DE4A5`) and `render-slow-v277-stacks-v278.txt` did not show the former three-way render lock cycle. Thread waits alone do not prove a deadlock. DWM refresh and three local one-second clock samples were plausible; no clock, license, display or security setting was changed. Host and guest absolute clocks must not be mixed when computing latency.

Original Alt+F4 reached the normal quit handler, released textures and detached callbacks; command 153 reported exit 0. Command 154 found SQLite integrity OK and stable seven-table counts, with expected progress/history changes. This is limited exit/integrity evidence, not byte-for-byte profile restoration or full item 18 acceptance. The guest was paused afterward and contains no running product.

Default-off keyboard diagnostics now also report last build/raster/total frame durations and maximum build/raster durations. They do not request frames, change focus or capture typed text. Actual successor validation is still required for both resume and delayed visible updates. The fixture has no audio and does not validate Quark.
