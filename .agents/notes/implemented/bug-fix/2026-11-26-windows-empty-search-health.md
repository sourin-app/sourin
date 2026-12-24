# Agent Note: Windows 正常空搜索恢复源健康

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)13；接续[搜索失败摘要](2026-11-26-windows-search-failure-summary.md)。

## Problem

v52 实际搜索先收到 HTTP503，随后 HTTP200 返回空 items。搜索页正确清掉失败清单并显示没有结果，但源卡片仍为红色搜索失败，磁盘也写入 succeeded=false。核心 registry 将正常空页转换为没有 reason 的 Miss 事件；Dart 原先把全部 Miss 当成请求失败。

## Decision

仅带非空原因的 Miss 记录请求失败。无原因 Miss 按成功记录，清除当前失败并更新成功时间。页面拒收的迟到或取消事件仍不更新健康；不改变核心事件格式及搜索页空结果规则。

## Verification

- v56 原实际业务失败保留：21步、HTTP503及HTTP200空请求、源卡片原图与磁盘记录相互一致。原 Ask/Quit 自然 exit0、150次 Job 零成员持续8.0457秒；七业务表、插件、开关及源码/包来源核对通过。
- 空字符串与 null 两项真实 API 回归在旧实现均失败；修复后与健康租约、失败显示、搜索能力状态共52项 Windows 回归通过。覆盖失败后空成功、拒收空响应不清失败、票据释放及磁盘重开成功。
- 当前与 HEAD 临时副本静态分析均为89条既有 warning、1条既有 info，诊断代码和文本计数相同，无新增；没有宣称零警告。
- 外置证据为 windows-feedback-20261124-v1/search-health-actual-v56/result.json、search-empty-health-red-v56、search-empty-health-green-v56 及 search-empty-checks-v56.json。
- v53 新 AOT 实际后继通过：同一隔离资料无重置，空成功→503失败→空成功，页面、卡片与磁盘一致；原卡片显示“最近请求已完成”。正常退出后新进程不重新搜索，原成功记录逐字段不变、卡片持续正常。两轮22步、原 Ask/Quit 自然 exit0、149/148次 Job 零成员持续8.030/8.015秒，七业务表、三个插件及源开关不变。
- 五张实际原图已查看，842产品源码、67运行文件和ZIP逐SHA一致。汇总为 search-empty-health-actual-v57/result.json；v55守卫失败与v56业务失败继续保留。完整13与18保持开放，不将隔离桌面启动当成最终真实资料普通启动。

## Alternatives considered

仅在页面隐藏红色提示会保留错误的磁盘状态。改变核心 wire 会扩大影响；按已有空 reason 约定修正健康记录即可。

## Consequences

没有搜到作品不会把一个正常响应的源标成失败。有原因的实际请求失败、历史诊断与配置代次保护保留。
