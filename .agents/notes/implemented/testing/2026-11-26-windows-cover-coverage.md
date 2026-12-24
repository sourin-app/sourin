# Agent Note: Windows 封面覆盖验收

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)01；汇总[原七张卡片](2026-11-25-windows-original-seven-cover-cards.md)、[系统代理](../bug-fix/2026-11-25-windows-system-proxy-fallback.md)、[失败封面刷新](../bug-fix/2026-11-26-windows-home-cover-refresh.md)。

## Problem

封面修复已有多个分散的实际证据，需要按原要求核对覆盖，并避免将上游不可用图片、组件交互和实际窗口结果混为一谈。

## Decision

复用原有效证据，只补失败刷新、滚动返回和本次PosterCard改动的悬停/按下回归。汇总11份记录并保留全部失败，不重复原七张图片远程获取、JS保存或排序。

## Verification

外置汇总：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/cover-item01-coverage-v87/result.json`。

- 原七张有效图片已有实际Windows卡片显示；系统代理的四张图片已做原地址/转发字节对照、首页/分类滚动、刷新和新进程重开。
- 额外图片的HTML响应、502/无可用DNS地址分别保留失败证据，不声称永久失效，也不作为成功图片。
- v65原切源A→B→A和首尾长标题已通过，原刷新失败总false保留；v66后继确认503初次加两次重试、原刷新恢复200、正常封面不重复下载。
- v66实际第9排滚回首排，起始和返回截图SHA完全相同；正常退出与隔离资料审计、845源码及67包成员/ZIP核对通过。
- 交互回归首轮22通过2失败，后者为旧InkWell类型断言及构造签名排斥已加入的可选releaseStatus。修正为不可点击卡片有布局且按下不缩放、既有命名参数/默认值兼容；后继15项通过，结合此前9项悬停共24个场景通过。实际原控件点击与滚动有原生证据；悬停/按下动画为Windows生产组件回归，不宣称移动了宿主鼠标或做过原生悬停测量。

## Consequences

01按上述边界完成覆盖验收。完整18项及真实资料普通启动仍未完成。当前v66匹配产品源码；本轮后继只修改测试和记录，无需重建同一AOT。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
