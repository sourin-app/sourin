# Agent Note: 玩耦封面 HTML 实体还原

Status: implemented

## Problem

Windows 真实源检查随机选到《你好，爱美丽》和《梅格雷探案 第二季》。玩耦的 HTML 图片地址包含 `&amp;`，列表与详情解析却原样保留，导致上游图片请求返回 HTTP 400。

同一张《你好，爱美丽》封面保留原实体请求返回 400、65 字节 JSON；只还原 HTML 实体后返回 200、30165 字节 JPEG，图片已实际读回查看。

## Decision

Wogg 列表和详情的图片属性各调用已有 `tvbox::decode_entities` 一次，再交给原图片代理。保持双重转义只解一层，避免改变图片地址中的原始参数内容。

本决定落实 [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 01，补充 [相对封面与属性解码](2026-11-09-relative-catalog-covers.md)；其他来源及截图原失败图片仍逐张检查。

## Alternatives considered

- 对代理里的所有 URL 统一解实体会改变 JSON 源中的合法参数；修复放在已确认的 HTML 属性解析处。
- 只增加重试无法修正错误地址，会继续得到相同 HTTP 400。

## Consequences

玩耦列表与详情采用正确图片地址。本次没有将 HTTP 成功等同于 Windows 卡片显示通过，也没有宣称所有封面失败均已解决。

## Verification

新增回归在原解析上实际失败；修复后 Wogg 相邻回归 14 项通过。原有需显式启用的真实网络用例未运行，1 项 ignored 不计为通过。回归覆盖 `data-src`、`data-original`、具名与数字实体，以及双重转义只解一层。

公开页面与两次真实图片请求证据位于外置 `windows-feedback-20261124-v1/wogg-cover-entity-network-v1`。源码 RED/GREEN 位于 `wogg-cover-entity-red-v1` 和 `wogg-cover-entity-green-v1`。新核心入包及 Windows 卡片显示仍待验收。
