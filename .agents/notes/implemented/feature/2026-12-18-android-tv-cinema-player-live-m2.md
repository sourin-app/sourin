# Agent Note: Android TV 影院首页、详情分组选集与播放/直播遥控重构（M2）

Status: implemented

## Problem

Independent: TV 端首页未默认进入影院布局且海报聚焦后缺少预览联动；无源空态停留在移动端提示不利于遥控配源；聚合详情页长剧集缺少分组选集且部分控件隐藏焦点边框；点播播放页与直播页缺少符合遥控器习惯的阶梯快进、快捷抽屉、防误退、频道双栏抽屉与数字键跳台交互。

## Decision

所有 TV 专属分支均以 `widget.isTv || Device.isTv` 严格隔离，保持桌面与手机端行为不变：

1. **首页与无源引导**：`lib/ui/home_page.dart` 在 TV 未显式写入 `dsh.homeMode` 时默认采用 `HomeLayoutMode.cinema`，无源时展示新建组件 `lib/ui/tv/tv_empty_source_guide.dart`（自动检查/拉起局域网遥控并展示二维码、设备名、地址与配对码）。`lib/ui/widgets/home_cinema_view.dart` 清理 TV 端 `showFocusBorder: false`，增加 350ms 焦点停留防抖联动预览（局部 `ValueNotifier` 更新 Hero 及滚动后的顶部预览条）与 Hero 三枚可聚焦主按钮。
2. **聚合详情页**：`lib/ui/widgets/work_source_detail_page.dart` 在 TV 端启用焦点环与主按钮首焦点保护；剧集数 `> 20` 时按每组 20 集渲染分段 Tab 与大按钮网格，默认定位续看集所在分组并静态展示清晰度与续看标签。
3. **点播与直播遥控状态机**：`lib/ui/player_page.dart` 增加 `TvSeekAccelerator`（`10s → 30s → 60s` 阶梯快进与居中 HUD）、`↓` 呼出选集/线路快捷抽屉、`↑/Menu` 呼出播放设置、`TvBackExitGuard`（分层收起与 2 秒二次按退）、TV 默认弹幕区 `kTvDefaultDanmakuArea = 0.25` 及硬解失败静默回退软解。`lib/ui/live_page.dart` 收起桌面页头，支持 `↑/↓/CH±/Page±` 切台、`OK` 打开左侧分组频道双栏抽屉、多线路 `←/→` 切换与 `TvChannelNumberBuffer` 1.5 秒数字键跳台，并暴露 `isAllChannelsOpen` / `hasTvChannelNumberBuffer` / `hasTvMultiLine` 供 `ShellPage` 协调。

## Alternatives considered

在 `HomePage` 与 `WorkSourceDetailPage` 中直接重写独立 TV 页面会复制大量数据流与缓存逻辑；在既有组件内按 `isTv` 隔离渲染与交互可复用既有缓存、预探测与线路逻辑，并降低后续维护漂移。

## Consequences

`test/tv_home_cinema_and_detail_test.dart`（6/6）、`test/home_cinema_view_test.dart`（23/23）、`test/work_source_detail_page_test.dart`（21/21）、`test/home_daily_rotation_test.dart`（6/6）、`test/tv_player_and_live_remote_test.dart`（普通与真 `Mpv.framework` 均 10/10）及 204/204 既有播放/直播回归均通过。
