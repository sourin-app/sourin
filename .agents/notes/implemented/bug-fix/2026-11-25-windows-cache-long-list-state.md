# Agent Note: Windows 缓存长列表保留页面状态

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)11；[真实暂存中断](../testing/2026-11-25-windows-cache-actual-staging-interruption.md)。

## Problem

v31 在900×600隔离窗口显示23项缓存。第一次滚动后只到fifo-02至fifo-07，第二次UIA SetScrollPercent(100)虽返回成功，截图逐字节相同，无法到达“查看更多”和末项。原失败保持，不能把driver正常退出算作页面通过。

真实DataManagePage的Windows组件回归复现：缓存数据异步填入后，滚到列表后部会丢弃整个PlaybackDiskCacheSection，再创建时重复读取stats。大块内容瞬间缩小，滚动范围和位置因此变化；已展开数量也会重置。

## Decision

缓存区使用AutomaticKeepAliveClientMixin，在同一页面的惰性列表内保留已读快照和展开数量。显式刷新、配置及清理仍走原入口，离开页面后随页面销毁；不缓存到全局、不改磁盘内容或Windows引擎。

## Verification

Windows实际原件位于外置证据根的`windows-cache-longlist-failed-v31.json`及两个smoke-runs。两次窗口均经原Ask/Quit自然exit0、Job连续排空超过8秒，未强制清理。退出后966个媒体块和完整下载文件SHA不变，SQLite完整性ok、23个条目保持。

新增回归使用实际DataManagePage和23项受控统计，先按语义滚动范围跳转，再展开最后3项并到达末项。原实现`windows-cache-longlist-range-red-v3`在滚动后重复读取stats处失败；修复后该回归及相邻清理归属、明暗主题、取消、容量和重试共7项通过，证据`windows-cache-longlist-range-green-v4`。两份先前测试夹具失败保留：首份暴露重复读取，第二份语义句柄释放过晚；不能算产品通过。

v32后继重新生成应用AOT，838个源码文件、67个包成员和ZIP逐字节核对通过。原首次启动在加载模块枚举遇到`MODULE_PATH_NATIVE_ERROR:6`，该轮强制清理及false保留。相同守卫第二轮实际滚至页面底部，再向上看到fifo-21和“查看更多（剩余3项）”，没有重回开头；自然exit0及966块、完整下载文件不变通过。该按钮的Windows无障碍边界仍在窗口外，未绕过动作资格检查，完整展开和末项待独立guest后继；汇总`windows-cache-longlist-partial-v32.json`保持false。

独立Windows guest后继通过。专用启动器核对v32的67成员，复制原核心创建的23项、966块缓存至全新隔离资料和独立namespace；没有复制个人资料。实际设置→数据管理→首批20项末尾→点击“查看更多（剩余3项）”后，fifo-22、23、24出现；滚至下方其他数据区后返回，末尾3项仍展开。截图241、243–247保留。Alt+F4走产品记忆的彻底退出入口，原PID4172自然exit0、所属窗口消失；启动器持有原进程句柄，退出后逐SHA核对966块不变。完整日志由guest命令40取得，7256字节的命令39日志尚未完成退出哈希，不能当成终态；命令40含最终审计和exit0。

汇总`windows-cache-longlist-guest-v32.json`记录上述有限通过，原234操作因启动时目标像素变化而拒绝且未发送输入，原件保留。所有点击、滚动和Alt+F4仅由QMP进入隔离guest；无宿主输入、激活或桌面切换。Windows无障碍坐标偏差没有在本后继修复，普通guest实际点击通过也不代表该偏差通过。

## Alternatives considered

重复发送滚动指令不能解决页面状态被销毁；扩大窗口也不能证明正常尺寸下末项可达。因此在原惰性列表保留缓存区状态，不修改无障碍工具来伪造页面成功。

## Consequences

源码修复、7项Windows组件回归、匹配新源码的AOT/包和实际长列表展开/滚动保留通过。11的完整覆盖核对及18项整体保持开放；TCG时间不计入07性能，最终真实资料启动尚未交付。既有JS全文/取消不写/排序及缓存清理链未重复。
