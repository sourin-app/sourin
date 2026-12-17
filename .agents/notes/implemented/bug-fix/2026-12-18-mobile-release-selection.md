# Agent Note: 跨平台更新按附件与发布序号选择

Status: implemented

covers: 13a5a3a74 3fee02f8e 69d7cfb3c 9e6d47f2b

## Problem

独立预发布的附件并不覆盖所有平台。按列表位置或压缩包扩展名挑选，会在 macOS 上拿到 Windows 包。

## Decision

延续[关于页更新归属](2026-11-28-windows-about-update-route.md)。更新先匹配系统和 ABI，再比较可安装的版本。macOS 优先 DMG，ZIP 必须具备独立平台标记。未知平台和 iOS 不下载。Android 经系统浏览器打开兼容附件并反馈失败。

## Alternatives considered

按标签文本排序会把 rc10 排在 rc9 前面。已知平台前缀只影响分发，候选序号按数字比较，正式版本优先。

## Consequences

更新逻辑、偏好、界面与回环下载共 86 项通过。新的平台须明确配置附件选择规则。
