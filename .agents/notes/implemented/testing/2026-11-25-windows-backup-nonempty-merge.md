# Agent Note: Windows 非空备份取消、损坏包与确认合并

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)05；[干净系统冷启动](2026-11-25-windows-guest-cold-start.md)。仅确认以下实际范围，WebDAV 已配置与初始化失败仍继续。

## Problem

本篇历史笔记的背景与问题见下文各节。

## Decision

沿用后台 Windows10 专用账号、原隔离资料和唯一 namespace。固定无凭据 ZIP 含进度、历史、片头片尾各一条，使用产品系统选择器、预览、取消和确认导入入口。没有修改个人资料或向宿主注入输入。

## Verification

v30 新 AOT 构建 exit0，838 个源码输入与 repo 匹配，67 个包成员在 guest 逐字节核对。ZIP SHA256 `F5DF10ED9F6AA5111E8CF81F09310F1DE84FD0B9C93A54CBE05F0057AAB407C7`，相对 v29 仅 app.so 变化。

`windows-guest-backup-cancel-damaged-v30.json`：备份初始页未选文件与云盘未配置无 null 错误；损坏 ZIP 显示明确无效 ZIP / EOCD 错误；非空预览识别三类各一条，原取消后自然退出0，业务库全零且11个稳定文件 SHA 不变。正常健康记录和首页缓存允许随请求变化，不声称整个资料字节不变。

`windows-guest-backup-merge-v30.json`：新 PID3872 原确认导入显示完成，三类各一条；原 X 按已记住 quit 自然退出0。只读 SQLite integrity ok。按真实表列序构造期望行并核对完整 SHA，确认作品/剧集身份、123秒进度、900秒时长、10–20秒片头、800–850秒片尾、自动跳过和时间戳均完全一致；其余业务表为零，原插件和源配置等8个文件不变。后继新 PID1524 设置页显示一个作品已配置；托盘退出后全部业务表行摘要不变。

截图、原回执与SHA位于 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。备份合并实测使用无凭据夹具，不能称为最终真实数据普通启动。

## Consequences

05 的本地初始、文件选择取消、合法非空预览取消、损坏包及确认合并均已取得实际 Windows 证据。WebDAV 已配置/初始化失败继续，05和18项整体不提前关闭。v30 后发现关闭选项显示不同步，详见[后继修复](../bug-fix/2026-11-25-windows-close-choice-live-state.md)，因此 v30 仍为候选。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
