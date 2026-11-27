# 源配置更新后拒收旧详情与播放地址

Status: implemented; regression passed, packaged successor acceptance pending

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；承接[健康归属](2026-11-28-windows-source-health-roundtrip.md)与[搜索配置往返](../testing/2026-11-28-windows-search-config-roundtrip.md)。

## Problem

健康记录拒绝旧配置响应，但业务值仍由 `track()` 返回。原作品入口等待详情时，用户在设置中连续更新 A→B→A；旧详情晚回仍会触发导航、显示旧标题并请求媒体。旧错误也会被当成本次错误，作品入口的普通错误回退还能自动打开播放页。

## Decision

详情、播放线路、剧集列表、播放地址四个 API 显式启用配置归属检查。复用请求持有的不可变配置快照及实际核心 lease；已确认过期的成功与失败统一返回简短的 `source_changed` 原因，并跳过健康写入。没有更换的配置继续返回；请求开始时元数据仍为 A、核心实际已使用 B 的合法响应保持。未管理源的已确认编辑同样阻止旧无标签内容。

作品入口另保留开始时的配置令牌，在默认路径、缓存续播和最终导航前核对整个操作，避免多个异步步骤拼接不同配置。过期异常停止该次入口，不自动回退打开播放器；原去重键在 finally 释放，用户再次点击仍可续播。旧入口已退到其他路由时不在那里补弹提示。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

- `content-config-red-v188`：四个真实 API × 旧成功/失败及实际路由别名，共9项业务失败；未改配置与真实 B lease 两个正对照通过。
- `detail-cycle-actual-v189/result.json`：未修复 v89 的原作品卡→设置→两次父更新，4.055秒完成 A→B→A，旧详情4.545秒后返回。实际页面出现“过期详情不应打开”，服务随后收到媒体请求，业务 false 和截图保留。3步操作、原 Ask/Quit 自然exit0、Job零8.055秒、七表及20文件恢复；845产品输入/67包成员/ZIP一致。
- `detail-cycle-actual-v188/result.json` 为工具失败：启动时历史详情预读先消费了延迟样本。后继改为页面就绪后才启用延迟，不改产品；旧日志及断连异常保留。原窗口正常退出0、Job零8.021秒且资料恢复。
- `content-config-regression-v190` 46项通过，含14个内容归属/重试/文案场景及32个相邻健康、lease和令牌场景。先前11项绿色检查不重复计数。
- `content-config-shell-v190` 10项通过：新增详情/剧集列表 × 旧成功/失败四项经真实 Shell 回调，旧请求不导航、不解析，明确重试恢复 B 第2集166秒；原六种历史入口保持。该检查使用 Windows 测试进程与既有原生库，跳过媒体 open，不称为实际视频验收。
- `content-config-analysis-v190-r2` 按诊断多重集与修改前冻结源码比较，前后均96条既有诊断，无新增；首轮发现一个测试重复导入，移除后复核，原记录保留。两组回归去重共56场景。

## Alternatives considered

只拒绝健康写入不足以阻止旧详情和媒体地址。把所有请求一律作废又会误拒核心确实已选择当前 B 的响应，因此保留实际 lease 与发起时快照的判据，并对完整入口增加配置检查。

## Consequences

不新增网络请求、轮询、磁盘格式或全局清理。当前正常播放无需因无关健康通知重启；此次检查作用于完成中的四种内容请求。新 AOT 和原 Windows 入口的修复后验收继续，完整12及18项交付保持开放。
