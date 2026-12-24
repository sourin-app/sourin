# 插件开发与开放/私有索引市场

> 适用于 `dev/next`（2026-12-22 核对）。文档地图见 [docs/README.md](README.md)；开发硬约束见 [docs/AGENTS.md](AGENTS.md)；提交与评审纪律见 [CONTRIBUTING.md](../CONTRIBUTING.md)。

---

插件是**单个 JS 文件**，运行在 Rust 侧的 QuickJS 沙箱中（每次调用独立上下文、24 MiB 堆上限与墙钟时间熔断）。

> 当前可用的全部宿主接口以 [rust/sourin_core/src/plugins/mod.rs](../rust/sourin_core/src/plugins/mod.rs) 为准。
> 宿主不提供旧版 `host.pan` 接口；插件需要播放时应返回可播放的媒体地址，不能依赖宿主内置任何商业网盘私有协议。

## 订阅能力声明

在文件头使用 `@csp CatalogA, CatalogB`，类名区分大小写，可省略 `csp_` 前缀。仅使用字母、数字和下划线。内置协议优先；多个已启用插件匹配时按用户排序选择。已停用插件的参数不会作为远程规则地址请求。

在订阅子源中，`host.runtime.ext` 是当前条目的参数文本，普通插件调用时为空值。不要把该参数写入全局配置、日志或不相关的网络请求。不同子源拥有独立的媒体标识，插件配置和登录仍由同一安装实例管理。缺少实现时，仅对明确的规则或单一接口配置做有界的协议判断；不执行订阅里的任意程序。

## 分享解析

插件在头部用 `@shareHosts share.example.invalid, files.example.invalid` 声明允许接收的精确主机，不接受通配符。可提供同步或异步 `canHandleUrl(url)`、`expandShare(url)` 和 `resolveShare(url, req)`。

- 内容源的剧集 ID 为分享地址时，展开返回 `{episodes:[{id,title,order,flag}],sources?:[]}`；保留内容源原线路。子集 ID 必须稳定且唯一。请求 `req.episodeId` 为匹配到的原始子集 ID，地址变化且无法匹配时需重新选集。
- 内容源只在取流时返回分享候选时，直接调用解析方法；多文件没有唯一选择应拒绝，不按大小或位置猜测。返回 `StreamCandidate[]`；需要代理时声明 `headers` 和 `notWebReady:true`。需登录时抛出前缀为 `unauthorized:` 的错误，不附带授权信息。
- 宿主按已启用源排序，只将完整链接交给主机匹配者或明确认领无查询参数分享源站的旧解析器；不复制内容源请求头。不要安装不受信任的插件。

## 统一索引清单与生态市场（公开 + 私有隔离）

市场源初始为空，不内置任何第三方仓库。客户端采用**同一套静态清单协议、两条物理隔离通道**：

### 1. 统一清单：`sourin-index.json`（v2，兼容 `plugins.json`）

解析仓库或目录时，宿主优先读取根目录 `sourin-index.json`，不存在时回退读取 `plugins.json`。一份清单可同时托管 **JS 插件、聚合点播源、直播列表与推荐分仓**：

```json
{
  "schemaVersion": 2,
  "name": "示例综合仓库",
  "plugins": [
    {
      "id": "catalog",
      "name": "目录扩展",
      "path": "plugins/catalog.js",
      "version": "1.2.0",
      "sha256": "<64位小写hex>",
      "description": "浏览自建目录",
      "type": "video-site",
      "csp": ["CatalogA"],
      "login_required": false
    }
  ],
  "sources": [
    {
      "id": "vod-main",
      "name": "综合点播订阅",
      "kind": "tvbox",
      "path": "sources/vod.json",
      "sha256": "<64位小写hex>",
      "requiresPlugins": ["catalog"],
      "requiresCsp": ["CatalogA"]
    }
  ],
  "lives": [
    {
      "id": "live-main",
      "name": "直播订阅",
      "kind": "m3u",
      "path": "lives/main.m3u",
      "sha256": "<64位小写hex>"
    }
  ],
  "registries": [
    { "name": "推荐社区分仓", "input": "owner/another-repo" }
  ]
}
```

- **路径安全与单条容错**：所有 `path` 必须为清单同目录内的安全相对路径（禁止 `..`、绝对 URL 或跨站跳转）。新版清单按条目级容错，单条非法时跳过并记录告警，不再因单条错误导致整仓不可用。
- **完整性校验与加速镜像**：公开市场源支持在弹窗中配置可选 HTTPS 加速镜像前缀，按 `镜像 → jsDelivr CDN → raw.githubusercontent.com → GitHub Contents API` 顺序回退；当清单包含 `sha256` 时安装前强制校验字节哈希，若镜像内容被篡改则自动拦截并回退至直连通道。
- **源与配套插件联动**：导入 `sources[]` 时若检测到 `requiresPlugins` / `requiresCsp` 在本机缺失且市场内有对应插件，界面提供「一并安装配套插件并导入」确认。
- **社区自动发现**：公开市场搜索 `topic:sourin-repo` 与 `topic:sourin-plugin`，固定过滤 `archived:false fork:false is:public` 并按最近更新排序，复用 `default_branch` 与已配 GitHub Token，禁止对社区仓触发目录递归扫描。
- **单仓无清单预览**：仅用户手动预览单个公开仓库且缺少清单时，才退回扫描至多 24 个目录、256 个 `.js`（按前 2048 字节头部 `@id`/`@name` 筛选）。

