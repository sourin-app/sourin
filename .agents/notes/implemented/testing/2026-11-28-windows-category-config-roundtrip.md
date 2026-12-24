# Agent Note: Windows 首页分类请求跨配置更新的实际验收

Status: implemented

历史状态说明：implemented; packaged Windows home category success/failure roundtrips passed

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；接续[搜索配置往返](2026-11-28-windows-search-config-roundtrip.md)与[详情归属](../bug-fix/2026-11-28-windows-source-content-roundtrip.md)。

## Problem

源配置 A→B→A 的列表健康、搜索和详情已有实际记录，首页动态目录尚需确认迟到成功或错误不会重新覆盖当前分类。

## Decision

使用匹配当前源码的v90及既有隔离资料和唯一凭据命名空间。原“刷新当前源”发出目录请求后，从原设置和父更新入口连续应用B、A；服务端观察到最后一次A首页读取后，才放回旧目录200或503。成功样本带独立过期分类ID，便于同时检查页面和实际列表请求。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

| 记录 | 旧目录响应 | 两次更新完成 | 旧响应返回 | 当前首页与原刷新 |
| --- | --- | --- | --- | --- |
| `category-cycle-actual-v194/result.json` | 200 | 3.395秒 | 3.914秒 | 当前动态目录保持，再次刷新成功 |
| `category-cycle-actual-v195/result.json` | 503 | 3.982秒 | 4.512秒 | 无迟到错误，当前目录保持，再次刷新成功 |

- 父配置阶段严格为a/b/b/b/a/a/a；旧目录晚于最终A读取，且晚于原更新动作完成。未发出过期分类ID的列表请求。
- 旧响应后home健康记录的时间位于当前A目录完成之后、旧响应返回之前，成功状态不变；明确原刷新后才产生新时间记录。
- 两轮当前首页及刷新后截图已查看，分类和作品均来自当前配置，没有过期分类或错误提示。
- 每轮9步，原Ask/Quit自然exit0，Job零成员持续8.045/8.039秒；七表保持并恢复、20个配置/插件文件逐字恢复，845产品输入、67包成员和ZIP匹配。夹具自然退出，无宿主输入、焦点或桌面切换。
- 验收helper仅把已观察的原刷新控件作为组合操作起点；六组既有资格/身份/文本/记录/滚动控制全部通过。没有产品源码变更。

## Consequences

首页动态目录跨A→B→A的成功和失败边界补齐。浏览页独立请求、其他详情/剧集入口及解析仍按覆盖矩阵继续；本记录不关闭完整12或18项交付，不重复已完成的分类和筛选常规验收。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
