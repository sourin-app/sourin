# Agent Note: Windows 跟随系统读取手动代理

Status: implemented

## Problem

真实魔方 AppGet 首页能显示当前六分类和作品，但《由你主动吻我吧》《十六夜膳房》《青与碧》《神探默多克第二十季》封面仍失败。相同原始图片在隔离资料的直连转发中超出三秒头等待，独立直连也失败；用 Windows 已开启的手动代理则四图均 HTTP 200、完整解码，每图的核心转发与同地址请求哈希一致。

当前进程没有 ALL_PROXY、HTTPS_PROXY 或 HTTP_PROXY。原 `ProxyStore::system_proxy_hint` 只读取环境变量，选择“跟随系统”后返回空 hint，八次核心图片转发都立即 502；同一 Windows 代理下的四个对照图片请求全部成功。不能以加长图片超时替代这个已复现的代理读取缺口。

## Decision

`rust/sourin_core/src/proxy.rs` 保留既有环境变量优先顺序，Windows 在环境变量没有有效值时调用独立 `windows_system_proxy.rs`。用 WinHttpGetIEProxyConfigForCurrentUser 只读当前用户的手动代理，释放所有原生返回缓冲，不写注册表或系统设置。

支持单一端点和 Windows 协议列表；按 HTTPS、HTTP、SOCKS 顺序选择，SOCKS 默认使用远端 DNS。`https=` 表示目的协议，未显式带协议的服务器仍以 HTTP 代理连接。端点走既有 URL 校验，拒绝内嵌凭据、路径、查询、片段、无效或歧义的重复配置。不执行 PAC，不把自动发现当作已获得端点。

`lib/ui/widgets/proxy_panel.dart` 的空提示改为检查系统代理设置或环境变量。选择直连的配置仍按用户选择执行；ApiOnly 的媒体路由、请求体时限和封面诊断 schema 沿用原行为。

本决定落实 [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 01，并补充 [全局封面代理归属](2026-11-10-cover-global-proxy-routing.md)。原四图的其他首页交互与永久无效图仍单独验收。

## Alternatives considered

- 延长三秒响应头时限不能使缺失的系统代理端点出现；本轮十二次成功图片请求均在原时限内得到响应头。
- 自动把直连改成代理会改变用户已选择的路由；本修复只完善“跟随系统”的解析。
- 把当前图片域名或 IP 写入产品，会把此次网络样本变成长期固定规则。

## Consequences

Windows 手动代理无需另行导出环境变量。只有 PAC 或自动发现时仍返回未检测到端点，用户可选择已有自定义代理入口；没有加入 PAC 执行器。Windows 协议列表与既有全局 API 模型同样选一个端点，不新增按目标协议的第二套路由。

## Verification

外置根 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`：

- `real-appget-v9/result.json`：真实六分类，各分类列表请求成功、各 30 部作品、内容不同。`w24-real-appget-home-v9` 完整 Windows driver/wrapper 通过、正常退出 0，但仍实际查看到多张封面失败。
- `failed-cover-current-comparison-v9/result.json`：两次列表请求失败，零图片样本，保留为未取得对照。
- `failed-cover-detail-comparison-v9/result.json`：从已观察内容 ID 取详情，四张原图全部找到；核心直连失败，独立直连同样失败，没有将 exit 0 算图片通过。
- `failed-cover-windows-proxy-v9/result.json`：Windows 当前无凭据的本地手动代理，四图各三次请求均成功解码，逐图哈希一致。
- `system-baseline-covers-v9.log`：首次基线脚本参数生成错误，没有执行预期对照。修正后 `failed-cover-system-baseline-v9-r2/result.json` 取得原系统模式空 hint 与八次 502，四个同图代理请求成功，原失败记录保留。
- `poster-dns-comparison-v9/result.json`：系统地址与一次加密 DNS 返回不同，另外两服务失败；未取得可信地址真值，不据此把图片域名判定为永久失效或做 IP 固定。

`windows-system-proxy-parser-v1` 的两项 Windows 端点/协议回归通过；`windows-system-proxy-adjacent-v1` 的十七项原有全局代理、封面策略和 HLS 请求回归通过，均无 ignored。测试编译仍报告既有警告，不称为零警告。核心构建、后继包及实际卡片显示验证继续进行；这些网络对照本身不代表整个 01 已关闭。
