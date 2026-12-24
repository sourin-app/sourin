# 配置说明

> 本文原为根 [README.md](../README.md) 的「配置说明」一节，2026-10-15 拆分到 `docs/`。
> 2026-12-20 核对来源与凭据说明，适用于 `dev/next`。
> 文档地图见 [docs/README.md](README.md)；开发硬约束见 [docs/AGENTS.md](AGENTS.md)；
> 提交与评审纪律见 [CONTRIBUTING.md](../CONTRIBUTING.md)。

---

# 配置说明

> 本文是最详细的一篇 —— 所有可调项、它们存在哪、怎么手改。

配置分**三层**，从「用户点的」到「系统级的」：

```text
① 界面设置      设置页里能点的开关与滑杆        → ui-prefs.json
② 数据目录文件  源列表 / 订阅 / 同步 / 数据库   → 见 [DATA-DIR.md](DATA-DIR.md)
③ 环境变量      编译期与运行期的逃生开关        → 进程环境
```

## ① 界面设置（`ui-prefs.json`）

全部偏好都是**扁平键值对**，存在 `<数据目录>/ui-prefs.json`。
文件不存在 / 损坏时**降级为空偏好**（不会让应用起不来）。

### 外观

| 键 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `dsh.theme` | `system` / `light` / `dark` | `system` | 跟随系统 / 浅色 / 深色 |
| `dsh.pageTransition` | `slideRight` / `fade` / `slideUp` / `zoom` / `fadeUp` / `none` | `slideRight` | 页面切换动画风格 |
| `dsh.homeSource` | 源 id | 空 | 首页默认站点 |

### 窗口

| 键 | 取值 | 说明 |
|---|---|---|
| `dsh.window.bounds` | `x,y,w,h` | 上次的窗口位置与大小。**会自动夹进显示器工作区**（扣掉任务栏）—— 换分辨率 / 拔掉副屏后不会跑到屏幕外 |
| `dsh.closeAction` | `ask` / `tray` / `quit` | 点 X 的行为。`ask` = 每次都问；选过一次之后自动记住 |

### 播放

| 键 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `dsh.playprefs.lastVolume` | 0 ~ 100 | 95 | 上次的音量 |
| `dsh.playprefs.lastSpeed` | 0.5 ~ 3.0 | 1.0 | 上次的倍速 |
| `dsh.playprefs.endAction` | `none` / `next` / `loop` | — | 播完之后干什么 |
| `dsh.playprefs.episodeStartAction` | `fromStart` / `prompt` | `fromStart` | 切集时从头播放或显示提示 |
| `dsh.playprefs.countdownBeforeNext` | 秒 | — | 「下一集」倒计时秒数 |
| `dsh.playprefs.keepSourceOnNext` | 历史值 `0` / `1` | 不读取 | 遗留字段，不影响播放；界面没有对应开关 |
| `dsh.playprefs.autoSkip` | `0` / `1` | — | 自动跳过片头片尾 |
| `dsh.playprefs.hwdecMode` | `auto` / `auto-safe` / `no` / … | `auto` | 硬解模式，直接透传给 mpv 的 `hwdec` |
| `dsh.playprefs.videoZoom` | 50 ~ 200 | 100 | 画面缩放百分比 |

> `hwdecMode` 是最常需要手改的一项。播某些老片源花屏 / 黑屏时，改成 `no`（软解）
> 通常能解决 —— 在设置页「播放与下载」里就能切，不用改文件。

### 下载

| 键 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `dsh.download.concurrency` | 0 ~ 8 | 4 | **片段**下载的并发数（0 = 不限制）。整片下载**不走这个** —— 它固定串行，把带宽留给播放 |
| `dsh.cache.limitMb` | 64 / 128 / 256 / 512 | 256 | 片段缓存上限。超了从**最旧**的开始删 |

> **整片下载不受缓存上限管**。它落在 `视频/源影/<剧名>/`，是你自己的文件，
> 不会被自动淘汰 —— 否则下一集就会把上一集删掉。

### 弹幕

| 键 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `dsh.danmaku.enabled` | `0` / `1` | 1 | 弹幕总开关 |
| `dsh.danmaku.fontScale` | 见设置页滑杆范围 | — | 字号缩放 |
| `dsh.danmaku.opacity` | 见设置页滑杆范围 | — | 不透明度 |
| `dsh.danmaku.speed` | 见设置页滑杆范围 | — | 滚动速度 |
| `dsh.danmaku.area` | 见设置页滑杆范围 | — | 显示区域（占屏比） |
| `dsh.danmaku.appId` | 字符串 | 空 | 弹幕 API 的 AppId（用户填写时优先） |
| `dsh.danmaku.appSecret` | 字符串 | 空 | 弹幕 API 的 AppSecret（用户填写时优先） |

> 用户填写的 `appId` / `appSecret` 会明文保存在 `ui-prefs.json`，用于需要认证的弹幕 API。
> 不要公开该文件。这两项不用于登录内容源。

