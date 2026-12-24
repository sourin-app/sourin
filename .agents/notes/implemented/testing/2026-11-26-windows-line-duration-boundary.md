# Agent Note: Windows 切线路时长边界

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)09与04；沿用[结尾重播恢复状态](../bug-fix/2026-11-25-windows-resume-eof-replay.md)与[播放源历史入口](../bug-fix/2026-11-26-windows-source-history-entry.md)。

## Problem

已有同长媒体切线与历史重开实测，仍需确认新线路比旧线路短时，恢复位置采用当前媒体时长，结束与重播不携带旧恢复遮罩；切回长媒体要使用此刻位置。

## Decision

复用与当前产品源码一致的v42包，在新隔离资料`w24-play-duration-v44`及唯一凭据命名空间验证。真实媒体A为600秒、B为120秒；B原文件SHA与ffprobe实际时长先核对。A第2集预置300秒，测试全过程通过原作品卡、播放画面、源按钮和播放按钮，不注入播放器状态。

## Verification

外置根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`，汇总为`play-duration-actual-v44-v2/result.json`。

- A从300秒续播后暂停354秒；选择B，实际发送119秒seek，原生时长120秒且没有超时兜底，最后画面119.958秒。B显示第3/2/1集目录并选中第2集，恢复遮罩消失。
- 原播放按钮重播后实际画面推进28.625秒，随后暂停59秒，没有旧恢复遮罩。
- 原A按钮切回600秒媒体，实际发送59秒seek，后继画面89.208秒；暂停130秒，A目录及选中第2集一致。
- 原请求恰好按A/a2→B/b2→A/a2解析，实际媒体只有A/B，没有C请求。正常退出后只读SQLite备份包含WAL且完整性通过，A130/600、B59/120分别保存，未写错集或沿用旧时长。原JS字节不变。
- 七张实际图片已查看；15业务步、原Ask/Quit自然exit0、148次Job零成员连续8.017秒、隔离桌面释放通过。840当前源码、67包成员与ZIP逐SHA核对通过。

`play-duration-actual-v44/result.json`保留首次收尾审计工具false：错误沿用v42之前初次取流不带source的期待；当前Shell已经传入明确的A。后继依据原始请求按A/B/A精确核对，没有重跑业务或修改应用/数据以迎合断言。

## Alternatives considered

只检查传给seek的数字不能证明新媒体真正播放，所以同时核对实际画面、当前原生时长、目录/选集及退出后历史。合成视频没有声音，不能作为夸克或声音通过。

## Consequences

09的长短线路切换边界及重播/返回续播通过，本次无需产品源码或新包变化。04的不可seek等其他边界、09覆盖审计和完整18继续。
