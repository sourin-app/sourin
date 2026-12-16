# Agent Note: Windows 重置草稿与完整跳过设置保存

Status: implemented

日期：2026-11-25

## Problem

[实际 Windows 验收](../testing/2026-11-25-windows-skip-save-reset-cancel.md)发现原重置立即删除持久设置，取消不能撤销。另一个独立问题是完整弹窗保存复用了部分更新契约，空点经 COALESCE 保留旧值；真正 FFI 请求的 RED 证实片头开始仍为 10 秒。

## Decision

重置只清空弹窗草稿，原取消与标题关闭不写库。确认通过原 set_skip_marker 携带可选 replace=true，一次提交完整四点快照。其他调用不传此字段，继续沿用原部分更新语义。

完整提交在同一 SQLite 事务里替换声明点并清除旧记忆，避免被清除的点经记忆回填。四点全空则清掉该作品的声明行；写入失败回滚声明与记忆，不能先删再保存。完整快照的非法数字、布尔值、区间在写库前拒绝。原播放器会话、主动 seek 和跳过触发规则不变。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `skip-reset-cancel-red-v31`：原 Windows 重置→取消的 1 项组件 RED；`skip-snapshot-core-red-v31`：真正 FFI 全快照的 1 项 RED。原件保留。
- `skip-snapshot-core-green-v31`：3 项通过，覆盖真正 FFI 的单点清除/旧部分更新/非法提交/旧记忆/全空清除，以及真实 SQLite 插入或删除失败的事务回滚、数据库重新打开。FFI 子进程用例包含在这 3 项里，不重复计数。
- `skip-reset-cancel-green-v31`：首轮 8 项通过，包含非法时间焦点等相邻检查。
- `skip-reset-snapshot-adjacent-v31`：10 项通过、1 项测试定位失败。标题关闭是自定义控件，不是 Flutter Material Tooltip，byTooltip 找到 0 个；原失败保留，不归为产品关闭失败。
- `skip-reset-snapshot-adjacent-v31-r2`：改用实际关闭语义后 11 项通过。覆盖原取消/关闭、确认真实命令 payload、保存失败后的原重试、保存超时、忙碌状态与读取三态。组件未加载媒体库，预览失败日志不算真实视频首帧。
- 旧即时重置的测试原件与哈希留在 `zz_t66_skip_write_path_before_snapshot_v31.dart` 和 `skip-write-test-expectation-change-v31.json`；对应过时期待由真实草稿取消/确认测试取代，保存超时与忙碌回归保留。

新核心与新 AOT 的 v25 包已完成实际完整快照后继，结果见[矮窗口后继与 v32/v33 验收](2026-11-25-windows-skip-short-window-layout.md)。四点保存、重置后取消/关闭不写、单点清空、确认全空与主播放位置保持通过；新进程空读回通过，但 900×600 实际布局失败原件保留。完整 17/18 项和真实数据普通启动继续开放。仅 Windows，不 push/发布、不派代理，不修改个人资料。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
