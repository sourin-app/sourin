# Agent Note: 加载详情时预留底部安全区

Status: implemented

## Problem

Independent: 详情页加载阶段也需避开系统手势区。

## Decision

在首帧按可用高度核对加载指示器中心。

## Alternatives considered

仅检查详情完成态会遗漏等待阶段。

## Consequences

详情和失效源测试 5 项通过。
