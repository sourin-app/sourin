# Agent Note: JS 保存保留全文与源位置

Status: implemented

## Problem

Windows 新包的实际 JS 编辑入口能完整读回超过 4096 UTF-16 单元的源码，但保存时删除最后一个换行。编辑器提交时对源码调用 `trim()`，磁盘文件与用户输入不一致。保存后源卡片还从首位移到末尾，因为 JS 重载先移除注册，再追加注册。

## Decision

`lib/ui/widgets/plugin_edit_dialog.dart` 对链接去首尾空白，对源码保留完整原文；纯空白仍不能提交。

`rust/sourin_core/src/commands_provider.rs` 在 JS 重载前保留完整注册顺序。重载后优先遵循持久化用户排序；没有持久化排序时恢复原注册顺序，不创建新的排序偏好。新增源沿用注册表的追加规则。

本修复属于 [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 10。实际窗口保存失败原件保存在外置 `windows-feedback-20261124-v1/js-full-value-product-v1`，不改写为通过。

## Alternatives considered

- 只补回末尾换行无法保留源码开头空白和多行结尾；源码直接使用输入原文。
- 保存时写一份用户排序会将内部重载变成用户偏好变更；没有已有偏好时仅恢复内存注册顺序。

## Consequences

源码字节和源位置在保存时保留，链接仍接受带首尾空白的粘贴。脚本改 ID、加载失败或新增源仍遵循原注册与失败语义。Windows v3 的完整保存、正常退出、新进程重开与取消不写有实际验证；最新包的全部模式切换矩阵仍待补齐。

## Verification

源码边界和完整长文本回归先取得 RED，修复后 Flutter 相关 15 项通过。新链接控制初次在按钮刷新前点击失败，补齐测试刷新后通过，没有为测试放宽产品逻辑。

完整注册表前后比较取得源位置真实 RED；初版过滤列表与完整注册表比较错误的结果保留为无效对照。修复后 JS 生命周期相关 10 项通过，包含位置、完整文件字节、停用和显式排序；单独位置用例包含在这 10 项中，不重复计数。

Dart 局部分析无错误或警告，报告测试文件两处已有风格 info。证据在外置 `js-save-edges-adjacent-green-v2`、`js-save-position-green-v1` 和 `js-lifecycle-adjacent-green-v1`。

Windows v3 重新构建核心与应用 AOT，59 个包文件及 9 个资源通过来源核对。实际编辑输入 8580 UTF-8 字节、5878 UTF-16 单元，原保存入口写入的文件和第二个进程重开读回均逐字节一致，包含首尾空白、中文和 emoji。保存后及新进程重开时示例源保持首位。取消修改并确认放弃后，磁盘文件的 SHA256 不变。

两个进程分别使用 PID 61084 和 61064，出生时间不同；都经原 Ask/Quit 自然退出 0，窗口消失、Job 排空与守卫通过，没有强制清理。证据在外置 `smoke-runs/w24-js-save-v3`、`smoke-runs/w24-js-reopen-v3` 和 `js-full-value-product-v2`。源码文件 SHA256 为 `24390224F4BB862F7D56A208CE4DC49BCA82340C03EE831B41800A31C4E71484`。这不代表整份 Windows 18 项计划通过。
