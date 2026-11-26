# Agent Note: 首页刷新重新加载失败封面

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)01；接续原七张封面和本机源列表重试。

## Problem

v65实际Windows页面的失败图片在503后耗尽两次自动重试。测试服务恢复200后，原“刷新当前源”重新请求目录和列表，却没有重新请求图片，封面持续占位。另行探测同URL取得有效12344字节WEBP；此探测不算应用请求。失败卡片只在URL改变时重置，同URL刷新无法恢复。

## Decision

首页原手动刷新通过在途去重后，向当前源内容分区传递新的封面重试标记。只有失败卡片重置有限重试，并提升图片代次，拒收旧回调。成功图片保留同一Image对象与解码缓存。目录仍在等待时即可恢复图片，无需等待全部列表返回。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `cover-refresh-actual-red-v83/result.json`保留实际业务false、截图与请求日志。A→B→A、首尾卡片和长标题省略有限通过；两次滚动工具失败单独保留。三个后台窗口均自然exit0，七表逐行不变、插件不变且原偏好恢复。
- `home-cover-refresh-red-v84`为真实loopback图片与生产解码的组件RED；原刷新后无新图片请求。
- `home-cover-refresh-green-v84`业务断言通过、相邻25项通过，但测试HTTP空闲连接计时器未收尾，整体false保留。测试服务改为关闭连接，未改变产品网络行为。
- `home-cover-refresh-green-v84-r2`两个场景通过：恢复200时显示解码图片；持续503时刷新后仍仅再试两次。两场景均确认成功图片对象/请求数保持，重复点刷新不重复请求目录。
- `home-cover-refresh-analyze-v84.log`无error/warning，4条既有info，无新增诊断。
- v66实际新包后继待验；完整01与18保持开放。

## Consequences

原v65包已完成845产品源码与67运行成员/ZIP逐SHA核对，但早于封面修复。交付必须使用包含本修复的新AOT并补实际Windows页面验证。所有失败证据保留，不把本机重放图片称为新远程取图。
