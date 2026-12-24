# Agent Note: 独立 Windows 普通启动焦点与窗口按钮

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)18；[关闭选择同步](../bug-fix/2026-11-25-windows-close-choice-live-state.md)。

## Problem

此前由后台测试进程启动时 Explorer 保持前台，不能证明用户从外壳启动后的默认焦点。宿主锁定期间，使用既有独立 Windows，不操作宿主输入或个人资料。

## Decision

只在已验证的 guest 账号运行原生启动器。启动器验证机器、账号、固定配置摘要及 v31 全部67成员，把产品资料目录和凭据 namespace 指向原隔离资料，然后无参数启动原 sourin_spike.exe。没有调用激活、设置焦点或输入 API；每250ms只读记录前台进程、窗口状态与焦点句柄，持有原子进程直到自然退出。启动器从 guest Explorer 原图标双击打开。

## Verification

源码 e031326 / v31，产品 PID1660。原始日志完整8254字节、未截断；窗口自行成为前台，主窗口可见，任务栏/托盘出现。首页截图216的窗口按钮无默认蓝框；原最大化/还原按钮分别实际显示1440×860与1280×800。第一次Tab将焦点给页面“追更0”，截图219可见焦点环。Alt+F4经原“按上次选择：彻底退出”和回调解绑路径自然exit0，全部所属窗口消失，前台回到Explorer。退出后只读SQLite完整性通过，全部业务行摘要与此前命令34相同。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`；汇总 `windows-guest-ordinary-start-v31.json`，截图213–220，原回执命令37/38，启动器 `ordinary-launch-v31`。命令38中的agent自身appExit属于先前PID4876，PID1660的exit0以持有原句柄的启动器日志为准。

## Consequences

本次补齐普通启动焦点、默认无窗口按钮蓝框、最大化/还原、Tab和Alt+F4子项。未重复之前最小化/任务栏/托盘/重复启动验收。TCG环境时间不用于播放页性能；真实资料普通启动和完整18项仍开放。没有push、发布或派子代理。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
