# Windows 启动更新失败提示

Status: implemented; component regressions passed; packaged follow-up pending

Date: 2026-11-28

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)06；[Toast 入口覆盖](../testing/2026-11-28-windows-toast-entry-coverage.md)。

## Problem

自动检查发现更新后，原“下载更新”按钮关闭弹窗。下载或文件校验失败时，控制器虽记录短错误，启动入口直接返回，用户看不到失败原因。Windows 无法打开已下载文件时，原提示错误地指向“下载”文件夹；实际文件位于应用资料的 updates 子目录。

## Decision

下载返回空文件时，把控制器已有短错误交给原界面的 ToastHost。只在原 context 仍 mounted 时提示，防止旧下载失败串到替换后的界面。用户尚未点击下载时，自动检查失败继续保持静默。打开安装包失败的指引改为“请在「关于」页重试更新”，使用已有检查与下载入口。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

- v88/v178 原自动更新入口、原下载按钮收到65字节不可执行文本，digest 故意不匹配。日志确认校验失败和文件删除，但十帧采样没有 Toast；第3至9帧与之后首页逐像素相同。`update-toast-actual-v178/product-failure.json` 保留业务 false。
- v88/v180 使用正确 digest 的同类无效文本，Windows Process.start 实际拒绝。原 Toast 出现并到期，底栏像素不变，但错误指向“下载”目录。`update-toast-actual-v180/product-failure.json` 保留业务 false；实际文件只在隔离资料 updates 下，没有安装器运行。
- 两轮各3步，原 Ask/Quit 自然 exit0，Job 零成员持续8.050/8.041秒；七表不变、20个配置/插件文件恢复。v178核对845当前输入、67运行成员和ZIP；v180明确记录旧包与当时未提交 bootstrap 修复的差异，不称旧包包含修复。
- `update-bootstrap-red-v179-r2` 复现两个业务 RED，自动检查静默和替换界面两个正对照通过。`update-bootstrap-green-v179-r2` 的4个新增场景与16个偏好场景通过；首轮另11个相邻场景通过，去重为31项。
- `update-install-red-v181` 真实打开自造无效文件，旧目录文案断言失败；修改后 `update-install-green-v181` 通过且文件字节保持。累计32个不同场景通过。
- `update-feedback-analysis-v181` 对两个产品文件和新测试分析，无任何诊断。测试仅替换HTTP边界，文件写入/删除与Windows拒绝执行均真实发生。
- 初版缺主题导入的编译失败、使用假时钟检查真实计时器、旧偏好测试误用DATA_DIR_OVERRIDE的工具失败全部保留；修正测试环境后取得上述结果，不算产品 RED。

实际新包后继待完成；完整06和18项交付仍开放。测试资料继续使用原隔离目录和唯一凭据命名空间，不接触个人配置。

## Consequences

失败原因可见并提供正确的重试入口，不新增下载请求、弹窗、计时器或安装操作。新包必须覆盖上述两条真实生产入口后再确认 Windows 验收。
