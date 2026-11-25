# Agent Note: Windows 浅色连接提示与连续点击验收

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第 06 项；[在途离页验收](2026-11-25-windows-webdav-inflight-route-exit.md)保留已完成的成功/超时离页证据；[备份列表失败状态](../bug-fix/2026-11-25-windows-webdav-backup-list-state.md)记录同一 v36 包的列表子项。

## Problem

深色四种连接结果和在途离页已实际验证，浅色长提示及原按钮连续点击是否只发一次请求仍缺少 Windows 证据。按钮回执成功不能代替提示可见，也不能以软件虚拟机的耗时判断进入播放页性能。

## Decision

沿用专用 Windows guest、v36 的 67 个运行文件、原隔离资料和唯一凭据 namespace。通过 Explorer 启动产品，实际进入设置和备份页。假 WebDAV 服务仅监听宿主 loopback；guest 通过既有映射访问，账号为已有隔离假账号，自动同步关闭。

先让测试响应延迟六秒，向原按钮发两次实际按下/松开并记录时间，再核对服务器请求。其余 207、401、404 和持有连接十二秒无响应分别从原按钮触发。使用只读取图序列捕捉短暂 Toast，未改产品提示时长或状态。

## Verification

- PID 4964 启动前核对 67 个文件。900×600 浅色窗口实际显示四种 Toast：连接正常；认证失败并说明应用密码；路径不存在并说明检查目标目录；请求超时并说明检查地址和网络。账号提示完整换成两行，未截掉原因和下一步。
- 两次按下间隔约 0.303 秒，服务器仅收到一次 `PROPFIND Depth:0`，六秒后返回 207。实际忙碌帧显示禁用按钮与“正在测试连接”。首轮短时截图没有捕捉成功提示，整份首轮观察仍为 false；后继只读取图序列取得成功 Toast，没有追改原结果。
- 401、404、超时各有独立真实请求。超时连接持有 12.001 秒且没有 HTTP 响应；超时提示后原按钮重新测试得到 207 和“连接正常”。软件虚拟机的显示时刻不算第 07 项的性能成绩。
- 原像素比较误把提示阴影包含在页面区域内，断言失败保留；差异实际只在提示附近的阴影范围。后继明确排除已观察的提示及阴影，在上部配置、凭据说明和下部自动备份区域逐像素核对，五种提示画面均与操作前完全一致。没有把整张画面称为不变。
- 16 个 guest 动作均核对原截图与点击区域，宿主输入始终为零；没有 PUT、DELETE 或个人资料修改。原 X 正常退出，启动器持有的原进程句柄得到 exit 0，窗口列表为空；随后停止假服务、确认取图线程全部结束，再暂停空闲 guest。
- 840 个产品源文件、67 个运行文件及 v36 ZIP 重新逐 SHA 核对通过。本轮未修改产品源码，无需重复构建相同 AOT。

汇总为外置 `resume-current/windows-feedback-20261124-v1/webdav-toast-guest-accepted-v36.json`。原首轮不足证据为 `webdav-toast-first-observation-v36.json`；像素失败为 `webdav-toast-pixel-differences-v36.json`；原日志回执为 `windows-full-session-isolation-v1/guest-v1/receipts/1795610514884590000-0051.json`。原截图、按钮事件、请求和五组被动取图全部保留并由汇总记录 SHA256。

笔记门禁前后均为 39 条既有格式问题，新增 0 条；`notes-gate-webdav-toast-v36-comparison.json` 保留对照，总门禁没有标为通过。

## Alternatives considered

只看禁用外观不能确认请求去重；只看操作八秒后的截图会错过提示。重复已通过的深色和离页测试没有新增覆盖，因此沿用既有证据。

## Consequences

06 的 WebDAV 明暗四种结果、长文案、连续点击去重、超时重试和已完成的在途离页子项有实际 Windows 证据。其他受影响 Toast 入口、播放页关键控件及完整 18 项仍未全部验收，真实资料普通启动也尚未交付。
