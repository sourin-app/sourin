# Agent Note: Job 成员保留已验证原句柄的身份与退休证据

Status: implemented

日期：2026-11-22。范围：当前批次外置 Win32 归属采集/验证流程，不修改产品代码、既有 owner/base/query、发布 manifest 或播放器状态机。目录检索未发现相同生命周期决定；[删除前证明归属](<2026-10-27-deletion-needs-ownership-evidence.md>) 仅约束历史产物保留，本文不改写它。

## Problem

当前包首轮 [UI v1 原件](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-20261122-v1/result.json>) 的 helper 生命周期失败，报告 passed:false、MSAA_HELPER_NOT_NATURALLY_ACCEPTED 与 forcedCleanup:true，未形成生命周期验收。已退出进程可能仍在刚采得的真实 Job PID 列表中；按 PID 重新打开后运行 image query，并不证明原来已退出的那个对象。v1 只保留 CreateProcess 子句柄，真实额外 Job 成员 conhost.exe 仍缺同对象的退休依据；在清场过渡期得到 RAW_IMAGE_PATH_QUERY_FAILED 时保守失败是正确边界，而不是把未知成员当空 Job 的理由。

## Decision

外置 [owner v2](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-current-v2/owned_job_current.py>) 和 [driver v2](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/interactive_acceptance_job_current_v2.py>) 实现已验证成员的原句柄保留。二者固定 SHA-256 分别为 `DFBE22933EA393A3EA1DD220B3C3171C2602D6C30EF9FB91E1CD5D9F1D21ED30`、`9A8E1CE4DF9A7B99E778E960C8AD2AE90CCD792BC27CAC3EE71DBE70CD75E86E`；原 [spawn/drain coordinator](<../../../../.probe/goal-resume-20261114/credential-review/profile-launcher-v1/owned_process.py>) 与 [query collector](<../../../../.probe/goal-resume-20261114/credential-review/profile-launcher-v1/query_owned_job.py>) 保持只读。

- `_retained` 仍只保存真实 CreateProcess child/hProcess 与 suspended-start 初始 PID/birth/assigned-before-resume 证明。额外成员归独立 `_verified_members`，不伪称由本 coordinator CreateProcess。
- 未见过的真实 Job 成员先通过实际 OpenProcess(0x101000 = QUERY_LIMITED_INFORMATION | SYNCHRONIZE)，在同一打开句柄上完成原 full live identity gate：GetProcessTimes birth、同 Job、完整 image/file hash、affinity=0xc000 与 BelowNormal；门前后均实际 WAIT_TIMEOUT，并核 GetProcessId。全部成功后才转移该句柄所有权，保存 initialVerifiedJobObservation、实际列表和原 liveHandleObservation。获取失败或尚未 verified 就退出仍报失败，不灌 PID/birth、不按 gone 猜退休。
- known 成员仍 live 时重跑原完整身份门并核原 birth/image；terminal 仅凭同一保留句柄的双 signaled Wait、实际 GetExitCodeProcess、GetProcessId 和 GetProcessTimes birth/正 exit FILETIME 证明。额外 retired-accounted 明确 retainedHandleProvenance=initialVerifiedJobObservation，字段来源与 initialSpawnObservation 分离。
- 真实 QueryInformationJobObject class3 的完整原列表/assigned_count/returned_count/PID 槽全部保留。retired-accounted 仍 countedAsJobZero:false，不把该槽删掉或把非零数改成零。原 drain 只在后继实际 Job=0 时启动零窗口；每个非零样本重置，monotonic 与 Windows100ns 各持续至少 8 秒，原限时及采样周期不变。
- verified 表上限 128，满表报错、不驱逐原证明；原 base 独占 spawn/Job 句柄，v2 子类独占额外句柄的准确一次 CloseHandle。close 幂等、重复调用不再执行原生关闭；close 后 spawn/snapshot fail-closed。driver 只在原 helper/seed 活跃循环内加真实 snapshot，原 sleep/deadline、guard、capture、Ask/Quit 和 UI 动作不变。

## Alternatives considered

- **退出后按 PID 重新 OpenProcess**：省去长寿命额外句柄及关闭表，继续复用原身份查询，代码最短。放弃它作为退休证明：新句柄不证明原已退出对象，既可能在真实退出过渡期查询失败，也缺原句柄的终态关联。只对未见过的成员保留这个严格 live 建证入口，成功后持有该次原句柄。
- **固定等待后认为已排空**：实现简单、串行 helper 步骤易安排，避免即时查询过渡态。放弃它作为排空判据：等待时长不证明 Job 真零，也不覆盖额外成员。当前只等待实际已保留句柄自然 signaled，之后仍读实际 Job 并执行原双时钟连续零窗口；未建证成员不获此旁路。
- **成员数等于显式 Python child 数**：数量断言短，容易定位意外进程。该夹具假设被真实完整 Job 中的 conhost 反例否定；当前要求所有实际 spawn PID 包含于完整原列表，并逐槽证明全部成员，不预设原生 assigned_count。

