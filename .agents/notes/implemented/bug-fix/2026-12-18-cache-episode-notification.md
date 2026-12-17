# Agent Note: 缓存重开期间同步选集与取消状态

Status: implemented

covers: 274d630 824fdb5 50dd3c5 4c06cd3 c492ec7 52090f7 a6f9064 6e08115

## Problem

Independent: 缓存命中和目录刷新可先后到达。注册回调时没有记录已通知的集号，目录丢失该线路时空值被去重。

## Decision

注册时同步记录集号。首份目录按同线路唯一同集校验，失配时取消旧请求、清除当前选集，禁止跨线连播和错误写入。允许合法 HLS 码率标签，Android 等待视频输出就绪再恢复进度。测试默认使用独立临时目录。

## Alternatives considered

按下标选中其他线路可能串集。提前释放旧请求会启动过期缓存。

## Consequences

原生缓存重开 8 项及元数据 30 项通过，保留缓存重开耗时限制。
