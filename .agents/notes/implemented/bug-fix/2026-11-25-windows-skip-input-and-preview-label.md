# Agent Note: Windows 片头片尾输入与预览标签

Status: implemented

日期：2026-11-25

## Problem

补充[Windows原播放画面动作](2026-11-25-windows-video-accessible-action.md)与[合并计划17](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)。v21实际13步已从隐藏控制条调用原播放动作、暂停第2集、原更多→片头片尾打开独立预览并看到首帧，原Ask/Quit及Job排空通过。但时间输入原生节点没有名称，四个预览标签被挤成竖排。`windows-skip-dialog-v26.json` 保留整体false，保存/取消/重开尚未执行。

## Decision

时间框使用现有 Miuix 输入控件的 `semanticLabel`，不改变输入处理。四个预览按钮使用实际测量的单行文字宽度与一致字号，布局预算和实际按钮保持同宽；按钮名字标明它预览哪一个端点，普通可见文字仍为“预览”。不联动主播放器、不改跳过语义。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `skip-access-red-v27` 两项真实组件RED：输入无名称，预览两行；原件保留。
- `skip-access-green-v27` 和 `r2` 原件保留：前者误读语义外层与文字包装，后者未给直接挂载的输入框分配焦点，不能算产品新缺陷或通过。
- `skip-access-green-v27-r3` 2项通过：遍历实际语义树找到命名编辑节点，原setText更新控制器；四个端点名称唯一，真实RenderParagraph选区各一行且高度不超过32。
- `skip-input-adjacent-v27` 2项既有时间回归通过：长时长、空值、邻居边界和非法输入取消。

上述组件预览故意不加载libmpv，明确显示预览失败；不是实际预览成功证据。v21实际独立预览首帧证据另外保留。新AOT及Windows时间修改/保存/取消/重开继续推进，完整17/18未完成，既有JS/排序不重测。

## Consequences

只测Windows，不push/发布、不派代理。保留所有原失败；沿用隔离桌面、资料、凭据命名空间与原退出守卫，无宿主输入或焦点变更。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
