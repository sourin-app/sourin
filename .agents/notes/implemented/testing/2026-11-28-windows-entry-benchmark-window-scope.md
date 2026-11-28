# Windows播放入口性能采样与窗口范围读取

日期：2026-11-28。关联[进入播放前等待页](../bug-fix/2026-11-28-windows-playback-entry-wait.md)和Windows合并计划07/15/18。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

`entry-benchmark-v252-old-1/result.json`：旧v100diag包短列表5次进入（1次冷进程、4次热进入）实际播放通过。5次native open及960×540画面，目录2集；正常退出0、Job零8.050秒，七表及20份测试文件全部恢复。页面构建35.2–46.7ms，转场完成290.3–330.6ms。均为阶段计时，未测精确首个可见视频帧或键盘可用时刻；affinity0xc000/BelowNormal的私有桌面结果不算普通性能验收。

`entry-benchmark-v252-old-2/result.json`：500集首轮false。MSAA完整树到1000节点截断，helper返回22，driver拒收后强制清理。旧失败不改写成正常退出；独立恢复脚本确认产品已停止，保存变更后恢复七表和20份资料文件。仅有一次入口的残缺时序，不作为完整比较。

`viewport-semantic-v253/result.json`：两份专用测试helper各增加窗口范围遍历。窗口外按钮本身仍保留，只有其不能操作的子内容不展开，输出明确标记`treeScope=window-intersecting-button-descendants`和省略分支数。相交按钮、未知/无效几何、非按钮容器仍完整展开。1000节点、32层、15秒、进程身份、桌面租约、非前台和输入限制均保持。14组无窗口控制通过；新driver仅替换两份helper路径，配套hash重新绑定，产品源码没有改变。

v253旧包500集后继进行中：首次实际截图`entry-01-playing.png`显示500集、正常视频与第2集高亮；读取534节点，省略492个窗口外按钮分支。后继尚未全部完成，不能据首轮通过关闭07、15或18。后续新旧对照采用同一窗口范围工具，声音不属于无音轨合成样本的覆盖范围。