### 2. 私有索引通道（独立鉴权与防泄露护栏）

维护者自用或小范围分发的私有插件与订阅源可直接复用同一份 `sourin-index.json`，在市场点击「添加私有源」接入：

| 方式 | 接入形式 | 传输与安全约束 |
|---|---|---|
| **GitHub 私有仓库** | `owner/repo` + 单仓 `Contents: Read-only` Fine-grained PAT | 强制仅走 `https://api.github.com/repos/.../contents`，严禁走任何公开镜像、CDN 或 raw 回退 |
| **自建 HTTPS + 口令** | 清单或目录 HTTPS 地址 + Bearer Token | 仅向目标站点发送 `Authorization` 头，禁止放入 URL 查询参数 |
| **WebDAV 目录** | WebDAV 目录/清单地址 + 用户名与密码 | 支持 HTTPS 或局域网/回环地址，通过 Basic 鉴权读取目录内清单与文件 |

- 所有私有源凭据按 `registry_id` 独立保存在本机系统钥匙串（`CredentialRole::PluginRegistry`），**绝不写入明文 JSON 配置文件**，移除私有源时同步清除钥匙串凭据与磁盘缓存；
- 私有源导入的直播列表缓存在本机 `data_dir/private-lives/` 下，不落盘任何访问令牌；诊断摘要默认屏蔽私有仓库地址。

### 3. 安装校验与版本升级

安装时校验 `@id`、`@version` 与可选 `sha256`；同 ID 不同来源不得静默覆盖。只有已登记相同来源地址且远端 SemVer 严格更高时才提示更新（忽略 `+build` 构建元数据），更新时保留 `plugins/.data/<id>.json` 中的用户配置与登录态，并将旧版本归档至 `plugins/.versions/` 支持回滚。

## 最小插件

下面用一条本地构造的记录说明分类、搜索、详情和取流的返回格式。媒体地址为占位符，不能用于实际播放。

```javascript
/** @id my-source @name 我的源 @version 1.0.0 */

const item = { id: '1', title: '示例影片' };
const episodes = [
  { id: 'ep1', title: '第一集', order: 1 },
  { id: 'ep2', title: '第二集', order: 2 },
];

globalThis.plugin = {
  capabilities: {
    vod: true,
    search: true,
    live: false,
    loginRequired: false,
  },

  categories: [{ id: 'series', name: '剧集' }],

  async home() {
    return [{
      id: 'recent',
      title: '最近更新',
      source: { type: 'category', categoryId: 'series' },
    }];
  },

  async list({ categoryId, page }) {
    const items = categoryId === 'series' && page === 1 ? [item] : [];
    return { items, page, pageCount: 1 };
  },

  async search(keyword, page) {
    const items = page === 1 && item.title.includes(keyword) ? [item] : [];
    return { items, page, pageCount: 1 };
  },

  async detail(id) {
    if (id !== item.id) throw new Error('not_found: 未找到影片');
    return {
      ...item,
      sources: [{ code: 'main', title: '默认', count: episodes.length }],
      episodes,
    };
  },

  async resolve(id, { episodeId }) {
    if (id !== item.id || !episodes.some(ep => ep.id === episodeId)) {
      throw new Error('not_found: 未找到选中的剧集');
    }
    const url = 'https://media.example.invalid/' + episodeId + '.m3u8';
    return [{ url, kind: 'hls', label: '默认' }];
  },
};
```

头部注释里的 `@id` 和 `@name` 必填。更新时保持 `@id` 不变，以便沿用该源的配置和记录。

可选头部注释 `@type` 用于声明插件源形态（例如 `video-site`、`aggregator`、`iptv`、`emby`、`pan`、`other`）。宿主会去空白转小写后透传到 `ProviderManifest.source_type`；未声明时省略该字段，`manifest.kind` 保持 `"js"`。

本例使用普通剧集 ID。`resolve` 的第一个参数是条目 ID，第二个参数中的 `episodeId` 对应选中的剧集。
如果源用 HTTP(S) 地址作剧集 ID，宿主会兼容旧插件，将该地址也作为第一个参数传入。

## 可用的 host API

