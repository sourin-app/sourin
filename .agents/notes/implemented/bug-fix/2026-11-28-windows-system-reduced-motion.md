# Agent Note: Windows 系统动画偏好接线

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)16；[动画中断实际验收](../testing/2026-11-28-windows-danmaku-animation-interruption.md)。本记录不关闭完整16或18。

## Problem

当前构建使用的 Windows 引擎只向 Flutter 上报高对比度，没有上报系统减少动画。MotionPrefs 虽然读 MediaQuery.disableAnimations，Windows 系统“动画效果”关闭时并没有连接到这个值。已有应用内“无动画”实际通过不能证明系统开关有效。

## Decision

Windows runner 新增只读 MethodChannel，使用 SPI_GETCLIENTAREAANIMATION 查询系统值，在原生插件分发前处理 WM_SETTINGCHANGE。查询失败保留上一次有效值，重复通知不触发重复更新；窗口销毁时注销回调，早于引擎销毁。

启动前有界读取一次，首帧使用该值；根部 WindowsMotionHost 订阅后再读，覆盖启动间隙。运行中更新不重建页面身份；通知比在途初次读取新时拒收旧结果。超时/平台读取失败不阻止启动。系统减少动画与引擎 disableAnimations 取逻辑或，仍通过既有 MediaQuery/MotionPrefs 消费。没有修改外部引擎、宿主设置、个人资料或动画样式偏好。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `system-motion-red-v223`：真实 SourinApp 根部的4项业务失败、1项引擎无障碍正对照通过。系统初始值、运行中通知、迟到读取与读取失败后通知都未传到页面，实际动画时长仍180ms。
- `system-motion-green-v223`：新增5项与组件动效10项、进行中的页面动画3项共18项通过。播放器原生用例默认跳过，未计入通过数。
- `system-motion-green-v223-r2`：新增7项与原窗口启动4项共11项通过，补首帧初值、超时后旧结果不回写和销毁后回调。显式启用原生播放器后，3个旧弹幕采用用例在测试第515行空值断言失败，整轮不称全绿。
- `system-motion-native-baseline-v223`：临时还原本次两个既有Dart产品文件后，同3个用例在同一位置失败；`system-motion-unrelated-baseline-v223`保存原字节并确认完整恢复。没有改断言来消除失败。
- 两轮共有24个不同组件场景通过，11与18有重叠，不相加。它们均在Windows运行，未测试Android/TV。
- `system-motion-native-v223`：生产C++桥和Flutter编解码器的31个断言通过，仅替换系统读取入口以覆盖开/关/读取错误、重复通知、恢复与销毁。另一次真实只读系统调用确认当前宿主动画开启；没有设置系统值。这不是系统关闭动画的实际包验收。
- `system-motion-analysis-v223`：修改前后均4条既有info，新桥与新测试零诊断，无新增error/warning/info。

官方 SystemParametersInfoW 说明已核对：SPI_GETCLIENTAREAANIMATION 以 BOOL 返回动画是否开启，FALSE表示关闭。当前宿主只读结果为TRUE。

## Consequences

产品代码接线和上述Windows回归已完成。新包构建、实际Windows启动及系统关闭动画的完整操作仍需后继记录。系统设置只在隔离环境中改变，不能拿当前宿主开启动画的结果关闭这一验收项。历史失败原件保留，不push、不发布、不派子代理。
