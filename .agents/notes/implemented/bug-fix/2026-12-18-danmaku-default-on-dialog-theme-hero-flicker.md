# Agent Note: 站源弹幕默认开启、弹窗深浅主题与主容器色收敛及首页 Hero 缩放防闪

Status: implemented

## Problem

桌面与跨端实测暴露三项互不耦合的配置与界面问题：

1. 站源原生弹幕提供方（见 [site-danmaku-mopen-provider-and-six-key](../feature/2026-11-01-site-danmaku-mopen-provider-and-six-key.md)）此前缺省为关闭，与其他四路默认开启的弹幕源不一致，用户零配置播放时缺少站源弹幕补充。
2. `miuixThemeData` 未覆写 `primaryContainer` / `onPrimaryContainer`，直接透传上游高饱和亮蓝，使「导入 TVBox 配置」弹窗顶部单选提示块呈现刺眼大块蓝底；同时 `MiuixTheme` 继承自 `InheritedWidget`（非 `InheritedTheme`），`showDialog` 走根 `Navigator` 捕获主题时遗漏 `MiuixTheme`，导致深色模式下部分弹窗回退到 `MiuixThemeData.light()` 纯白卡片底。
3. Windows 桌面端连续拖拽缩放窗口时，首页 `HomeCinemaView` 顶部 Hero 背景与高斯模糊层按实时 `stageWidth` / `heroHeight` 逐像素重建 `ResizeImage`，在窄宽临界点还会触发 `cacheWidth` 与 `cacheHeight` 轴翻转，且 `coverImage` 未开启 `gaplessPlayback`，每帧新 key 解码完成前出现空白闪底。

## Decision

1. **站源弹幕默认开启并保留显式关闭持久化**：将 `MopenDanmuConfig.enabled` 改为 `UiPrefs.get(keyEnabled) != '0'`，`setEnabled(bool v)` 显式写入 `'1'` 或 `'0'`；同步将 `DanmakuSourcePage` 初始开关状态设为开启，未启用文案由「默认关」更新为「已关闭」。
2. **收敛主题主容器色并补齐弹窗路由 `MiuixTheme` 同步**：在 `miuixThemeData` 中为深色（`#252B38` / `#D8E6FF`）与浅色（`#EBF2FF` / `#16439C`）显式配置低饱和高对比 `primaryContainer` / `onPrimaryContainer`；将 `ProviderImportDialog` 单项 `_modeTab` 改为中性表面信息提示卡（保留 `TVBox 配置` 与 `sites/spider` 文案）；在 `showAppDialog` 路由构建器中注入与当前 `Theme.brightness` 对齐的 `AppThemeHost`，并在 `AppDialogShell` 与 `AppGlassDialog` 中增加 `MiuixTheme.maybeOf` 亮度校验兜底与 `1px` 前景微描边。
3. **Hero 解码尺寸向上分桶量化与 `gaplessPlayback`**：保持 `coverDecodeWidth` / `coverDecodeHeightFor` 公式不变，为 `coverImage` 新增 `gaplessPlayback = true` 默认参数；新增 `HomeCinemaView.quantizeHeroDecodeLogicalWidth` 将宽幅剧照按 `[960, 1440, 1920, 2560, 3840]` 物理像素档位向上量化且仅传 `layoutWidth`（`_decodeBackdrop` 预热、上一帧保留层与当前展示层共用同一 key），将 28px 高斯模糊层固定为 `480` 物理像素解码宽度，并对 `_HeroSidePoster` 按 `[480, 780]` 两档物理高度量化。

## Alternatives considered

- 直接修改 `coverDecodeWidth` / `coverDecodeHeightFor` 全局量化：会破坏普通网格海报按真实布局像素精确下行缩放的既有契约（`t74` / `t66`），因此仅在 Hero 舞台与侧边海报层做分桶量化，并在 `coverImage` 统一开启 `gaplessPlayback`。
- 关闭站源弹幕时调用 `UiPrefs.remove(keyEnabled)`：在缺省值改为 `true` 后，删键会导致重启后重新变回开启，因此改为显式持久化 `'0'`。

## Consequences

- 站源弹幕在未配置偏好时默认启用，用户主动关闭后跨重启保持关闭状态。
- 深色与浅色模式下 `showAppDialog`、`AppDialogShell`、`AppGlassDialog` 均稳定继承对应亮度的 `MiuixTheme` 与克制描边，TVBox 导入弹窗不再出现高饱和亮蓝底与纯白回退。
- 拖拽调整窗口尺寸时，同档位内 Hero 背景零重复解码，跨档位升级时由 `gaplessPlayback` 保持上一帧画面直至新档位解码完成，消除闪烁。
