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

产品代码接线和上述Windows回归已完成。系统设置只在隔离环境中改变，不能拿当前宿主开启动画的结果关闭这一验收项。历史失败原件保留，不push、不发布、不派子代理。

## 实际包后继 v96 / v224

产品提交 `37bdebcc621661ae0cdd7f4bd6cba2cad14c839a`。v96构建99.7秒、零错误警告，无输入漂移；849个源码输入与67个运行文件及ZIP逐摘要一致。相对v95仅程序exe和app.so改变，核心与引擎沿用已核对版本。

`Sourin-Windows-v96-candidate-20261128.zip` 为49,318,571字节，SHA256 `BB19DF4133CA0366252A5F1F19EFF8C69824B831DF842D901ACA6D5913E35C0B`。这是当前候选包，仍非完整18项交付。

`danmaku-rapid-tabs-actual-v224/result.json` 保留整体 **false**：12次原页签切换中有一次间隔192.5102ms，超出180ms要求，其余80.3628–151.8639ms；不能记作全部在动画结束前操作。原严格审计日志及失败回执保留，后继只完成其他核对和资料恢复，最终仍为false，没有放宽后改成通过。

可确认的实际结果：13步原作品入口、播放、暂停、设置打开、12次连续切页和关闭完成；每次选中状态正确，24张采样内容非空，切页后无新增请求。播放前后保持暂停63秒，视频区域两图逐像素一致，SQLite最终位置63秒。无音轨、无封面URL，不算声音、网盘或封面验收。正常Ask/Quit退出0，Job零成员稳定8.039秒；七表和20个资料文件均恢复。无宿主输入、焦点抢占、最小化恢复或桌面切换。

前后只读系统查询均为动画开启。此轮证明新包可启动并完成上述操作，**未证明系统关闭动画的实际行为，也未关闭完整16**。`CURRENT_STATE.json`已记录v96及v224实际false和恢复完成，当前没有残留本轮GUI、测试或HTTP夹具进程。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
