# Agent Note: Windows 动态分类刷新与重启验收

Status: implemented

## Problem

已有动态目录回归不能代替实际 Windows 首页显示。导入时保存的六分类可能掩盖当前接口的分类变化；[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 08 需要核对名称、ID、顺序、删增、刷新与重启。

## Decision

在新授权隔离资料中仅启用一个生产 `csp_Wogg` 源，用本机 HTML 服务提供合法导航和作品条目。核心、解析器、首页、刷新入口和 AOT 均为已经绑定的 v9 产品包，没有 mock 产品接口或加入测试分类代码。服务端先返回六类，导入保存六类；变成三类后，实际核心 get_categories 返回新的名称、ID 和顺序。首页实际显示三类，再将服务端变成两类，通过原刷新按钮更新，正常退出后换新进程重开同一资料。

本轮读取实际完整 MSAA 树，定位“刷新当前源” grouping 下唯一无名 role 43 按钮，再调用该按钮的默认动作。此前 WebDAV 返回操作误调用页面 grouping，说明动作 HRESULT 成功不能代替导航；不改产品按钮、不添加另一个控制通路。后续 Back 同样先观察当前树中的实际按钮。

## Alternatives considered

- 只核对导入结果或核心返回不能证明首页采用新目录。
- 只修改保存的分类 JSON 会绕过真实源获取路径。
- 把 Wogg 合成源的通过外推为魔方当前上游问题已经解决，超出证据范围。

## Consequences

- 接受 Windows 受控源的六类导入、三类当前目录、两类实际刷新和新进程重开，覆盖 ID、名称、顺序与删增。
- 真实 AppGet 本次六分类及各分类作品请求已成功；支持空分类源的成功空结果、错误恢复和父订阅更新联动仍待完成，完整 08 继续开放。
- 夹具作品故意没有图片或媒体，页面占位不能算封面失败，也不能算播放验收。

## Verification

外置证据根 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `dynamic-wogg-seed-v9/result.json`：导入确有六类；实际核心从六类切到 `30/新第三类、10/改名第一类、20/新第二类`。凭据命名空间在加载核心前设置，没有个人凭据或云写入。
- `dynamic-directory-windows-v9.json`：首页显示三类后，从真实刷新按钮变成 `20/再次改名、31/变更 ID 的分类`；新进程重开仍显示这两类。三张真实 Flutter PNG 已查看，实际 MSAA 名称与顺序精确核对。
- `w24-dynamic-three-v9` 与 `w24-dynamic-reopen-v9` 的完整 driver/wrapper 均通过，原 Ask/Quit 自然退出 0，Job 排空，无强制清理、无宿主输入、未切桌面。HTML 服务自然退出 0；客户端关闭 keepalive 后服务端读下一请求出现 ConnectionResetError，原工具输出保留，没有把该夹具退出称作零异常。
- 同期 `random-quark-decode-v9/result.json` 从两个真实源读取四部作品，两条明确夸克线路均在取流前返回未登录，无视频地址、无解码帧、播放不通过。四张真实封面 HTTP 取回并解码（JPEG/WebP），对应图像已查看；尚不接受原反馈全部卡片的滚动/重试/显示闭环。

补充[动态分类实现](../bug-fix/2026-11-24-dynamic-categories-and-line-switch-wiring.md)与[锁屏独立桌面](2026-11-24-non-input-windows-desktop-locked.md)；已通过 JS 主链和排序未重测。

11 月 25 日后继 `real-appget-v9/result.json` 实际返回全部、连续剧、电影、综艺、动漫、短剧六分类，各列表 30 作品且内容不同；`w24-real-appget-home-v9` 实际首页分类与作品显示、完整 driver/wrapper 和正常退出通过。本次没有再出现图 4 分类错误，不外推为全部源网络稳定。第二次指令发布前 issuer v9 的 live lease leaf resolve 比较失败，指令未发布；改成稳定 parent 加精确文件名的 issuer v10 后，第 2 读取与第 3 finish 正常通过，失败原件和边界检查均保留。封面仍失败，后续证据及实现见[Windows 系统代理读取](../bug-fix/2026-11-25-windows-system-proxy-fallback.md)。
