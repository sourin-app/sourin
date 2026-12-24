# Agent Note: 源配置表单名称与错误反馈

Status: implemented

历史状态说明：implemented; HTTP feedback and live configuration accepted on Windows

Date: 2026-11-28

Relations: [Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；接续[HTTP握手请求头](2026-11-28-windows-http-handshake-headers.md)实际发现，扩展[源配置草稿](2026-11-28-windows-source-import-drafts.md)。

## Problem

v86/v163原HTTP保存被401拒绝时，表单露出了SourinCoreException(network)、Network与整段远端JSON。原错误转换器只剥不带括号的类型前缀，与实际异常格式不符。“添加直播”的来源名称、主地址、备用地址三个输入框在真实无障碍树中名称全空，且处于同父节点；可见标签不能独立标识可编辑控件。

## Decision

共享地址表单直接使用既有TextField.semanticLabel，为来源名称、主地址或配置JSON、备用地址提供稳定名称，保持原输入值与编辑动作。HTTP和订阅错误复用SourceFailure的安全摘要，401/403分别引导检查自定义头或地址/权限。完整诊断留日志；本地JSON校验仍显示具体原因，不发送网络请求。

## Verification

- v163原截图、树、服务端请求和两份业务false保留，HTTP保存重试/新进程读回通过与这两处失败分开记录。两进程正常退出，隔离配置已恢复。
- 干净前提交的同一用例确认8项业务RED：四种地址表单空值/回填及普通/JSON模式、HTTP401/403/网络错误、订阅403。原JSON格式校验正对照保持。
- 当前新9项全部通过，地址提交与导入草稿相邻14项通过，共23个不同场景。修改区域静态分析0error/0warning，无新增诊断。
- v164漏测试模型import、v165语义句柄释放过晚、v167订阅按钮误名都是工具夹具失败，原件保留；均已修正并通过后继，不计为产品RED。基线v167四个名称断言仍失败，清理句柄后的修复版四项通过。
- v87/v169两个Windows进程102步通过：原HTTP401短提示可见且无内部异常/响应正文、失败不写、原保存重试和重开；直播原三个字段可独立编辑、继续编辑保留草稿、放弃不写、新建保存实际拉取播放列表、旧配置修改取消不写、保存后同进程及新进程准确读回，origin/provider身份、备用地址和其他来源保持。两次自然exit0、Job零各8.007秒、七表不变、全部隔离配置恢复、JS不变，845源码/67包成员/ZIP一致。原v163总体false保留。
- 已查看HTTP拒绝提示、直播卡片、修改后编辑页及新进程重开截图。聚合订阅实际矩阵与配置ABA仍待，完整12开放；本轮是配置验收，没有以播放列表导入代替真实直播播放。

## Consequences

辅助工具可以按三个明确名称独立编辑，用户看到的连接失败提示包含下一步检查方向。请求响应正文仍用于日志诊断，表单保持原草稿和重试按钮。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
