# Agent Note: 源失效和等待期间保留换源与返回

Status: implemented

covers: b5fe34a a9b50ae c9dc9ff 0948e75 4b3cdf4

## Problem

Independent: 详情不可用时换源依赖的标题丢失，长时间等待还会遮挡返回操作。

## Decision

从实际入口传入标题，缺少标题时允许编辑后主动搜索。限定历史预取总时间，慢加载显示操作，错误返回优先恢复已确认的上次线路并保持偏好一致。

## Alternatives considered

用任意第一集启动会破坏同集续播。停留在无操作的加载页无法恢复。

## Consequences

换源和详情 98 项、入口和超时 10 项、布局与状态 35 项通过。
