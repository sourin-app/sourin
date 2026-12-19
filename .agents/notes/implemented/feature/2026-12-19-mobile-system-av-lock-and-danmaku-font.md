# Agent Note: Mobile system AV gestures, player control lock, and danmaku min font scale

Status: implemented

Independent: Introduces the native `sourin/system_av` brightness/volume channel, touch screen-lock overlay, and lower `DanmakuConfig.fontScaleMin` without superseding a prior system-AV or lock-screen decision.

Applies: 2026-12-19, Flutter mobile player (Android / iOS) and danmaku configuration.

## Problem

1. Touch brightness gesture previously rendered a black `ColoredBox` overlay instead of adjusting the device screen brightness, and touch volume gesture only modified in-app player volume after pointer release.
2. `DanmakuConfig.fontScaleMin` was `0.6` (60%), which remained too large on compact mobile screens.
3. Touch playback lacked a screen-lock toggle to prevent accidental taps, drags, double-taps, pinch-zoom, or long-press speed gestures while watching.

## Decision

1. **System brightness & volume (`sourin/system_av`)**:
   - Added `lib/core/system_av.dart` wrapping `MethodChannel('sourin/system_av')` (`getBrightness`, `setBrightness`, `resetBrightness`, `getVolume`, `setVolume`) with silent fallback on `MissingPluginException` and `PlatformException`.
   - Android (`MainActivity.kt`) reads/writes `window.attributes.screenBrightness` (falling back to normalized `Settings.System.SCREEN_BRIGHTNESS`, resetting to `BRIGHTNESS_OVERRIDE_NONE`) and `AudioManager.STREAM_MUSIC` with `flags = 0`.
   - iOS (`AppDelegate.swift`) reads/writes `UIScreen.main.brightness` (restoring the initial value on `resetBrightness`) and reads `AVAudioSession.sharedInstance().outputVolume` / writes via a hidden `MPVolumeView` `UISlider`.
   - `TouchVideoGestures` removes the black `ColoredBox` overlay, reads system brightness/volume on pointer down, throttles live `SystemAv` updates during drag, falls back to `widget.onVolume` when native volume is unavailable, and `_PlayerPageState.dispose()` calls `SystemAv.resetBrightness()`.
2. **Danmaku font scale minimum**:
   - Lowered `DanmakuConfig.fontScaleMin` from `0.6` to `0.4` (`40% ~ 200%`), shared by both the full danmaku settings dialog and the bottom-bar quick panel.
3. **Touch control lock**:
   - Added `_controlsLocked`, `_unlockButtonVisible`, and `_unlockHideTimer` in `_PlayerPageState`, plus an optional `onLockControls` callback on `PlayerBottomBar` rendered only when `touchOnly` is true.
   - Locking hides the top/bottom bars and disables touch drag/double-tap/zoom/long-press gestures. Tapping the locked surface toggles a left-edge circular unlock button that auto-hides after 3 seconds; tapping unlock restores controls.

## Alternatives considered

- Adding third-party Flutter brightness/volume plugins: rejected to avoid extra native dependency maintenance and Pod/Gradle lock churn when a ~80-line direct `MethodChannel('sourin/system_av')` covers both Android and iOS cleanly.
- Retaining the fake black `ColoredBox` brightness overlay as fallback: rejected because users explicitly reported it only dimmed the app rather than adjusting actual screen brightness.

## Consequences

- Android and iOS touch playback now adjusts real window/screen brightness and media stream volume, restoring window brightness on player exit.
- Danmaku font scale can be lowered to 40% (`0.4`) on compact mobile screens.
- Touch players gain screen-lock protection (`PlayerBottomBar.lockControlsKey` + left-edge auto-hiding unlock button) without affecting desktop or TV controls.
