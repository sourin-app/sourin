# Agent Note: 统一第三方与源提供弹幕磁盘缓存及异常兜底

Status: implemented

## Problem

Independent: 第三方弹幕与插件弹幕缺少本地缓存，直连弹幕与站源原生弹幕仅内存短时缓存且空列表或接口失败会覆盖旧缓存或提前跳过聚合渲染，导致网络抖动时弹幕空白。

## Decision

新增纯 Dart `lib/core/danmaku_cache.dart`，按 `<dataDir>/danmaku-cache/<sha256>.json.gz` 落盘（GZip 紧凑元组、>= 64KB 走 Isolate 编解码、原子写与退避重试、坏文件自愈、L1 内存 16 条 + L2 磁盘 64 MB / 500 条 LRU，零配置）。按通道隔离键（`danapi:ep`/`danapi:auto`、`bili:cid`、`plugin`、`mopen`），仅缓存非空有效弹幕，空列表与异常不覆盖旧缓存；新鲜窗口内复用（直连 30 分钟，第三方与插件 6 小时），手动刷新穿透；异常或空结果静默回退磁盘缓存并照常经 `_aggregateDanmaku` 合并渲染，保留 `player_page.dart` 单行状态门禁。

## Alternatives considered

在 Rust 核心新增独立 SQLite 表会增加 FFI 契约与迁移面，纯 Dart 复用 `DiskCache.dataDir` 即可自动获得测试与开发目录隔离。

## Consequences

弹幕缓存与关联集成回归全部通过（新增 `test/danmaku_disk_cache_test.dart` 9/9 通过），数据管理页清理入口随搜索缓存批次一并接入。
