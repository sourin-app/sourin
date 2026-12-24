# Agent Note: Windows 滚轮之后的剧集键盘焦点

Status: implemented

## Problem

历史状态说明：源码修复与58项回归通过，候选明暗窗口后继待验。

关联 Windows 合并计划15/18，接续[键盘归属](2026-11-29-windows-sidebar-keyboard-ownership.md)。证据根为外置 `windows-feedback-20261124-v1`。

v109/v300在真实900×600浅色窗口用Tab进入第1集后Enter，正确从第2集切到第1集，未触发全屏；暂停134秒后滚轮到19～23集，固定头部保持。随后Tab停在屏幕外的第18集，Enter确实播放a18但此时才滚入。截图019/020及日志共同确认焦点可见性失败，`guest-v1/sidebar-v300-result.json`保持false。深色及实际ShiftTab尚未完成。

默认Tab使用单方向keepVisibleAtEnd；鼠标已经滚过目标时不会往回滚。剧集按钮获得键盘焦点时现在复用独立选集控制器，将屏幕外按钮立即滚入；已可见时不动，不自动播放，不移动固定头部。原播放身份变化仍走原动画滚动。

- `sidebar-focus-red-v301-r2`：明暗两项业务RED，焦点顶部-48而视口顶部228。首轮测试finder失败单独保留。
- `sidebar-focus-green-v301`和`r2`：初次修复位置和跨焦点组方案均未解决，两轮失败保留；最终`r3`的12项目录场景全部通过。
- `sidebar-focus-controls-v301-final`：46项通过，含滚轮后Tab、Tab再ShiftTab保持可见位置、Enter只选一次、长列表按需创建、远处当前集、方向导航和独立滚动。此前43过3失败保留；三条源码字符串检查更新了方法签名/原转发路径，仍检查实际滚动调用及仅使用_epsCtrl。其中两条为此前已确认的旧失败。
- `sidebar-focus-native-v301`：真实MediaPage的12项页面场景通过，含Enter/Space/小键盘Enter、视频快捷键、全屏Esc、详情State和9种窗口布局；媒体打开及账号网络按原组件夹具禁用。
- `sidebar-focus-analysis-v301`：前后2条既有诊断，无新增。

v300原X关闭，cmd212尚未退出、cmd214确认exit0。cmd215数据库完整性通过；收藏、平台历史、同步和片头片尾两表摘要保持，进度/历史按播放变化。fixture自然exit0，system主题和系统动画On。播放时两次恢复宽度拖动只到937×600，未达到1280×800，后继需要恢复；未声称窗口恢复。guest已暂停，测试/构建/GUI继续串行。

本轮fixture将500个剧集地址映射到两份合成无音轨视频，只用于身份和控制测试；不代表500份不同媒体、夸克或声音验收。完整15/18及02/07/14继续开放。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
