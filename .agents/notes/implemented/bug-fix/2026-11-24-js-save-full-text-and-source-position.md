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

源码字节和源位置在保存时保留，链接仍接受带首尾空白的粘贴。脚本改 ID、加载失败或新增源仍遵循原注册与失败语义。完整 Windows 保存、正常退出、新进程重开与取消不写还需使用新包验收。

## Verification

源码边界和完整长文本回归先取得 RED，修复后 Flutter 相关 15 项通过。新链接控制初次在按钮刷新前点击失败，补齐测试刷新后通过，没有为测试放宽产品逻辑。

完整注册表前后比较取得源位置真实 RED；初版过滤列表与完整注册表比较错误的结果保留为无效对照。修复后 JS 生命周期相关 10 项通过，包含位置、完整文件字节、停用和显式排序；单独位置用例包含在这 10 项中，不重复计数。

Dart 局部分析无错误或警告，报告测试文件两处已有风格 info。证据在外置 `js-save-edges-adjacent-green-v2`、`js-save-position-green-v1` 和 `js-lifecycle-adjacent-green-v1`。
