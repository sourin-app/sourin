# Agent Note: Windows 恢复播放与缓冲覆盖验收

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第04项；汇总[结尾重播](../bug-fix/2026-11-25-windows-resume-eof-replay.md)、[无数据归因](../bug-fix/2026-11-25-windows-unread-media-failure.md)、[停滞重试](2026-11-25-windows-buffer-stall-retry.md)、[自动恢复](2026-11-25-windows-buffer-automatic-recovery.md)、[受限续播](../bug-fix/2026-11-26-windows-unseekable-resume.md)和[未确认位置退出](../bug-fix/2026-11-26-windows-unconfirmed-resume-exit.md)。

## Problem

原反馈是缓冲读数100%而恢复提示不结束。只看命令成功、位置回显或缓冲百分比都不能证明真正恢复。各次实测先后发现结尾重播残留遮罩、增长时长错误夹取，以及取消后将未确认位置覆盖历史。旧remaining应由完整覆盖审计更新，原失败仍保留。

## Decision

按真实Windows原入口、画面、请求和落盘核对第04项。当前改动补受影响回归，未变的早期实际场景保留其原版本，不声称全在最新包重跑。外置 `windows-feedback-20261124-v1/resume-item04-coverage-v47/result.json` 逐字段与SHA核对以下覆盖。

## Verification

| 要求 | 实际证据 |
| --- | --- |
| 正常历史续播、超时长夹取、EOF原重播、暂停98秒无误报 | `resume-eof-actual-fixed-v34/result.json` |
| 首帧前无媒体数据正确归因、迟到不清失败、原重试恢复 | `media-input-actual-fixed-v35/result.json` |
| 首帧后真实停帧有界终态、原按钮重试恢复 | `buffer-stall-actual-v35/result.json` |
| 100%缓冲后原连接放行自动恢复，无重试或新open | `buffer-recovery-actual-v37/result.json` |
| 不可seek不给增长时长错误夹取，失败保留300秒、原重试恢复 | `unseekable-actual-fixed-v46/result.json` |
| 恢复等待中切下一集、迟到旧数据不覆盖、两集历史正确 | `resume-cancel-actual-v47/result.json`对应通过字段 |
| 恢复中返回与退出保留完整历史、同资料重开300→346秒 | `resume-exit-actual-fixed-v47/result.json` |
| 快速切线最后选择生效，迟到解析不覆盖媒体/集数/历史 | `windows-rapid-lines-v36.json` |
| 解析候选实际换媒体并保留位置 | `windows-candidate-position-v37.json` |

v46切集结果的整体false由v47返回历史后继关闭，原记录不改写。当前单轮120项回归通过，随后原目标300秒重试及解析等待不写的增强用例通过；不将较早120项声称为最终一行增强后全重跑。最终产品/测试SHA、842源码和67包成员及ZIP重新核对。

暂停、切集和返回分别通过。原生width事件没有来源epoch，当前保证已观测open顺序及旧请求拒收，不声称任意迟到原生广播可绝对归属。部分seek区间解析用当前组件覆盖，不伪称另一个远端实测。60秒精确阈值由受控时钟回归证明；实际停帧证明有界终态，没有测得提示出现的精确时间戳。新媒体无音轨，不算02声音验收。

## Alternatives considered

只隐藏提示或命令返回成功不能通过；机械重跑旧remaining也会重复已经完成的场景。本次将明确实际证据、当前源码回归和仍属其他项目的验收分开。

## Consequences

当前Windows点播范围的04通过。02真实夸克账号与声音、07同机性能、14其他阶段与键盘底栏，以及其余项目和最终真实资料普通启动继续。
