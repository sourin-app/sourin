# Agent Note: Windows 备份初始化与导入覆盖验收

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)05；汇总[本机初始化](../bug-fix/2026-11-26-windows-backup-initialization-state.md)、[云端列表](../bug-fix/2026-11-25-windows-webdav-backup-list-state.md)和[非空合并](2026-11-25-windows-backup-nonempty-merge.md)。

## Problem

第05项的实际证据分散在多个版本，本地导入通过不能替代初始化失败或WebDAV读取中过渡，需要逐项对应要求并保留原失败结论。

## Decision

第05项按具体范围接受。较早实测保留其原运行包版本，不声称在v49全部重跑。原false与部分通过独立记录，组件覆盖不冒充原生文件选择器实测。

## Verification

| 范围 | 已取得证据 |
| --- | --- |
| 未选文件、云盘未配置、系统选择器取消 | v29普通Windows与原选择器，业务表全零、稳定资料文件不变 |
| 合法ZIP预览取消、损坏包拒绝 | v29空包与v30非空包原入口；取消无写入，损坏包明确报错 |
| 确认合并与重开 | v30三类完整行、身份、时长、进度和时间戳一致，后继重开保持 |
| WebDAV已配置及初始化401失败 | v36实际失败提示、原按钮重试、207成功空态 |
| 真正读取中过渡 | v47原重试6秒延迟，响应前实际截图“正在读取云端备份…”，之后才显示0份 |
| 本机初始化真实失败及恢复 | v49原核心报错、中文归属、诊断日志、原按钮恢复统计；七表完整行不额外改变 |

当前81项Windows回归通过，包括核心null错误、合法可选字段、重试去重、离页及导入后刷新与迟到初始结果的竞争。该并发导入是原页面组件/控制器覆盖，不声称另做了原生文件并发操作。静态分析与基线相同两条既有提示，无新增。笔记树与相对链接通过；总格式门禁仍有既有39项，不称全部绿色。

842源码、67运行包成员和ZIP核对匹配356d189；v49实际进程自然exit0，149次Job零成员8.014秒。归档根为 D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1，完整六组覆盖清单位于 backup-item05-coverage-v49/result.json。

## Alternatives considered

只凭组件测试关闭会漏掉原生初始化失败位置和读取帧；重复全部已通过实际操作则增加无关验证。采用已有原始证据、受影响回归与新包失败恢复后继组合，并明确各自边界。

## Consequences

第05项在本轮反馈范围内接受。坏数字字段仅用于新隔离资料的受控故障，不推断用户数据库也有该问题。加密凭据导入等反馈外范围未新增验收声明，其他Windows工作项和最终真实资料普通启动继续。
