# Agent Note: 修复 Linux CI Android 交叉编译 rquickjs-sys bindgen 误用宿主头文件

Status: implemented

## Problem

相关笔记：[../feature/2026-12-18-four-platform-rc-android-dual-abi.md](../feature/2026-12-18-four-platform-rc-android-dual-abi.md)。

GitHub Actions `ubuntu-latest` 执行「编 Android 的 Rust 核心」时，`rquickjs-sys` 调用 `bindgen` 未指定 NDK `LIBCLANG_PATH` 与 `BINDGEN_EXTRA_CLANG_ARGS_*`，导致调用宿主 `Ubuntu clang 22` 并搜索 `/usr/include/limits.h`，报 `bits/libc-header-start.h file not found`（exit 101）。

## Decision

在 `.github/workflows/build.yml` 的 Android Rust 交叉编译步骤中显式导出 `LIBCLANG_PATH`、`CLANG_PATH` 以及 `aarch64-linux-android` / `armv7-linux-androideabi` 对应的 `BINDGEN_EXTRA_CLANG_ARGS_*`（绑定 NDK sysroot 与目标头文件目录）。

## Alternatives considered

在宿主安装 `gcc-multilib` 会污染编译目标头文件路径且不匹配 Android bionic ABI；直接绑定 NDK 自带的 `libclang` 与 `sysroot` 是标准做法。

## Consequences

Linux CI 的 Android 双架构 Rust 交叉编译不再回退到宿主 `/usr/include`，`rquickjs-sys` `bindgen` 可正常生成 `arm64` 与 `armv7` 绑定。
