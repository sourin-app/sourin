# Agent Note: 搜索区分源声明不可用与请求失败

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)13；接续[搜索安全摘要](2026-11-26-windows-search-failure-summary.md)与[空搜索健康](2026-11-26-windows-empty-search-health.md)。

## Problem

HTTP 源的现有 manifest 契约支持 working=false 与 brokenReason。核心搜索遇到该标记会在请求前返回原因，源管理能显示声明原因，但搜索安全摘要把它变成普通请求失败，无法分清明确声明不可用和本次请求失败。

## Decision

搜索页在原列表读取时保存明确 working=false 的源身份。该源的搜索失败显示“源已声明不可用，可在设置中查看原因或更新配置”；其他失败沿用安全摘要。配置变更清空旧声明、按当前列表重建，仍受既有代次保护。没有按站名或错误文案推定退役，不改变用户启用开关，不将一般不可用宣称永久退役。

## Verification

- 明暗两个真实搜索页用例在原实现失败；修复后确认源名称、声明提示、正文不泄漏。同一源更新成 working=true 后，即使错误仍含“停止服务”，也只按本次请求失败显示。
- 首轮相关回归36过2失败：旧 search_all_test 仅匹配直接函数调用和单独 mounted 判断，现有函数引用与代次联合判断已不满足字符串写法。原失败保留。将这两项改为真实 SearchPage 经实际 SourinApi 流入口验证：流完成前首个结果可见；页面卸载后的事件返回 false、不写失败、释放票据。后继38项全部通过。
- 外置证据：search-unavailable-red-v58、search-unavailable-green-v58、search-unavailable-green-v58-r2。当前与 HEAD 临时副本均4条既有info，无新增诊断。
- v54实际两轮搜索验收通过：独立HTTP源manifest声明working=false，原搜索显示明确声明，服务端搜索请求为零；服务恢复声明后，同资料新进程原搜索收到503，再次200空结果正常恢复。20步、两次原Ask/Quit自然exit0及Job零成员核对，七业务表/三个JS/开关不变；842源码/67成员/ZIP逐SHA一致。
- 首轮工具在ready.json产生前读树，被就绪前置拒绝且没有发动作；原日志保留，后继待就绪后读取成功，不改守卫。
- 同时实际发现首页把已启用但声明不可用的源隐藏后，仍提示“在设置里启用或导入”。原启动截图及树保留，declared-source-actual-v59/result.json整体false，搜索通过与首页失败分别记录。首页文案修复继续，完整13与18保持开放。

## Alternatives considered

直接显示原始 reason 会重新暴露长响应正文；按错误里的“退役”文字推断状态会把单次失败提升成整源状态。采用现有结构化声明，并把详细原因留在源管理。

## Consequences

搜索可区分上游明确声明不可用与普通失败，恢复声明随配置更新生效。核心请求和源开关规则没有改变。
