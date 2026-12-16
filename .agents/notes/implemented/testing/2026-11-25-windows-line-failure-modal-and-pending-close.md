# Agent Note: Windows 取流失败与播放器线路面板恢复

Status: implemented

日期：2026-11-25

## Problem

[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 09 的取流失败归属和播放器自身线路入口仍缺实际媒体证据。[缺集与中文季号后继](../bug-fix/2026-11-25-windows-line-season-and-error-context.md)已通过；本次复用其 v12 包，未改产品源码。

## Decision

使用 fresh 隔离资料 `w24-line-failure-v14`、加载核心前的唯一凭据命名空间，以及已授权独立 Windows desktop。新本机夹具 A 两集、B 按第 2/1/3 集返回；B 的实际媒体请求在返回 HTTP headers 前关闭连接。取流、错误与换线均由原页面入口触发，不修改播放器状态。宿主持续锁屏，没有鼠标、键盘、焦点、桌面切换或窗口恢复操作。

## Verification

`w24-line-failure-v15-r1` 原首页作品卡片先实际播放 A 第 1 集；原 B 按钮选择同一第 1 集，实际 `/b-one.mp4` 请求一次遭到夹具断连，本地代理返回 502。原生打开尝试后约 0.04 秒给明确终态：“这一条流取不到 / 播放服务/网络问题”，上下文正确为 B 第 1 集，提供原“重试”和“线路”按钮；没有把它说成登录失败或笼统源退役。

点击错误页原“线路”按钮，实际打开播放器选集/线路面板；通过该面板原 A 按钮切回同一 A 第 1 集，原生重新打开正确 A 缓存身份，156 ms 后首帧。日志实际续播请求 30 秒；后续图中媒体时间 85.500 秒，错误消失，最终只读库快照保存 A 第 1 集 115 秒。没有把缓存取流称为此次新的 A 上游取流。

保留两个未通过/待修点：

- 原面板“关闭” grouping/role20 的 MSAA 调用返回 S_OK，但下一次真实图与树仍有面板，关闭没有通过。没有宣称面板已关闭或画面无遮挡，也没有据此认定普通鼠标点击关闭失败；需继续追这条无障碍路径。
- B 原始剧集标题顺序为第 2/1/3 集，详情栏正确；播放器面板格子和无障碍 label 仅按数组序号显示 1/2/3，当前第 1 集高亮在标为 2 的格子。`episode_panel.dart:_cell` 确实使用 `i+1`，源标题展示归入 15 的后继工作，不误判成实际播放了另一集。

11 个工具步骤均被原调用门禁接受；关闭步骤的实际结果单独 false，不能将工具动作计数等同完整业务通过。观察失败后只执行原 Ask/Quit，app/driver exit 0、Job 零成员、wrapper 完成，1170 次宿主锁定观察，无强制清理。三张实际图已查看，原 API/媒体记录、日志与含 WAL 的只读 SQLite backup 保留。

汇总 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-line-failure-and-modal-v15.json`，SHA256 `6F4233A43F1C07E05F9A8ECC1F5CD24DBBFBDCB65FBC457A0DAC8B17A104B48B`。总 passed=false；`failureAndPlayerModalRecoveryAccepted=true`，`modalCloseAccepted=false`。

## Consequences

09 的实际媒体失败终态/归属、播放器面板原线路入口切回正确媒体和续播子项通过。面板关闭和源标题显示继续修复；09 快速 A→B→C 与解析地址候选入口、其余 18 项矩阵及真实数据普通启动未完成。本包候选 ZIP 与产品源码逐 SHA 匹配；不 push、不发布，不测试 Android/TV，无音轨媒体不代替夸克或声音验收。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
