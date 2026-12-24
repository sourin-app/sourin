# Agent Note: 首页推荐每日轮换与手动刷新穿透缓存

Status: implemented

## Problem

Independent: 豆瓣列表固定拉第 1 页且 30 分钟内存缓存无法穿透，磁盘缓存不区分自然日，Hero 队列同源刷新也不重洗，导致首页多日静止。

## Decision

Rust 侧开放 `douban::clear_cache()`（仅清列表缓存保留剧照）并经 FFI 暴露 `clear_douban_cache`；首页快照记录自然日 `cacheDate`，跨日冷启动先秒开旧缓存再跳过冷却后台刷新；新增按日与刷新轮次确定性轮换及近期已看降权逻辑，支持分页空结果平滑回退第 1 页；`HomeCinemaView` 在 `refreshEpoch` 变化时重建并洗牌 Hero 队列。

## Alternatives considered

直接禁用内存与磁盘缓存会增加冷启动白屏与上游限流风险。

## Consequences

Rust `douban` 单线程回归 28/28 通过，Flutter 首页与影院回归 51/51 通过。
