# Agent Note: Windows Toast 入口覆盖与缓存删除实测

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)06；沿用[播放页提示](2026-11-26-windows-player-toast-controls.md)与[WebDAV 明暗矩阵](2026-11-25-windows-webdav-light-toast-and-dedup.md)。

## Problem

旧调用点测试除真实片头片尾弹窗外主要扫描源码，不能证明所有入口均实际操作过。测速清空组件只有定义，没有生产调用点；把它列为待点击入口会重复验证不存在的页面。

## Decision

按入口和证据类型记录覆盖，保留旧失败；继续补可到达的 Windows 原控件。缓存删除仅使用本轮新建目录和两个样本文件，隔离资料临时指定该下载目录，退出后恢复全部偏好与七张数据表。

## Verification

| 入口 | 已确认的证据 | 边界 |
| --- | --- | --- |
| WebDAV 测试连接 | 深浅色207/401/404/超时、长文案、连续点击去重、超时原按钮重试、在途离页不串提示 | 沿用v9/v11/v36原实际记录，不重复 |
| 播放页收藏 | v50实际收藏/取消提示、自动消失、底栏逐像素不变 | 不代表其他调用点均已点击 |
| 片头片尾保存失败 | v149真实SQLite锁复现内部诊断；v84/v153中文Toast与行内原因、草稿保持、原确认重试和60秒暂停保持通过 | 原v149业务false保留；见[本地保存占用提示](../bug-fix/2026-11-28-windows-database-busy-toast.md) |
| 已缓存删除 | v146原更多→删除整部→取消、重开确认→删除；原Toast可见并自动消失 | 仅本轮专用样本，不操作个人下载 |
| 测速清空 | `PluginSpeedTestClearButton`全lib仅定义，无生产调用点 | 源码接线检查，不列作实际入口通过 |
| 投屏地址限制 | v148原本地视频→更多→原CastButton，提示可见/消失，底栏与暂停保持 | 只验Windows客户端拒绝本地地址，不涉及电视设备播放 |
| 自动更新启动反馈 | v178/v180两项实际false保留；修复后32项组件场景通过，v89/v182浅色校验失败及v183深色打开失败提示可见/到期，底栏像素不变 | [启动更新反馈](../bug-fix/2026-11-28-windows-update-failure-feedback.md)覆盖两条生产启动入口；未泛化为关于页全部操作 |
| 关于页更新 | v91/v201深色旧检查结果不串到代理页、当前失败短提示及原按钮重试；v202浅色已校验下载离页不启动安装，原重试后Windows拒绝打开提示可见/到期 | [关于页结果归属](../bug-fix/2026-11-28-windows-about-update-route.md)；31/23步自然退出、资料恢复；不运行真实安装器 |
| 播放页详情区收藏/追更 | v92/v205–v208实际数据库忙、中文提示/到期、回滚、原按钮重试、快速返回后旧失败不串首页通过 | [操作反馈后继](../bug-fix/2026-11-28-windows-detail-action-feedback.md)；v205追更采样容量false保留，由v206补齐；窄退出动画窗口另有真实Navigator业务RED/green |

v146使用匹配当前产品源码的v83包，1200×900浅色窗口。取消后两个文件名称、字节数和SHA不变；确认弹窗明确显示1集/4.1 KiB，确认后样本目录消失，页面显示“还没有下载过东西”。实际截图显示“已删除 Toast sample v146：2 个文件 / 4.1 KiB”，之后提示消失。样本为一个4096字节的未完成视频文件与元数据文件，未启动播放。

底部导航区域(310,815)-(890,900)在取消后、提示显示中与提示消失后逐像素一致。15个业务步骤通过，原Ask/Quit自然exit0，Job零成员持续8.021秒；七表未变化并恢复，偏好与disabled-providers恢复，JS字节不变。845产品输入、67包成员和ZIP逐SHA核对通过。没有宿主输入、桌面切换或个人资料修改。

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

- 新汇总：`cache-toast-actual-v146/result.json`；取消核对：`cancel-verification.json`。
- 原窗口：相邻`smoke-runs/w24-cache-toast-v146`；已查看`flutter-ui-capture/toast-cache-delete-05.png`与`cache-after-delete.png`。
- 沿用：`webdav-dark-four-cases-v9.json`、`windows-webdav-route-exit-v11.json`、`webdav-toast-guest-accepted-v36.json`、`toast-player-actual-v50/result.json`、`toast-callsite-real-v50-r2/result.json`。

v148在1200×900深色窗口，从原已缓存卡片打开十分钟合成视频，原画面点击暂停于22秒；更多菜单的原“投屏到电视”按钮显示“这个地址不能投屏（只支持 http/https）”，原日志与截图均确认。提示前与消失后整张菜单画面逐像素一致，底栏(0,805)-(840,900)在提示前中后不变。关闭菜单后原按钮可达，历史/进度仍22秒。13步自然exit0、Job零8.034秒、七表/偏好恢复、样本和JS哈希不变、845源码/67成员/ZIP核对通过。

该后继汇总为`cache-toast-actual-v148/result.json`，实际图位于相邻`smoke-runs/w24-local-toast-v148/flutter-ui-capture/toast-local-cast-04.png`。v147误多切换一次播放，使控件自动收起，第10步没有找到更多；原false保存在`cache-toast-actual-v147/result.json`，正常退出、Job排空和资料恢复通过，没有把工具操作顺序错误归为产品缺陷。合成视频无音轨，不作为声音或性能验收。

## Alternatives considered

不为没有生产入口的组件伪造操作，不把源码扫描当原生验收。短提示使用原时长和十帧被动采样，未延长产品Toast时长。

## Consequences

合并06按本表受影响入口完成验收：WebDAV错误账号、目录、超时与正常连接，明暗/窄窗长文案、忙碌/连续点击去重、原重试及迟到结果归属已有实际记录；其他受影响Toast入口的提示显示/到期、布局/关键控件避让及错误重试分别由表内后继补齐。

`toast-coverage-audit-v208.json`逐字段核对14份成功汇总，以及v205中明确取得的深色收藏提示子场景；v205整份false不改写，缺失的浅色追更画面由v206补齐。另核对9项源码SHA：当前WebDAV面板、统一Toast、片头片尾弹窗、缓存页、投屏按钮、启动更新入口/控制器与关于页仍等于各自已验版本，沿用证据不重跑。

06在本计划范围内关闭；不是全仓每个提示、每条源请求或完整18项都已验收。详情区退出动画内成功/失败由真实Navigator组件RED/green覆盖，原生包验证当前失败和返回后的迟到失败。12的配置/解析请求矩阵、15/18的键盘与系统窗口、16的系统减少动画、07性能及真实资料普通启动仍按原计划继续。
