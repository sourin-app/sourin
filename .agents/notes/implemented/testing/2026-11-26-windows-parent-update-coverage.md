# Agent Note: Windows 聚合源更新覆盖验收

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第03项；承接[父订阅调度归属](../bug-fix/2026-11-11-tvbox-parent-clock-and-scheduler.md)、[子源说明](../bug-fix/2026-11-25-windows-managed-source-update-hint.md)、[失败结果](../bug-fix/2026-11-25-windows-subscription-update-failure-result.md)和[配置探测失败](2026-11-25-windows-parent-config-probe-failure.md)。

## Problem

此前03各路径分批修复、分批验收，旧记录中的“待验证”已经有后继结果，但尚未逐条汇总。需要区分原失败、已修复的后继，以及当前包实际仍未覆盖的部分，避免重复测试或只凭其中一次成功关闭整项。

## Decision

按当前支持的Windows更新路径验收：聚合订阅拥有原生子源配置，子源更新入口指向同一父订阅；独立JS保持独立。当前TVBox导入与更新不生成受管JS文件，不将未支持的外部脚本执行计为通过。

已有实际页面与磁盘结果复用；调度补用v42包内真实核心DLL，在新隔离资料和唯一凭据命名空间观察125秒，覆盖两个真实定时周期，不伪造时钟、不直接调用更新命令。

## Verification

外置根为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。`parent-item03-coverage-v43/result.json`逐项核对以下原字段与证据SHA，旧整体false原样保留。

| 验收要求 | 已核对证据 |
| --- | --- |
| 子源明确跟随、原按钮进入正确父订阅 | `windows-parent-hint-v38.json`实际页面 |
| 无变化、请求失败和恢复提示 | `parent-states-actual-v37/result.json`通过字段；缺说明由v38后继关闭 |
| 一次应用更新带动子源和分类变化 | `windows-parent-catalogue-red-v21.json`父更新通过字段；成功空缺陷由v22–v24后继关闭 |
| 更新持久、重开采用当前分类且不重下载父配置 | `windows-current-categories-v22.json`对应通过字段 |
| 成功空清旧内容、失败归因和原重试恢复 | `windows-typed-catalogue-v24.json`实际页面 |
| 同名同址父订阅互不串写、重开保持 | `parent-isolation-matrix-v38/`、`parent-isolation-reopen-v38/`原生核心 |
| 完整失败、部分新增与失败可区分 | `source-cards-parent-actual-v40/result.json`实际页面 |
| 配置已更新但探测失败，开关/顺序/历史/独立JS保持 | `parent-config-actual-v40/result.json`实际页面与新进程磁盘审计 |
| 只更新到期父订阅，不因子源旧时钟重复更新 | `parent-scheduler-observe-v43/result.json`真实Windows核心125秒 |

调度夹具先导入两个同名父订阅，再将主地址设为同一失败地址、备用地址分别指向各自配置。只有Alpha父时钟过期，两个子源时钟均为0；Beta子源禁用。新进程30秒时无请求，65秒时仅Alpha主地址503→自己的备用配置200与两次分类探测，共四个请求；95秒和125秒仍为四个。Alpha原地更新且成功时间推进，Beta父完整记录、子源完整旧元数据和禁用状态保持。最后关闭隔离自动更新，核心进程与夹具自然exit0。夹具keep-alive连接在客户端进程退出后出现两次WinError10054读取下一请求异常；已完成响应与请求计数不受影响，诊断保留，不称日志无错误。

当前源码与早前冻结记录核对：v20的首页/核心home，v40的TVBox/父目录/管理页/更新面板共六文件SHA一致；v42包67个成员及ZIP重新核对通过。未重跑JS全文、模式、保存/重开/取消或排序已通过用例。

## Alternatives considered

只看手动更新请求不能证明后台不会逐子源更新；本次补齐原生调度观察。全量重跑已通过页面不会增加该边界的证据，因此沿用与当前源码一致的原结果。

## Consequences

合并计划03在当前支持的Windows范围内通过。该结论不覆盖所有外部源格式、08真实上游完整分类验收或其他17个工作项；整体计划与最终真实资料普通启动继续。
