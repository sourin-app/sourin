# Agent Note: 修复 CI native-media 诊断任务挂起 1 小时并在 RC 快速构建时跳过

Status: implemented

## Problem

相关笔记：[../feature/2026-12-18-four-platform-rc-android-dual-abi.md](../feature/2026-12-18-four-platform-rc-android-dual-abi.md)。

`.github/workflows/build.yml` 中的 `native-media` 诊断 job 存在两处缺陷：
1. 未响应 `inputs.skip_legacy_tests` 与 `inputs.four_platform_rc`，快速发 RC 测试版时仍全量拉起 55 个无头 `libmpv` 诊断套件；
2. 测试步骤既无单步 `timeout-minutes`，也未向 `flutter test` 传递 `--timeout`，一旦 Windows 无头 `flutter_tester` 加载 `libmpv-2.dll` 死锁，整条 job 会空挂满 60 分钟直至被平台强杀，导致「汇总」步骤无法产出分类日志。

## Decision

1. 为 `native-media` job 添加 `if: ${{ !(github.event_name == 'workflow_dispatch' && (inputs.skip_legacy_tests || inputs.four_platform_rc)) }}`，仅在普通 push / PR / 常规手动构建时运行，发 RC 或显式跳过存量测试时自动跳过。
2. 为「跑 native-media 硬门禁」步骤增加 `timeout-minutes: 25`，并为 `flutter test` 补充 `--timeout=60s`，防止单条用例挂死拖垮整批测试与汇总输出。

## Alternatives considered

直接删除 `native-media` job 会丧失日常 PR 对 `libmpv` 真实加载回归的诊断观测能力；通过条件跳过 + 单条/单步双重超时保护可在保留日常诊断的同时彻底消除 1 小时死等。

## Consequences

四端 RC 发布不再被 `native-media` 诊断任务拖尾；日常 PR/push 中即使某条 native 用例挂起也会在 60 秒内超时继续，且整步最长 25 分钟收口并保证汇总日志可读。
