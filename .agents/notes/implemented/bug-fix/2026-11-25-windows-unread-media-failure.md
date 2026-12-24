# Agent Note: 未收到媒体字节时不误判格式不支持

Status: implemented

Relations: [Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)04、14；[播放阶段时限](2026-11-21-playback-attempt-phase-deadlines.md)部分重叠，沿用当前失败终态与请求归属规则。

## Problem

v34实际Windows中，测试服务器返回HTTP头但暂不发送视频正文。37.13秒后原生播放器返回`Failed to recognize file format.`，页面却显示“这个格式解不了”和“播放器问题”。此时服务端记录仍为零媒体字节，因此不能证明编码不支持或播放器有错。随后放行字节，失败页仍保留；原“重试”按钮重新打开同一媒体，实际画面推进到19.583秒，进一步排除本例的格式不支持。

## Decision

将“未识别格式”和“输入数据无效”从本机解码分类分离，显示“未能读取有效媒体数据”，归属保持未知，并保留重试和换线。明确HTTP故障、认证与网络错误仍按原优先级分类；真正的codec错误保留原解码提示。既不凭等待时长猜网络故障，也不把无数据等同于格式不支持。

## Verification

原实际失败在外置`windows-feedback-20261124-v1/media-input-actual-red-v34/result.json`，截图、零字节请求记录与原源码均保留；7步业务操作及原Ask/Quit自然exit0、连续8.044秒Job排空通过，但提示业务false。该轮未触发60秒阶段时限，不能当作阶段超时通过。两项分类/原错误卡组件在旧源码上确实RED，证据`media-input-red-v35`。修复后的`media-input-green-v35`有96项通过，默认跳过的原生套件在`media-input-native-adjacent-v35`显式启用后7项通过，共103项；静态分析无error但有warning/info，未做旧基线对照，不称全绿。

v35新AOT实际后继`w24-player-timeout-v35-r1`通过：原生同样37.13秒报错时，实际页面显示“未能读取有效媒体数据／说不清是哪一侧”，重试/换线可见，作品、集数、线路及源归属正确。媒体字节放行后旧失败页仍保持；原重试重新打开媒体，实际画面推进到17秒，退出后历史位置也大于17秒。PID52640自然exit0、Job连续8.029秒149次零成员，强制清理false，隔离资料SQLite完整。840份源码、67份运行包及ZIP字节重新核对通过；汇总`media-input-actual-fixed-v35/result.json`。没有宿主输入、个人资料测试写入或音轨验收；仍不能据此关闭首帧后缓冲停滞和60秒时限矩阵。

## Alternatives considered

把所有识别失败改成“网络超时”仍会误导：坏文件、非媒体正文和传输未完成都可能产生这类原句。保留未知归属可表达已有事实，具体根因仍需原请求和解码诊断。

## Consequences

新增媒体输入类别，原错误卡直接使用同一分类和归属映射。播放、取消、超时和重试状态机不变；完整04/14、18项与真实数据普通启动继续开放。
