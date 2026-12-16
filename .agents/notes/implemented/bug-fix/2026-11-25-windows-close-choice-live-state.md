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

v31 实际后继通过：源码 e031326 的新 AOT 包在独立 Windows 核对全部 67 个成员。PID4876 的外观页读回托盘设置，改为询问后从原关闭弹窗选托盘，任务栏隐藏；托盘单击恢复时无残留弹窗，原设置页立即正确高亮托盘。再从原设置选择彻底退出、点击 X，自然 exit 0；只读 SQLite 完整性和全部业务行摘要与 v30 退出前相同。截图 201–209、命令31/33/34及 `windows-guest-close-sync-v31.json` 保留。首页缓存、健康记录和关闭偏好文件有变化，没有声称这些文件不变；首个汇总脚本误把首页缓存列为固定文件的断言失败保留，后继只对七个稳定配置文件核对。普通启动默认焦点及完整18仍待验。

v31 首次部署被 guest 的 wlms 到期关机打断，原命令30没有完成回执，原半写目录原样保留。后继命令31在独立恢复目录完整解包并校验；没有改系统时间、授权或安全设置，也没有将原中断改记为成功。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
