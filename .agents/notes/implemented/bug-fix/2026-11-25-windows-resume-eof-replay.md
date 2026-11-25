# Agent Note: Windows 续播到结尾后的恢复状态

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)04、14；[播放阶段与续播判据](2026-11-21-playback-attempt-phase-deadlines.md)部分重叠，保留原判据和失败请求终态约束。

## Problem

v33 实际 Windows 中，历史位置 800 秒而当前视频时长 600 秒，原续播入口正确夹取到 599 秒并播放结束。再次点击原播放按钮后视频从头推进，17.012 秒的实际画面仍被“正在恢复播放位置、缓冲读数 100%”遮住；到 79.012 秒已自行消失，但不能据此接受前面的错误等待。

原始截图、命令、媒体日志和隔离资料保留于外置 `resume-current/smoke-runs/w24-resume-boundary-v34-r1`；`windows-feedback-20261124-v1/resume-eof-actual-red-v34/result.json` 明确业务 false。该轮原 Ask/Quit 自然 exit0、Job 排空通过，只证明生命周期正常。

## Decision

原 completed 事件明确结束本次等待，清掉恢复目标与待提交的续播请求，记录为 ended 而非假称恢复成功。重播沿用当前原生 open，由后续实际位置继续推进状态；下一次真实停滞仍有原时限。失败终态、旧 token 与尚在解析的请求不得被结束事件改成成功。

## Verification

真实 PlayerPage 的已订阅 completed/playing 流回归在原代码上确实 RED：原 599 秒恢复目标导致重播一秒后仍有“正在恢复播放位置”。证据 `resume-eof-red-v34`。`resume-eof-green-v34` 显式启用 native-media，20 项页面原生事件回归和 27 项状态回归共 47 项通过，包含旧 token、失败终态及重播后的真实停滞时限。组件的最终 native open/纹理和事件输入仍是受控边界。

匹配新 AOT 的 v34 实际 Windows 后继 `w24-resume-fixed-v34-r1` 通过18个原生步骤。800秒旧历史夹取到600秒媒体结尾后，原播放按钮重播的17.208秒实际画面没有恢复遮罩；暂停在51.958秒，间隔98.301秒的两张实际图逐字节一致且无超时报错，再继续到69.167秒仍正常。另一作品原120秒历史实际发送120秒seek，原UI显示02:44，正常退出后的数据库也保存164秒；前一作品保存重播后的103秒，而非旧800秒。该合成视频无音轨，画面烧录时钟每120秒循环，不能只凭烧录数字判断正常续播或当作声音验收。

PID63900按原Ask/Quit自然exit0，Job连续8.047秒、147次零成员，forcedCleanup=false；隔离桌面未注入宿主输入。840份源码、67份运行包与ZIP成员重新核对匹配。只读SQLite备份与完整性检查通过，汇总为外置`windows-feedback-20261124-v1/resume-eof-actual-fixed-v34/result.json`。汇总脚本初版把Job观察对象误当列表而拒绝，失败脚本及回执原件保留；修正结构读取后直接复核原结果，没有重做业务或改写原失败。静态分析为0 error、20 warning、17 info，未做本文件集旧基线对比，不称全绿。

## Alternatives considered

以缓冲 100% 直接宣告恢复会把有数据但未 seek 到位的场景当成功；缩短等待时限只会缩短错误遮罩。本修复在实际 EOF 生命周期中结束旧请求，保留正常续播的画面和位置确认。

## Consequences

新增明确的 ended 阶段，正常停止与重播不携带上一轮恢复目标。没有改变历史夹取、连播、循环、用户 seek 或原停滞时限；04 其他恢复场景及完整 18 项仍需实际验收。