### 字幕

| 键 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `dsh.subtitle.enabled` | `0` / `1` | 1 | 字幕自动加载总开关 |
| `dsh.subtitle.autoLoad` | `0` / `1` | 1 | 播放时自动匹配外挂字幕 |
| `dsh.subtitle.languages` | 逗号分隔 | — | 优先语言（如 `zh,en`） |
| `dsh.subtitle.lastKeyword` | 字符串 | 空 | 上次搜索字幕用的关键词 |
| `dsh.subtitle.attribution` | `0` / `1` | 1 | 是否显示字幕来源标注 |

### 源偏好

| 键 | 取值 | 说明 |
|---|---|---|
| `dsh.srcpref.<provider>:<id>` | 源 id / 线路 code | 每部剧**单独记住**上次用的源或线路。换源/切线后下次打开优先恢复并滚入可视区 |
| `dsh.source.quality.v1` | JSON 映射 | 源级实测最高清晰度与有效/无效状态缓存（24 小时 TTL，用于搜索/详情/换源的清晰度优先排序） |
| `dsh.bili.*` | — | 外部弹幕的分集绑定、自动更新开关与间隔、上次同步时间 |

### 来源与备用地址（2026-11-09）

在「设置 → 源」导入 TVBox、添加直播或安装 JS 插件（支持 GitHub），并管理源开关、类型、聚合来源和地址。首页直接展示各个可用源；「调整顺序」单独保存首页顺序，并显示各源来自哪个聚合订阅。相同站点有多个提供方时，可以选择其中一个或多个，也可以全部关闭。

TVBox 订阅、直播订阅和远程 JS 插件各有一个主地址，最多八个备用地址，每行一个。备用地址应提供同一份订阅或同一个插件。主地址请求失败、拒绝访问或内容无效时依次尝试备用；成功的地址会短期优先使用，五分钟后重新尝试主地址。插件身份不匹配会终止本次下载，避免更新成其它插件。所有备用尝试保留同一代理策略。多地址只负责订阅、插件下载与刷新，不保证其中每个站点都能播放。

地址设置和源开关分别保存，刷新订阅不会自动启用手动关闭的源。声明式源停止新增和运行，旧配置与历史继续保留。代理地址统一在「全局代理」设置；历史 TVBox 引擎的接入仍在逐项验证，不能把订阅下载遵守代理等同于全部引擎已经覆盖。

**备用地址不用于解析播放页。** 它只用于获取订阅或插件。客户端没有默认公网解析服务。TVBox 的 `parses[]` 只对支持该配置的源生效，不为 JS 插件提供解析接口。各类源的条件见[来源与插件说明](TVBOX-PAN-STATUS.md)。

「设置 → 备份与恢复」中的云盘同步使用 WebDAV，与媒体目录访问和插件的登录状态分开配置。客户端没有商业网盘专用账号入口。

## ② 数据目录文件

| 文件 | 内容 | 能否手改 |
|---|---|---|
| `ui-prefs.json` | 上面所有界面偏好 | ✅ 改完重启生效 |
| `provider-order.json` | 源列表的顺序 | ✅ 数组顺序 |
| `disabled-providers.json` | 被停用的源 id | ✅ |
| `third-party-providers.json` | 第三方源持久化 | ⚠️ 一般别手改 |
| `tvbox-sources.json` | TVBox 订阅来源（每个源从哪个配置来） | ⚠️ 通过「设置 → 源」维护订阅，链接可能含敏感参数 |
| `source-catalog.json` | 来源身份、主备地址、提供方选择与近期成功地址 | ⚠️ 使用「设置 → 源」修改 |
| `global-proxy.json` | 代理模式、地址、绕过规则和用户名等 | ⚠️ 使用「全局代理」修改，代理密码由系统凭据存储管理 |
| `github-discovery.json` | GitHub 发现设置、候选、检查时间与通知 | ⚠️ 使用发现页面修改；候选需手动启用 |
| `remote-pref.json` | 手机遥控的开关与端口 | ✅ |
| `sync-settings.json` | WebDAV 云同步配置 | ⚠️ **密码不在这个文件里**（走系统凭据存储） |
| `dsh-media.db` | SQLite：收藏 / 历史 / 进度 / 片头片尾 | ⚠️ 建议只读 |
| `plugins/*.js` | 已安装的插件 | ✅ 见 [PLUGINS.md](PLUGINS.md) |
| `plugins/.data/*.json` | 插件配置及私有数据，可能包含登录态 | ⚠️ 不是系统钥匙串，请勿公开 |
| `logs/` | 运行日志（Dart + Rust 按天合写，可在设置页或播放器面板一键打开所在位置/导出） | ✅ 排查问题看这个 |
| `playback-cache-v1/` | 跨重启视频磁盘缓存（支持按影片分组清理与容量上限设置） | ⚠️ 使用「数据管理 → 管理缓存明细」清理 |
| `mpv-cache/` | 播放器解复用缓存 | ✅ 可随时删 |
| `clip-cache/` | 片段下载缓存 | ✅ 可随时删（设置页有「清空」） |

