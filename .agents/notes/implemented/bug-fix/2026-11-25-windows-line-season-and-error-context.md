# Agent Note: Windows 切线路保留中文季号与失败归属

Status: implemented

日期：2026-11-25

## Problem

[18 项 Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 09 的实际边界验收发现两项缺陷。v11 包从原作品卡片、原第 2 集和原 B 线路按钮操作：缺集时 B 的列表正确变为仅第 3 集，没有打开 B 媒体，但错误说明仍标为 A；“第一季第2集”切到仅有“第二季第2集”的 B 后，实际打开 B 媒体、产生首帧并写入 B 的进度。

两个进程均在授权的独立 Windows desktop 和唯一隔离资料/凭据命名空间中运行，宿主锁屏；原 Ask/Quit、app/driver exit 0 与 Job 排空通过。业务失败独立于工具生命周期通过，截图和只读 SQLite backup 包含 WAL 的进度证据保留于 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-line-boundary-red-v13.json`，SHA256 `DDAF0502F6B466448B3E8C67BA78AE2FDB5B322AB1CF6A0904A99974275865E8`。

## Decision

跨线路编号匹配同时识别中文和数字季号，与已有 SxxEyy 比较；显式季号不同、不可解析或多个季号时不退化成仅按集号匹配。未注明季号的旧集标题兼容规则保持。中文季号支持一至九十九、两以及数字写法；不认识的写法拒绝编号匹配，完整标题唯一相同时仍可匹配。

新线路缺少当前集时，不启动新媒体，不改变当前剧集身份；显示错误前将已取消尝试的说明更新为当前请求线路，避免保留旧媒体线路。用户仍可在新列表主动选集。

## Verification

`line-season-red-v14` 的 7 项 Windows 用例中 5 项真实失败，修复后 `line-season-green-v14` 7 项全部通过：跨中文/数字/SxxEyy 季号、重排同季剧集、歧义/未知季号、旧仅集号兼容、实际渲染的线路入口、缺集错误说明及不同季不发起第二次取流。未选择手机或 TV 用例。

更早 `line-season-red-v13` 的两个组件用例在异步缓存初始取流完成前取计数，错误地把初始请求当切线请求；原失败保留，不据此认定产品缺陷。v14 用有界测试缓存 transport 并先确认初始请求，再操作原渲染控件。真实 Windows v11 截图与进度证据独立存在。

本次实际“播放线路”按钮走播放器 `_pickEpisodeFlag`，使用已加载剧集；没有新的 `/api` 请求。夹具按 HTTP 响应触发的被动 Toast 相机没有触发，因此不声称测试了详情的“播放源”重取或 Toast；使用实际最终页面图取证。

## Consequences

源码修复及 Windows 针对性回归完成；匹配当前源码的新 AOT/包与实际 Windows 修复后验收仍待完成。原缺集拒绝错误媒体的通过保留，但归属和跨季业务失败未追认通过。09 快速切线、取流失败、地址候选与完整 18 项继续推进；本样片无音轨，不代替夸克实播或真实数据普通启动。
