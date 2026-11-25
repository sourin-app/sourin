# Agent Note: Windows 聚合源配置更新与探测失败

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第 03 项；[更新失败结果显示](../bug-fix/2026-11-25-windows-subscription-update-failure-result.md)的实际 Windows 后继。

## Problem

已有真实失败与部分新增结果通过，仍缺配置已经保存但可用性检查失败的页面、重开与原资料保留证据。组件结果不能代替这些实际状态。

## Decision

在唯一隔离资料 `w24-parent-config-v40` 中，通过原生客户端的“订阅更新 → 检测更新 → 应用更新”验收已接受配置但探测失败的情况。测试使用本机受控订阅、两个实际注册的核心 Provider，配置型源禁用，普通 CMS 源启用，预先保存 123 秒观看进度。没有使用个人凭据或资料。

当前支持的 TVBox 子源走 Rust 原生 Provider 配置，导入与订阅更新不生成 JS 文件。`tvbox.rs` 的实际导入/更新路径及 `import_produces_no_js_files`、`update_produces_no_js_files` 体现这一契约。因此不把不存在的“生成受管 JS”链路当作成功；本次核对原生配置更新和独立 JS 文件不受影响。不支持的外部 JS 不计入通过。

## Verification

匹配产品源码 `ad8ee88f9e9e57205e755d62d27eed5570d7f754` 的 v40 Windows 包实际完成 17 个业务步骤。检测显示“新增 0 · 变更 1”；应用显示“部分更新失败”“新增 0 · 变更 1 · 删除 0”和“1 个源已保存配置，但可用性检查失败”，并列出配置保留验收源。关闭后父订阅显示失败，两个子源卡片等高，原开关状态保持。页面使用安全摘要，具体“缺少 host/site”诊断保存在父状态中。

原 Ask/Quit 自然退出 0，146 次 Job 零成员连续 8.011 秒；隔离桌面释放，无宿主输入注入。随后新进程只读核心接口确认配置 `ext.revision` 从 1 到 2、源 ID 和显示顺序不变、普通源完整配置不变、禁用状态不变、观看历史与进度完整行不变（123 秒），一个独立 JS 文件路径和 SHA 均不变。父失败状态和具体原因重开仍在。

请求记录包含首次导入、原检测、原应用、应用后自动检测各一次父配置请求；不能把“一次点击应用”描述成整个流程只有一个 HTTP 请求。受控服务自然退出 0。840 产品源文件、67 运行包成员及 ZIP SHA 均与 v40 清单一致。本轮没有产品代码变化，无需重建相同包。

证据根目录为 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`：

- `parent-config-actual-v40/result.json`：实际页面、生命周期、包与源码核对汇总。
- `parent-config-reopen-after-v40/observed-after-update.json`：原新进程完整读取结果。
- `parent-config-audit-after-v40/result.json`：逐源配置、顺序、开关、历史、JS 与父状态核对。
- `parent-config-fixture-v40/requests.jsonl`：请求序列与响应字节 SHA。
- `../smoke-runs/w24-parent-config-v40-r1/configured-applied.png`、`configured-after.png`：实际窗口截图。

两份工具失败保留：seed 末尾读取了错误的持久文件名，业务调用已经完成，后继只读恢复，没有重复导入；首次重开审计误将存储行序当作显示顺序，并预设配置摘要分组 ID 不变。实际显示顺序由 `provider-order.json` 决定，分组 ID 按 API 与 ext 派生。后继仅按唯一源 ID 比较存储行，并精确重算 revision 对应分组 ID，没有放宽源身份、开关或历史断言，也没有重复更新。

## Alternatives considered

- 只检查配置文件会漏掉页面误报，因此同时取原控件、截图与新进程接口结果。
- 重新执行更新会改变尝试时间并覆盖现场，因此审计修正只使用原新进程读取结果。

## Consequences

03 的配置探测失败实际路径已通过。首次导入的成功时间含义不属于本次更新结论；本记录不覆盖所有外部脚本格式。完整 03 需结合已有父身份、分类和调度证据做覆盖审计；完整 18 项及最终真实资料普通启动继续开放。
