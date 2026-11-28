# Windows 弹幕设置动画期间连续切换

Status: implemented; packaged Windows interruption sequence passed

Relations: 补充[连续页签与无动画偏好](2026-11-27-windows-danmaku-tab-runtime.md)，对应[Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)16。

## Problem

v119/v122原动作间隔长于180毫秒，未覆盖动画未结束时再次切换。逐次遍历整棵无障碍树本身花费较长时间，无法用已有结果证明这一边界。

## Decision

验收工具先完整观察弹窗，定位标题与三个原页签；每次动作前重新读取这些控件当前名称、角色、可用性、位置及所属窗口，动作后读取真实选中状态。保留进程身份、非激活窗口、桌面租约和退出守卫，最后重新读完整树。缩小读取范围，没有修改产品动画时长、源码、鼠标、键盘或焦点。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

- `interrupt-tabs-helper-v184/result.json`：既有身份/资格/正文预算/记录对照全部通过。实际使用当前v89和同一隔离资料、凭据命名空间。
- `danmaku-rapid-tabs-actual-v184/result.json`：原“高级→显示→弹幕来源”连续4轮，共12次动作。QPC实测相邻间隔57.702–110.138毫秒，11段均小于原180毫秒动画，选中状态每次实际更新。
- 同步24张被动采样均有内容，最少94种颜色；已查看整张联系图，包含切换中间画面与稳定后的来源页。采样不能证明每一帧，也不作为普通桌面帧率结论。
- 后续只读像素记录`indicator-pixel-observation.json`补充前六张原采样的蓝色指示条位置：第258行左边界依次470、393、389、305、172、335，实际有中间移动画面，不只读取页签选中值。没有重新操作页面，也未扩展为全帧或普通桌面性能结论。
- 原关闭后暂停位置仍59秒；切换开始后没有新增服务请求。13步、原Ask/Quit自然exit0、Job零成员8.005秒，七表恢复、20个配置/插件文件递归逐字恢复，插件字节不变。
- 845个当前产品输入、67个运行成员及ZIP逐SHA匹配v89；夹具自然退出。没有宿主输入、桌面切换或个人资料修改。

## Consequences

动画期间连续切换的实际边界补齐。Windows系统减少动画仍需独立系统环境验收，不用应用自身“无动画”偏好替代；完整16及最终普通启动交付继续开放。已完成的输入草稿和保存场景不重跑。
