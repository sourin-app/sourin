# Agent Note: 同名换源、签发更新与来源实例缓存隔离

Status: implemented

Related: [首次重签处理](2026-12-20-dedup-mobile-touch-gestures-and-reissue-episode-token.md), [候选身份](2026-12-20-strict-switch-title-match-and-github-raw-manifest.md)

## Problem

衍生作品能凭集数或画质进入候选。重载的同名来源还会等待旧详情，强制刷新结果也会被迟到请求覆盖。错集或提前写进度会丢失用户选择。

## Decision

普通搜索保留宽松召回，播放、目录和详情使用同名、季、版本、已知年份一致性过滤；同档综合实测画质、正片集数和相关性。注册实例与缓存代次一同捕获，只有当前请求可以写回及释放在途记录。签发拒绝仅尝试一次同来源同线路唯一同集的强制刷新，确认有可播放流后才采纳并同步侧栏。

## Alternatives considered

追加关键词黑名单无法覆盖新衍生标题；仅延长缓存时间会保留旧签发记录；按下标或相邻集替换会误播。

## Consequences

缺集、歧义、跨年和被新会话取代的结果不得迁移播放记录。空预览地址不创建原生播放器。回放覆盖迟到、取消、冷恢复、交互操作与同集续播。
