# Agent Note: Windows 包带齐编译器运行时

Status: implemented

Relations: 延伸[运行包清单](2026-11-08-windows-package-runtime-inventory.md)和[原生依赖生产者](2026-11-14-windows-native-dependency-producers.md)，补齐[Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)18的冷启动依赖。保留原清单、源目录绑定和核心摘要验证；[后台guest准备](../testing/2026-11-25-windows-background-guest-preparation.md)继续完成实际新系统验收。

## Problem

v27候选ZIP的原生PE导入表显示：主程序和多个必加载插件依赖 `msvcp140.dll`、`vcruntime140.dll`、`vcruntime140_1.dll`，但59个包成员没有这些文件。以前在已安装VC++运行时的宿主上启动，不能证明新Windows系统能启动。此处依据是包内容与实际导入，不把尚未完成的guest启动写为实际失败。

## Decision

`windows/CMakeLists.txt` 在应用安装阶段包含新的 `windows/cmake/system_runtime.cmake`。沿用CMake的 `InstallRequiredSystemLibraries` 从当前MSVC工具链选择对应架构、版本的Release可分发DLL；关闭该模块的默认安装规则，再显式安装到 `INSTALL_BUNDLE_LIB_DIR` 并纳入正常install manifest。Flutter的安装前缀包含目标目录表达式，必须使用显式目标才能在生成时正确展开。没有拷贝宿主System32，没有运行VC++安装器，不向包内加入Debug CRT。

MSVC配置若找不到上述三个必要运行时即失败；`tools/windows_package_inventory.ps1` 同样要求它们在构建安装清单中。包组装和验证继续使用同一份清单，不追加未登记文件，也不靠用户系统已有DLL使不完整包通过。

本改动涉及打包，Dart、Rust核心、引擎和产品交互代码未变化。后继构建须核对这些未变输入和实际AOT/核心摘要；无变化的AOT无需仅为安装DLL强制重新生成。原v27ZIP与此前通过/失败记录保留，仍可作为原包冷启动对照。

## Alternatives considered

把已安装宿主的System32文件手工补入候选包不能保证工具链版本、架构和安装清单一致；由CMake生产并登记。仅提醒用户另装VC++运行时会给便携包增加额外步骤，且不修复本次包内容缺口。

## Verification

`test/windows_package_test.dart` 的6项Windows验证通过，新增三种必要CRT未进入安装清单时的实际PowerShell组装拒绝；即使DLL还在Release目录也不能通过。原配置、核心、清单路径越界、隐藏额外文件、原生资源清单和Windows PowerShell UTF-8路径检查继续通过。

实际MSVC CMake工程调用新源码模块，Release/Runtime安装得到8个AMD64 DLL并全部位于安装根目录。字节与已核对微软有效签名的工具链可分发文件逐一相同。该结果证明新模块的生产和安装行为，不证明产品新包或guest冷启动已通过。

后续实际Flutter v28构建在install阶段失败，原日志和false回执保留于 `sourin-w24-build-v1/app-build-v28/`。普通固定prefix的前项工程没有覆盖Flutter的表达式prefix：内置相对 `.` 规则把 `$<TARGET_FILE_DIR:sourin_spike>` 当作目录文字。修正后，`windows-crt-generator-install-v2/` 用真正可执行目标及同样表达式prefix逐项复现原安装exit 1，再验证新规则安装exit 0；8个DLL的字节、安装根目录和清单登记均通过。此后继不覆盖原失败、不修改原v27包；继续实际产品后继构建。

外置证据根 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`：`windows-runtime-dependencies-v40.json`、`windows-crt-inputs-v1/audit-v2.json`、`windows-crt-source-install-v1/result.json` 与 `package-compiler-runtime-v41/result.json`。首次经典PowerShell签名查询因模块载入失败，原false/log保留；后继使用匹配的PowerShell7模块检查已有8个文件，没有重新获取DLL或重做CMake安装。

## Consequences

修正后的v29实际Flutter构建exit 0，没有源码漂移；Dart/核心输入未变，实际AOT摘要与v27逐字节相同。67个成员已按当前工具的安装清单组装并验证；前59个成员均与原v27相同，新增8个CRT与已核对签名输入一致。首轮组装因构建清单记录已核对的编译junction别名、参数使用规范目录而被越界守卫拒绝，false和原日志保留；后继核对junction精确指向本次冻结目录，再用实际编译路径通过原守卫，未放松路径检查。

`Sourin-Windows-v29-candidate-20261125.zip` 为49,203,042字节，SHA256 `EA5CB64F516F30D47924F25F7D18817E01AFB1673ACB2D0CB30801BA5CFD7B4F`。ZIP逐成员解压摘要与已验证清单一致，原v27仍完整。产品目录为 `D:/WishProject/daidai_scripts/sourin-w24-build-v1/runtime-v29`，核对回执为同级 `package-verification-v29.json` 和 `runtime-staging-v29.json`。只读guest介质已准备，尚未挂载；后台Windows首次启动仍在Just a moment阶段，尚无guest-ready回执。新包尚未作为最终交付，guest冷启动、完整18项与真实数据普通启动仍开放。