## Consequences

收益：退休关联落在已验证的同一原对象上，能区分 spawn 和 verified descendant，保留原始非零观测而不伪造空 Job。代价：每 Job 最多多持有 128 个查询/同步句柄，新增完整 live 查询与 image hash IO、关闭责任和采样记录；短命成员在首次建证前消失仍保守失败。此流程改善不证明 GUI/媒体验收，也不承诺采样性能无影响。

## Verification

最终 [root 回归执行器](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned_job_current_regression_v2.py>) SHA-256 为 `B830FBD50973A397EC84F1CEB17327E9977EAD3FA76D5BFEDA675A3386698F22`。六份 result.json 均记录该 SHA，与各自同名 [原生执行 log 示例](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-baseline-race-owner-v2-3.log>) 和 [exit 示例](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-baseline-race-owner-v2-3.exit>) 交叉核对；完整逐项 log/exit 链及 Windows 原始 ticks 见 [短验证报告](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-current-v2-validation.md>)。本笔记只读取已跑回执，不再次运行测试或门禁。

| 实际回执 | 归类 / exit | 目标列表 assigned / returned | monotonic 秒（原精度） | Windows 秒 | Windows Δ100ns |
| --- | --- | --- | --- | --- | --- |
| [baseline-race-owner-v2-3](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-regression-v2-runs/baseline-race-owner-v2-3/result.json>) | business RED / 1 | 2 / 2 | 8.041229900001781 | 8.0412325 | 80412325 |
| [candidate-race-owner-v2-2](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-regression-v2-runs/candidate-race-owner-v2-2/result.json>) | GREEN / 0 | 2 / 2 | 8.045507300004829 | 8.0454997 | 80454997 |
| [live-query-owner-v2-2](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-regression-v2-runs/live-query-owner-v2-2/result.json>) | 参数负控 / 1 | 2 / 2 | 8.00055749999592 | 8.0005592 | 80005592 |
| [wait-failure-owner-v2-1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-regression-v2-runs/wait-failure-owner-v2-1/result.json>) | 参数负控 / 1 | 2 / 2 | 8.022199800005183 | 8.0221995 | 80221995 |
| [birth-mismatch-owner-v2-1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-regression-v2-runs/birth-mismatch-owner-v2-1/result.json>) | 参数负控 / 1 | 4 / 4 | 8.052171100003761 | 8.0521705 | 80521705 |
| [live-drain-owner-v2-1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-regression-v2-runs/live-drain-owner-v2-1/result.json>) | GREEN / 0 | 2 / 2 | 8.04826550000871 | 8.0482649 | 80482649 |

所有六份回执最终实际 assigned=returned=0；forcedCleanup=false、cleanupErrors=[]。monotonic 列直接保留原 JSON 小数，Windows Δ100ns 用原始整数字面量相减，不经浮点截断或四舍五入。

candidate 实际非 spawn conhost PID 35496 的 handle 456 在 full live 观测中以 0x101000 打开并保留，随后在原非零 2/2 列表中与 spawn 主进程分开呈现 retired-accounted，双 Wait、原 birth/exit/PID 证明和 initialVerifiedJobObservation 均在原件；verifiedNonspawnRetirementTargetReached/covered 为 true。额外 CloseHandle result=1/error=0，重复 close 无新增 API。正常 live-drain 的 covered=false 只说明正常 live/排空正控，不外推该额外退休覆盖。

baseline 的主 PID 93684 在原列表成功复制后自然 exit0，同原句柄 Wait 258→0，原 QFPI result0/error31、有效原长度且无参数 fault，是真生命周期 business RED。三个负控分别真实 QFPI length=0/error122、关闭 DuplicateHandle 副本后的 WAIT_FAILED、GetProcessTimes 请求 A 改用同 Job B 句柄；均严格抛错且自然清场，归显式参数/句柄负控，不伪称自然 birth 变化或业务 RED。

早期诊断保留原 exit：v1 hardcount 误判、v1 live-query 与两个 wait 的未知 conhost drain 失败，以及 v2 baseline-race-owner-v2-1 缺 legacy identityKind（diag2）、live-query-owner-v2-1 的过渡期 image 查询（diag2）均不升通过。root 最终 runner 只修旧 schema 分类，并在负控结束后等待真正已保留 verified handles 自然退出，再执行原实际 drain；不改 owner/driver、不造计数/时间。旧 UI v1 生命周期失败原件仍保留；该 headless 记录阶段尚未复跑 GUI，后继有限同包 UI 证据独立列下，不外推真实媒体或17项。

