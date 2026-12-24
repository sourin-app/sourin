# Agent Note: Windows 云端备份列表失败状态

Status: implemented

## Problem

[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 05 要求 WebDAV 已配置后的初始化失败不能假装成功。v35 实际 Windows 使用唯一隔离账号配置成功后，列表 PROPFIND 返回 HTTP 401，页面却显示“云端备份（0 份）”和“云端还没有备份”。Rust 返回了错误，`SyncPanel._reloadBackups` 只记录日志，默认空数组被误当成成功结果。

## Decision

列表分别记录读取中、成功和失败状态。只有成功后才显示份数和空列表说明；失败时显示“云端备份加载失败”及重新加载按钮。401 和 403 给出账号或目录权限说明，其他失败给出测试连接和检查配置的建议，原始详情留在日志中。

重新加载在请求进行中去重，成功后清除失败提示；离页后的完成不更新已销毁的页面。测试连接继续使用既有 Toast，列表错误显示在其所属列表内。

预设测试仍查找旧 Material TextField，修改前的源码也有相同五项失败。定位改为当前 `ui.TextField`，保留默认值、预设切换、手动修改、占位符阻断及提交的原断言。

## Alternatives considered

- 将请求失败显示为空列表能保持页面简单，但会把读取不到误说成没有备份；保留明确失败态。
- 只弹一次 Toast 能立即告知，但用户向下滚到列表时提示可能已消失；列表保留原因和重试入口。

## Verification

原 v35 隔离 Windows 运行 `w24-webdav-list-v35-r1` 实际截图确认错误空态，服务记录同一次列表返回 401。13 个原生动作与原 Ask/Quit 收尾通过，工具成功不改变产品 false。

针对性测试原代码有三项 RED；首轮后继的一项等待不足及五项旧输入框定位失败完整保留。修改前预设基线同样五项失败。修正异步测试等待和当前控件定位后，`webdav-list-green-v36-r2` 在 Windows 的四项列表测试及相邻备份、预设、面板和 Toast 共 72 项通过。

证据根目录：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`，包含 `webdav-list-actual-red-v35/result.json`、`webdav-list-red-v36`、`webdav-list-green-v36`、`webdav-presets-baseline-v36` 和 `webdav-list-green-v36-r2`。

v36 新应用 AOT 对应源码提交 `7a6a7f6`，840 个源码输入、67 个运行文件和 ZIP 成员均逐 SHA 核对通过。ZIP `D:/WishProject/daidai_scripts/sourin-w24-build-v1/Sourin-Windows-v36-candidate-20261125.zip` 为 49234837 字节，SHA256 `13B85DDF49EEF071537F4618FC9176A0F42DFAEEA99A004A3798D448EBBBBEDD`。核心未改，沿用已核对的 v33 核心。

非输入桌面 `w24-webdav-list-v36-r1` 实际显示了正确账号错误和原地重试按钮。但 Windows 无障碍仍返回滚动前的按钮边界，步骤14被守卫拒绝且没有调用动作，整体 false 保留在 `webdav-list-partial-v36.json`。原 Ask/Quit 自然退出0，149次连续 Job 零成员、8.0459秒，无强制清理。启动前过早导航和新树缺少旧锚点的两次工具失败也保留；没有放宽守卫。

独立 Windows 10 后继通过：仅使用新隔离资料、假 DAV 凭据及 `sourin-feedback17-smoke-w24-webdav-guest-v36` namespace，启动器核对67个包文件。实际鼠标沿设置→备份页→列表看到账号失败；恢复服务后原“重新加载备份”发出第二次列表请求，6.0008秒后207响应，页面清除错误并显示真实0份空态。首次401与后继207均有请求日志，未发生PUT/DELETE。截图261、263实际查看，12个guest动作通过；原X正常退出PID5040、exit0、窗口消失。原进程句柄日志由guest命令44取得。

汇总 `webdav-list-guest-accepted-v36.json` 仅确认失败提示、原按钮重试及成功空态。被动截图262在请求后约0.35秒仍是旧错误画面，不算读取中显示通过；不修改该原图或追认成功。guest正常产品退出后暂停，fixture正常停止，没有宿主输入、焦点或个人资料修改。该虚拟机耗时不作为07性能证据。

笔记关系及提交覆盖检查通过；总格式门禁仍为既有39条错误，相对先前基线没有新增，不能称总门禁绿色。

## Consequences

云端读取失败不再报告备份数为零，用户可以原地重试。列表状态实现、回归、匹配源码包及实际401恢复链通过；Windows无障碍滚动边界偏差未解决，读取中过渡帧、其他初始化失败、完整05/06、18项总验收及真实资料普通启动仍保持开放。
