# Agent Note: 锁屏期间独立 Windows 测试桌面

Status: implemented

## Problem

用户要求休息期间自行找到锁屏可测试办法，不再等待其解锁。原隔离桌面守卫把宿主锁屏视为停止条件，无法继续页面验收。该限制属于工具前置，不是 Windows 客户端缺陷。

## Decision

沿用已授权的非输入 Windows desktop，把运行目标绑定到新建 `SourinAcceptance_` 桌面。新的守卫允许宿主 active 会话在锁定与解锁之间正常变化，要求会话编号、锁定标志与布尔状态一致；锁定时只查 WTS，不打开宿主输入桌面，记录 `LOCKED_NOT_OPENED`；解锁时只读核对 Default。其他桌面、断开状态、过期 lease 和身份变化仍停止。每次 driver 检查同时验证自身线程确实位于绑定的独立桌面，不能把 Default 或 Winlogon 当目标。

没有调用解锁、切换桌面、宿主鼠标/键盘、激活或恢复窗口 API，没有操作 LockApp 或安全界面。凭据命名空间在核心加载前设置，页面操作仍只使用新隔离资料。旧 lease v2、19 项控制与所有失败保持原件。

新包装、driver 与 issuer 的 lease 路径统一绑定；前置早期失败也保留 driver.raw.log。原模块探针把 GetModuleFileNameExW 返回 0 统称截断，实际启动取得一次失败。后继完整快照只对明确原生 126/299 做最多五次有界重试，丢弃整份部分快照；路径真正截断、非绑定模块、重复模块、Job 身份错误和其他原生错误继续拒绝，要求实际加载 EXE、Flutter 与核心 DLL。

## Alternatives considered

- 操作宿主锁屏界面或恢复宿主窗口不符合用户约束。
- 只放宽 unlocked 标志而不验证目标线程的独立桌面，会把宿主窗口误当成测试对象。
- 忽略模块取证失败或从部分快照继续不能证明运行包身份。

## Consequences

- 已取得锁屏期间真实 Flutter 页面、像素截图与正常 Ask/Quit 的一轮资格通过，可以继续本轮 Windows 页面验收。
- 此轮只有首页/设置导航与退出，不能关闭 18 项产品计划，也不算普通任务栏、托盘或正常用户启动矩阵通过。
- 文件对话框涉及同账号 Shell 状态，仍需单独解决其资料隔离，不能因为非输入桌面已可运行就执行确认导入。

## Verification

外置根目录 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `locked-lease-controls-v1/result.json` 九项前置控制通过；严格锁定方案的一次启动恰逢宿主已解锁，在应用启动前拒绝，原记录保留。
- `w24-non-input-qualification-v9` 的旧路径校验失败发生在应用启动前，原结果保留；r2 在模块路径取证失败后强制清理，仅作为失败。
- `non-input-desktop-controls-v2/result.json` 十项控制通过，含锁定/解锁一致状态、矛盾/未知标志、断开、过期、安全桌面、宿主目标、缺授权与 stopped。
- 实际 `smoke-runs/w24-non-input-qualification-v9-r3/result.json` 与 `private-desktop-non-input-v4/.../result.json` 都通过。守卫取得 902 次锁定观察；首页和设置 PNG 已实际查看；原 Ask/Quit 自然退出 0，Job 排空，无强制清理，宿主输入和桌面没有切换。该轮完整模块快照无需重试，不能倒证原模块失败具体原因。
- `w24-non-input-webdav-v9` 在锁屏切换时 OpenInputDesktop 返回 5，原失败保留；v5 改为锁定时不打开输入桌面，八项针对性控制通过。`w24-lock-safe-webdav-v9` 实际进行了设置读取和两次滚动，随后 Python 状态文件读取报 Permission denied，守卫停止并强制清理，整轮失败。
- 原生只读 reader 使用 READ/WRITE/DELETE 共享、拒绝 reparse 与超过 64 KiB 的文件。实际控制发现 os.replace 在持有读句柄时失败，ReplaceFileW 能保留旧完整快照，但替换路径期间可能短暂返回原生 2/32。后继 reader 仅对这两个码最多重试六次、合计等待不超过 25ms；权限错误立即拒绝，持续共享冲突仍拒绝，过期/停止/身份规则不变。v6/v7/v8 控制失败均保留；`shared-lease-controls-v9/result.json` 四项控制通过，其中 500 次原子替换、3,585 次完整并发 JSON 读取无失败。
- 浅色 `w24-atomic3-webdav-v9` 得到超时与正常重试 Toast，但父页面 grouping 的默认动作没有返回。读取仍是备份页后又错误请求外观入口，第 17 步失败，整轮失败；原 Ask/Quit 退出 0、无强制清理、lease 无错误。该次导航错误不能算产品返回按钮故障或离页通过。
- `webdav-dark-four-cases-v9.json`：1959 次实际锁定观察，深色正常、401、404、八秒超时与正常重试 Toast 全部实际查看，面板上部 600 行像素逐字节不变。全部步骤、整轮 driver/wrapper 与原 Ask/Quit 自然退出 0 通过，无强制清理。自动同步关闭，独立假账号，服务自然退出。仅接受四种结果、主题与超时恢复子范围，完整 06 的在途离页、连续点击去重和其他入口仍待验。

对应[18 项合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)的隔离验收前置，补充[既有停止联动](2026-11-24-private-desktop-stop-linkage.md)。按用户最新明确要求覆盖技能中此前需要解锁的操作安排，其余身份、停止联动、资料和宿主输入约束保留。
