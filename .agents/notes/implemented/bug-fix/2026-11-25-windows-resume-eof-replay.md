# Agent Note: Windows 续播到结尾后的恢复状态

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)04、14；[播放阶段与续播判据](2026-11-21-playback-attempt-phase-deadlines.md)部分重叠，保留原判据和失败请求终态约束。

## Problem

v33 实际 Windows 中，历史位置 800 秒而当前视频时长 600 秒，原续播入口正确夹取到 599 秒并播放结束。再次点击原播放按钮后视频从头推进，17.012 秒的实际画面仍被“正在恢复播放位置、缓冲读数 100%”遮住；到 79.012 秒已自行消失，但不能据此接受前面的错误等待。

原始截图、命令、媒体日志和隔离资料保留于外置 `resume-current/smoke-runs/w24-resume-boundary-v34-r1`；`windows-feedback-20261124-v1/resume-eof-actual-red-v34/result.json` 明确业务 false。该轮原 Ask/Quit 自然 exit0、Job 排空通过，只证明生命周期正常。

## Decision

原 completed 事件明确结束本次等待，清掉恢复目标与待提交的续播请求，记录为 ended 而非假称恢复成功。重播沿用当前原生 open，由后续实际位置继续推进状态；下一次真实停滞仍有原时限。失败终态、旧 token 与尚在解析的请求不得被结束事件改成成功。

## Verification

真实 PlayerPage 的已订阅 completed/playing 流回归在原代码上确实 RED：原 599 秒恢复目标导致重播一秒后仍有“正在恢复播放位置”。证据 `resume-eof-red-v34`。`resume-eof-green-v34` 显式启用 native-media，20 项页面原生事件回归和 27 项状态回归共 47 项通过，包含旧 token、失败终态及重播后的真实停滞时限。最终 native open/纹理和事件输入仍是受控边界；匹配新 AOT 的 Windows 实际后继待执行，不据组件通过宣称整项完成。

## Alternatives considered

以缓冲 100% 直接宣告恢复会把有数据但未 seek 到位的场景当成功；缩短等待时限只会缩短错误遮罩。本修复在实际 EOF 生命周期中结束旧请求，保留正常续播的画面和位置确认。

## Consequences

新增明确的 ended 阶段，正常停止与重播不携带上一轮恢复目标。没有改变历史夹取、连播、循环、用户 seek 或原停滞时限；04 其他恢复场景及完整 18 项仍需实际验收。