| API | 说明 |
|---|---|
| `host.http.get(url, opts)` | GET，返回**响应体字符串** |
| `host.http.post(url, body, opts)` | POST |
| `host.http.raw(method, url, opts)` | 支持 `GET`/`POST`/`PUT`/`DELETE`/`HEAD`（不区分大小写，非法方法返回明确错误）。返回 JSON 文本（需 `JSON.parse`），结构为 `{status, body, setCookie, headers, timeout}`：`setCookie` 为数组，`headers` 为小写键名的响应头对象（如 `location`、`content-type`），`timeout` 表示是否因超时中止 |
| `host.log.debug/info/warn/error(msg)` | 写进应用日志（四级） |
| `host.store.get/set/remove(k[, v])` | 插件私有存储（落在 `plugins/.data/<id>.json`），值是**字符串** |
| `host.config.get/getBool/getNumber/getString/all()` | 读用户在设置页填的值 |
| `host.util.*` | 通用小工具：`urlEncode` / `urlDecode` / `sleep(ms)`（异步 Promise，上限 30000ms）/ `base64Encode` / `base64Decode`（UTF-8） / `md5` / `sha1` / `sha256` / `hmacSha256(key, msg)`（哈希与 HMAC 均返回小写十六进制） |
| `host.util.aesCbcEncrypt(input,key,iv,opts?)`、`aesCbcDecrypt(input,key,iv,opts?)` | 兼容已有协议的 AES-CBC / PKCS7。密钥 16/24/32 字节，IV 16 字节；`keyEncoding`/`ivEncoding` 支持 `utf8`（默认）/ `base64` / `hex`，可选 `inputEncoding` 与 `outputEncoding`（`utf8`/`base64`/`hex`，兼容旧 `encoding` 选项），支持任意二进制字节往返；错误抛异常。 |
| `host.util.rsaEncrypt(input,publicKeyPem,opts?)` | 兼容已有协议的 RSA PKCS#1 v1.5 公钥加密；PEM 支持 SPKI 与 PKCS#1；`opts` 可选 `inputEncoding`（默认 `utf8`）与 `outputEncoding`（默认 `base64`），均支持 `utf8`/`base64`/`hex`。不得用于代替传输认证。 |
| `host.util.gzipCompress(input,opts?)`、`gzipDecompress(input,opts?)` | 标准 gzip 压缩与解压。`gzipCompress` 默认 `inputEncoding: 'utf8'`、`outputEncoding: 'base64'`；`gzipDecompress` 默认 `inputEncoding: 'base64'`、`outputEncoding: 'utf8'`（均支持 `utf8`/`base64`/`hex`，解压上限 16 MiB，非法数据或超限抛异常）。 |
| `host.base()` | ★ 多域名池：当前该用的域名。见下方「多域名池」一节 |
| `host.extract.regex(text, pattern)` | ★ 按正则提取，返回 `string[]`。见下方「通用提取器」 |
| `host.extract.json(text, path)` | ★ 按路径取 JSON 值，返回 **JSON 文本**或 `'null'` |
| `host.playback.probe(url)` | ★ 探测地址：能不能放 / 什么流 / 有没有 DRM / 跳转过没。见下方「播放地址探测」 |

> `opts` 支持 `headers`（对象；同名请求头只保留**第一个**）。`host.http.raw` 的 `opts` 还支持 `body`（可选 UTF-8 字符串）、`bodyBase64`（可选 Base64 编码原始二进制请求体，优先于 `body`，上限 16 MiB）、`responseEncoding`（可选 `'utf8'` 默认或 `'base64'` 返回原始字节 Base64，上限 16 MiB）、`followRedirects`（可选布尔，默认 `true`；设为 `false` 时不自动跟随重定向，便于读取 `302` 与 `headers.location`，且继续遵循宿主站点代理策略）以及 `timeoutMs`（可选正整数毫秒，范围 `100..=120000`，超时后返回 `status: 0, timeout: true`，适合长轮询接口）。

> ⚠️ **2026-10-17 更正**：本表原写作 `host.cache.*` —— **宿主从来没有这个 API**
> （`plugins/mod.rs` 里注入的是 `host.store`，全仓搜 `cache` 零注入点）。
> 同时漏了 `config` / `util` / `base`。原表是凭印象写的，没有对照注入代码。

## 安装插件

在「设置 → 源」选择安装方式。JS 代码会在本机运行，安装前请核对来源与脚本内容。

| 入口 | 用途 |
|---|---|
| **安装 JS** | 粘贴插件源码或输入插件链接，在「添加插件」中选择使用哪一种。 |
| **插件市场** | 添加多个仓库、公开 HTTPS 清单或单个 JS 地址，也可直接搜索 GitHub 后预览、勾选安装。 |

「导入 TVBox」直接读取配置，不安装或生成 JS 插件。
支持的配置类型和播放条件见[来源与插件说明](TVBOX-PAN-STATUS.md)。

### 插件存储与账号

`host.store` 是按插件隔离的文件存储，不是系统钥匙串。`host.config` 读取本插件的配置。
插件按自身实现提供登录功能，不能读取宿主的 WebDAV 同步账号来访问媒体库。

若插件需要基于 Web 页面的登录态，可在 `capabilities` 中声明通用网页登录三元组（宿主机与前端不内置任何站点逻辑，完全按声明驱动）：

```javascript
capabilities: {
  login_supported: true,
  login_web_url: 'https://login.example.invalid/auth',
  login_web_cookie_domain: 'example.invalid',
  login_web_cookie_keys: ['session_token'],
}
```

- **宿主校验规则**：`login_web_url` 须为合法 `https://` 公网域名（禁止内嵌凭据、IP 或 localhost）；`login_web_cookie_domain` 须为多标签有效域名且与 URL 主机名按标签边界匹配；`login_web_cookie_keys` 须包含 1 到 16 个合法 Cookie 键名（仅允许 ASCII 字母、数字、`_`、`-`、`.`）。任一项未通过校验时三元组整体忽略。
- **前端自动捕获流程**：客户端在内置 WebView 中打开 `login_web_url`，仅在匹配 `login_web_cookie_domain` 的页面中检测到全部 `login_web_cookie_keys` 齐备且相对打开前基线发生变化后，组装成 `k=v; ...` 字符串直接调用插件的 `login('', cookieString)` 完成登录与持久化。

请勿把账号或登录态写入脚本、日志或示例。备份和同步对插件私有数据的处理见[数据目录](DATA-DIR.md)。

## 弹幕能力（2026-10-16 新增）

