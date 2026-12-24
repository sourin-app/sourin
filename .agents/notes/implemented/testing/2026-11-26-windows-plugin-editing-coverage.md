# Agent Note: Windows 插件独立字段覆盖验收

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)10；汇总[独立字段](../feature/2026-11-25-plugin-separate-fields.md)及其关联的全文与模式切换证据。

## Problem

第10项已经完成，外置状态仍同时保留早期“未完成”和后期“Completed”文字，容易造成重复验证和进度误报。

## Decision

按原始证据接受第10项，移出待完成列表。旧记录本身不改写；不重复用户明确要求保留的全文保存、重开、取消和排序验证。

## Verification

- v3原8580字节、5878个UTF-16单元的全文保存、新进程读回、取消不写和位置保持记录逐SHA核对。
- v33两个固定字段分别保存、选中模式生效、未选文本保留、两次新进程完整读回均通过。源码保存没有下载，链接保存仅一次请求，切回源码不再次下载。首轮隔离守卫失败的整体false保留，两次后继自然exit0与至少8秒Job零成员通过。
- 当前插件弹窗、设置编辑入口和五个相关核心文件与v33产品提交cc636d8一致。源管理页后来只改父更新说明与同行高度，API后来改动在其他模型；卡片实际结果沿用v40，不把它算作新一轮保存测试。
- 842个当前产品源文件与67个运行文件逐SHA匹配v49。审计无新增产品改动，不重复构建。

汇总为 D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/plugin-item10-coverage-v50/result.json，引用原windows-plugin-separate-fields-v33.json及js-full-value-product-v2证据。

## Alternatives considered

只改待办文字不足以核对事实，重复全部操作会违反用户要求。读取原证据、校验SHA与受影响源码范围后更新当前状态。

## Consequences

第10项接受，配置A→B→A及其他源类型仍归第12项。当前总计03、04、05、09、10、11六项已接受，其他Windows验收与真实资料普通启动继续。
