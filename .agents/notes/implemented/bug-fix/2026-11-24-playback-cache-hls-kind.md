# Agent Note: 缓存分类跟随实际 HLS 地址

Status: implemented

## Problem

保留的随机夸克样本 `random-quark-samples-v3/result.json` 中，两个作品返回实际 `media.m3u8` 地址与 playlistTotalMs，kind 却为 mp4。播放器原缓存入口只按 kind 选择 range_file，原生 HLS observe_playlist 仅接收 vod_hls，因而不会把这些清单与分片作为 HLS 缓存。明确的 HLS MIME 类型也未进入缓存分支。

这证明缓存分类不一致，不能据此认定用户夸克在线播放失败的全部根因。该样本没有证明真实首帧、声音或播放时间推进；合并计划 02 的实际播放仍未完成。

## Decision

`PlayerPage` 在缓存注册之前复用已有 `playerStreamIsHls(kind, url)`，同时识别明确的 HLS 类型与地址路径的 m3u8 后缀。HLS 使用 vod_hls；其余明确 mp4 仍使用 range_file；查询参数中的 m3u8 不改变 MP4 分类。复用现有判据，不增加取流前网络探测。

直播、DRM、内容/集/线路身份与 variant 规则继续由原分支守卫处理，原生缓存继续验证实际响应。媒体 URL 与请求头按原路径传递，缓存注册拒绝时仍能使用原始媒体地址。

## Alternatives considered

- 全局把 mp4 改成 hls 会误判真实 MP4。
- 为缓存分类再发请求会增加进入播放页和首帧前等待；当前已有 URL/类型判据可复用。

## Consequences

- 上游误标 mp4 的 HLS 不再按整文件缓存处理，明确 HLS MIME 也走分片缓存路径。
- 本次 Dart 产品源码改变，需要后继匹配 AOT；v8 包不能代表该修复。
- 实际 HLS 落盘、离线读回与夸克首帧仍按计划单独验证。

## Verification

新增三项走真实挂载 PlayerPage 的 load 入口、原缓存注册及最终 native-open observer 的回归：夸克形态 HLS 标成 mp4、HLS MIME 的无后缀地址、查询中含 m3u8 的真实 MP4。修复前前两项失败、后一项通过，原件在 `cache-kind-red-v1`；修复后三项通过，记录在 `cache-kind-green-v1`。测试初始化真实 Windows libmpv，但视频通道和最终 open 使用观察器，证明生产入口的注册类型、URL、请求头和一次打开顺序，不证明媒体首帧或真实上游解码。

原 load/reload 缓存未命中的两项相邻回归通过，记录在 `cache-kind-adjacent-v1`。当前两文件与冻结 v8 产品源码的分析均 exit 1、各 30 条诊断；保留完整消息、严重度、文件与诊断代码，只归一化冻结路径和变动行号后逐条多重集相同，没有新增诊断。比较记录为 `cache-kind-analysis-comparison-v1.json`，不能记作静态分析零警告通过。

外置证据根目录：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。补充[持久缓存计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 11，涉及 02 的候选媒体形态；已通过的 JS 保存、重开、取消不写和排序没有重复测试。
