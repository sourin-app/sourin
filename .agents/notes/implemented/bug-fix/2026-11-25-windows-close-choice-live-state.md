# Agent Note: 关闭弹窗修改后外观页同步选中态

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)18；[关闭行为设置入口](2026-11-25-windows-close-behavior-settings.md)。

## Problem

v30 的独立 Windows 实际路径：外观页将 quit 改回 ask，原 X 弹窗取消仍保持 ask；再次 X 选择托盘后窗口隐藏，托盘单击恢复没有残留弹窗。下一次 X 正确直接隐藏，但外观页仍高亮 ask。设置只在自身点击时重建，未收到关闭弹窗写偏好的通知。原截图 `guest-v30-tray-restore-178.png` 和总 false `windows-guest-close-matrix-v30.json` 保留。

## Decision

AppTray 的既有记忆入口在值真正变化后发送通知；外观页只监听关闭选项区块。偏好仍由原 UiPrefs 保存，关闭、托盘恢复与退出机制不改。取消不触发更改，也不使整页高频重建。

## Verification

`windows-close-dialog-sync-red-v1` 在真实 Windows 组件中调用原 onWindowClose、点击原取消及托盘按钮，确认隐藏调用和偏好已改变后，选中态断言真实失败。修复后的 `windows-close-dialog-sync-green-v2` 共 7 项通过：上述原弹窗流程、设置三项与落盘重开、退出媒体回调生命周期、明暗窄宽外观及键盘操作。原 RED 不覆盖。新 AOT 和实际后继仍继续。

v30 实际托盘右键菜单退出 PID1524 自然 exit 0；退出后 SQLite 完整性、三条导入数据全部行摘要与此前完全一致。完整18仍开放，不能因功能退出成功忽略选中态失败。证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。