## ③ 环境变量

### 编译期（`--dart-define`）

| 变量 | 说明 |
|---|---|
| `DATA_DIR_OVERRIDE` | 覆盖应用数据目录。开发与测试使用隔离目录，并单独隔离系统凭据与下载路径，见 [DATA-DIR.md](DATA-DIR.md) |
| `DANDANPLAY_APP_ID` | 外部弹幕服务的官方 API 凭证（AppId）。仓库里只有空占位符，发版时构建期注入（见下发版说明）；空缺时回落到用户自填凭证 |
| `DANDANPLAY_APP_SECRET` | 外部弹幕服务的官方 API 凭证（AppSecret）。**敏感值** —— 只放 GitHub secrets，绝不写进仓库 |

```bash
flutter build windows --release -t lib/shell.dart \
  --dart-define=DATA_DIR_OVERRIDE=D:\tmp\sourin-dev
```

> ⚠️ 这一条很重要：**真实用户数据目录是 `%APPDATA%\app.sourin.player`**，
> 里面有真实的收藏、进度、片头片尾。开发调试时一定要用 `DATA_DIR_OVERRIDE` 隔离，
> 否则一次写探针就可能把用户数据改掉。

#### 外部弹幕服务凭证（发版说明）

外部弹幕识别（番剧/条目匹配）需要一对官方凭证：`DANDANPLAY_APP_ID` /
`DANDANPLAY_APP_SECRET`。开源仓库里只有空占位符 —— 发版时由 GitHub Actions
在构建期注入：

1. 到该外部弹幕服务的开放平台申请一对 AppId / AppSecret。
2. 本仓库 **Settings → Secrets and variables → Actions** 里新增两个 secret：
   `DANDANPLAY_APP_ID` 与 `DANDANPLAY_APP_SECRET`。
3. `.github/workflows/build.yml` 已接好通道：凭证 env 只挂在三个平台的
   **构建那一步**（`env: DANDANPLAY_APP_ID: ${{ secrets.DANDANPLAY_APP_ID }}`，
   Secret 同理）—— 不挂 job 级，避免「全量测试」与第三方 Action 也读到 Secret
   （最小权限）。构建命令自动追加对应 shell 语法的引用：Windows 是
   `--dart-define=DANDANPLAY_APP_ID="$env:DANDANPLAY_APP_ID"`，macOS / Android
   是 `--dart-define=DANDANPLAY_APP_ID="$DANDANPLAY_APP_ID"`。
4. fork 的 PR 拿不到 secrets（GitHub 内建规则）⇒ 构建出的包与未配置时行为逐字一致：
   App 回落到用户自填凭证，无需任何额外处理。

⚠️ 凭证真值只允许存在于 GitHub secrets 与开发者本机环境，**永远不要**写进
README、源码、issue 或截图。

### 运行期（进程环境变量）

| 变量 | 取值 | 说明 |
|---|---|---|
| `SOURIN_RENDERER` | `impeller` | Windows 默认使用 Skia 渲染；遇到显卡兼容问题时，设为 `impeller` 并重启可切回原后端。仅影响渲染，不改数据或界面偏好；Flutter 显式引擎开关优先。 |
| `SOURIN_DRAG_SELFTEST` | `1` | 启动时跑一次「标题栏拖拽」自检然后退出。结果写到 `%TEMP%\sourin_drag_selftest.txt` |
| `SOURIN_WF_DEPENDS_ON_SIZE` | `0` | 让窗口边框**不**注册尺寸依赖（模拟修复前的行为，用来复现「白角」）。**只用于验证** |
| `SOURIN_LOG_DIR` | 目录路径 | 覆盖 Dart 与 Rust 侧按天日志输出目录（优先于默认 `<数据目录>/logs`） |
| `SOURIN_LOG_FILE` | 文件路径 | 覆盖 Rust 侧完整日志文件路径（优先级高于 `SOURIN_LOG_DIR`） |
| `SOURIN_KEYRING_SERVICE` | 服务名 | 指定系统凭据服务名前缀，分别隔离代理、WebDAV 同步、凭据同步口令和 GitHub 发现凭据。测试使用独立的非空值 |
| `SOURIN_NO_REMOTE_AUTOSTART` | 任意 | 不自动启动手机遥控服务 |
| `SOURIN_PREFETCH_DISABLE` | 任意 | 关掉流代理的预取。★ 在**构造** `StreamProxy` 时读一次并存进实例字段（2026-10-08 改）—— 改前是每次请求现读全局，会让并发跑的测试互相干扰（见 `streamproxy.rs` 的 `prefetch_switch_is_per_instance_not_process_global`） |
| `SOURIN_PREFETCH_DEBUG` | 任意 | 打开预取的调试日志 |

> 默认全部**关闭** —— 生产行为与不设这些变量时逐字相同。
