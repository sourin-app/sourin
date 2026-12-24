# Agent Note: Windows 首页与窗口已有验收核对

Status: implemented

## Problem

日期：2026-11-28。关联合并计划13、18；本记录不关闭整项。

2026-11-29后继：`home-item13-coverage-v299/result.json`已完成13的覆盖审计；18继续开放。复核原9组候选窗口记录、真实核心/原HomePage恢复及当前30项组件，共11组、93份关联文件SHA。旧整轮false只采用原明确通过字段，保留失败本身。核心注册表恢复证据仍明确是Windows flutter_tester加实际核心，不冒充候选EXE。

当前30项重新验证初次/切源加载、缓存首帧、刷新失败保留、成功空/失败/恢复、禁用源、目录与列表迟到及原重试。原native恢复用例的HomePage、SourinApi、FFI、依赖锁和测试源码SHA与当前一致，加载核心也与v109构建内容一致。结合原刷新控件、源参与规则、搜索取消/迟到和健康记录的实际窗口证据，13接受；本轮没有产品源码变更，不重跑已验证的上游样本。

Relations: 补充[本机源列表失败重试](../bug-fix/2026-11-26-windows-home-registry-retry.md)及[隔离Windows键盘与系统动画](2026-11-28-windows-guest-keyboard-motion.md)，不替代各原结果。

`audit_remaining_coverage_v259.py`只读取既有证据，核对14组结果的明确字段及135份引用文件SHA。汇总为外置证据根下`remaining-coverage-v259/result.json`。没有重跑应用、改变原结果或把部分通过的整轮失败改成成功。

| 范围 | 已有实际证据 | 仍需区分 |
| --- | --- | --- |
| 首页禁用、空结果、请求失败与重试 | home-source-v52、home-declared-v61 | v52搜索空态文案失败由search-source-v53接续 |
| 搜索参与、错误分类、空结果恢复、健康持久化 | search-source-v53、search-health-v56、search-empty-health-v57、search-kind-v70 | v56空结果健康失败由v57接续；v70另有浏览页失败，不能改写整轮 |
| 取消和迟到结果 | search-cancel-v66、home-late-v76、guest-home-v77 | v77目录200/503拒收通过，信息弹窗键盘失败另验 |
| 最小化、任务栏恢复、重复启动、托盘恢复 | windows-guest-cancel-shell-v29 | 原PID与窗口保持，重复进程自然退出 |
| 询问/托盘/退出记忆与设置同步 | windows-guest-close-matrix-v30、close-sync-v31 | v30设置高亮失败保留；v31原入口纠正并跨进程读回 |
| 普通外壳启动、初始焦点、窗口按钮、Alt+F4 | windows-guest-ordinary-start-v31 | guest Explorer启动，不是宿主性能数据或个人资料验收 |
| 连续关闭弹窗键盘 | keyboard-actual-v249 | 深色重复Esc、正反Tab/Enter、system主题Esc通过；不代表其他弹窗 |

`home-registry-native-ui-v257-r4`已把真实本机注册表错误、真实HomePage和原重试恢复串起来：逐SHA和实际模块路径确认加载v104核心，未启动时真实`listProviders`报错，页面显示“内容源列表读取失败”；未恢复依赖时原重试仍准确失败。随后启动同一个核心、在独立资料目录装入无网络JS源，不重建HomePage，点原“重试”成功读取目录和卡片并清除错误。没有替换核心transport或首页fetcher。偏好落盘完成，测试自然exit0，两张真字体截图已人工复核。

该证据运行于Windows的`flutter_tester`，不是候选EXE窗口；旧内容保留等场景仍引用既有组件与实际窗口记录，不能冒充本次覆盖。原首轮编译错误、r2路径表示差异和r3收尾挂起全部保留。r3业务已恢复但未完成退出，按失败记录；r4通过同时推进真实事件循环与测试时钟完成保存，未改产品源码。正常初始化后的注册表枚举仍是本地内存操作，没有用HTTP503伪造本机注册表错误。

后继已补[信息弹窗实际键盘](2026-11-29-windows-dialog-keyboard-v286.md)及[中断 guest 恢复审计](2026-11-29-windows-guest-recovery-v285.md)。18仍需关闭播放器旧帧等剩余缺口；原v103动画On预览Esc通过与Off旧帧失败保持各自范围。宿主个人资料和输入限制仍有效，不安排个人资料普通启动。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
