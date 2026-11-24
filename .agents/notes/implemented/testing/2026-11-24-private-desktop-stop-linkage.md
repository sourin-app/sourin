# Agent Note: 隔离桌面守卫与验证进程停止联动

Status: implemented

## Problem

Windows v7 两轮 WebDAV 验证中，外层 wrapper 在 OpenInputDesktop 读取失败后退出，内部 driver 仍继续等待并执行后续指令。实际超时 Toast 已显示“请求超时：请检查地址和网络后重试”，但后续正常重试发生在 wrapper 停止以后，整轮不能通过。原 v6 超时失败、v7 部分图像及 wrapper 失败回执均保留。

## Decision

外置验收工具派生新版本，不改旧文件：`interactive_acceptance_parent_text_v24.py`、`run_private_desktop_v7.py`、`issue_parent_text_driver_command_v16.py`，共用 `private_desktop_lease_v1.py`。wrapper 在独立 desktop 中以 suspended 状态创建 driver，先发布绑定 run、nonce、双方 PID 与进程创建时间的状态，再启动 driver。每 250ms 更新宿主输入桌面及会话锁定观察，状态超过三秒未更新即拒绝使用。

driver 启动、窗口监视、动作启动、等待原生 helper、截图请求和正常退出检查均验证状态；issuer 写命令前也独立检查。同一进程一旦观察到停止、过期、错误身份或损坏状态，就保持停止，后来的有效状态不能继续该轮。wrapper 异常时发布 STOPPED 并等待 driver 完成已有 owned Job 清理，不再发送 GUI 动作。异常清理仍按失败记录；正常通过继续使用原 Ask/Quit。

宿主桌面锁定或读取失败时不启动新 GUI。新模块只读取桌面、会话和进程身份，不调用切换桌面、激活窗口、鼠标或键盘 API。外置工具变更不要求重建 v7 客户端，包与产品源码仍按已有完整绑定检查。

## Alternatives considered

- 仅禁止 issuer 发送新命令，无法停止已运行的 driver 或在途等待。
- 仅让 wrapper 捕获异常并退出，会重复本轮已观察到的子进程继续运行缺口。

## Consequences

- 桌面守卫中止以后，该轮不再作为完整产品通过证据。
- 超时断联最多三秒后被内部监视发现；新动作前总是再次校验。已经启动的 helper 按现有 owned Job 规则收口，不声称撤回已发生的动作。
- 工具通过与 Windows 产品验收分开记录。18 项产品计划继续执行。

## Verification

`windows-feedback-20261124-v1/desktop-lease-controls-v1/result.json` 记录 18 个工具控制通过：有效状态、错误 run/nonce/PID/创建时间、停止、结束、过期、未来时间、锁定、输入桌面变化和非法时钟；四个真实无 GUI 子进程验证过期、明确停止、损坏 JSON 及创建时间错误，均停止检查、拒绝状态恢复，并自然退出 0。新 Python 文件解析通过，没有启动 GUI 或注入宿主输入。

v7 视觉部分结果仍为 `webdav-timeout-visual-partial-v7.json` 的 `passed=false`，不能用本轮工具控制覆盖。当前宿主会话观察为 Default、WTS sessionFlags=0（已锁定），已按 computer-use guidance 请求用户解锁，解锁前继续独立准备工作。新 wrapper/driver 的完整 GUI 停止与正常退出联动尚待实际验证。

外置证据根目录：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。对应[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 05、06、18 等验收前置；已通过的 JS 全文保存、重开、取消不写和排序不重复。

用户解锁后，匹配源码的 v8 实际启动。wrapper 在原子更新状态文件时遇到 WinError 5；Python reader 的 Windows sharing 模式短暂阻止替换。内部 driver 检测到状态过期后停止，未执行后续 GUI 指令；owned app 清理完成，wrapper 确认 driver 已退出。该轮是强制清理、整轮失败，证据保存在 `desktop-stop-linkage-actual-partial-v8.json`，不能记成正常 Ask/Quit 通过。

后继派生 `private_desktop_lease_v2.py`、driver v25、issuer v17 和 wrapper v9，保留所有旧文件。原子替换对 PermissionError 只允许最多 250ms 的有限重试，长期拒绝仍失败并使状态过期。新增真实 Windows reader 持有文件时的替换控制，连同原停止与身份控制，共 19 项通过，记录在 `desktop-lease-controls-v2`。第二轮启动前会话再次锁定，wrapper 在 CreateDesktop/CreateProcess 之前停止，没有新客户端进程；用户已再次收到解锁请求。完整 GUI 联动、自然退出和 Toast 验收继续待完成。