### 2026-11-22 后继有限同包 GUI 闭环

[basic-v2](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-basic-v2/result.json>) 已实际完成同包源管理往返及原 Ask/Quit，自然exit0，146个 appDrain 样本完整 assigned=returned=0；Windows From/Through 134397886832324576→134397886912727362，原差8.0402786秒，monotonic原值8.040279099994223秒。root已亲看source/ask；不是匿名按钮或全目标验收。

[modal-v4](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-modal-v4/result.json>) 已实际完成20编号步骤及原Ask/Quit，passed/lifecycleAccepted/exactOwnedWindowGone=true、driverexit0、forced=false，cleanup/monitor/appJobQueryFailures=[]。148个 appDrain 样本全部完整0/0；Windows From/Through 134397901241679860→134397901321945312，原差8.0265452秒，monotonic8.02654469999834秒，双钟连续≥8s。两运行绑定同一manifest摘要00180096F43229C76B0CD8F70BF49F1C1B3CF9BC006C00CDD1D50BC266C8B6F9。

匿名Step007资格及动作成功，Step008独立新树确认原Modal祖先消失，root亲看before/after；JS→链接→JS仅getter受限4096字同值及PNG见证，未Save。该跨helper/driver协议由 [精确匿名资格笔记](<../testing/2026-11-22-owned-semantic-target-qualification.md>) 持有；[短UI报告](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-semantic-target-ui-validation.md>) 记录有限动作与原精度时钟，不改本篇Job句柄决定。旧parser空Name exit10/主finally强制清场原件不升通过、不归产品/Job；sourceProvenanceAccepted=false，普通focus/taskbar、真实媒体和全17项仍待验。

### 已验证额外成员的有界退出过渡同步

后继 [owner v3](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-current-v3/owned_job_current.py>)（61430476806A3F04D572712AB1EA4EB7B9A49854345C3BBAFBDBFF43FDB03080）仅对先前完成 full-live gate 的非 spawn、同一 held handle，在 RAW_IMAGE_PATH_QUERY_FAILED 后的真实 Wait0=TIMEOUT 支路请求有界 kernel Wait。每 snapshot 累计 requested budget 为250ms，不承诺调度墙钟绝对250ms。原失败/error和firstWait0BeforeKernelWait保留；signal仅同步，随后重新零等待、PID/birth/正exit FILETIME、双exit一致和第二零等待都仍需真实成功。仍live、未知、未建证及spawn仅suspended证明不获此等待旁路；原slot/count、deadline、cap、准确close及连续双钟Job0八秒保持。

[原 offline-v1 Quit失败](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-v1/original-quit/result.json>) 中已verified conhost18896的image error5与两次Wait0=258终态未立，仍为失败。固定等待本身仍不是终态证明；新增kernel wait只提供同步机会，代价是每失败snapshot最多请求250ms的阻塞。

Root 实跑 [extra-live-owner3-v1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-transition-runs/extra-live-owner3-v1/result.json>)，真实heldextra QFPI native零capacity返回0/error122、前后Wait0=258，真实Wait250=258，原错误仍被拒，exit1/no forced/cleanup[]；最后真实Job0连续双钟8.0347288/8.034728600003291秒。Root 实跑 [extra-transition-owner3-v1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-job-transition-runs/extra-transition-owner3-v1/result.json>)，只在第二个真实Wait0 TIMEOUT返回后发parent自然EXIT门，真实同held handle Wait250 signal，PID/birth/exit双等待proof完整，原nonzero槽保留，exit0/no forced/cleanup[]，最后双钟8.029535/8.029536100002588秒。两例均为显式原生参数/同步控制，不伪称自然business RED；未知/noextra/未达支路继续诊断失败。

[普通v3控制](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned_job_current_regression_v3.py>) 的实际candidate退休exit0，live影像/闭合副本Wait/birth替换三负控各exit1。后继 [暖HLS缺媒体重开](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-hls-offline-owner-v3-1/result.json>) 原Ask自然exit0，150完整真0样本，双钟8.0207522/8.02074839999841秒；该自然GUI run没有boundedWait字段，不额外宣称它覆盖了有界等待支路。媒体结论归缓存决定，全17项不由此完成。

## Relations

- [开发工具显式输入](<2026-11-20-portable-dev-tool-resolution.md>)：不同决定；沿用明确根和工具 hash，本次不改产品数据根。
- [删除前证明归属](<2026-10-27-deletion-needs-ownership-evidence.md>)：保留全部失败原件与谱系，不以新 GREEN 覆盖旧诊断。
