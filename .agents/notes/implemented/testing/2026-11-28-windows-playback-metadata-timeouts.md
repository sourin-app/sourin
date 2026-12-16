# Agent Note: Windows 解析等待终态和原重试

Status: implemented

日期：2026-11-28。关联 [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第14项、[阶段等待保护](../bug-fix/2026-11-21-playback-attempt-phase-deadlines.md)。本记录补两种实际等待终态，不关闭完整14或18。

## Problem

本篇历史笔记的背景与问题见下文各节。

## 实际范围

沿用 v96、唯一隔离资料 `w24-toast-player-v50` 和既有凭据命名空间。两次均从原首页作品卡进入第2集、线路A，再用原错误卡的“重试”。使用独立非输入 Windows desktop，未移动宿主鼠标、注入宿主键盘、切换桌面、恢复用户窗口或触及个人资料；没有产品源码改动、重构建和 Android/TV 测试。

外置证据根目录：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。原树、截图、日志分别在同级 `../smoke-runs/w24-resolve-timeout-v229` 和 `../smoke-runs/w24-metadata-deadline-v230`。两个错误页和重试后的真实视频截图均已目视检查。

## v229：HTTP 不回结果

夹具接受第一笔 `/resolve?episode=a2&source=A` 后不发送响应。实际页面先显示“正在解析播放地址…”，随后显示“源站暂时连不上”，包含当前集/线路和原“重试”。相对服务端收到请求，错误树最迟在30.2473213秒被读到；该路径生产代理客户端设置20秒请求超时，**不能把这次记成45秒播放器 watchdog 通过，也没有测到错误出现的精确时刻**。

原重试第二次请求相同身份，真实 native open 和960×540首帧各发生一次，沿用30秒续播。暂停后页面与退出落盘均83秒。第一笔请求被保留175.7195251秒后才释放200响应，客户端已关闭连接，响应正文实际发送0字节；之后没有新请求，暂停视频区域 `(0,234,840,706)` 逐像素相同。此证据证明旧连接超时后的结果未影响当前播放，不宣称已将迟到成功送进 Dart。

9个步骤通过，原 Ask/Quit 自然退出0，Job连续零成员8.0354917秒。运输曾在第6步回执尚未完成时提前尝试第7步，门禁在入队前拒绝；原件 `transport-007.prequeue-rejected.log` 保留，确认无命令入队后才按新观察执行一次。

证据：`resolve-timeout-actual-v229/result.json`、`business-result.json`、`resolve-timeout-fixture-v229/requests.jsonl`、`audit_resolve_timeout_v229.py`。

## v230：HTTP 成功但插件 Promise 不完成

仅在已备份的本地 loopback 测试插件中增加夹具分支：首笔HTTP成功响应含标志后返回未完成的 Promise。产品、驱动和包不变；第二次请求正常返回原视频。HTTP 200在0.0023251秒内完整发送27字节，之后没有媒体请求，实际页面仍为“正在解析播放地址…”。

47秒后发起只读观察，48.0306574秒内读到“解析播放地址超时”，明确“具体原因尚未确定，请重试本集或更换线路”，归属第2集、A，没有“源站问题”或网络错误标签。此为生产45秒 metadata watchdog 的实际终态；精确45秒边界仍由既有受控时钟测试证明，本次实际采样不宣称精确触发时刻。

原“重试”重新解析相同身份并产生真实 native open、960×540首帧，沿用30秒续播。暂停后两次页面读取及SQLite均62秒，视频区域逐像素不变，超时/解析/恢复遮罩消失。9个步骤通过，原 Ask/Quit 自然退出0，Job连续零成员8.0020227秒。未完成的旧Promise没有妨碍重试或正常退出；本轮未验证它之后完成时的结果拒收。

证据：`metadata-deadline-actual-v230/result.json`、`business-result.json`、`owned-fixture-change.json`、`metadata-deadline-fixture-v230/requests.jsonl`、`audit_metadata_deadline_v230.py`。

## 清场和边界

两次均在正常退出、Job排空后恢复全部七张业务表与20个原配置/插件文件；修改前后原件保留，夹具自然退出。各次重新核对849个冻结源码输入、67个包成员和ZIP一致。产品源码仍为 `37bdebcc621661ae0cdd7f4bd6cba2cad14c839a`，本次不需要重建。

已覆盖解析网络等待失败、metadata watchdog 终态及各自原重试恢复。详情/其他等待阶段的剩余路径、底栏鼠标/键盘/seek实际矩阵仍开放，合计仍为10/18整项完成。媒体无音轨，本轮不计真实网盘声音验收。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
