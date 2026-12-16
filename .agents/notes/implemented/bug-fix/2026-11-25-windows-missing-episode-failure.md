# Agent Note: Windows 缺集提示与重试出口

Status: implemented

日期：2026-11-25

## Problem

[总源线路恢复实测](2026-11-25-windows-default-catalogue-line-recovery.md)已通过恢复，但 v16 真实 A 缺第3集仍显示“播放失败／说不清是哪一侧”和“重试”。目录已知没有匹配集，尚未发起该线路取流，未知归因与重复重试都会误导。

## Decision

目录匹配拒绝直接设置 `missing_episode` 类型；请求构造中的同一拒绝也抛出带该类型的已有核心异常。共用归类器消费明确类型，显示“这条线路没有当前集／线路目录”，建议切线路或选择其他集，`canRetry=false`。不靠源返回的相似文案猜缺集，不把目录不匹配推给播放器或源解析故障。

## Verification

外置证据根目录：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `missing-episode-red-v20` 未启用 native-media 跳过用例，未跑业务，保留失败准备记录；后继 `missing-episode-red-v20-r2` 真实原 PlayerPage 断言缺集标题不存在，RED 保留。
- `missing-episode-green-v20` 首次产品修复后旧测试正文定位误将新标题一起计入，另一测试误假设无候选分类为 unknown，保持 false。修正两个测试断言，没有因此修改产品。
- `missing-episode-green-v20-r2` 的3个 Windows 原播放器用例与2个分类用例，共5 passed；不跑同文件其他模式。
- `missing-episode-adjacent-v20` 的归属全表、实际徽标组件及净化/归因相邻37项通过。

所有实际测试在加载前设置专用资料与唯一凭据命名空间，串行完成。首次生成脚本的 PowerShell 引号准备错误未运行产品，改用保存的脚本后接续。JS 全文/重开/取消与排序未重测。

## Consequences

### v17 AOT 实际后继

`w24-panel-v20-r1` 实际17业务步和1572次宿主锁定观察通过。原详情从 B 第3集切缺集 A，真实截图和树均显示“这条线路没有当前集／线路目录”，正文归属 A，未知原因和重试按钮消失；从原线路入口回 B，面板与详情都选 B 第3集，原关闭后媒体仍推进到91.625秒。四张实际截图已查看。

app/driver 原 Ask/Quit 自然 exit 0，Job 零成员，夹具自然结束。退出后只读 SQLite backup 的 B 第3集标题/非零历史与实际 TWO 媒体响应共同通过，汇总 `windows-missing-episode-v20.json` 的 `knownMissingEpisodeLabelAccurate` 为 true。836产品文件和59包文件逐 SHA 相符，仅新界面 AOT 改变。

候选 v16 ZIP 字节与此前失败证据保留。完整09/18项及最终真实数据普通启动仍开放；只测试 Windows，不 push/发布，不派子代理。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
