# Agent Note: 区分系统凭据损坏、缺失和临时访问失败

Status: implemented

covers: 628277e ec76598 6e50550 421a066

## Problem

Independent: 移动端使用应用沙盒保存日志及 Android 系统凭据。读取失败被当作空记录会使临时错误持续生效。

## Decision

网盘凭据只在确认损坏时允许重新登录恢复，保留能解析的其他账号。代理认证只缓存成功和明确缺失。系统凭据删除仅接受成功或记录缺失。保留系统密钥与应用目录隔离，不自动初始化整库。

## Alternatives considered

清空共享密钥库会影响其他账号。临时失败写空值会阻止后续重试。

## Consequences

Rust 定向回归 114 项通过，6 项原有忽略，Android ARM64 release 检查通过。
