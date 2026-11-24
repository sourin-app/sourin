# Agent Note: 隔离 Windows 页面按需截图

Status: implemented

## Problem

独立 Windows desktop 不切换宿主输入桌面，能通过真实无障碍入口操作客户端，但 PrintWindow 返回统一空白图像。语义节点和动作回执不能证明备份面板、Toast 等页面的实际样式，原空白截图不能作为视觉通过证据。

## Decision

`lib/core/windows_acceptance_capture.dart` 提供默认关闭的截图通路。`SOURIN_ACCEPTANCE_CAPTURE_DIR` 必须指向新建、空、绝对且非链接的目录；仅 Windows、防激活模式及 `sourin-feedback17-smoke-` 隔离凭据命名空间同时成立时启用。正常启动不增加截图边界或轮询。

通路复用 `lib/shell.dart` 根 RepaintBoundary。只处理安全文件名的空 `.request` 文件，串行请求当前帧，等待 endOfFrame，再编码 PNG；请求不能携带导航、脚本或资料修改指令。输出先写临时文件再发布，已有输出拒绝覆盖，原请求保留。每张图有 PID、命名空间、时间、尺寸、字节数、来源及成功/失败回执；图像资源在 finally 中释放。帧等待有五秒上限，单进程最多处理 500 个请求。

截图覆盖 Flutter 当前页面像素，不覆盖系统窗口边框、任务栏或视频纹理。像素读取与内容目视审查仍由验收工具分别完成；截图成功本身不代表产品通过，也不用于代替正常桌面的性能采样。

## Alternatives considered

- PrintWindow 能读取指定 HWND 并保留原生来源，但本次非输入桌面返回空白；失败原件保持，后继使用不同且明确的截图来源。
- 自动轮切现有 SOURIN_TABS 自拍能产出图像，但会替代真实产品入口和当前操作，因此没有启用。

## Consequences

- 隔离验收可保留当前 Flutter 页面的实际渲染证据，无需切换宿主桌面、移动鼠标、注入键盘或恢复最小化窗口。
- 新 Dart 通路需要新的源码冻结、应用 AOT、整包核查及运行绑定。未启用开关的用户体验包保持正常启动方式。

## Verification

`test/windows_acceptance_capture_test.dart` 三项通过：正常禁用与隔离条件拒绝；真实绘制页面生成可解码且 RGB 非统一的 PNG；带指令请求、已有输出与非法文件名拒绝。Windows 测试记录位于 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/capture-path-v1/`。这些用例只证明截图通路，实际 Windows 包的页面视觉验收继续单独记录。

Windows v6 实际使用该通路产出 1280×800 根页面图像。验收工具独立解码 PNG，核对 CRC、行滤镜、PID、凭据命名空间、客户区尺寸和文件出处，并使用原 RGB 非统一门槛；四项解码控制通过。备份初始页没有原 null 错误；真实 WebDAV 正常、401、404 的 Toast 和原始 120 秒超时失败均取得图像。完整 WebDAV 运行经原 Ask/Quit 自然退出 0、Job 排空，无强制清理，宿主输入桌面前后均为 Default。截图和逐像素比对不是全部 18 项通过；原始超时文本按产品失败记录。

后继滚动工具支持精确命名的静态文字或按钮，仅定位最近的 owned vertical ScrollPattern，不点击定位点或改变焦点。静态文字七项和按钮六项资格控制通过。此前把按钮传给只接受文字的工具，原 exit10 与强制清理保留；不能改成成功运行。

本轮对应[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 05、06 等页面验收前置；没有关闭尚未完成的工作项。
