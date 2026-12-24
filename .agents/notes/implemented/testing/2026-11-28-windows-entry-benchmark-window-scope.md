# Agent Note: Windows播放入口性能采样与窗口范围读取

Status: implemented

## Problem

日期：2026-11-28。关联[进入播放前等待页](../bug-fix/2026-11-28-windows-playback-entry-wait.md)和Windows合并计划07/15/18。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

`entry-benchmark-v252-old-1/result.json`：旧v100diag包短列表5次进入（1次冷进程、4次热进入）实际播放通过。5次native open及960×540画面，目录2集；正常退出0、Job零8.050秒，七表及20份测试文件全部恢复。页面构建35.2–46.7ms，转场完成290.3–330.6ms。均为阶段计时，未测精确首个可见视频帧或键盘可用时刻；affinity0xc000/BelowNormal的私有桌面结果不算普通性能验收。

`entry-benchmark-v252-old-2/result.json`：500集首轮false。MSAA完整树到1000节点截断，helper返回22，driver拒收后强制清理。旧失败不改写成正常退出；独立恢复脚本确认产品已停止，保存变更后恢复七表和20份资料文件。仅有一次入口的残缺时序，不作为完整比较。

`viewport-semantic-v253/result.json`：两份专用测试helper各增加窗口范围遍历。窗口外按钮本身仍保留，只有其不能操作的子内容不展开，输出明确标记`treeScope=window-intersecting-button-descendants`和省略分支数。相交按钮、未知/无效几何、非按钮容器仍完整展开。1000节点、32层、15秒、进程身份、桌面租约、非前台和输入限制均保持。14组无窗口控制通过；新driver仅替换两份helper路径，配套hash重新绑定，产品源码没有改变。

`entry-benchmark-v253-old-2/result.json`：旧包500集后继五次全部完成，31步、5次native open及960×540首帧，正常exit0、Job零8.039秒，七表/20文件恢复。首次截图`entry-01-playing.png`显示500集、第2集高亮和长名换行；读取534节点，省略492个窗口外按钮子分支。mediaBuilt约34.0–50.5ms，routeInteractive约413.4–501.5ms；五次UI最大帧分别234.4/224.8/261.7/257.5/208.0ms。阶段定义与资源限制同上，不算普通条件验收。

`entry-benchmark-v253-new-2/result.json`：v103同条件轮次false。首次进入/暂停/返回完成；第二次进入的树读取在节点277的get_accName期间达到helper截止时间，守卫拒收并强制清理，无清理错误。两次媒体open/首帧不能替代五次整轮通过。失败恢复脚本保存变化后核对七表/20文件全部恢复；不能记成正常退出。没有放宽时间、节点或输入限制。

`detail-large-catalogue-red-v254/result.json`：真实DetailPage在360×900侧栏创建了500个按钮，少于80个的有界构建断言失败；明暗两项远距离当前集跟随通过。此证据对应长列表产品构建负担，不以测试工具失败本身作为产品修复依据。后继优化及实际对比继续，07/15/18保持开放。声音不属于无音轨合成样本的覆盖范围。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
