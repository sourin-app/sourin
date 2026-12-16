# Agent Note: Windows 聚合订阅配置实际验收

Status: implemented

历史状态说明：implemented; subscription form acceptance passed, item 12 remains open

Date: 2026-11-28

Relations: [Windows 18 项计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；接续[配置表单反馈](../bug-fix/2026-11-28-windows-source-form-feedback.md)。

## Problem

本篇历史笔记的背景与问题见下文各节。

## Scope

使用匹配当前产品源码的 v87 Windows 包、原隔离资料 w24-toast-player-v50 及原凭据命名空间。所有配置通过客户端原表单输入和保存，服务端只监听本机回环地址。只验聚合订阅配置，不将测试条目导入视为媒体播放通过。

## Actual result

- v171 两次启动共 70 个操作/读取步骤通过。原订阅地址 403 时显示简短权限说明，不露内部异常或响应正文；失败不写配置。取消后继续编辑保留三个字段。
- 原“导入并探测”成功导入一个 CMS 子源，卡片显示随聚合源更新及一个备用地址。修改后放弃不写；保存后同进程、新进程都读回新的主地址和原备用地址。
- origin ID、provider ID、其他来源保持。服务端仅收到拒绝地址、原父订阅及两次 CMS 探测；保存地址和重启没有重复下载父订阅。
- 两进程经原 Ask/Quit 正常 exit 0，无强制清理；空 Job 连续观察分别为 8.035、8.007 秒。七张业务表不变，递归备份的 20 个配置/插件文件逐字节恢复，本轮新增文件单独归档后移除。
- 845 个产品输入、67 个运行成员及 ZIP 逐 SHA 核对通过。亲眼检查子源卡片、保存后编辑页和新进程读回截图。没有宿主输入或桌面切换。

## Retained failure

v170 的本机 CMS 夹具返回空列表，产品按既有探测规则跳过该站。脚本只看到“完成”按钮便尝试读取尚未生成的 provider 文件，导致 FileNotFoundError。原 31 步、空列表画面与服务端请求保留，整轮仍为 false；不计作产品缺陷。正常退出、Job 零 8.048 秒、资料恢复及包来源核对通过。v171 补有效条目，并同时断言“成功 1 个”与实际 provider 文件存在。

## Evidence and remaining work

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

结果：`subscription-actual-v170/result.json`、`fixture-failure.json`，以及 `subscription-actual-v171/result.json`、`verified-requests.json`、`edit-result.json`。审计脚本为 `audit_subscription_v170.py` 和 `audit_subscription_v171.py`；原树、截图与退出记录在相邻 smoke-runs 的三个对应目录中。

HTTP、直播和聚合订阅的本轮保存/取消/重开矩阵已分别实测。配置 A→B→A 与旧分类、搜索、详情、解析及健康结果归属仍需继续验证；完整第 12 项、18 项计划及真实资料普通启动不在此关闭。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
