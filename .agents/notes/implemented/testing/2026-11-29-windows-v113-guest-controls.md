# Agent Note: v113 隔离 Windows 恢复与操作后继

Status: implemented

Relations: 补充[接续证据](2026-11-29-windows-resumed-evidence.md)、[普通资源矩阵](2026-11-29-windows-normal-entry-matrix.md)及[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)14、18。保留先前锁屏和中断记录，不替换其失败结论。

## Problem

v335停在测试账号锁屏，用户说明该环境由前会话创建，要求自行解决。v341仅记录当时的暂停状态，不能作为后继恢复或产品运行证据。

## Decision

v342沿用原生成的专用测试账号和原系统盘，在用户要求接手环境后正常登录。原账号、磁盘身份、截图时效和像素守卫继续生效，凭据没有进入日志或输出，没有改密码、账号、时间、许可或安全设置。只在原QMP guest输入，不接触宿主键鼠或个人资料。由Explorer原入口打开既有SourinGuestResume程序后，收到新的guest-resumed-v7回执。

命令243只读审计与上次241逐项相同：七表内容/完整性及全部审计文件保持。系统动画On。命令244把v113解到新运行目录，67成员与候选manifest逐SHA一致；命令245只改guest非持久分辨率1440×900。先前v339“未部署”仅适用于该时点。

`guest-controls-v343/result.json`保留整体false：命令246启动v113/PID6088，以已有320×180静音视频夹具进行后继。已经亲看并对应原回执的有限结果如下。

- 首页、任务栏项和原最小化按钮可用；命令247确认同PID窗口最小化，任务栏恢复回原页面。
- 原重复启动命令248启动PID4680；后继250确认它自然exit0，原PID6088保留单个可见主窗口。
- 首次重开命中旧历史a36，当前两集夹具不支持该剧集，原错误卡保留正确第36集身份且侧栏未误选。由原第2集按钮进入后，日志确认320×180首帧，画面推进并可暂停于80秒。该夹具范围差异不归为产品解析缺陷。
- “更多”悬停最终展开，指针进入菜单后保持，移出后关闭；最终截图均保持80秒暂停。显示有明显延迟，18秒后的第一次截图也可能仍是旧画面，不能把最终出现当成响应速度通过。
- Tab依次显示返回、快捷键和详情区焦点；第二步曾因观察超过30秒被守卫拒绝，未发送输入，重新观察后才继续。没有完成底栏菜单内键盘矩阵。

随后guest自行显示Shutting down，再显示Getting Windows ready。未操作原退出入口，因此没有应用正常exit0证明；本次关机原因和退出后资料需由恢复后审计确认。最新logs回执的当前进程文本已截断，只引用保留片段中明确出现的首帧等字段，不当作完整日志。夹具经stop.request自然退出0；原截图、动作回执及中断false全部保存。

## Alternatives considered

不重建账号或测试系统，不改系统许可或时间，不以组件结果替代实际输入。此前未执行的private desktop键盘helper继续不执行；本轮仅复用已有guest动作工具。关机期间不强制终止或重启正在准备的Windows。

## Consequences

测试账号登录问题已解决，v113已部署并取得上述有限操作证据。显示延迟、菜单键盘、正常退出及完整14/18仍未闭环；02真实夸克和07精确性能也保持开放。外置证据根为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`，恢复审计为`guest-v1/recovery-audit-v342.json`，本轮汇总为`guest-controls-v343/result.json`。
