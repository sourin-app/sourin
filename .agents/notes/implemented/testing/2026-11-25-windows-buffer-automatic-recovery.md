# Agent Note: Windows 短暂缓冲后的自动恢复

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)04、14；接续[停滞终态与原重试](2026-11-25-windows-buffer-stall-retry.md)。

## Problem

此前已经实际验证长时间无进展后的终态和点击重试，但还没有证明短暂断流恢复时，原连接能继续播放并自动清掉缓冲遮罩。

## Decision

沿用匹配源码的 v37 Windows 包和既有合格媒体，使用新的隔离资料及独立凭据命名空间。服务发送前 24 秒媒体后只传 TS 空填充，再放行同一连接中的剩余真实媒体。原页面不点击重试、不重新打开媒体、不注入播放状态。

## Verification

`w24-buffer-recovery-v37-r1` 实际先播放到 7.292 秒，随后画面停在 23.750 秒并显示“正在缓冲／缓冲读数 100%”。前段发出后约 70.12 秒，服务放行原连接剩余媒体；后继截图画面到 33.292 秒，遮罩消失。原播放画面按钮暂停于 01:21，实际帧为 81.583 秒，退出后的 SQLite 同集历史为 81 秒。

完整请求记录只有一次媒体 GET、一次原生 open，共传出 216717940 字节真实媒体。空填充期间真实媒体字节不增加；放行前没有达到应用无进展终态。本轮接受的是超时前自动恢复，不把它解释为终态后的迟到结果可以撤销失败。

六个业务步骤、原 Ask/Quit 自然 exit 0、150 次 Job 零成员及连续 8.046 秒排空通过。服务自然结束，SQLite 只读 backup 含 WAL，840 产品源文件、67 运行包成员和 ZIP 哈希相符。汇总及原图、请求、日志和库：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/buffer-recovery-actual-v37/result.json`。

## Alternatives considered

重新点击重试会建立新 open，不能回答原连接是否自行恢复。仅观察缓冲百分比也不能证明画面继续，故同时核对帧内时间、原生 open 和历史落盘。

## Consequences

04/14 的短暂缓冲自动恢复实际通过，无产品改动、宿主输入或个人资料写入。其他恢复边界、请求归属、键盘/底栏操作及完整 18 项继续；本样片无音轨，不作为夸克声音验收。
