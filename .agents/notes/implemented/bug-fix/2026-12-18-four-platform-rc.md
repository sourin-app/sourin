# Agent Note: 四端候选版统一由 Actions 构建

Status: implemented

## Problem

Independent: 原流程缺少 iOS 真机包，且桌面构建成功就可能提前发布。

## Decision

四端模式从同一提交生成安装文件，移动端采用同一构建号。Android ARM64 构建后离线签名，iOS 交付自签包。

## Alternatives considered

直接发布临时证书签名的 APK 会中断旧版升级。

## Consequences

工作流解析、脚本语法与版本注入 7 项通过，发布前须核对四端资产。

Linux 运行器未将 sdkmanager 加入 PATH。使用 Android SDK 安装目录中的命令行工具安装构建依赖。

交叉编译 Android 核心时，需将 bindgen 的 libclang 与目标头文件搜索路径限定到 NDK sysroot，避免回退至宿主 `/usr/include`。