插件可以**提供**某一集的弹幕，也可以**发送**弹幕。两者是**独立**的能力位 ——
因为「能取弹幕」的站点远多于「能发弹幕」的站点（取 = 公开读接口，
发 = 要登录 + 签名 + 风控）。

### 能力位

```javascript
capabilities: {
  danmaku: true,      // ① 能提供某集的弹幕列表
  danmakuSend: true,  // ② 能发送弹幕
}
// 已实现 danmakuSend() 但当前条目不支持发送时，应抛出带 unsupported: 前缀的错误。
```

两个都**默认 false** —— 老插件不声明，行为与今天完全一致。

> ⚠️ `danmakuSend` 只决定**界面上发送入口出不出现**。
> 「真正能不能发」看插件**有没有实现 `danmakuSend()`** ——
> 只声明不实现会走到「该源不支持发送」这条降级路径（不报错，但发不出去）。

### 取弹幕：`danmakuList(req)`

```javascript
async danmakuList(req) {
  // req = {
  //   provider,      // 源 id（宿主填，一般不用）
  //   mediaId,       // 条目 id      ★ 已剥掉 "provider:" 前缀
  //   episodeId,     // 剧集 id      ★ 已剥掉前缀
  //   title?,        // 作品名    —— 按标题搜索弹幕库时用
  //   episodeTitle?, // 剧集名    —— 同上
  //   duration?,     // 时长秒    —— 裁时间轴时用
  // }
  return {
    items: [
      { cid: 101, p: '1.5,1,16777215,u1', m: '第一条弹幕' },
      { p: '3.0,5,255,u2', m: '这条没给 cid —— 见下方说明' },
    ],
    source: 'my-source:777',  // 可选：这条弹幕从哪来（排错用）
    truncated: false,          // 可选：上游是否被截断
  };
}
```

### wire 格式：**与 dandanplay 协议一致**

`items` 的每一项就是 dandanplay 的 `{cid, p, m}`。**这是本协议的一等公民**，
不是「顺便兼容」—— 因为：

```text
① 宿主渲染层**已经有**这个格式的解析器 ⇒ 插件输出直接喂它，零转换
② 它是**多方交集**：dandanplay 生态、外部视频源弹幕 XML 都落在这个形状上
   （外部视频源的 <d p="时间,模式,字号,颜色,…"> 只是段位不同，一次重排即可）
③ 所以插件接一个**走 dandanplay 协议的上游**几乎是直译，不用发明映射表
```

`p` 串的分段：

```text
"出现时间秒,模式,颜色,用户ID"

  时间   秒，可带小数（如 1.5）
  模式   1 = 滚动（右→左）   4 = 底部固定   5 = 顶部固定
         ⚠️ 其余取值一律按**滚动**处理（不丢弃 —— 历史数据格式很杂）
  颜色   十进制 24 位 RGB（白 = 16777215 = 0xFFFFFF）
  用户ID 可空
```

### ★★★ `cid` 可省略，但**必须知道它的代价**

`cid` 是**可选**的。有些上游（外部视频源弹幕 XML）根本没有这个概念，
硬要求会逼你去**编一个假 id** —— 那比缺它更糟。

但宿主渲染层原来的解析器在 `cid` 缺失时会**整条丢弃、且不抛异常**：
```text
插件明明取到了 100 条 → 用户看到「加载成功但一条都没有」→ 无从排查
```

⇒ 所以**宿主侧已经自动补位**（按下标 + 1）。你**不需要**自己编 cid。

> 如果你确实知道上游的真 cid（如 dandanplay 系），**照实给** ——
> 补位只补空缺，不会覆盖你给的值。真 cid 对去重/去黑名单更有用。

### 发送弹幕：`danmakuSend(req)`

```javascript
async danmakuSend(req) {
  // req = {
  //   provider,
  //   episodeId,   // ★ 已剥前缀
  //   text,        // 正文
  //   time?,       // 出现时间秒（默认 0 = 当前进度）
  //   mode?,       // 1 滚动 / 4 底部 / 5 顶部（默认 1）
  //   color?,      // 十进制 RGB（默认 16777215 白）
  //   progressMs?, // 当前播放进度（毫秒）—— 按进度发的站点用
  // }
  return { ok: true, id: '上游给的弹幕 id' };
}
```

### ★★★ 三条硬纪律（不支持就说不支持）

用**错误前缀**声明失败类型（与其它方法同一套约定）：
不支持发送时应抛出异常，不要返回表示成功的空结果。

```javascript
throw new Error('unsupported: ...')   // 该源不支持弹幕 / 不支持发送
throw new Error('unauthorized: ...')  // 需要登录（下一步是去登录）
throw new Error('network: ...')       // 网络问题
throw new Error('parse: ...')         // 上游改版了
```

```text
① 不支持 ⇒ 必须 throw 'unsupported: <原因>'
   ✗ 不许 return { items: [] }
     因为「这一集真的没人发弹幕」与「我不支持弹幕」是两件完全不同的事。
     空数组会让用户以为前者。

② 发送未实现 ⇒ 必须 throw 'unsupported: <原因>'
   ✗ 绝不许 return { ok: true } 假装成功
     用户会以为发出去了 → 刷新找不到 → 反复发 →
     在真站点上可能**已经触发风控封禁**。
     （宿主也把 { ok: false } 当成失败拒掉，不给「软失败」留口子。）

③ 能发但没登录 ⇒ throw 'unauthorized: ...'（不是 'unsupported:'）
   两者对用户的**下一步动作**完全不同：需要登录 → 去登录；不支持 → 别试了。
```

