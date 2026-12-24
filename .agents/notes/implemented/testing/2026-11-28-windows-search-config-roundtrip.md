# Agent Note: Windows 搜索配置改回原值后的迟到响应

Status: implemented

历史状态说明：implemented; packaged Windows success and failure responses passed

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；补充[健康状态配置归属](../bug-fix/2026-11-28-windows-source-health-roundtrip.md)。

## Problem

列表请求已经完成实际 A→B→A 对照，搜索仍需确认：配置改回原值后，原搜索成功或失败能否串回当前页面、改写健康记录，以及能否保留关键词并重新搜索。

## Decision

使用当前 v89、既有隔离资料及唯一凭据命名空间。从原搜索框发起搜索，再经原设置和聚合更新入口连续应用 B、A。服务端一直保留旧搜索，观察最终 A 首页读取后才返回；分别覆盖 HTTP 200 和 HTTP 503。返回原搜索页检查，再点击原搜索按钮取得当前结果。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

| 记录 | 原响应 | 两次更新完成 | 原响应返回 | 实际结果 |
| --- | --- | --- | --- | --- |
| `search-cycle-actual-v186/result.json` | 200 | 4.762秒 | 5.270秒 | 旧结果未展示，关键词保留，原按钮新搜索成功 |
| `search-cycle-actual-v187/result.json` | 503 | 3.944秒 | 4.437秒 | 旧错误未展示，关键词保留，原按钮新搜索成功 |

- 两轮父配置读取阶段均严格为 a/b/b/b/a/a/a，21条服务响应各自核对；旧搜索确实晚于最后一次 A 首页读取，后继搜索在其返回后发出。
- 旧搜索均未写入 search 健康记录；后继搜索生成一条成功记录，配置指纹与原 A 一致。由此覆盖内容相同但请求已过期的情况。
- 已查看两轮 `search-after-stale-response.png` 和 `search-current-retry.png`：旧响应后是保留关键词的正常搜索初态，后继只展示当前结果。
- 每轮15步，原 Ask/Quit 自然 exit 0；Job 零成员持续8.051/8.006秒。七表未变、20个配置/插件文件逐字恢复，845个产品输入、67个包成员及 ZIP 一致。夹具自然退出；无宿主输入、焦点或桌面切换。

### 保留的工具失败

`search-cycle-actual-v185/result.json` 保持 false。helper 从第一次动作返回后计算十秒，driver 从动作前计算；实际10.009秒触发预算拒绝，外层执行既有 Job 清理。该轮不算业务验收。进程退出后已核对并恢复七表与20个文件。后继统一为首次动作前的同一 QPC 起点，组合操作预算12秒、外层15秒、每个观察阶段1.5秒，未取消时限。

v187首次导航在 ready 文件生成前被拒绝，没有命令入队和 UI 动作。原日志及 `pre-ready-rejection.json` 保留，确认 ready 和空队列后使用 r2 新日志继续，未覆盖原件。

## Consequences

搜索成功/失败的实际配置往返边界补齐，未修改产品源码。分类、详情和解析的完整配置矩阵仍需继续核对；本记录不关闭完整12，也不替代真实媒体播放或普通桌面性能验收。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
