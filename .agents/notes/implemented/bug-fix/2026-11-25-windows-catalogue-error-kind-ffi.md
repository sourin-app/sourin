# Agent Note: Windows 分类错误类型穿过核心接口

Status: implemented

日期：2026-11-25

## Problem

补充[首页空分类与解析失败状态](2026-11-25-windows-home-empty-provider-group.md)。v19实际页面成功空态与失败标题正确，切到首次503的新源没有残留旧源作品；重试显示新源作品，切回显示原源作品。13业务步、1029次锁定观察、6张实际截图、原Ask/Quit自然退出与Job排空有证据，但解析原因仍为通用提示，整体false保留在外置 `windows-empty-home-v23.json`。

真实Type1 Provider已产生 `ErrorKind::Parse`，首页和分类的 `HealthOutcome` 却用 `map_err(|e| e.message)`丢掉类型。接口只能从文字重新判断，未认出该消息。仅增加Dart解析说明不能接通这条真实路径。

## Decision

首页和分类的带健康信息入口保留结构化 `ProviderError` 到最终接口信封。异步序列化层同时接受结构化错误与既有String错误：前者直接输出原错误类型和原文，后者沿用既有分类器；成功返回仍沿用原类型序列化。已有返回String的内部入口保持原错误原文。无需更改C接口、Dart接口或引擎契约。

## Verification

外置证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `catalogue-ffi-red-v24` 真实本机HTTP → Type1 Provider → 原 `dispatch_inner` 的隔离子进程复现 `kind=other`，RED原件保留。
- `catalogue-ffi-green-v24` 同一回归通过：首页/分类各自检查原信封及健康信封，解析失败、HTTP503网络失败、成功空共12次真实 `ac=list` 请求。错误原文没有人为类型前缀，旧成功JSON逐字相同。父/子用例计为1个回归，不重复相加。
- `catalogue-ffi-adjacent-v24` 28项标准接口回归通过，含原String错误分类与正常返回；`catalogue-login-envelope-v24` 另4项登录盘种信封回归通过。

只测Windows，子进程继承独立资料与唯一命名空间，使用内存数据库、不bootstrap个人资料。构建/测试/GUI串行。已通过JS全文/重开/取消与排序未重测。

## Consequences

v20 新核心自然构建成功，836 个产品文件与 59 个包成员逐 SHA 核对，复用匹配 v19 AOT。`windows-typed-catalogue-v24.json` 实际后继通过：有旧目录时准确说明解析失败与旧缓存；原重试成功空清掉旧目录并显示说明；空目录后的解析失败准确说明且不声称显示缓存；再次原重试恢复当前分类和作品。9 个业务步骤、4 张已查看实际截图、原 Ask/Quit、app/driver exit 0 和 Job 零成员均通过，父配置请求 0 次。此前 v18/v19 整体 false 保留。

v20 ZIP SHA 为 `119303D8B321F9F736ADF1C64AA412E0A4F5C2F9EB1E71F048ABF2092568EAAD`，仍是候选。暂存工具误保留 v18 索引键导致的 KeyError 原件保留，正确 v20 索引已单独补齐；包与实际 manifest 始终为 v20。完整08/13与18项及真实数据普通启动仍开放，不push/发布、不派代理。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
