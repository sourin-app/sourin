# Agent Note: Windows JS 两种编辑模式的草稿实测

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)10、12；[全文保存与源位置](../bug-fix/2026-11-24-js-save-full-text-and-source-position.md)。

## Problem

已通过的全文保存、重开、取消不写与排序不重复；当前v32仍需实际验证源码和链接来回切换时各自草稿保留。

## Decision

复用已授权的独立测试资料及凭据namespace，在非输入Windows桌面运行匹配源码的v32。测试只在原编辑弹窗修改两份草稿、来回切换并读回；不点保存。产品源码和包未改。

## Verification

`w24-js-modes-v32-r4`完成18个原生步骤：源码输入→链接输入→源码读回完全一致，链接再次读回完全一致，选择态和实际900×600截图相符。关闭触发原“放弃未保存的修改”确认；后续按窗口原Ask/Quit正常退出，未提交草稿。原PID18196自然exit0、Job连续8.013秒共147次零成员观察，测试插件字节不变，无宿主输入或个人资料写入。

前三次启动失败原件保留：旧测试资料在第二屏的125%缩放位置导致截图尺寸守卫拒绝；只删除该隔离资料的记忆窗口位置后，后两次在模块路径读取返回`MODULE_PATH_NATIVE_ERROR:6`。守卫后继只在原进程存活、同一Job、完整新模块清单中原模块已经消失时容许有界重读；真无效进程句柄、仍在清单、外部Job、截断及枚举失败均拒绝。8项工具资格检查通过；本次实际启动未触发该重试分支，因此不宣称原生消失分支已经实际复现通过。初版生成工具的GBK解码失败也保留，后继显式UTF-8。

证据根`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`；汇总`windows-js-mode-drafts-v32.json`，工具资格`test_module_observer_v3.py`及`module-observer-v3-preparation.json`，原生结果在相邻`smoke-runs/w24-js-modes-v32-r4`。

## Alternatives considered

仅看高亮切换不能证明两份草稿保留；因此读取完整输入值并与各自预期逐字比较。没有放宽窗口、进程身份或模块完整性守卫，也没有重测已通过的源码保存链。

## Consequences

两方向草稿保留取得当前Windows包实际通过。后继 `w24-js-link-save-v32` 与 `w24-js-link-reopen-v32` 已完成旧交互的链接保存和新进程默认链接模式读回；两次自然 exit0，Job 分别连续 8.032 / 8.031 秒无成员，汇总 `windows-js-link-legacy-v32.json`。用户随后要求独立字段和持久化选择，这些历史通过不代表新需求完成；新需求见 [独立字段计划](../../proposed/feature/2026-11-25-plugin-separate-fields.md)。10和18项整体保持开放。
