# Agent Note: 首页刷新重新加载失败封面

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)01；接续原七张封面和本机源列表重试。

## Problem

v65实际Windows页面的失败图片在503后耗尽两次自动重试。测试服务恢复200后，原“刷新当前源”重新请求目录和列表，却没有重新请求图片，封面持续占位。另行探测同URL取得有效12344字节WEBP；此探测不算应用请求。失败卡片只在URL改变时重置，同URL刷新无法恢复。

## Decision

首页原手动刷新通过在途去重后，向当前源内容分区传递新的封面重试标记。只有失败卡片重置有限重试，并提升图片代次，拒收旧回调。成功图片保留同一Image对象与解码缓存。目录仍在等待时即可恢复图片，无需等待全部列表返回。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `cover-refresh-actual-red-v83/result.json`保留实际业务false、截图与请求日志。A→B→A、首尾卡片和长标题省略有限通过；两次滚动工具失败单独保留。三个后台窗口均自然exit0，七表逐行不变、插件不变且原偏好恢复。
- `home-cover-refresh-red-v84`为真实loopback图片与生产解码的组件RED；原刷新后无新图片请求。
- `home-cover-refresh-green-v84`业务断言通过、相邻25项通过，但测试HTTP空闲连接计时器未收尾，整体false保留。测试服务改为关闭连接，未改变产品网络行为。
- `home-cover-refresh-green-v84-r2`两个场景通过：恢复200时显示解码图片；持续503时刷新后仍仅再试两次。两场景均确认成功图片对象/请求数保持，重复点刷新不重复请求目录。
- `home-cover-refresh-analyze-v84.log`无error/warning，4条既有info，无新增诊断。
- v66新AOT构建成功；845产品源码、67运行成员及ZIP逐SHA匹配。ZIP为`Sourin-Windows-v66-candidate-20261126.zip`，49303322字节，SHA256 `3B22113DE52D42E70428E174F856FE91F5B2EB5DE25F01C13C4C770FBAAA90C3`。首轮准备器误保留旧工具文件名，被独占写保护拒绝，原失败保留；核对已冻结文件后续建完成。
- `cover-refresh-actual-green-v85/result.json`确认实际原刷新后503×3→200；成功四图每进程各只请求一次。v85七步与v86九步均通过，两窗口自然exit0，148/149次连续Job零成员；七表逐行、插件字节保持，原偏好已恢复。
- v86从首排滚到第9排，再三次向上滚回首排。实际首尾长标题省略正常、图片正确，返回首排截图与起始截图SHA完全一致。v85仅回到中段；后继补全返回，没有重复已通过的刷新操作。
- 工具`uia-scroll-v7`只增按唯一已观察祖先消歧同名文字/按钮；原角色、进程、窗口、桌面、焦点和输入守卫保持。旧实现资格RED186、新增8个资格场景及原六组守卫全部通过；实际按分区选择“查看全部”执行标准UIA滚动通过。
- 汇总首轮把`membersAfterDrainWait`快照对象误当列表，审计失败原件保留；后继逐条核对真实进程数量为零。最新五份runtime保留审计通过，v60/v61解压目录与保留ZIP完全一致且无进程占用后清理，所有ZIP及失败证据保留。
- 当前修复的实际刷新与滚动返回通过；完整01的覆盖汇总及18项总验收继续。

## Consequences

当前v66包含本修复，并已完成上述实际Windows页面验证。所有失败证据保留，不把本机重放图片称为新远程取图。完整计划及最终真实资料普通启动尚未完成。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
