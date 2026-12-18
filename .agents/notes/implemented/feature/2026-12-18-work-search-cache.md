# Agent Note: 新增 30 分钟影片搜索缓存与实时校验并接入数据管理清理

Status: implemented

## Problem

Independent: 旧 `WorkSearchMemoryCache` 仅内存 3 分钟且无源集合指纹，且 FFI 层会吞掉 `SearchEventKind.done`，导致等待 `done` 置位的逻辑在生产中从未写入缓存；搜索页、选源弹窗与换源弹窗均未复用缓存。

## Decision

新增 `lib/core/work_search_cache.dart`（L1 内存 64 条 LRU + L2 磁盘 `search-cache-v1.json`，复用 `DiskCache` 原子写，TTL 30 分钟，上限 2 MB，300ms 写入防抖与惰性过期清理）。仅缓存第 1 页聚合结果，键包含规范化关键词与启用可搜源集合指纹；在 `SourinApi`、`SourceDiscovery` 与 `shell.dart` 源变更时立即失效。将写入完成判定改为流未取消且正常 `await` 返回，拒绝写入提前取消、0 命中或失败率 >= 80% 的结果。搜索页、聚合详情页、自动寻源及选源/换源弹窗统一接入缓存时间提示与手动刷新穿透；点开候选仍实时校验，失效时局部 `evictCandidate` 并切下一候选，全部失效自动穿透重搜一次。在 `data_manage_page.dart` 新增 `danmakuCache` 与 `searchCache` 可清理分类（同步清内存）并兼容 `sourin-backup-`/`dsh-backup-` 归类。

## Alternatives considered

更长 TTL 会放大热播剧更新延迟；直接跳过点开后的实时校验会导致用户点击已失效候选源时无法自动切换。

## Consequences

`work_search_cache_test.dart` 与关联回归（149/149）及 `zz_t65_data_manage_test.dart` 全部通过。
