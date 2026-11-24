# Agent Note: Windows WebDAV 在途离页实际验收

Status: implemented

## Problem

[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 06 已有四种结果的深色 Toast 验收，但原路由开始测试后立即返回、迟到成功和超时结果是否污染设置页，尚未实际闭环。[路由归属修复](../bug-fix/2026-11-24-webdav-route-exit-result.md) 的组件结果不能代替 Windows 页面。

## Decision

沿用已授权的隔离资料 `w24-webdav-exit-v11`、独立凭据命名空间和不激活的独立 Windows desktop。测试服务仅监听 loopback，使用此前隔离假凭据，自动同步与凭据同步关闭。使用原“测试连接”与原返回按钮，不移动宿主鼠标、不注入键盘、不切桌面、不操作锁屏或恢复窗口。

单次 helper 先确认唯一可见测试按钮并调用原动作，再读取新的树、确认准确忙碌提示和备份页直属返回按钮，随后执行返回。QPC 要求两个动作之间大于零且小于两秒；原进程身份、窗口范围、lease 与八秒 Job 零成员证明保持不变。14 项目标识别控制及 22 项原守卫控制通过，编译 `/W4 /WX` exit 0。

隔离桌面的实际截图确认按钮变灰和“正在测试连接…”，但 MSAA 仍返回原可用状态。新版识别实际忙碌分组，并限制返回按钮为原页直属按钮；不声称取得 MSAA 禁用标记，也不据此声称连续点击去重已通过。被动截图请求仅取得 UI 像素，在请求途中及结果可能到达时取图。

## Alternatives considered

- 每步退出后再操作会经历八秒 Job 证明，不能在八秒连接超时前返回。
- 只看动作后十余秒的最终图可能错过三秒 Toast，因此保留响应后及超时附近的被动图。
- 等待宿主解锁与用户休息期间自行完成验证的最新授权冲突，沿用已经验证的非输入桌面。

## Verification

当前源码对应 v11 包没有产品改动。完整运行 `w24-webdav-pair-v11-r4` 的 18 步均通过：

- 正常连接：原请求与返回间隔 222.03 ms；授权 `PROPFIND Depth:0` 在返回前到达服务，207 响应延迟四秒。响应后约 0.25、0.75、1.25 秒取得三张设置页图，逐字节相同，没有“连接正常” Toast；第一张实际查看。
- 超时：原请求与返回间隔 167.71 ms；服务持有连接十二秒且没有响应。请求后约 7.5、8、8.5、9、9.5、10 秒的六张设置页图，与上述已查看的设置页图逐字节相同，没有迟到超时 Toast；八秒附近图另行查看。服务持有时长和图片时刻为实际记录，不宣称观测了 Dart 回调的精确结束时刻。
- 两次新鲜树均确认返回设置页。两个服务各只有一次 `Depth:0` 测试请求，没有 PUT/DELETE；请求数不代替连续点击去重验收。
- 原 Ask/Quit 正常退出，app 和 driver exit 0；Job 零成员、wrapper 完成，1489 次实际宿主锁定观察，forcedCleanup=false，lease 与清理错误为空。

汇总证据 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-webdav-route-exit-v11.json`，SHA256 `0A0E78AF4E3BE45433045AB67E51381D3EF0CDF2E606B99E5DFFEB3EF85486CC`。索引记录 v15 wrapper、v39 driver、v3 helper，活跃 GUI 已清空，两服务自然停止。

原失败完整保留：`w24-webdav-pair-v11` 因测试按钮越界，在首动作前拒绝；r2 首动作真实发出，但没有取得忙碌资格；r3 截图和新树确认忙碌文案，原 helper 错误要求 MSAA 禁用状态，未执行返回。三轮均保持 passed=false，经原退出流程结束，无强制清理。它们是验收工具失败，不追认为产品离页通过。

## Consequences

06 的正常与超时在途离页子项通过。完整连续点击去重、其他受影响 Toast 与剩余主题/长文案矩阵继续待验；05 系统文件选择的 Shell 资料隔离仍单独待处理。完整 18 项目标与最终真实数据普通窗口启动尚未完成。
