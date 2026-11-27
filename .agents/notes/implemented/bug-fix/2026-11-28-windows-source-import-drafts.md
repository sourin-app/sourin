# Agent Note: Windows 源配置草稿与保存边界

Status: implemented

Relations: [Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；扩展[源卡片与独立草稿](../feature/2026-11-21-source-cards-modal-drafts.md)和[地址提交语义](2026-11-16-source-address-submission-semantics.md)，沿用统一确认与弹窗。

## Problem

v84/v154实际HTTP源卡片被标为“内置源”，原编辑页的地址、请求头两个输入框名称均为空且处于同一语义父节点，不能通过名称独立操作。源码与组件回归同时确认HTTP/TVBox导入弹窗漏了草稿放弃确认；保存期间返回可以提前结束页面，同一帧重复触发原保存回调会发出两次写入请求。

## Decision

HTTP卡片明确显示“HTTP 源”，两个原输入框分别暴露“HTTP 服务地址”“自定义请求头”，不另加语义包装层。HTTP编辑与尚未完成的TVBox导入复用既有放弃确认；取消、关闭、Esc和返回都经过同一草稿判断，继续编辑保留同一份内容，明确放弃才退出。

保存期间保持弹窗结构与关闭控件，用禁用状态和返回守卫等待结果；提交函数自己拒绝重复进入。失败保留输入并恢复原保存按钮。已实际完成的TVBox导入直接返回已有结果，不能把“完成”变成误导的放弃确认。

## Verification

- v154原包实际11步读回旧地址与假请求头，截图与无障碍树确认类型标签和空名称问题；没有尝试修改。原Ask/Quit自然exit0、Job零8.025秒，七表不变、全部隔离配置文件恢复、JS不变，845产品输入/67包成员/ZIP核对通过。业务false保留。
- v155/v156原失败保留；首次关闭控件定位和语义句柄收尾问题分别属于测试夹具，不作为产品反证。干净的前提交worktree在v158确认10个业务RED，并复现原窄屏JS测试仍期待旧SourceAddressDialog的既有失败，该旧断言未改。
- v160新12项全部通过，覆盖输入名称、四条关闭路径、只改请求头、无改动直接取消、重复提交、在途返回、失败后同参数重试与已完成结果。v160明暗HTTP/TVBox加载状态6项通过。v157其余地址和来源关系等相邻通过保留，不重复JS全文/排序实际验收。
- 已完成导入的测试最初漏了输入后的绘制帧，未触发导入；v158/v159原件保留。补足实际按钮启用帧后，当前及干净基线的同一完成结果正对照通过。
- 新包实际后继尚待完成，不能将组件通过计为完整12或18项通过。
- 受影响文件静态分析无error/warning；与干净基线相比没有新增产品诊断，新增测试的单行大括号提示也已补齐。

证据在外置工作记录的`source-config-actual-v154`、`source-config-red-v155`、`source-config-red-v156`、`source-config-green-v157`、`source-config-baseline-v158`、`source-config-green-v159`、`source-config-green-v160`、`source-config-busy-green-v160`和`source-config-completed-baseline-v160`。

## Alternatives considered

给两个匿名输入框按坐标或顺序硬选只绕过工具限制，不能改善真实辅助操作。仅禁用保存按钮不能挡住绘制前的第二次回调，也不能阻止返回。对所有有输入的导入结果都询问放弃，会把已经落盘的订阅错误描述为尚未保存。

## Consequences

用户关闭改过的HTTP或未提交订阅时会看到与JS编辑一致的确认。保存期间只能等待结果，失败后可以原按钮重试。本轮不改请求契约、源ID或落盘格式；源配置ABA、其他类型实际保存矩阵和普通启动交付继续。若导入结果增加部分可编辑步骤，应重新核对“已完成”和草稿之间的边界。
