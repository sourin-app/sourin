# Agent Note: Windows 启动更新失败提示

Status: implemented

历史状态说明：implemented; component regressions and packaged follow-up passed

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

### v89 打包客户端后继

`update-toast-actual-v182/result.json` 为浅色校验失败，`update-toast-actual-v183/result.json` 为深色 Windows 拒绝打开无效文件。均使用原自动更新入口及原“下载更新”按钮，两次本机请求分别为元数据和65字节无效资产，没有真实安装器运行。

- v182实际日志确认digest失败，文件删除；第4帧显示“文件校验未通过，已删除，请重试”，第9帧与之后首页逐像素相同。
- v183实际ProcessException保留文件，SHA与服务端一致；第4帧显示“没能自动打开安装包，请在「关于」页重试更新。”，第9帧提示消失。保留文件随后归档并从隔离资料清理。
- 已亲眼查看两轮第4帧。提示中与消失后的底部导航区域(310,815)-(890,900)逐像素一致。每轮3个业务步骤，原Ask/Quit自然exit0，Job零成员持续8.026/8.007秒；七表不变，20个配置/插件文件递归逐字恢复。
- 当前845个产品输入、67个运行成员及ZIP逐SHA一致；v89重新编译AOT，仅`data/app.so`相对v88改变。ZIP为`Sourin-Windows-v89-candidate-20261128.zip`，SHA256 `98D555A858E283B7CD04B3B283737A4C349E472C171F2B40CD4333F58561CBCE`。
- 原v178/v180业务失败与工具失败继续保留。没有宿主输入、桌面切换、焦点操作或个人资料修改。

启动更新两条失败入口实际闭环；完整06的其他入口及18项交付继续按总表核对，不把本轮通过扩大为整项完成。

## Consequences

失败原因可见并提供正确的重试入口，不新增下载请求、弹窗、计时器或安装操作。实际后继覆盖上述两条生产入口，组件回归另覆盖网络失败、未操作静默与旧界面失效边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
