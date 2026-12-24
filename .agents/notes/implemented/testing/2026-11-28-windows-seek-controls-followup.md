# Agent Note: Windows 进度条与主动跳转补验

Status: implemented

## Problem

日期：2026-11-28。对应合并计划14、17的部分边界，实际候选EXE键盘验收仍继续。

Relations: 补充[Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)14与17，沿用[长时长实际验收](2026-11-27-windows-skip-long-native.md)已有结果，不重复该矩阵。

`seek-native-controls-v262`在独立profile、data和凭据命名空间下串行运行，17项全部通过并自然exit0。

- `t20261119_player_click_native_seek_test.dart`通过原底栏滑块点击驱动真实AppPlayer/libmpv，从0跳到约22.5秒并继续推进；使用本地生成的30秒PCM及null音频输出，没有网络或听音验收。
- `zz_t1023_player_seek_behavior_test.dart`的16项使用真实PlayerPage回调，覆盖主动跳回0优先于自动片头、续播与会话变化、失败重试不被底栏遮住。该组隔离核心请求并跳过媒体open，不能当作完整媒体或候选窗口验收。

`bottom-controls-v263`另有7项组件回归通过并自然exit0：进度圆点和端点不裁切、鼠标移出收起、键盘焦点留在面板且Esc可关闭、拖动未释放时保持、触摸释放不误触鼠标关闭、按钮与面板共享hover生命周期。仍不代替候选窗口中的真实输入。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。原日志、退出码、输入文件SHA与运行参数均位于上述run目录。无产品源码修改。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