### 一个完整的取弹幕例子（外部视频源 XML → wire）

```javascript
async danmakuList(req) {
  const xml = await host.http.get(
    `https://comment.example.com/${encodeURIComponent(req.episodeId)}.xml`,
  );
  if (xml.startsWith('__ERR__')) throw new Error('network: ' + xml.slice(7));

  const out = [];
  const re = /<d p="([^"]*)">([\s\S]*?)<\/d>/g;
  let m;
  while ((m = re.exec(xml)) !== null) {
    const seg = m[1].split(',');
    // ★ 上游格式：时间,模式,字号,颜色,时间戳,池,hash,弹幕ID,权重
    //   颜色在下标 3；而 wire 要的是 时间,模式,颜色,用户ID —— 必须重排
    out.push({
      p: [seg[0], seg[1], seg[3] || '16777215', seg[7] || ''].join(','),
      m: m[2],
    });
  }

  if (out.length === 0) {
    // ★ 200 但一条都没有 —— 如实说，不要返回空数组（那是"有但为空"的语义）
    throw new Error('unsupported: 该弹幕池是空的（cid=' + req.episodeId + '）');
  }
  return { items: out, source: 'example:' + req.episodeId };
}
```

> ⚠️ 上面的「颜色在下标 3」是最容易抄错的一处：
> **上游 XML 里颜色是第 4 段，wire 里是第 3 段**。直接透传上游的 `p` 串会得到
> 一串**把字号当颜色**的弹幕（全部显示成奇怪的颜色），而且不报错。

---

## 播放候选与宿主解析标记（2026-10-17）

`resolve(id, req)` 应返回候选数组。每个候选至少包含媒体地址 `url` 和与之匹配的 `kind`，例如 `hls` 或 `mp4`。如果插件只能取得播放页或分享页，请明确报告不支持，不要把网页标成媒体流。

| 可选字段 | 默认值 | 含义 |
|---|---|---|
| `needsHostResolve` | `false` | 为 `true` 表示地址尚未解析。当前客户端没有为 JS 插件配置默认解析器，未解析的候选不能播放。 |
| `siteId` | `null` | 站点代号，如 `S1`。不填写真实站名，代号本身不会启用任何站点适配器。 |
| `streamFlags` | 空对象 | 描述已知的 `drm`、`hdr` 或 `codec` 属性，不请求宿主取流。解析失败不能据此标为 DRM。 |

`host.playback.probe` 只探测给定地址，不会把网页转换为媒体流。TVBox 订阅的 `parses[]` 不是插件 API，不能通过设置这些字段来调用。

字段兼容性见[候选序列化测试](../rust/sourin_core/tests/zz_t33_host_resolve_contract.rs)，可播条件见[播放器候选模型](../lib/core/models.dart)。

---

## ★ 多域名池：`hosts` + `host.base()`（2026-10-17 新增）

> **Owner 口径（逐字）**
> 「多 host 由插件提供，自动轮值由软件本身实现」

⇒ 职责划分是**硬约束**：
```text
插件   负责「有哪些候选域名」      —— 数据
宿主   负责「选哪个、什么时候换」  —— 算法
```
⇒ 宿主侧**一行站点代码都没有**：它不认识任何具体域名，
  只处理「一批字符串 + 当前用哪个 + 失败计数」。

### 插件怎么写

```js
globalThis.plugin = {
  capabilities: { vod: true },

  // ★ 候选域名（有序 = 你给的优先级）
  hosts: [
    'https://a.example.com',
    'https://b.example.com',
  ],

  async list({ categoryId, page }) {
    // ★ 用 host.base() 拿「当前该用哪个」——不要自己写死域名
    const base = host.base()
    return host.http.get(`${base}/api/list?cat=${categoryId}&page=${page}`)
  },
}
```

| 字段 / API | 类型 | 语义 |
|---|---|---|
| `hosts` | `string[]` 可选 | 候选域名，**含协议**，末尾不要带 `/` |
| `host.base()` | `string` | 当前应使用的域名；**未声明 `hosts` 时返回 `''`** |

```text
hosts 省略 / 空数组 ⇒ 不用域名池，行为与今天完全一致（向后兼容）
hosts 只有一项      ⇒ 合法但无用（失败无处可切），宿主会记日志提醒
hosts 含重复项      ⇒ 宿主去重，保留首次出现的顺序
```

### 宿主怎么选（这是宿主的事，但你该知道行为）

```text
① 已锁定的 current（仍健康） ⇒ 继续用，不抖动
② 健康域名里 failures 最少   ⇒ 同失败数时按你给的顺序
③ 失败 3 次 ⇒ 进冷却，换下一个
④ 冷却到期 ⇒ failures **减半**（不是清零）后重新入候选
⑤ 全在冷却 ⇒ 选 failures 最少的（保证总有能用的）
⑥ 任一请求成功 ⇒ 该域名 failures 归零并**锁定**
```

> ⚠️ 为什么冷却后「减半」而不是「清零」：
> 清零会让刚恢复的坏域名**立刻被重选**、马上又失败，来回撞墙。
> 减半保留「它历史上有问题」的记忆，让它排在健康域名之后。

### ⚠️⚠️ 三条硬纪律

**1. `hosts` 只是数据，不是逻辑**
```text
✗ hosts: [...] + if (failed) base = hosts[1]     ← 插件自己在轮值，职责越界
✓ hosts: [...] + 一律用 host.base() 拼 URL
```

**2. ★ 声明了 `hosts` 却不经 `host.base()` ⇒ 整个机制失效**
```text
宿主不知道「这一次请求打的是哪个域名」⇒ 失败无法归因 ⇒ 池子形同虚设。
请求必须用 base 拼出来的 URL，否则失败不会被记到正确的域名头上。
```

**3. 域名必须是真·同构镜像，不能是不同站点**
```text
宿主会在 a 失败后**无缝换到 b**，并假设两者 API 完全一致。
若 a/b 其实是两个不同站点，切换后会给用户返回风马牛不相及的内容 ——
而且不报错，更难查。
```

### ⚠️ 声明 `hosts` 时，请自己处理缓存与域名的绑定

宿主**不会**替你清缓存。`host.store` 的 key 是你自己定的字符串，
宿主只做 `map[key]` 存取，**不参与 key 的构造**。

```js
// ✗ 危险：换域名后拿到的仍是旧服务器的数据（且看起来完全正常）
host.store.set('views', JSON.stringify(list))

