# Agent Note: Windows 播放日志隐藏完整凭据与媒体签名

Status: implemented

Relations: 对应[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)02，补充[隔离环境后继](../testing/2026-11-29-windows-v113-guest-controls.md)。

## Problem

授权迁移夸克登录态后，检查发现 PlayerPage 的普通 debugPrint 会输出整个 HTTP header map；release 模式同样会走该调用。AppLog 原脱敏只遮住 Cookie 的第一段，后续 __puus 等值仍在；完整媒体地址中的路径、用户信息、verify 和过期参数也可能进入控制台、内存和导出文件。真实客户端播放前先关闭此泄漏路径。

另一个独立缺陷位于仓库外 v353 测试脚本：响应 headers 为二维列表，新签发的 Cookie/Video-Auth 未被遮挡。v354 已原地处理71份文本证据，6份发生改变；77份文件扫描未再发现收集到的凭据值，没有建立含原文备份。旧 result 纠正了过窄的扫描结论，整体false保持。已显示过的工具输出不能通过文件清理撤回。

## Decision

v366真实播放发现 demuxer 调试仍截取原URL最后60字，可能留下签名尾部。该调用现直接使用完整URL脱敏结果；不再先截断。v367重复32项日志与错误隐私检查通过。

播放器普通日志只记录 headerCount。计时日志也经过统一脱敏。AppLog 遇到认证头时隐藏该行剩余值，覆盖空格、多段 Cookie、map和二维列表；HTTP(S)媒体地址只保留主机，移除用户信息、路径和完整查询。控制台、内存和磁盘共用脱敏后的文本。

- `playback-log-red-v360`：六项真实日志入口回归复现泄漏，原失败保留。
- `playback-log-green-v360`：脱敏场景通过，磁盘与内存比较因Windows换行差异失败；修正测试比较，未改产品换行。一个默认跳过的native媒体测试不计通过。
- `playback-log-green-v361`：七项日志回归和二十五项既有播放错误隐私回归全部通过。实际检查控制台、内存及临时磁盘文件，不使用真实凭据作为夹具。
- `playback-log-analysis-v361`：修改前后二十八条既有诊断，无新增；补丁空白检查通过。

## Alternatives considered

仅遮挡原始Cookie不能覆盖服务端新签发的值；仅处理文件日志会漏掉release控制台。播放功能仍使用原始请求头，脱敏仅发生在诊断出口。

## Consequences

源码与回归完成，新AOT和候选包实际后继待验。v355使用当前v113核心与libmpv，通过带请求头的真实夸克解码：两部样本分别72/76帧，各推进3秒，并识别H.264/AAC；两次临时文件清理返回成功。该探针无GUI且使用空音频输出，不替代真实页面、声音、seek和重开。

v357/v358凭据导入器经原任务令牌认证和一次性loopback内存传输，已在专用guest凭据库写入并读回一致。源凭据不变，服务已关闭，光盘/普通文件不含夸克凭据。guest命令252恢复审计确认数据库完整、七表数量相同，只有history/progress及播放相关缓存变化；253部署相同v113的v1131别名并核对67成员。255启动后由原窗口X关闭，256确认exit0，257审计完成；本轮没有GUI夸克播放。系统动画On，guest现暂停用于串行构建。02、07、14、18继续开放。

证据根为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`；真实解码为`authenticated-quark-v355/result.json`，凭据传输为`windows-full-session-isolation-v1/guest-v1/quark-credential-transfer-v357.json`。

后继实测：v114第一文件的代理连接3116ms失败、尚无首帧；第二文件取流200/206并报告480×270首帧，但当前guest没有音频端点，出现音频初始化错误。截图未证明持续可见视频，不计02通过。原窗口X退出由263回执确认exit0，随后guest自行关机，264资料审计未完成，单独保留false。计划加入仅输出到任务WAV文件的虚拟声卡后继续验证；不改宿主输入或系统时间。
