# Agent Note: Windows 苹果CMS 当前动态分类

Status: implemented

日期：2026-11-25

## Problem

补充[动态分类与线路接线](2026-11-24-dynamic-categories-and-line-switch-wiring.md)及[动态目录实际验收](../testing/2026-11-24-windows-dynamic-directory-runtime.md)。CSP 路径已有当前目录读取，但 Type1 苹果CMS 的 `home` 和 `categories` 直接使用导入保存的 `classes`。分类成功清空后仍显示旧标题，与动态要求冲突。

v17 包的 `w24-parent-v21-r1` 从原父订阅入口检测、应用新增1/变更1，源管理显示2源和父 clock，首页自动从3类变2类；503 后明确显示上次缓存和失败，原重试恢复通过。但200且 `class:[]` 后仍显示旧两个标题“暂无内容”。真实截图、响应与失败整体保留在外置 `windows-parent-catalogue-red-v21.json`，`successfulEmptyDirectoryAccepted=false`。29业务步、4516次锁定观察、原 Ask/Quit、app/driver exit0、Job排空及夹具自然结束通过，不能将生命周期成功当作业务全部通过。

## Decision

Type1 的首页和分类页统一从当前 `?ac=list` 请求读取，使用原代理、HTTP时限与JSON解析路径。显式空数组是成功空目录；缺少列表、无效条目与HTTP失败分别传播解析/网络错误，交给现有页面标注上次成功缓存。构造器仍接受保存的导入分类以兼容记录恢复，但不把它们保存成运行期分类事实。

## Verification

外置证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `current-categories-red-v22` 的3项在原生产 Provider 全部失败，分别返回导入旧分类、吞没格式错误和吞没HTTP失败。
- `current-categories-green-v22` 的3项通过：同一Provider两次响应改变ID/名称/顺序，随后空目录；缺少/空值/无ID/无名称；503传播。真实本机HTTP请求精确为 `ac=list`。
- `current-categories-adjacent-v22` 27项通过，包含上述3项，不重复相加。旧首页区块用例改为本机真实分类接口，确认区块数量上限仍生效，不再依赖公开虚构地址或导入旧目录。

本轮只执行 Windows 宿主测试，启动前设隔离资料与唯一凭据命名空间，构建/测试/GUI串行。已通过JS全文/重开/取消和排序未重测。

## Consequences

实际后继v18：新进程显示当前接口改名/ID/顺序，父更新持久结果未变且没有父配置下载；503旧缓存标注、原重试、成功空清掉旧目录、格式错误失败均有限通过。11业务步、933次锁定观察、自然退出/Job排空和6张实际截图保留在 `windows-current-categories-v22.json`。成功空页面缺说明及随后失败标题/解析原因问题仍标false，继续[首页空分类与解析失败状态](2026-11-25-windows-home-empty-provider-group.md)。没有把整个03/08或18项关闭。

需要新的 Windows 核心及其实际动态/空/失败后继。Dart、引擎和原生接口契约未变，可在逐源码核对后复用 v17 匹配 AOT，不把只构建DLL认作用户行为通过。父订阅重启持续、完整03/08与18项、真实数据普通启动仍开放。不 push/发布，不测试Android/TV，不派子代理。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
