# Agent Note: Windows 系统动画后继中断与恢复

Status: implemented

## Problem

历史状态说明：v288 整轮失败保留；v289 恢复完整性检查通过，后继继续。

Relations: 接续[v107 独立桌面播放](2026-11-29-windows-v107-private-video-followup.md)及[隔离系统恢复](2026-11-29-windows-guest-recovery-v285.md)，对应[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)14、16、17、18。

通过测试 Windows 原设置入口将系统动画 On 改为 Off。命令174和176只读查询均确认关闭。命令175启动v107，原卡片实际续播318秒，暂停画面为370秒；真实Tab显示返回按钮焦点，后续弹幕齿轮浮层可见。本轮没有完成高级设置页签或键盘矩阵。动作016因像素变化被拒绝，没有输入，后继截图失败时QEMU已退出。

本轮原计划使用320×180、3fps小视频，但新增fixture没有收到请求。确认旧v271与新v288服务同时绑定55094端口，实际请求由旧服务接收，日志首帧仍960×540。小视频准备成功不能算实际播放证据。两服务均通过stop.request自然退出；v290后继服务改用SO_EXCLUSIVEADDRUSE并关闭地址复用，启动后只见一个监听进程。原v288错误记录保留。

v289恢复使用原系统磁盘、原测试账号及原SourinGuestResume。前三次登录观察因界面退回锁屏而未发送凭据；后继在短时观察中精确比较已人工查看的账号区域，再调用原登录守卫正常成功。没有改凭据、时钟、许可或安全设置。代理新回执确认无产品进程，命名空间正确，系统动画仍Off；后继[v290](2026-11-29-windows-motion-seek-v290.md)已通过原系统设置恢复On并只读确认。

系统Event1074、record1284明确wlms.exe因评估许可到期发起关机。旧应用175无正常退出码证明。命令177与173比较：SQLite integrity OK，七表计数一致，只有progress/history摘要变化；没有新增或缺失文件。数据库及播放/缓存元数据变化单列，不声称资料逐字节恢复。命令178读取旧日志仅作为保留诊断。

同一个v107 ZIP再次部署至guest别名v1072，命令179核对67文件通过，旧目录保留。这不是新产品构建。命令180重设非持久化1440×900，命令181启动后继；系统动画仍Off以继续验收，结束后恢复原值。

证据：外置windows-feedback-20261124-v1/windows-full-session-isolation-v1/guest-v1下interrupted-v288.json、recovery-audit-v289.json、post-restart-v289-app-175-tail.log、restage-v289.json、guest-v288/289截图与回执173–181。小视频和服务分别位于guest-light-media-v288及guest-player-fixture-v288/v290。当前记录不关闭完整工作项。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
