# Agent Note: iOS 原生核心按构建平台与架构嵌入

Status: implemented

covers: 9ec31ef9d 5ba661df0 b06e26907 58508ade7

## Problem

Independent: iOS Runner 的平台切片与签名由 Xcode 决定，现有桌面构建记录不覆盖该约束。模拟器与手机均可使用 ARM64。

## Decision

Runner 从包内 Frameworks 加载核心。逐架构验证构建平台，保留工具失败状态，仅合并 ARCHS 指定切片。仅在项目允许签名时签名。

## Alternatives considered

只验证处理器架构会放过另一平台的库，直接复制多架构文件还会保留未请求的切片。

## Consequences

Xcode 双架构模拟器库的抽取、合并、错平台拒绝通过，实际 ARM64 核心完成嵌入检查。嵌入成功不授予真机分发资格。
