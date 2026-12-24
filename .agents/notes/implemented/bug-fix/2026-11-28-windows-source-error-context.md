# Agent Note: 换源失败提示指向正在尝试的新源

Status: implemented

日期：2026-11-28。关联并补充[换源失败保留当前剧集和进度](2026-11-28-windows-source-switch-atomic-state.md)，对应 Windows 合并计划14。

新源解析失败时，播放器应保留旧视频，但错误卡应说明失败的是新源。v98 实际验收暴露错误卡仍显示旧作品、旧集和旧线路；新增真实页面文字断言在旧代码上失败，原记录保留。

`_resolveAndPlay` 现在从待采用的新源详情和解析请求生成错误上下文，包含作品名、剧集名与线路。它只更新本次尝试的说明，不提前替换当前视频状态；原重试仍携带相同目标，新一次尝试继续淘汰旧回调。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `takeover-error-context-red-v239`：原空地址场景找不到新源上下文，业务失败保留。
- `takeover-error-context-native-v239`：16个换源/配置场景通过。空地址与异常均检查实际渲染的新源文字，同时保留原剧集/进度、原按钮重试、配置往返和迟到请求断言。
- `takeover-error-context-analysis-v239`：冻结v98与当前均28条诊断，无新增。`git diff --check`通过。

组件测试的媒体open由适配器控制，不能代替实际视频验收。

## Problem

本篇历史笔记的背景与问题见下文各节。

## v99实际后继

产品提交`dccd070742d0df63d5c0e91e971542127c08649a`。849个冻结源码输入、67个运行成员与ZIP逐项一致，只有app.so相对v98改变。包`Sourin-Windows-v99-candidate-20261128.zip`，49,324,701字节，SHA256 `0E26E256CE23760F256B8D5FF80F588FA66FE4CA2326CBAFBA6E99FFE065394C`。

`source-error-context-actual-v239/result.json`通过。实际16步中，旧源A第2集暂停61秒，新源B返回空地址后，错误卡明确显示新作品名、第2集、B；右侧仍保留旧A两集与第2集高亮，视频烧录时间61秒。原“重试”请求B第2集，960×540真实首帧从61秒续播，侧栏更新为完整3/2/1集，第2集高亮。最终两次暂停均111秒，画面逐像素相同，SQLite保存111秒。请求顺序a2/A→b2/B→b2/B，只有一次新源详情、两次native open。错误和暂停截图已查看。

原Ask/Quit自然exit0，Job零持续8.049秒；七张表、20个原文件完整恢复，临时插件归档移除，HTTP夹具正常结束。未使用宿主输入或切换桌面。本轮媒体无音轨，未计声音验收；完整14及18项计划继续。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
