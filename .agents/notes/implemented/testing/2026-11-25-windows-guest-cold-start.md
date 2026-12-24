# Agent Note: 干净 Windows 系统中的旧包失败与新包启动

Status: implemented

Relations: 延伸[Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)05/18、[后台测试系统](2026-11-25-windows-background-guest-preparation.md)与[运行库打包](../bug-fix/2026-11-25-windows-compiler-runtime-packaging.md)。这是限定范围的实际验收，完整 18 项仍开放。

## Problem

宿主已安装编译器运行库，旧包在宿主能打开不能证明干净系统可用。用户休息期间要求自行推进锁屏验证；宿主输入、焦点、桌面、最小化窗口及个人资料仍不操作。

## Decision

沿用原后台 QEMU 系统，不重建安装；系统自行关机后正常重启同一个虚拟磁盘。安装曾出现的恢复错误原件保留；现在 Windows 10 19044 已实际进入专用 `SourinAcceptance` 桌面。原 FirstLogonCommands 未启动控制程序，Explorer 实际检查确认任务目录不存在。固定原生后台 bootstrap 校验机器名、账号、六份任务输入 SHA 和唯一 namespace 后，在 `C:/SourinAcceptance` 解包任务资料并启动固定 pythonw 控制程序。没有通过 Explorer 执行终端命令。

guest-ready 原回执实际确认 namespace `sourin-feedback17-smoke-w24-full-guest-v1`、隔离 APPDATA 和运行目录。重新接通 guest 的虚拟网卡后回执成功；宿主网络和安全设置未改。只读介质 v6 的新增 bootstrap 没有改变 v5 原输入字节。原控制程序准备失败和安装恢复截图保留。

## Verification

原 v27 实际普通启动 PID 972 依次显示缺少 `MSVCP140.dll`、`VCRUNTIME140.dll`、`VCRUNTIME140_1.dll`，然后另一次 MSVCP140 错误；每次只关闭已观察到的普通错误框。原进程自然结束为 `0xC0000135`，没有用强制终止或 WM_QUIT。这是原包真实失败，截图 `guest-v27-cold-071` 至 `074` 和状态回执均保留。

原进程结束后挂载 v29 只读介质，在 guest 再次核对 ZIP 与所有 67 成员 SHA，解到新的 runtime-v29，不覆盖 v27。当前任务介质是 v6，挂载脚本后继据此严格校验；保留硬编码 v5 的原脚本。Windows 分辨率临时设置为 1440×900，没有写入注册表。

v29 普通启动实际显示源影首页、任务栏项与托盘图标；随后原设置入口可操作，备份页未选择文件时正常显示本地统计和“云盘同步：未配置”，没有原 null 解析错误。原关闭按钮显示 Ask 弹窗，选择“彻底退出”后进程自然 exit 0、任务栏/托盘项消失。退出后的只读 SQLite 完整性为 ok，收藏/历史/进度/片头片尾等业务表均为零。该审计作为后续取消导入基线。

主回执 `windows-guest-cold-start-v29.json` 包含原截图、guest-ready、包落地、启动、退出和基线审计 SHA。外置证据根为 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。第一份记录工具按 Windows 默认 cp936 读取 relay UTF-8，标题断言拒绝，原工具和 false 回执保留；后继显式 UTF-8 读取已有原回执通过，没有重复产品启动。

## Consequences

后继 `windows-guest-cancel-shell-v29.json` 核对了 command 9/11/14–17 和 11 张原截图的 SHA。05 的原选择器取消、合法 ZIP 预览取消通过；取消后数据库、WAL、SHM、原插件、源配置、禁用列表和 UI 偏好等 11 个资料文件 SHA 不变，业务表全零且 integrity ok。网络健康和首页缓存因正常请求变化，不宣称全部资料逐字节不变。该 ZIP 的业务数据为空，不能代替非空合并。

18 的原最小化按钮、任务栏恢复、重复启动和托盘单击恢复实际通过：主 PID 3340、HWND 131278 保持，重复进程 4464 自然 exit 0，原窗口恢复且只有一个主窗口。普通后台启动时 Explorer 曾保持前台，因此默认焦点仍未验收。

第一次自行关机通过 guest 只读 System 1074 事件确认是 `wlms.exe` 报授权期结束；没有改时间、授权或安全设置。第二次中断后，原 QEMU PID 51648 仍可打开进程句柄，但 `WaitForSingleObject=0`、退出码 1，证明已结束；不能把残留句柄当作运行中。原 v3 重启守卫拒绝保留，后继核对退出状态和 QMP 端口独占绑定后正常启动同一磁盘，PID 49580。第二次中断原因待读取 guest 日志，未归因于产品。

18 的干净系统运行库冷启动和初次正常退出通过，05 的未配置初始页与上述取消通过。非空合并、损坏包与 WebDAV 状态仍继续；18 的关闭到托盘、右键菜单及完整关闭记忆矩阵继续。没有把当前候选当作最终交付，完整 18 项和真实数据宿主普通启动尚未完成。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
