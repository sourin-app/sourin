# Agent Note: Spawn成员postresume原句柄资格与有界退出同步

Status: implemented

## Problem

[原helper成员失败](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/helper-member-race-independent-review-v1.md>) 发生于已有4次full-live成功的spawn helper76244/held568：QFPI error5前后原Wait0仍258，owner3仅持suspended初始证明而未记录postresume完整资格，因而强失败。额外成员决定的spawn/extra边界保留于[既有笔记](<2026-11-22-job-member-retained-handle-evidence.md>)，不重写它为本决定。

## Decision

派生owner4（实际验证SHA F977199857128C62320B5E3BC6741A97B30324D9494EF63E7600FE9D7744A8B8）以非owning表保存spawn后续完整live资格，仅在整次真实Job snapshot全部成功后提交。原同保留handle前后Wait0=258/GetPid、Job槽、原birth、raw-image/file SHA、CPU/priority全门必须先通过，suspended-start单独不构成资格。失败snapshot不提交新资格。

先前真实postresume资格存在且同Job/pidSlot/held/birth一致时，exact RAW_IMAGE失败后的Wait0 timeout才进入全snapshot共享250ms requested kernel wait。原第一次错误/Wait0保留；wait signal只提供同步，随后原freshPID/birth/正exitFILETIME/双signal/双exitcode仍全部证明。live timeout、缺prior、closedhandle、wrongbirth及未知错误保持红；retired-accounted原pidSlots/非零assigned/returned全部保留，不冒Job0。既有extra表与原base的句柄/关闭所有权不改。

原owner3/614、driver7/510、main F2与旧失败原件不覆盖。派生driver8仅一处owner路径，main-owner4仅一个OWNER_SHA硬pin，driver9仅一处main路径；各逆替换与原文件全字节一致，仍强校验实际源而不自动采currenthash。原主窗口行为断言未降。产品、SDK、发布包及缓存字节不由此次守卫修改。

## Alternatives considered

- **对所有spawn沿用等待**：实现很短，复用额外成员分支。未采用：原suspended初始观察不证明postresume仍同live对象；必须新增非owning完整资格。
- **固定睡眠或缓存身份充当live**：便于少写探针状态。未采用：时间/旧身份不是同对象终态，不证明freshsignal、birth、exit或真实Job0。
- **只凭helper正常stdout追认成功**：可以继续UI动作。未采用：raw内容与originalprocess终态是两个合同，原失败保留。

## Consequences

收益：已完整live建证spawn成员的短退出过渡有严格同步机会，保留原错误和实际非零槽；Live/未知负控仍真红。代价：每snapshot添加只读原生采样及非owning表，失败时最多requested250ms阻塞。组件改进不等于主窗口终态或完整17项通过。

## Verification

- [原owner3业务RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/spawn-member-controls-v1/runs/baseline-red-2/result.json>)：targetReached/businessRed/priorOriginalFullLive真，exit1、RAW_IMAGE失败、无boundedWait，真实child自然0/fullJob0双8.04876s，无forced/cleanup错误。
- [七原生控汇总](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/spawn-member-controls-v1/native-owner4-summary.json>)：positive/normal两exit0，live250timeout/缺prior/第二真实heldwrongbirth/关闭DuplicateHandle副本error6/未知affinityerror6五expected退出1；全部真API/targetContract到达，所有owned child自然0、完整Job0双钟各≥8。正常控零窗口前1/1样本保留，只zeroStart后150真零算窗口。
- 正控同held492/PID77728、QFPI原生capacity0真实122，failure后Wait0与preboundWait0均258→nativeWait250 signal，freshbirth134398882044966564/exit134398882047460134/双exit0，priorseq1<curr2、原2/2槽保留；QPC实等待约54ms，非预先5秒等退出。
- [GUI v6原件](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/cache-management-binding-fixed-v6/result.json>) 具正式helper/树资格并Root亲见1→5 GiB恢复及原800/Ask，SQL限5368709120、133块/126770198bytes保持。actualApp自然0、145完整零/Windows80404497ticks=8.0404497s/mono8.040455800000927s/noForce/noCleanup；但原主monitor LIVE_BIRTH_OR_EXIT_DRIFT，整run失败/lifecycle null，严格不追认主guard/全部管理通过。
- 节点/角色/祖先/文本截断、无OS输入/焦点、原主guard与500ms/2s媒体预算保持。单项/全清、cancel、toggle、FIFO/bodypin、SDK Save及其余完整矩阵仍待；主新终态失败另行原生诊断。

## Relations

- [既有额外成员原句柄合同](<2026-11-22-job-member-retained-handle-evidence.md>)：保持原spawn/extra来源和关闭职责，本决定只补postresume独立资格。
- [主窗口严格终态](<../testing/2026-11-22-main-window-terminal-guard.md>)：仅pin派生不改变其行为，当前新主monitor失败保持。
- [MSAA完整文本预算](<../testing/2026-11-23-msaa-complete-text-budget.md>)：独立决定，不把文本完整读取当成员退休证据。
