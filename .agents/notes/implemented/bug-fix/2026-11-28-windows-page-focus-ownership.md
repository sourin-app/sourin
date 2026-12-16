# Agent Note: Windows 页面延后焦点归属

Status: implemented

## Problem

日期：2026-11-28

关系：[Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)15、18；接续[v249实际键盘与系统动画](../testing/2026-11-28-windows-guest-keyboard-motion.md)。

v102真实Windows动画预览页先收到容器焦点，稍后自动焦点移到窗口最小化按钮；Esc到达Dart但没有返回。标题栏位于Navigator之外，旧全局候选排序会优先选几何位置更高的窗口按钮。旧页面已经被遮挡后，其延后回调也仍可能运行。

自动选焦点现在绑定发起任务的路由；回调执行时该路由必须仍是当前路由。子页面的候选限制在该页面中，首路由保留原标题栏启动行为，用户已选中的叶子焦点保持。PopupRoute交由既有弹窗焦点作用域处理，避免自动选中按钮改变Tab/Shift+Tab取消顺序。没有更改键盘返回、退出动作或系统窗口激活策略。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `preview-escape-actual-v249`：真实业务false与日志、截图保留；原X自然退出0，七表内容一致。
- `preview-escape-red-v250-r5`：真实SourinApp→设置→动画预览，在页面容器焦点后调用生产延后选焦点逻辑；动画开关两种状态均RED。普通pump时序未复现的首轮和r3、缺导入的r2、强制起点的r4均保留，不当作最终通过证据。
- 中间修法改变弹窗焦点/取消顺序，或影响启动标题栏焦点，已撤回；`preview-escape-green-v250*`、`preview-focus-local-fix-v250`、`preview-focus-observer-v250`及`preview-focus-final-regression-v250`原失败保留。`preview-focus-baseline-dialogs-v250`确认修改前连续弹窗通过。
- `preview-focus-final-regression-v250-r2`：39项通过，覆盖动画开关下预览Esc、重复关闭弹窗、信息弹窗、方向键、路由返回、标题栏明暗/hover、启动焦点及Enter/遥控激活。测试为隔离资料和命名空间。
- `preview-focus-final-red-v250-r2`以最终测试对修改前源码再次确认两项业务RED，结束后源码精确恢复；前一版仅重放observer时序未能报红，原记录保留。`preview-focus-analysis-v250`基线与当前各2个既有诊断，无新增；补丁空白检查通过。

v103候选包已包含新AOT，851个源码输入和67个运行文件核对通过；与v102相比产品源码仅`spatial_nav.dart`、包内仅`data/app.so`变化。ZIP SHA256为`792C672C3729E8772F264569191C005483973D0624372452B9F1987661F74F51`。

v250真实Windows PID2304在系统动画开启时，预览页返回按钮获得焦点，原Esc返回设置；`preview-escape-actual-v250/result.json`为该范围通过。关闭系统动画后发现独立的旧帧停留问题，详见[实际记录](../testing/2026-11-28-windows-v103-motion-stale-frame.md)。整包实际验收不通过，完整15/16/18保持开放。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
