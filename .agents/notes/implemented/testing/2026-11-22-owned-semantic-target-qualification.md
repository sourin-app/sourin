# Agent Note: 本 owner 精确匿名语义目标的共享资格与独立 UI 见证

Status: implemented

日期：2026-11-22。范围：外置 helper/driver 的匿名 observed 请求协议与资格验证，非产品 UI 修改。检索未发现同归属匿名目标资格笔记；旧 [AOT 默认退出范围](<2026-11-17-production-aot-default-quit.md#L309-L316>) 只持有其旧包/退出范围，不改写为本决定。

## Problem

[旧 Step007](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-job-v2/step-007/result.json>) 请求空 label、role43 与完整具名祖先时，原 helper parser 在实际动作前 return10，[raw 原件](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-job-v2/step-007/raw.log>) 无 stdout。该 helper forcedCleanup=false、jobQueryFailures=[]，外层 [主运行](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-job-v2/result.json#L632774-L632781>) finally forcedCleanup=true；这是探针参数 Baseline，动作未执行，不是产品或 Job 采集失败。

## Decision

外置 [helper v4 源码](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/semantic_helper_observed_v4.cpp>) 与 [driver v4](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/interactive_acceptance_job_current_v4.py>) 承载同一精确请求协议：parser 和真实 QualifyObserved 共用 ObservedRequestAllowed。空 label 仅用于非 setting、ROLE_SYSTEM_PUSHBUTTON=43、非空 exact ancestor；set-value 不借匿名规则，named 原行为保留。

匿名资格只接受当前本 owner 完整可视树中的唯一完整 tuple，不用旧 index、坐标或 first match。whole-tree 的 exact ancestor Name 必须唯一，anchor 为可用 role20 group；按钮仍走原 UsableButton。每条父边检查 parent index 严格早于 child、depth 相差1，name/role/state/location HRESULT 成功、role 正值、无 INVISIBLE/OFFSCREEN/UNAVAILABLE、rect 非空且在 main 内并包含 child；找到 anchor 后仍向上检查，above-anchor 隐藏父层同样失败。链未完成或超过既有深度预算不通过。named 分支沿原循环，不偷偷套匿名父链新约束。

driver 仅 invoke-observed 选择新 helper 并绑定新 hash，其他 read-tree/set-value/Ask/Quit 仍用原 helper。PID/birth/image、NOACTIVATE、foreign/trunc、标准 MSAA 动作、RGB 与原 Ask/Quit 门槛不变；owner v2 的原句柄/Job 合同由 [Job 笔记](<../process/2026-11-22-job-member-retained-handle-evidence.md>) 持有，不在此重写。

固定输入：源码 SHA `7C0421ADC7818699E9EA39DBE2F53341BB0C282DE986D75BE87197670C2A1CD5`；[新 EXE](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/semantic_helper_observed_v4.exe>) SHA `E2B8BC9E0DA4690555008C10BA8DEFC2A532D3BCEF7C9DA04778C1D678E0FD3B`；driver SHA `35974C28A812DE988DE8FCE3D2F8CFCA567D945E305BC9EFC1D9A54F77F88463`。原源码/EXE/driver、manifest 和失败原件保留；新派生不覆盖旧资格。

## Alternatives considered

- **坚持所有按钮必须有非空 Name**：原规则简单、容易审计，避免宽泛匿名选择。真实 Modal 关闭按钮没有 Name，原运行直接 parser exit10，因此原协议没有完成所需精确动作；只放开 role43+完整唯一具名祖先+全父链的匿名协议，不放宽其他模式。
- **坐标、旧树 index 或 first-match 关闭**：接入快，不必增加匿名请求协议。树会变，匿名控件也可能不止一个，旧位置不证明当前本 owner 的那个目标；采用 fresh tree 完整 tuple 唯一资格及独立下一树验证，不以几何位置选择动作。
- **v3 只校按钮与最终 anchor**：改动小，首轮20个共享控制实际 GREEN。隐藏中间父层三节点反例在共用资格函数 return153 真实 RED，否定了该覆盖假设；v4 检查全父链且继续 above-anchor，不用20项绿覆盖未测边界。

## Consequences

收益：parser、headless 和实际 UI 共用同一资格规则，匿名动作保持完整本 owner/祖先/可视边界，动作成功与界面结果有独立见证。代价：增加完整父链检查及工具版本/hash维护，必需属性或唯一性不足时保守失败；共享资格控制本身不执行 COM/GUI，也不声称点击或整产品验收通过。

## Verification

- [v3 原20控制](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/observed-helper-v3-qualification.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/observed-helper-v3-qualification.exit>)：共享规则 GREEN，未覆盖 middle parent。
- [parent RED 原件](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/observed-helper-parent-red.log>) / [exit153](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/observed-helper-parent-red.exit>)：root 在共用函数加入三节点反例后，隐藏中间父层被错误 qualify；raw 无 stdout，归资格业务 RED，不编造错误 JSON，也不记为编译失败或真实 UI 误点。
- [v4 31控制](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/observed-helper-v4-qualification.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/observed-helper-v4-qualification.exit>)：sharedRequestRule/sharedTreeQualifier=true，guiCreated/comInitialized/comActionInvoked=false；仅共享资格 GREEN。[task13 独立报告](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/observed-helper-v3-review.md>) 已在 v4 关闭原 P2，报告保持其审核时快照；后继 UI 证据独立如下。
- [basic 同包运行](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-basic-v2/result.json>) 与 [modal 同包20步骤运行](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-modal-v4/result.json>) 均绑定 runtimeManifestSha256=`00180096F43229C76B0CD8F70BF49F1C1B3CF9BC006C00CDD1D50BC266C8B6F9`；passed/lifecycleAccepted/exactOwnedWindowGone=true，forced=false、monitorErrors/cleanupErrors/appJobQueryFailures=[]，root 已收 driver exit0。均完成原 Ask/Quit 自然 exit0。

| 实际 appDrain | 完整 assigned=returned=0 样本 | Windows100ns 原始 From → Through | Windows 秒 | monotonic 秒（原精度） |
| --- | --- | --- | --- | --- |
| basic-v2 | 146 | 134397886832324576 → 134397886912727362 | 8.0402786 | 8.040279099994223 |
| modal-v4 | 148 | 134397901241679860 → 134397901321945312 | 8.0265452 | 8.02654469999834 |

modal [Step007](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-modal-v4/step-007.done.json>) actual actionQualified/actionInvoked=true、invokeHresult=0；[Step008 独立新树](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-modal-v4/step-008.done.json>) 原完整请求记录 ancestor Name 数量由1变0。root 已查看 [Modal before PNG](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-modal-v4/source_health_details.png>) 和 [after PNG](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-modal-v4/source_after_modal_close.png>)，确认 Modal 消失、源界面返回；31个共享控制或单一 S_OK 不替代此下一树/视觉见证。

JS→链接→JS 的 [before getter](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-modal-v4/step-010.done.json>) / [after getter](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/current-ui-modal-v4/step-014.done.json>) 返回受限4096字见证，同值 UTF-8 SHA `F90E30DD89819DA5C8AF582233797EFDE8255790152807603AD7CB0D99984092`，root 已查看前后 PNG。本轮只打开编辑器并切换，未 set-value 或 Save；不外推完整 JS 字数、持久 Save 或保存后跨进程。随后 Cancel→Source→Settings→Home→原 Ask/Quit，20编号步骤闭环不是 whole matrix 通过。完整短链与证据见 [短 UI 报告](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/owned-semantic-target-ui-validation.md>)。

普通 focus/taskbar、真实媒体解码、全17项与其他输入方式仍待验；两运行 sourceProvenanceAccepted=false，不改成来源内容或整源资格通过。此笔记仅同步已跑证据，不运行 GUI/测试/构建/门禁，真门禁由 root。

## Relations

- [Job 原句柄证据](<../process/2026-11-22-job-member-retained-handle-evidence.md>)：不同决定的同包后继验证，保留原非零计数与双时钟8s。
- [AOT 原退出范围](<2026-11-17-production-aot-default-quit.md#L309-L316>)：只部分相关，不把旧包或默认模式资格移植到本任务 UI。
