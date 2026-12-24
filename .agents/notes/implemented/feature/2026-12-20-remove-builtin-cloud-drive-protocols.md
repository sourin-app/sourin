# Agent Note: 彻底剥离主仓内置商业网盘协议、UI 与 host.pan 桥接

Status: implemented

Related: [云盘账号画质与只读桥接](../bug-fix/2026-12-19-pan-account-quality-qr-background-and-clean-toast.md), [更新与 GitHub 插件安装](../bug-fix/2026-12-19-update-service-ua-proxy-fix-and-github-plugin-install.md)

## Problem

主仓源码与二进制中内置了各家商业网盘的私有登录、扫码、转存、取流协议及对应 UI 入口，存在潜在服务条款与合规风险。目标形态对标通用播放器架构：本体仅保留开源/通用协议与通用 JS 插件运行时，不内置任何商业网盘私有协议。

## Decision

1. **Rust 侧剥离**：移除 `pan*.rs`、`csp/pan_*.rs`、`qu_pan_so*.rs`、`mi_pan_sou.rs` 及对应 FFI 命令与 `host.pan` 桥接；保留 Emby、WebDAV、AList、本地文件、TVBox 通用解析、更新代理及 GitHub 插件安装。
2. **Flutter 侧剥离**：移除设置页网盘账号中心、网盘链接识别弹窗、扫码/网页登录组件及 `sourin_api.dart` 中的 `pan_*` 调用，保留 Emby 与普通站点登录。
3. **测试同步**：移除纯网盘测试，更新混合测试并验证全仓 Flutter 分析与 Rust/Flutter 核心回归通过。

## Alternatives considered

- 仅隐藏 UI 保留 Rust 私有协议壳：二进制与源码仍包含商业网盘接口，无法达到零内置目标，已否决。

## Consequences

- 主仓源码与产物不再包含任何商业网盘私有协议与登录界面。
- 后续网盘能力完全由用户通过外部 JS 插件自行扩展。