// ✓ 把域名并进 key
host.store.set('views@' + host.base(), JSON.stringify(list))
}
```

> 实测依据：仓库里的 `emby.js` 用固定 key `'views'` / `'token'`，
> 不含 serverUrl。它目前不声明 `hosts` 所以还没出问题；
> 一旦加上 `hosts`，换域名后会读到旧服务器的媒体库列表。

### 宿主侧的当前状态（诚实说明）

```text
★ 已实现（rust/sourin_core/src/hostpool.rs + plugins/mod.rs 接线）：
  · 选路算法、失败计数、冷却与减半恢复
  · 失败计数与当前选择**落盘**（<dataDir>/host-pools.json，重启不忘）
  · host.base() 注入
  · 单测覆盖（含确定性、故障注入、真实网络切换）

⚠️ 截至 2026-10-17 **尚未在真实第三方插件上验证过** ——
   因为仓库内的插件（demo.js / emby.js）都还没有声明 hosts。
   端到端只用内联的假插件源码验证过。
   ⇒ 若你是在真实插件上第一个用这个能力的，请把问题反馈回来。
```

---

## ★ 通用提取器：`host.extract`（2026-10-17 新增）

> **为什么是「通用提取」而不是「内置站点解析器」**
>
> 宿主**不认识任何具体站点**，这是硬约束（见 `test/t98_no_site_names_test.dart`）。
> 站点知识（页面结构、接口地址、签名算法）全部由**你的插件**持有。
> 宿主只提供「按规则从文本里取值」这个执行能力 —— 对所有站通用。

### 两个方法

| 方法 | 返回 | 说明 |
|---|---|---|
| `host.extract.regex(text, pattern)` | `string[]` | 所有匹配的第 1 个捕获组；**无捕获组时取整个匹配** |
| `host.extract.json(text, path)` | `string`（JSON 文本）或 `'null'` | 按路径取值 |

### `regex` 的两个关键行为

```js
// ① 有捕获组 ⇒ 取第 1 组（绝大多数场景）
host.extract.regex(html, 'data-vid="([^"]+)"'));
// ⇒ ['abc123']

// ② 无捕获组 ⇒ 取整个匹配
host.extract.regex(html, 'vid=\\w+');
// ⇒ ['vid=abc123', 'vid=def456']

// ③ 没匹配到 ⇒ 空数组（不是错误）
host.extract.regex(html, 'zzz');
// ⇒ []

// ④ ★ 正则语法错误 ⇒ 抛异常（不是返回空数组）
host.extract.regex(html, '(unclosed');
// ⇒ throw: 正则语法错误: ...
```

> ⚠️ 第 ③ 与第 ④ 的**区分很重要**：
> 如果语法错误也返回空数组，你会以为「页面上没有这个字段」，
> 从而去改选择器 —— 但真正的问题是你的正则写错了。

### `json` 的路径语法

```text
a.b.c        对象嵌套
a.b[0]       数组下标
a[0].b[2].c  混用
（空串）      整个文档
```

```js
const body = await host.http.get('https://example.com/api/detail?id=1');

const title = JSON.parse(host.extract.json(body, 'data.title'));
const ep1   = JSON.parse(host.extract.json(body, 'data.episodes[0].url'));
const ep2   = JSON.parse(host.extract.json(body, 'data.episodes[1].url'));

// ⚠️ 返回的是 JSON **文本**，要自己 JSON.parse
//    与 host.config.get 一致：跨 QuickJS 边界传字符串比传对象稳

