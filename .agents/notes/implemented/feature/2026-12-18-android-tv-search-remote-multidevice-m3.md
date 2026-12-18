# Agent Note: Android TV 免打字搜索、网盘扫码优先与同局域网多设备遥控（M3）

Status: implemented

## Problem

Independent: TV 端依赖系统软键盘输入片名或粘贴源链接体验极差；网盘账号页在 TV 端仍显示不可用的桌面 WebView 登录按钮；设置页包含大量桌面/触屏专属项且缺少 TV/触屏兜底切换入口；同一局域网内同时存在电脑与多台 TV 时，遥控网页缺少设备身份标识、全局单键 `sourin_remote_pin` 易互相覆盖且无法快速在设备间切换。

## Decision

1. **TV 搜索内置键盘与扫码搜片**：新建 `lib/ui/tv/tv_search_keyboard.dart`（关键词只读预览、退格/清空/搜索、6×6 A–Z/0–9 遥控键盘、历史与快捷词胶囊、扫码搜片卡片），在 `lib/ui/search_page.dart` 的 TV 模式下渲染左右双栏布局并复用结果 slivers；订阅 `RemoteBridgeEvents.searchPush` 并通过静态 `_lastConsumedSearchPush` 消费懒挂载前到达的首推搜片词。
2. **网盘扫码优先与设置页收敛**：`lib/ui/settings/pan_settings_page.dart` 在 TV 端隐藏桌面 WebView 网页登录按钮与 WebView2 提示条，置顶 `pan-tv-qr-priority` 大号内联二维码与盘种切换，标注移动云盘默认免登播放；`lib/ui/settings_page.dart` 在 TV 端隐藏触摸手势、播放手势、PC 播放手势与自定义 HTML 首页，新增「界面模式」三选一兜底切换，并在局域网遥控区展示当前设备名、多设备提示与「扫描同局域网设备」入口。
3. **局域网扫码导源与多设备共存**：在 `rust/sourin_core/src/remote/` 新增 `ImportTvbox` / `ImportLive` / `PushSearch` 命令、受 PIN 鉴权的 `POST /api/import_source` 与只读 `GET /api/info` / `GET /api/peers`；新增 `discovery.rs`（`SO_REUSEADDR` UDP `8643` 发现，仅在遥控开启时响应且绝不携带 PIN，复用传递依赖 `socket2 = "0.6"`）；`commands_remote.rs` 与 `ffi.rs` 新增 `remote_set_device_info`、`remote_discover_peers` 及可选 `auto_fallback_port` 端口避让；`page.html` 顶栏展示设备名与类型徽章、按 `deviceId` 隔离 PIN 并提供设备切换列表与推送源面板；`lib/core/sourin_api.dart` 新增 `RemoteLanPeer` / `remoteSetDeviceInfo` / `remoteDiscoverPeers`，`lib/ui/remote_bridge.dart` 新增 `RemoteBridgeEvents` 与导入/投送回调并在 `lib/shell.dart` 接线。

## Alternatives considered

在 `Cargo.toml` 中引入完整 mDNS/DNS-SD 依赖会显著增加原生体积与跨平台适配复杂度；使用基于已有传递依赖 `socket2` 的轻量 UDP 广播/响应协议即可覆盖家庭局域网同网段多设备发现，且完全可控地排除 PIN 等敏感字段。

## Consequences

`test/tv_search_and_settings_test.dart`（6/6）、`test/remote_bridge_test.dart`（70/70）及关联搜索/设置/遥控回归（除既有的 `tvbox_config_tool_test.dart` 第 1 条主仓基线失败外）全部通过；产品代码 diff 与新增文件经 `t98` 禁用词表扫描为 0 命中。
