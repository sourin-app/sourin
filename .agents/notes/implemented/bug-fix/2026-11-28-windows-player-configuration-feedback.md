# Agent Note: Windows 播放请求配置更新提示

Status: implemented

历史状态说明：implemented; component checks and packaged Windows player exit/update/reopen acceptance passed

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12、14；接续[内容请求归属](2026-11-28-windows-source-content-roundtrip.md)。

## Problem

播放解析已拒绝 A→B→A 之前的结果，但播放器将结构化 source_changed 当成普通源失败，显示“这个源没有返回可播放地址”“插件侧问题”，建议换源。配置被用户更新不等于插件故障。

## Decision

为已确认的配置更新增加独立提示和归属，明确建议用原“重试”重新取当前地址。仅由结构化类型触发，不从上游文字推测；旧 HTTP 错误不能覆盖配置归属，普通网络错误保持。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

- `player-config-attribution-red-v216`：真实归因函数将配置作废归到插件，业务断言失败，自然 exit1。
- `player-config-green-v216-r2`：68项通过。新增真实 PlayerPage 的首次加载、重载、换源三个入口，各覆盖旧成功/503；旧结果不进入 native open、不注册缓存、不起播，loading结束，页面明确配置更新，原 FilledButton“重试”后仅打开一次当前地址。真实 libmpv 构造及健康 lease 解码执行；纹理适配和最终 open 边界由测试观察，不称为实际画面或声音验收。
- 同轮覆盖内容归属正反对照、所有错误归属及徽标显示、原错误净化和起播超时归因。配置更新优先于旧错误文字，普通 HTTP503 和无结构化类型的文字不误判。
- `player-config-analysis-v216-r2`：修改前后各90条既有诊断，新测试0，无新增；首轮新测试缺const的info保留。
- 保留测试工具失败：v215/r2的异步回调断言与pump守卫冲突；r3错误正文包含作品上下文而精确文本finder未匹配；r4未推进按钮手势的模拟时间；v216首轮未清各场景健康记录，及新归属遗漏文案主体列表。后继分别修正测试设施，不将这些误记为产品业务RED。

## Consequences

没有修改播放请求、缓存、超时和重试策略。完整12与18项交付保持开放；不替代网盘、性能或最终真实资料启动。

## Windows packaged acceptance

v94对应产品提交`ac4d4e31f27ba1f6c73cd655e88f7ed85d9d11f0`，重新构建AOT。845个产品输入、67个运行成员及ZIP逐SHA一致；归档`Sourin-Windows-v94-candidate-20261128.zip`，49,315,813字节，SHA256 `D7402EEDEE5309FFC621D0105B414E2CE0C2600D0721828244365E88468CC5CF`。

原作品卡进入播放器并发出真实解析请求，原返回退出播放器，再通过原设置/父订阅按钮连续更新A→B→A。旧请求在更新完成后返回，再由原作品卡重新进入播放。

| 证据 | 旧HTTP响应 | 两次更新完成 | 旧响应送达 | 新视频暂停/历史 |
| --- | --- | --- | --- | --- |
| `resolve-cycle-actual-v217/result.json` | 200 | 10.277秒 | 10.432秒 | 33秒 |
| `resolve-cycle-actual-v218/result.json` | 503 | 8.565秒 | 8.656秒 | 29秒 |

两轮均12步成功、原Ask/Quit自然exit0，Job零成员持续8.075/8.032秒。旧结果没有跳页、没有覆盖解析健康记录；每轮仅当前地址发生一次native open，实际960×540画面推进，暂停前后截图和SQLite位置一致，loading已结束。成功旧请求读取过一次旧HLS清单，这是Rust解析候选时的时长探测；没有旧视频分段请求，不误称旧地址零请求。失败轮HTTP503是输入响应，解析最终按原实现归为不支持，不能将HTTP状态等同于最终错误类型。

七表与20个资料文件逐轮恢复，插件文件内容保持；夹具自然退出，无宿主输入、焦点抢占或桌面切换。v217的step001、v218的step003截图超过transport 25秒等待，原false日志保留；原receipt随后成功，检查原图后从下一步续跑，没有重复GUI动作。

本路径在父更新前已销毁PlayerPage；保留页面时配置变化、正确配置提示和原“重试”由上面的6项组件场景证明，不能混称实际包已覆盖。测试视频无音轨、无封面URL，不计入声音、网盘或封面验收。完整12的JS榜单等请求归属继续。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
