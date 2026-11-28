# 换源失败保留当前剧集和进度

日期：2026-11-28。接手对话：01a20b19-81ed-7093-9e87-56541f37eb94。范围：Windows 合并计划14；整项仍开放。

关联并补充[播放器换源后同步右侧详情](2026-11-28-windows-player-source-sidebar.md)：前篇覆盖成功后同步，本篇补解析失败前不提前采用新状态，保留前篇已有证据。

## 问题与修复

v97 的实际失败记录 `sidebar-resolve-actual-v237` 暴露了身份不一致：新源没有可播放地址，源名称仍旧，但播放器已替换剧集、线路并清零进度。补充组件断言在修改前真实失败：期望旧 `episode-1`，实际 `new-1`。

新源的目录、续播位置和记录迁移现在作为待采用数据保留。解析请求从新目录取得集ID、线路、标题和线路内序号，不借用旧源字段。取得可播放地址且请求仍有效后，先等待记录迁移，再一起采用新身份、目录、进度和详情快照。解析失败、空地址或被后一次请求淘汰时，保留原状态；原重试保留同一个新源目标。记录迁移失败仍允许播放，取消则不能继续采用新源。

## 验证

证据根目录：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `takeover-source-atomic-red-v238-r2`：旧代码业务断言失败。首轮测试类型错误保留于 `takeover-source-atomic-red-v238`，不算业务RED。
- `takeover-source-atomic-native-v238-r3`：10个换源/迁移/续播场景及6个配置往返场景通过。使用真实 NativePlayer，纹理与最终 open 仍由测试适配；不代表真实视频解码。
- `takeover-source-atomic-adjacent-v238-r2`：5个既有接线检查和27个播放等待状态检查通过。旧t77的三个文字位置断言被实际行为检查替代，覆盖迁移等待、迁移失败和0/3/4秒续播边界；未将删除断言视为验证。
- `takeover-source-atomic-transition-v238-r2`：29个无目录进度、显示进度与seek场景通过。两个旧用例原先要求尚未成功的换源提前清零，已按保留旧状态的新行为修订；旧续播等待任务仍不得发出seek。
- 共77个上述检查通过。扩展线路文件另有10个失败，`takeover-source-atomic-transition-baseline-v238` 使用修改前HEAD的播放器原文重跑，复现相同10个用例；当前改动已逐字节恢复。相关失败没有算通过。
- `takeover-source-atomic-analysis-v238-r2` 对比冻结的v97源码：静态诊断无新增。`git diff --check` 通过。

新Windows包及实际失败后原重试验收将在完成后追加。完整14/15/18未完成，无推送或正式发布。
