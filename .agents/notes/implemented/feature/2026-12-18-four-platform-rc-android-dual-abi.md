# Agent Note: 四端 RC 构建同步产出 Android arm64 与 armv7 单包合一双架构 APK

Status: implemented

## Problem

相关笔记：[2026-12-18-android-fixed-release-signing.md](2026-12-18-android-fixed-release-signing.md)。

`.github/workflows/build.yml` 在 `four_platform_rc == true` 时将 Android `APK_OPTIONS` 固定为单架构 `--target-platform android-arm64`，未同步构建 `armeabi-v7a`，无法覆盖 32 位老款 Android TV 盒子与旧手机。

## Decision

将 `four_platform_rc == true` 时的 Android `APK_OPTIONS` 调整为 `--split-per-abi --target-platform android-arm64,android-arm --build-name=${version%-rc*} --build-number=$BUILD_NUMBER`，与已接入的 GitHub Secrets 固定 Release 签名配合，一次四端 RC 构建即可产出全部支持架构的正式签名包。

## Alternatives considered

手动在本地额外构建 `armv7` 再与 CI 产物拼装容易导致构建号或源码提交不一致；在 CI 中统一按 `--split-per-abi` 产出双架构可保证四端所有资产同源同提交。

## Consequences

四端 RC 构建将同步上传 `sourin-android-arm64-<tag>.apk` 与 `sourin-android-armv7-<tag>.apk`，同时保留 iOS `arm64`、macOS `.dmg`/`.zip` 与 Windows `.exe`/`.zip`。