// 路径不存在 ⇒ 得到 'null'，可以这样兜：
const year = JSON.parse(host.extract.json(body, 'data.year') ?? 'null') ?? 2024;
```

> ⚠️ 「路径不存在」返回 `'null'` 而**不抛异常**：
> 解析页面时「某个字段没有」是常态（页面结构会变），
> 每次都抛异常没法用。只有**路径语法错误**才抛。

### 完整可运行示例

```js
/** @id myplugin @name 我的源 */
globalThis.plugin = {
  capabilities: { vod: true },

  async resolve(id) {
    // ① 抓页面
    const html = await host.http.get(`https://example.com/v/${id}`);

    // ② 从 HTML 里取视频 id
    const ids = host.extract.regex(html, 'data-vid="([^"]+)"');
    if (!ids.length) throw new Error('页面里没找到 data-vid');

    // ③ 用 id 调接口
    const body = await host.http.get(
      `https://example.com/api/play?vid=${ids[0]}`,
    );

    // ④ 从 JSON 取播放地址
    const url = JSON.parse(host.extract.json(body, 'data.playUrl'));
    if (!url) throw new Error('接口没返回 playUrl');

    // ⑤ 交给宿主
    return [{ url, quality: '原画', kind: url.includes('.m3u8') ? 'hls' : 'mp4' }];
  },
};
```

> 这个示例的完整可运行版本（含本地 http server 与真实请求）见
> `rust/sourin_core/tests/t41_extract_e2e.rs`（`cargo test --test t41_extract_e2e`）。

### 宿主侧的当前状态（诚实说明）

```text
★ 已实现：host.extract.regex / host.extract.json
  · 纯函数实现（不碰网络/磁盘），单测 11 条
  · 契约测试 4 条（从 JS 侧真调用，走 QuickJS → Rust 全链路）
  · 端到端 1 条（本地 http server 喂真实响应，插件真的解析出来）
  · 故障注入验证过：把数组下标改错 ⇒ 单测 2 条红 + 端到端红

⚠️ 未做（下一步）：
  · host.playback.probe —— 探测地址能不能放
  · DRM 嗅探 —— 读 #EXT-X-KEY / ContentProtection
  · 错误分类 —— 把播放失败翻译成人类能懂的类别
```

---

## ★ 播放地址探测：`host.playback.probe`（2026-10-17 新增）

> **它回答什么**：这个地址能不能放、是什么流、有没有 DRM、跳转过没有。
>
> **为什么需要**：插件拿到的地址可能被防盗链拦截返回 HTML 错误页、
> 可能是 DASH（本播放器未实现）、可能带 DRM（架构上不可能播）。
> 不先探测就交给播放器 ⇒ 用户看到黑屏，而你查不出原因。

### 调用

```js
const r = JSON.parse(await host.playback.probe(url))
```

### 返回字段

| 字段 | 类型 | 说明 |
|---|---|---|
| `verdict` | string | 结论标签，见下表 |
| `kind` | string | `Hls` / `Dash` / `Mp4` / `AudioOnly` / `WebEmbed`（仅 playable/dash 时有值） |
| `contentType` | string | **原始** Content-Type 响应头（空串 = 响应没带） |
| `statusCode` | number | HTTP 状态码（0 = 请求没发出去） |
| `redirected` | bool | 是否发生过跳转 |
| `finalUrl` | string | 跳转后的**最终**地址（未跳转时等于入参） |
| `message` | string | 给用户看的一句话 |
| `retryable` | bool | 是否值得重试 |

### `verdict` 五种取值 —— **必须能区分**

| verdict | 含义 | retryable | 用户该做什么 |
|---|---|---|---|
| `playable` | 可以尝试播放 | false | 直接播 |
| `dash_unsupported` | DASH 格式，**本播放器未实现** | false | 换源 |
| `drm` | 受 DRM 保护，**架构上不可能播** | false | 换源（换播放器也没用） |
| `not_a_stream` | 地址能访问但**返回的不是媒体流** | false | 检查地址/防盗链 |
| `unreachable` | 网络或 HTTP 失败 | **true** | 可以重试 |

```text
⚠️ 这五种必须互不混淆。
混成一句「播放失败」⇒ 用户不知道该重试、该换源、还是该放弃。
```

### 探测示例（`getPlayUrl` 由插件实现）

```js
/** @id myplugin @name 我的源 */
globalThis.plugin = {
  capabilities: { vod: true },

  async resolve(id) {
    const url = await getPlayUrl(id);

    const r = JSON.parse(await host.playback.probe(url));

    if (r.verdict === 'playable') {
      return [{ url, quality: '原画', kind: r.kind.toLowerCase() }];
    }
    if (r.verdict === 'unreachable' && r.retryable) {
      // 网络抖动 ⇒ 可以换线路再试
      throw new Error('地址暂时不可达，请稍后重试');
    }
    if (r.verdict === 'drm') {
      // 如实告诉用户，不要假装能放
      throw new Error(r.message);
    }
    // dash_unsupported / not_a_stream ⇒ 换源
    throw new Error(r.message);
  },
};
```

### 它怎么判（宿主内部逻辑，你该知道）

```text
① HTTP 失败（0 或非 2xx/3xx）⇒ unreachable
② 嗅探响应体里的 DRM 标记（**先于**格式判定）
     HLS  #EXT-X-KEY:METHOD=SAMPLE-AES  ⇒ drm
     DASH schemeIdUri = Widevine/PlayReady/ClearKey ⇒ drm
③ 按 Content-Type 判格式（**不看 URL 后缀**）
     认识 ⇒ playable 或 dash_unsupported
     不认识（text/html、application/json…）⇒ not_a_stream
④ Content-Type 缺失 ⇒ 才退回按 URL 猜
```

> ⚠️ **为什么 AES-128 不算 DRM**
>
> `#EXT-X-KEY:METHOD=AES-128` 是普通 HLS 加密，密钥就是一个普通 HTTP 地址，
> libmpv 自己能解（本仓 streamproxy 就在改写这类 playlist）。
> 把它当 DRM 会让一大批**本来能播**的内容被误判为不可播。
> 只有 `SAMPLE-AES`（需要 FairPlay CDM）才算。

