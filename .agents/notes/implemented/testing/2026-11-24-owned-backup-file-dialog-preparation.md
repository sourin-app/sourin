# Agent Note: Windows 备份文件对话框验收准备

Status: implemented

## Problem

合并计划 05 的系统文件选择取消、ZIP 预览取消、确认合并与损坏包尚未实际完成。已有 Flutter 无障碍 helper 只处理主窗口，不能把它的成功当成系统文件对话框已经操作。当前宿主再次锁定，继续 GUI 不满足隔离验证条件。

## Decision

外置 `prepare_backup_import_samples_v1.py` 从已授权的 w24-backup-uia-v4 隔离资料复制到新 w24-backup-import-v8。凭据命名空间 sourin-feedback17-smoke-w24-backup-import-v8 在加载匹配核心前设置，自动同步关闭，凭据状态检查没有启用凭据同步。实际核心 backup_export 生成合法 ZIP，backup_inspect 与本机 preview 的计数相同，明确未包含登录凭据；另建损坏 ZIP。未调用 backup_import。

外置 owned_file_dialog_v2 原生 helper 只接受绑定 PID、进程创建时间、应用路径、带 noActivate 的 Flutter 主窗口及其唯一 owned #32770 对话框。读取 UIA 控件后，动作再次按精确名称、ControlType、AutomationId、可用状态及所有权定位；仅支持 Cancel、文件名 ValuePattern 与 Open。设置/打开路径只允许本轮两份已知 ZIP，不能指向个人文件。Shell 文件列表、导航树和面包屑内容不收集，不使用宿主输入、焦点或激活 API。

driver v26、issuer v18、wrapper v10 派生到新文件并固定 helper 哈希，沿用已完成停止联动的 lease v2。动作仍经过当前包、helper 与进程校验；一项失败之后只允许原 finish 清理。所有旧文件和失败保留，产品包未因外置工具准备而改变。

## Alternatives considered

- 用鼠标/键盘操作系统选择器不符合用户约束。
- 替换文件选择器为手填路径或直接调用导入，不能完成要求的实际 Windows 入口验收。

## Consequences

- 新工具为系统对话框的真实入口验收补齐通路，但正向 UIA 资格和实际动作仍待验证。
- 合法样本 3667 字节，不含凭据；文件准备与 inspect 不能代替 GUI 选择、取消和导入结果。
- 宿主锁定时只执行代码、编译及无 GUI 资格控制，不操作客户端窗口。

## Verification

`backup-import-fixtures-v1/result.json` 记录合法 ZIP 自检、匹配核心预览与 inspect 一致，backupImportCalled=false。原 native v1 因 ValuePattern::SetValue 需要 BSTR 编译失败，build.log 和对应输入保留；v2 正确分配/释放 BSTR，释放 COM 对象后退出，编译成功。

`owned-file-dialog-controls-v2/result.json` 五项通过：缺参数、缺身份、错误创建时间、错误进程路径及不可用 HWND 均在 UIA 操作前拒绝，actionQualified/actionInvoked 均为 false，没有 GUI。新 transport 的 Python 解析通过，记录为 `file-dialog-transport-v1.json`。这些都是前置检查；真实对话框、资料不写入/合并及窗口退出仍未验收通过。

外置根目录：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。补充[隔离桌面守卫](2026-11-24-private-desktop-stop-linkage.md)，对应[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 05。
