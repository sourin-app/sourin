# Agent Note: 原 Quit 主窗口采样的同句柄严格终态

Status: implemented

日期：2026-11-22。范围仅任务验收的主进程窗口观测器与派生 driver；客户端包、原 driver5、owner3 和 helper 原件不改。源码实现、真实 Win32 正负控及一轮全 API/media 离线原 Quit 已落地；不表示完整17项通过。

## Problem

[原监视器失败](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/main-window-quit-transition-review.md>) 留下 exit-check→QFPI 的 TOCTOU：两次 exit_code(None) 仍可在同 held-main handle 的原 image 查询前后自然退出。旧全离线 run 的 app0/149真零不能替错误同期的终态证明，其 passed=false 保留。[原 extra-member 决定](<../process/2026-11-22-job-member-retained-handle-evidence.md>) 不覆盖主 guard；本决定不翻转它的 spawn/extra 边界。

## Decision

[独立观测器](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/main_window_guard_v1.py>) 不拥有进程、Job或HANDLE，不按PID重开对象。它复用原CreateProcess held handle，先以原完整live guard及真实pre/post WAIT_TIMEOUT、PID、birth、Job、image和CPU先验取得full-live资格；所有API结果、错误、长度、FILETIME原始高低位与精确整数保存。

[派生driver6](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/interactive_acceptance_job_current_v6.py>) 保留原业务guard，仅允许trackedKernel传入。原Quit helper派发前、最后正常guard后arm；RLock覆盖arm与watch。一类是已记录真实QFPI失败后的同held终态；仅此类允许真实≤250ms kernel同步，TIMEOUT/FAILED仍失败。另一类是已arm时的真实signal或原callback退出检查；同样严格证明，但不记QFPI race覆盖。

任何terminal候选都要求fresh GetProcessId、相同birth、正exit FILETIME、双signaled wait和双一致exit code。未知错误、身份漂移、未arm早退不获得豁免。最后仍独立要求原Quit receipt、自然app exit0、HWNDgone、原完整Job列表持续真0且两钟均≥8秒、原deadline、无monitor/cleanup错误；不提前停monitor或降低门槛。

源码实际路径是.hs内Python，采用stdlib SourceFileLoader读取唯一冻结字节，不复制或按.py猜。当前实际raw SHA为AA987464A7CBF89FE37DDB8926D2325BF246BBF2F596D4A7F2DE46C9A979D7F8；source-receipt、control、8个已执行result与driver固定CLI一致。旧叙述AA987未获原字节证据，不作为pin，不猜归一化或修改原因。Root以Node原Buffer、native Python及Get-FileHash独立确认。

## Alternatives considered

- **Quit开始就停monitor**：最小改动并避免窗口关闭采样错误。未采用：遗漏仍live的错误和身份变化。
- **因后续app0或无force便忽略QFPI**：能快速接受原失败跑次。未采用：后置排空不证明失败同期，可能掩盖live错误。
- **复用extra-member退休豁免**：已有严格代码和控制可复用。未采用：原owner3明确区分spawn/extra；主guard需要独立Quit阶段及同held证明，原代码不扩散。

## Consequences

收益：记录原image故障与严格终态，原live失败仍失败，GUI原Quit不因退出竞态假失败。代价：额外只读API采样、锁和可复核trace，最多250ms只限已arm且已验证的image-failure路径；正常终态不是自然QFPI错误覆盖。客户端、原Data/缓存所有权及OS输入策略保持。

## Verification

- [原guard真实RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/main-window-guard-baseline-red-v1.log>)：原AST未改，真实QFPI capacity0/result0/error122之后本child自然退出，原guard仍RAW_IMAGE失败，exit1；同held完整终态和150真零双钟成立，无force。参数控制是headless证据，不称原GUI。
- [8项控制](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/main_window_guard_regression_v1_control.json>) 的实际main-v1-*原件：4positive exit0、4negative exit1，全部到target/noDiag2。live真实122+250ms TIMEOUT、closed duplicate WAIT_FAILED6、第二owned child birth和未arm早退均保持失败；正常/callback退出与raw-image来源分别记录。每组原完整Job、自然child receipt、147–149零样本与双钟≥8均实核。
- [同包全离线GUI证据](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/strict-v6-hls-api-off-proof-v1.json>)：MH2922A5…A3CCBB，PID39396/birth134398220772658274，同current-hls-profile-v1不reseed；Root亲见实际7.333/frame176→117.667/frame2824与原Ask。源站API5各0、media0/0；driver/app自然exit0，无forced/monitor/cleanup错误，150完整零样本、Windows80370951ticks=8.0370951s/mono8.037091300000611s。
- 本GUI terminal source=signaled_before_callback，fresh同held/PID/birth/positive-exit/双wait/双exit严格成立；naturalQfpiRaceCovered=false。故不把该GUI正例冒充自然QFPI故障窗口覆盖，真实raw-image控制独立存在。旧driver5全离线失败原件保持false。

## Relations

- [原窗口资格](<2026-11-22-owned-semantic-target-qualification.md>)：命名动作与原Quit资格保持。
- [续播身份决定](<../bug-fix/2026-11-22-cached-entry-resume-identity.md>)：仅加强验收观测，不改媒体身份/字节。