> ⚠️ **为什么不看 URL 后缀**
>
> 实测踩过：某个源的 MP4 直链被伪装成 `.mp3` 后缀。
> 按后缀判成 AudioOnly ⇒ 播不了；按「无扩展名当 HLS」⇒ 无限转圈。
> 只有 Content-Type 可信。

### 宿主侧的当前状态（诚实说明）

```text
★ 已实现：host.playback.probe
  · 纯函数判定（可穷举测试）+ 真 HTTP 探测（读真响应头）
  · 单测 + 契约测试 + 本地 TcpListener 端到端（不 mock、不依赖外网）
  · 两个故障注入验证过（忽略响应头 ⇒ 红；Hls/Dash 互换 ⇒ 红）

⚠️ DASH 只能**识别**，不能播放 —— streamproxy 没有 mpd 改写逻辑。
   识别出来如实报 dash_unsupported，绝不映射成 Mp4 糊弄。
```

---

## ★ 写插件时该做与不该做（2026-10-25）

> 这一节的写法借鉴自 WebHome Devkit 的"脚本适合/不适合做什么"。
> 取舍理由见 [PLUGIN-SPEC-PARITY.md](PLUGIN-SPEC-PARITY.md)。

### 该做的

- **一次请求拿一页**。`list()` 应该只发 1 次 HTTP，而不是"先拿列表，再为每一条补封面"
  （一次翻页 = N+1 次网络，用户看到的是转圈）。
- **字段映射写得能看出来**。某个字段拿不到就给 `null`/省略，让 UI 显示"无"；
  不要层层兜底到"总能返回点什么" —— 那样上游改版时你只会看到内容变歪，
  而看不到"哪一处的取法失效了"。
- **失败要能定位**。抛错时说清是哪一步（取分类 / 翻页 / 解析详情），
  包含上游返回的状态码或片段。`throw new Error('detail: HTTP 403')`
  比 `throw new Error('failed')` 有用一百倍。
- **`detail()` 只解析用户要看的那一集**。不要把整季几十集全解析成直链 ——
  用户点开一集却拉了几十个地址，既慢又容易被上游限流。

### 不该做的

- **不要把账号或登录态写进插件文件**。脚本是纯文本，可能随备份一起导出。
- **不要在没有用户动作时批量请求**。插件只在宿主调用时才执行，
  但一次调用里发几十个并发请求同样会被上游风控。
- **不要用"万能解析"掩盖失败**。例如无论什么页面都正则抓第一个 `.m3u8` ——
  它会在绝大多数站点返回**错误但看起来能用**的地址，用户点开黑屏。
  宁可明确报"这个站不支持"，也不要给出一个错的直链。
- **不要依赖固定结构的选择器/下标**。上游改一版 DOM/JSON 就全废，
  而且报错会指向你自己的代码，看起来像你的 bug。

### 多线路、缓存与后台探测契约（2026-12-22）

1. **多线路与 `episodes()` 契约**：
   - `detail(id)` 若一次返回多条线路的全部剧集，每条 `episode.flag` 必须与 `sources[].code` 精确一致。此时插件无需实现 `episodes(id, sourceCode)`，宿主会自动复用 `detail` 缓存并按 `sourceCode` 过滤剧集。
   - 仅当站点必须按源二次发请求才能拿到某条线路的剧集列表时，才需要实现 `episodes(id, sourceCode)`，且该函数只返回对应 `sourceCode` 下的剧集。
2. **播放缓存标识稳定性**：
   - `detail()` 返回的 `episode.id` 在同一集多次打开间应保持稳定，不得混入一次性签名、随机数或时间戳，确保本地播放缓存和断点续播能够准确命中。
3. **后台画质/失效预检与可选 `probe(id, req)`**：
   - 免登录普通点播插件的 `resolve(id, req)` 应保持无副作用，不得在取流时触发不可逆写操作；仅拿到播放页或分享页 HTML 时应抛出 `unsupported:` 或标明不可播，不要伪标为 `hls`/`mp4`。
   - 宿主会自动跳过 `@type pan` 与 `loginRequired: true` 的高风控/登录源；免登录普通点播插件默认参与后台画质与失效探测。如需自定义轻量探测路径，可实现可选 `async probe(id, req)`（返回与 `resolve` 同结构的 `StreamCandidate[]`），未实现时宿主自动复用 `resolve`。

### 失败会怎样（每条 API 的失败语义）

| 场景 | 宿主表现 | 你该做什么 |
| --- | --- | --- |
| 插件抛错 | 该次调用返回错误，卡片标记 `broken` 并显示原因 | 错误消息里写清步骤 |
| 返回结构不符 | 宿主解析失败，同上 | 对照本文开头「最小插件」里的返回结构检查字段名与类型 |
| 超时（默认 10s） | 强制终止，报"插件执行超时" | 减少请求数 / 缩小单次解析量 |
| 声明了能力但没实现 | **静默返回空**（这是最坑的一种） | 不实现就不要在 `@capabilities` 里声明 |
| `health_check` 未实现 | 卡片显示"未检测"，**不等于可用** | 建议实现，否则用户无法判断源是否还活着 |

> ⚠️ 最后两行是真实存在的"看起来没问题"的形态：
> 能力位声明了但方法没写，宿主按空数组处理，UI 显示"暂无内容"而不是报错。
> 排查时要先确认**能力位与实际实现是否一致**。
