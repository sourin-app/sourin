# Agent Note: Windows 矮窗口保留四个跳过设置入口

Status: implemented

日期：2026-11-25

## Problem

[完整快照修复](2026-11-25-windows-skip-reset-draft-and-snapshot.md)的新包 v25 实际通过四点保存、重置后取消/标题关闭不写、单点清空、确认全空，以及主播放位置保持。v32 的 71 个原生步骤、五次暂停 99→99 秒、自然退出 0 与 Job 排空已核对；六张实际截图中的值与状态正确。v33 新进程无 reseed 读回空设置，九步和自然退出通过。

v33 的 900×600 深色实际截图却显示片尾开始部分被裁、片尾结束完全在正文滚动视口外。四个语义节点存在不能证明四个控件可見，原业务回执保留，后继视觉审计记为 false。Windows 原弹窗的明暗两项组件 RED 同样复现第三行越过视口。

## Decision

弹窗低于 640 且宽度足够（至少 760）时，片头和片尾分组并排展示。原四点输入、微调、预览、保存和取消行为保持；正常高度及宽度不足时保留纵向排布。保留预览最小高度与正文滚动，没有减小按钮命中范围。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `windows-skip-snapshot-native-v32.json`、`windows-skip-snapshot-visual-v32.json`：v25 实际完整快照行为通过；约束提示存在省略号，长时长和完整 17 尚未验收。
- `windows-skip-empty-narrow-visual-red-v33.json`：语义空设置读回通过，实际窄窗布局失败；九步、456 次锁定观察、退出 0、150 次连续 Job 零成员，无宿主输入/桌面切换/强制清理。
- `skip-short-window-red-v33`：原页面明暗两项失败；`skip-short-window-green-v33`：四行在可见视口内且原预览按钮可命中，两项通过。组件未初始化媒体库，不算实际预览首帧。
- `skip-short-window-adjacent-v33`：18 通过、1 条旧分组行距测试失败。旧期待误把两组间的片尾标题算成色条增加行高；`skip-pair-height-baseline-red-v33` 在未改的 HEAD 产品也得到相同 68/40 失败。原件保留为 `skip_pair_grouping_before-v33.dart`；测试改为核对每组内部实际行距，不能据跨组标题得出控件行高回退。
- `skip-short-window-adjacent-v33-r2`：19 项通过，包含前述两项。旧多宽度 helper 重复挂同一 MaterialApp 导致旧 Modal 遮住下一次 open，命中警告原件保留；增加卸载前一条路由后 `skip-pair-height-widths-green-v33-r3` 10 项通过，每个宽度都新开弹窗，不重复计为 29 项。静态分析无 error/warning，四条既有 info 未改。

对应矮窗新 AOT 与[原四点输入、550秒预览和保存实际后继](../testing/2026-11-25-windows-skip-short-window-native.md)已通过；范围提示、下方开关、键盘和片尾自动跳过等剩余场景继续推进。完整 17、18 项与真实数据普通启动保持开放。只测试 Windows，不 push/发布、不派代理、不修改个人资料。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
