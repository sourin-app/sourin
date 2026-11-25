# Agent Note: Windows 播放地址切换保留进度

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第 09 项；接续[连续线路切换](../testing/2026-11-25-windows-rapid-line-late-response.md)，本次覆盖同一剧集的解析地址候选。

## Problem

v36 实际 Windows 在候选甲播放到 55 秒后暂停，通过原“清晰度”菜单选择候选乙。新媒体确实打开，但画面从头开始，后继截图仅 7.958 秒和 30.458 秒。菜单调用 `_startPlayback` 前没有保存当前位置，原生 open 把位置归零。

## Decision

清晰度菜单、底栏候选选择和线路抽屉统一调用候选选择方法。点播换地址前保存待恢复位置；已有尚未完成的续播目标优先于原生暂时归零的位置。随后沿用原来的打开、时长就绪后 seek 和旧请求代次检查。直播继续走原来没有点播续播目标的路径。

## Verification

原实际运行 `w24-candidates-v36-r1` 的九步原动作与正常退出通过，产品续播结果单独 false。55 秒暂停与切换后另一画面的两个低时间截图、实际候选数 2、两个原生 open、退出后数据库以及修复前源码保存在 `windows-feedback-20261124-v1/candidate-actual-red-v36/`；没有把工具成功算作产品通过。

Windows 页面回归先出现两项 RED：清晰度和底栏流选择都得到 null 续播目标，预期为 55 秒。修复后同文件 11 项通过，包含保留未完成 95 秒目标及旧候选迟到成功/失败不覆盖新选择。相邻续播元数据、重试 seek 代次、直播选择归属和会话切换共 44 项通过。

原始测试：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/candidate-position-red-v37`、`candidate-position-green-v37`、`candidate-position-adjacent-v37`。它们使用隔离资料与独立凭据命名空间；只运行 Windows。组件替代最后 native open，不代表实际解码续播通过。

匹配源码 `ebe8625` 的 v37 新 AOT/Windows 包已实际通过原候选菜单后继。`w24-candidates-v37-r1` 从既有隔离历史进入，候选甲暂停于 02:01，选择候选乙后实际打开另一媒体 `/c-one.mp4`，继续播放并暂停于 02:57；菜单标记乙选中。画面计数每 120 秒循环一次，绝对位置同时由原播放器时间和退出后的 SQLite 177 秒核对，不能只按画内计数判断。

13 个业务步骤、原 Ask/Quit 自然 exit 0、147 次 Job 零成员和连续 8.003 秒排空通过。SQLite 使用只读连接及 backup 连同 WAL 内容取证，仅一条同集历史，position=177、duration=600、finished=0。840 个产品源文件、67 个运行包成员和 ZIP 每个文件逐 SHA 核对通过。媒体服务自然退出，没有宿主输入或个人资料写入。

汇总：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-candidate-position-v37.json`。首次收尾审计把种子内存字符串的 LF 哈希与 Windows 写入的 CRLF 文件哈希直接比较，断言失败记录保留；后继明确核对 CRLF 字节形式和逐字文本一致，不修改插件、不重跑产品。该审计失败不伪装为播放失败或产品通过依据。

## Alternatives considered

在所有 `_startPlayback` 调用里保留位置会把新剧集、初次加载与主动换地址混在一起。因此只在原用户候选选择入口保存当前集位置，并复用现有续播流程。

## Consequences

修复同一集更换清晰度或播放地址后从头播放的问题。源码、55 项回归及 v37 实际 Windows 后继通过。09 其余要求继续按既有证据核对；完整 18 项及真实资料普通启动未完成，原 v36 失败证据不改写。
