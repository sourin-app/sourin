# 换源失败提示指向正在尝试的新源

日期：2026-11-28。关联并补充[换源失败保留当前剧集和进度](2026-11-28-windows-source-switch-atomic-state.md)，对应 Windows 合并计划14。

新源解析失败时，播放器应保留旧视频，但错误卡应说明失败的是新源。v98 实际验收暴露错误卡仍显示旧作品、旧集和旧线路；新增真实页面文字断言在旧代码上失败，原记录保留。

`_resolveAndPlay` 现在从待采用的新源详情和解析请求生成错误上下文，包含作品名、剧集名与线路。它只更新本次尝试的说明，不提前替换当前视频状态；原重试仍携带相同目标，新一次尝试继续淘汰旧回调。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `takeover-error-context-red-v239`：原空地址场景找不到新源上下文，业务失败保留。
- `takeover-error-context-native-v239`：16个换源/配置场景通过。空地址与异常均检查实际渲染的新源文字，同时保留原剧集/进度、原按钮重试、配置往返和迟到请求断言。
- `takeover-error-context-analysis-v239`：冻结v98与当前均28条诊断，无新增。`git diff --check`通过。

组件测试的媒体open由适配器控制，不能代替实际视频验收。新包实际错误卡/原重试后继待验，完整14和18项计划仍开放。
