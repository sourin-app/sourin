// ═══════════════════════════════════════════════════════════════════════
//  网盘账号配置页（N8b-3：登录 / 查看登录信息）
// ═══════════════════════════════════════════════════════════════════════
//
// # 它是什么（Owner 2026-10-27 原话：网盘独立配置页，登录、查看登录信息）
// ```text
// ① 登录状态   每个盘一行：未登录 / 已过期 / 已登录 + 账号名；有凭据可登出
// ② 扫码登录   选盘 → 出二维码（复用 QrView）→ 2 秒轮询 → 成功后刷新登录状态
// ③ 分享文件浏览  粘分享链接 → 识别 → 列出文件（复用 PanShareListingSection）
// ```
//
// # 三条诚实边界（一条都不能破，门禁 zz_t1050 逐条盯着）
// ```text
// ① 「已登录」只来自钥匙串链路（pan_auth::load / pan_auth_status），
//    页面**绝不**自己造一个登录态 —— 没接好就如实说没读到，不许冒充。
// ② 凭据**只走系统钥匙串**（pan_auth 既有实现）。本页不 import dart:io、
//    不碰任何文件 —— 数据目录会被备份/云同步，cookie 落盘就跟着到处跑。
// ③ **没有任何播放入口**。能列出文件 ≠ 能播放（取直链要真账号，
//    批末 Owner 扫码后另验）—— 界面上连播放图标都不许出现。
// ```
//
// # 扫码登录为什么长这样（复用两条既有先例，不重造）
// ```text
// 组件    → QrView（qr_view.dart，解析 Rust 签发的二维码 SVG，失败提示重新获取）
// 链路形状 → 旧19 provider_qr_login_start / provider_qr_login_poll：
//           start 返回 {key, url, svg}；poll 按 ~2 秒间隔问一次，
//           status ∈ pending / scanned / confirmed / expired / failed
// ```
//
// # 接线契约（Rust 侧 pan* 执行者接线；命令未注册时本页如实报错）
// ```text
// pan_auth_status     {}        → { accounts: [{kind, kindName, loggedIn,
//                                        account, expired, keyringAvailable}] }
// pan_qr_login_start  {kind}    → { key, url, svg, hint? }
// pan_qr_login_poll   {kind,key}→ { status, message?, account? }
// pan_logout          {kind}    → {}（清钥匙串条目，等价 pan_auth::clear）
// pan_password_login  {kind,account,password} → { ok, account }
//                               （**只有 123**：它没有扫码这条路，见 §123 那段）
// ```
// 这批命令注册之前，生产路径调它们会得到可读错误 —— 页面把错误原样
// 收口成一句人话显示，**这是刻意的**：宁可显示"没读到"，不显示假的。
//
// # 门禁注入点（生产恒 null；Rust 命令到位后**置空即接真命令**）
// ```text
// debugPanCredentialStatusFetcher / debugPanQrLoginStarter /
// debugPanQrLoginPoller / debugPanLogoutCaller / debugPanIdentifyFetcher /
// debugPasswordLogin
// ```
// 与 `debugTvboxAggregateFetcher`（tvbox_aggregate_page）同一条纪律。
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../widgets/miuix_controls.dart' as ui;
import '../widgets/settings_dropdown.dart';
import '../widgets/settings_sub_page.dart';

import '../../core/device.dart';
import '../../core/external_url.dart';
import '../../core/ffi.dart'
    show SourinCore, SourinCoreException, userErrorText;
import '../../core/provider_display.dart' show formatProviderDisplayName;
import '../../core/sourin_api.dart';
import '../../design/icons/app_icons.dart';
import '../../design/widgets/app_glass_dialog.dart';
import '../../design/widgets/app_text_button.dart';
import '../tokens.dart';
import '../tv/tv_focus_surface.dart';
import '../widgets/app_inline_spinner.dart';
import '../widgets/overlay_motion.dart' show showAppDialog;
import '../widgets/pan_share_dialog.dart' show PanShareListingSection;
import '../widgets/pan_qr_login_dialog.dart';
import '../widgets/pan_login_session.dart';
import '../widgets/pan_web_login.dart';
import '../widgets/provider_login_panel.dart' show showProviderLoginDialog;
import '../widgets/qr_view.dart';
import '../widgets/source_pan_badge.dart';

/// 打开账号中心独立页（供配置工具入口及二级页跳转调用）
Future<void> showPanSettingsPage(BuildContext context) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(builder: (_) => const PanSettingsPage()),
  );
}

/// 账号中心独立二级页
class PanSettingsPage extends StatelessWidget {
  const PanSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return const SettingsSubPage(
      title: '账号中心',
      subtitle: '统一管理网盘账号与站点源登录态，同类与关联源自动复用',
      scrollBody: PanSettingsBody(),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════
//  登录态分档 —— 语义照搬 Rust `pan::reason_tier` / `reason_text`
// ═══════════════════════════════════════════════════════════════════════

/// 账号登录态（取 reason_tier 里与"账号"有关的三档；①认不出/②无分享 id
/// 是"链接"的档位，不属于账号，这里用不到）
enum PanAccountTier {
  /// ③ 没登录（reason_tier::NeedLogin）
  needLogin,

  /// ④ 登录过期（reason_tier::Expired）
  expired,

  /// ⑤ 本地已读取凭据。保留历史枚举名，不承诺远端会话或播放能力。
  loggedInNoDirectLink,
}

/// 分档判定（纯函数，入参由钥匙串链路算出来）
///
/// ★ **顺序即优先级**（2026-10-27 round33c 的教训原样搬过来）：
/// 未登录必须先判 —— 一份已过期的凭据在链路侧回来是
/// `loggedIn=true, expired=true`；要是把"过期"排在"未登录"前面，
/// 一个从未登录过的盘就会被报成"已过期"。
PanAccountTier panAccountTierOf({
  required bool loggedIn,
  required bool expired,
}) {
  if (!loggedIn) return PanAccountTier.needLogin;
  if (expired) return PanAccountTier.expired;
  return PanAccountTier.loggedInNoDirectLink;
}

/// 本地账号状态文案；具体集的播放能力由后续检验与取流决定。
String panAccountTierText(PanAccountTier tier, String kindName) {
  switch (tier) {
    case PanAccountTier.needLogin:
      return '需要先登录$kindName';
    case PanAccountTier.expired:
      return '$kindName的登录已过期，请重新登录';
    case PanAccountTier.loggedInNoDirectLink:
      return '已登录$kindName（应用已读取保存的凭据）';
  }
}

const Map<String, String> _panOfficialSiteUrls = <String, String>{
  'quark': 'https://pan.quark.cn/',
  'uc': 'https://drive.uc.cn/',
  'baidu': 'https://pan.baidu.com/',
  'aliyun': 'https://www.alipan.com/',
  '123': 'https://www.123pan.com/',
  '115': 'https://115.com/',
  'tianyi': 'https://cloud.189.cn/',
  'guangya': 'https://guangyapan.com/',
  'xunlei': 'https://pan.xunlei.com/',
  'caiyun': 'https://yun.139.com/',
};

const Map<String, String> _siteOfficialUrls = <String, String>{
  'juying': 'https://www.jying.top/',
  'wn4k': 'https://wn4k.com/',
  'renren': 'https://www.rrdynb.com/',
  'bili_ys': 'https://www.bilibili.com/',
};

/// 返回网盘官方网址；未登记的盘种返回空串。
String panOfficialSiteUrl(String kind) =>
    _panOfficialSiteUrls[kind.trim().toLowerCase()] ?? '';

/// 返回内置站点源官方网址；未登记的站点返回空串。
String siteOfficialUrl(String kind) =>
    _siteOfficialUrls[kind.trim().toLowerCase()] ?? '';

String _resolveOfficialUrl(String explicitUrl, String fallbackUrl) {
  final explicit = parseExternalHttpUrl(explicitUrl);
  if (explicit != null) return explicit.toString();
  final fallback = parseExternalHttpUrl(fallbackUrl);
  if (fallback != null) return fallback.toString();
  return '';
}

/// 一个网盘的登录状态（来自 `pan_auth_status`，字段与钥匙串链路一一对应）
class PanAccountStatus {
  const PanAccountStatus({
    required this.kind,
    required this.kindName,
    required this.loggedIn,
    required this.expired,
    required this.keyringAvailable,
    this.account = '',
    this.siteUrl = '',
  });

  /// 机器可读盘种（`pan/<kind.code()>` 的 kind，如 `quark`）
  final String kind;
  final String kindName;

  /// 该盘的钥匙串条目里有没有凭据（`pan_auth::load(kind).is_some()`）
  final bool loggedIn;
  final bool expired;

  /// 账号显示名（空 = 链路没给；**绝不**用盘名冒充账号名）
  final String account;

  /// 钥匙串不可用 ⇒ 登录功能整体不可用，必须如实说
  final bool keyringAvailable;

  /// 后端可选下发的官网地址；缺失时回落到内置官网映射。
  final String siteUrl;

  String get effectiveSiteUrl =>
      _resolveOfficialUrl(siteUrl, panOfficialSiteUrl(kind));

  PanAccountTier get tier =>
      panAccountTierOf(loggedIn: loggedIn, expired: expired);

  /// 有没有可清除的凭据（登出按钮的显隐判据）
  bool get hasCredential => loggedIn || expired;

  factory PanAccountStatus.fromJson(Map<String, dynamic> j) => PanAccountStatus(
    kind: '${j['kind'] ?? ''}',
    kindName: (j['kindName'] as String?) ?? '未知网盘',
    loggedIn: j['loggedIn'] == true,
    expired: j['expired'] == true,
    keyringAvailable: j['keyringAvailable'] != false,
    account: '${j['account'] ?? ''}',
    siteUrl: '${j['siteUrl'] ?? ''}',
  );
}

/// 一个内置站点源的登录状态（来自 `pan_auth_status.siteAccounts`）
class SiteAccountStatus {
  const SiteAccountStatus({
    required this.kind,
    required this.kindName,
    required this.cspClass,
    required this.authMode,
    required this.loggedIn,
    required this.expired,
    required this.keyringAvailable,
    this.account = '',
    this.reuseScope = '',
    this.matchedProviders = const <String>[],
    this.matchedNames = const <String>[],
    this.siteUrl = '',
  });

  final String kind;
  final String kindName;
  final String cspClass;
  final String authMode;
  final bool loggedIn;
  final bool expired;
  final String account;
  final bool keyringAvailable;
  final String reuseScope;
  final List<String> matchedProviders;
  final List<String> matchedNames;
  final String siteUrl;

  String get effectiveSiteUrl =>
      _resolveOfficialUrl(siteUrl, siteOfficialUrl(kind));

  PanAccountTier get tier =>
      panAccountTierOf(loggedIn: loggedIn, expired: expired);

  bool get hasCredential => loggedIn || expired;

  bool get supportsPasswordLogin =>
      authMode == 'password_or_token' || authMode == 'password_or_cookie';

  String get secretLabel =>
      authMode == 'password_or_token' ? 'Token' : 'Cookie';

  factory SiteAccountStatus.fromJson(Map<String, dynamic> j) =>
      SiteAccountStatus(
        kind: '${j['kind'] ?? ''}',
        kindName: (j['kindName'] as String?) ?? '站点源',
        cspClass: '${j['cspClass'] ?? ''}',
        authMode: '${j['authMode'] ?? 'cookie'}',
        loggedIn: j['loggedIn'] == true,
        expired: j['expired'] == true,
        keyringAvailable: j['keyringAvailable'] != false,
        account: '${j['account'] ?? ''}',
        reuseScope: '${j['reuseScope'] ?? ''}',
        matchedProviders: <String>[
          if (j['matchedProviders'] is List)
            for (final item in j['matchedProviders'] as List) '$item',
        ],
        matchedNames: <String>[
          if (j['matchedNames'] is List)
            for (final item in j['matchedNames'] as List) '$item',
        ],
        siteUrl: '${j['siteUrl'] ?? ''}',
      );
}

/// 内置站点源预设描述符（供播放页等外部入口按 kind 直接拉起登录弹窗）
SiteAccountStatus siteAccountPresetOf(String kind) {
  final normalized = kind.trim().toLowerCase();
  return switch (normalized) {
    'juying' => const SiteAccountStatus(
      kind: 'juying',
      kindName: '聚影资源',
      cspClass: 'Juying',
      authMode: 'password_or_token',
      loggedIn: false,
      expired: false,
      keyringAvailable: true,
      reuseScope: '所有聚影站点源共享此登录态',
      siteUrl: 'https://www.jying.top/',
    ),
    'wn4k' => const SiteAccountStatus(
      kind: 'wn4k',
      kindName: '蜗牛 4K',
      cspClass: 'Wn4k',
      authMode: 'password_or_cookie',
      loggedIn: false,
      expired: false,
      keyringAvailable: true,
      reuseScope: '所有蜗牛 4K 站点源共享此登录态',
      siteUrl: 'https://wn4k.com/',
    ),
    'renren' => const SiteAccountStatus(
      kind: 'renren',
      kindName: '人人影视',
      cspClass: 'RenRen',
      authMode: 'cookie',
      loggedIn: false,
      expired: false,
      keyringAvailable: true,
      reuseScope: '所有人人影视站点源共享此登录态',
      siteUrl: 'https://www.rrdynb.com/',
    ),
    'bili_ys' => const SiteAccountStatus(
      kind: 'bili_ys',
      kindName: '哔哩影视',
      cspClass: 'BiliYS',
      authMode: 'cookie',
      loggedIn: false,
      expired: false,
      keyringAvailable: true,
      reuseScope: '所有哔哩影视站点源共享此登录态',
      siteUrl: 'https://www.bilibili.com/',
    ),
    _ => SiteAccountStatus(
      kind: normalized,
      kindName: normalized.isEmpty ? '站点源' : normalized,
      cspClass: '',
      authMode: 'cookie',
      loggedIn: false,
      expired: false,
      keyringAvailable: true,
      reuseScope: '同类站点源共享此登录态',
    ),
  };
}

/// 需要登录管理的插件源条目（来自 `pan_auth_status.providerAccounts`）
class LoginProviderAccount {
  const LoginProviderAccount({
    required this.id,
    required this.name,
    required this.kind,
    required this.loginRequired,
    required this.loginSupported,
    required this.loginNeedsUsername,
    required this.loginQrSupported,
    required this.enabled,
    this.siteUrl = '',
  });

  final String id;
  final String name;
  final String kind;
  final bool loginRequired;
  final bool loginSupported;
  final bool loginNeedsUsername;
  final bool loginQrSupported;
  final bool enabled;
  final String siteUrl;

  String get effectiveSiteUrl => _resolveOfficialUrl(siteUrl, '');

  factory LoginProviderAccount.fromJson(Map<String, dynamic> j) =>
      LoginProviderAccount(
        id: '${j['id'] ?? ''}',
        name: '${j['name'] ?? ''}',
        kind: '${j['kind'] ?? ''}',
        loginRequired: j['loginRequired'] == true,
        loginSupported: j['loginSupported'] == true,
        loginNeedsUsername: j['loginNeedsUsername'] == true,
        loginQrSupported: j['loginQrSupported'] == true,
        enabled: j['enabled'] != false,
        siteUrl: '${j['siteUrl'] ?? ''}',
      );
}

/// 分层判定：这个异常是不是"**命令根本没接线**"（而不是"接线了但这次失败"）
///
/// # 为什么要把这两者分开（R2-#3 的核心）
/// ```text
/// · `kind == unsupported` + 文案含「还没有接入」
///     ⇒ **能力缺失**：当前版本不存在这条后端链路。用户点一百次都一样。
///       ⇒ 界面该**如实说明**，而不是让按钮把人带进一次次同一个报错。
/// · 其它异常（network / unauthorized / other…）
///     ⇒ **这次没成功**：接线在，重试/换网/重新登录有意义。
///       ⇒ 界面该保留重试入口。
/// ```
/// ★ 判据与 `zz_n9_ffi_wiring.rs`（Lead 的 FFI 接线门禁）**同一条**：
///   `kind == "unsupported"` ∧ 文案含「还没有接入」= 落到 dispatch 兜底分支
///   ⇒ 全仓只有一个"命令没接线"的可观测出口，这里复用它，不另造信号。
/// ★ 纯函数：门禁可直接喂构造出来的异常，不必起真核心。
@visibleForTesting
bool panCommandMissing(Object error) {
  if (error is! SourinCoreException) return false;
  return error.kind == 'unsupported' || error.message.contains('还没有接入');
}

// ═══════════════════════════════════════════════════════════════════════
//  门禁注入点（生产恒 null；与 SourinApi.debugPanListShareFetcher 同一纪律）
// ═══════════════════════════════════════════════════════════════════════

/// 登录状态查询的替身（测试喂钥匙串夹具；生产走 `pan_auth_status`）
@visibleForTesting
Future<List<PanAccountStatus>> Function()? debugPanCredentialStatusFetcher;

/// 扫码第一步的替身（生产走 `pan_qr_login_start`）
@visibleForTesting
Future<Map<String, dynamic>> Function(String kind)? debugPanQrLoginStarter;

/// 扫码轮询的替身（生产走 `pan_qr_login_poll`）
@visibleForTesting
Future<Map<String, dynamic>> Function(String kind, String key)?
debugPanQrLoginPoller;

/// 登出的替身（生产走 `pan_logout`）
@visibleForTesting
Future<void> Function(String kind)? debugPanLogoutCaller;

@visibleForTesting
Future<bool> Function(String kind)? debugPanWebLoginCaller;

/// 分享识别的替身（生产走 `SourinApi.identifyPanShare`；
/// sourin_api.dart 是既有文件不许动，替身只能放在本文件）
@visibleForTesting
Future<PanShareStatus> Function(String text)? debugPanIdentifyFetcher;

/// **123 账号密码登录**的替身（生产走 `SourinApi.panPasswordLogin`）
///
/// # 为什么需要它
/// ```text
/// 真登录 = 打 123 的 sign_in + 写系统钥匙串。`flutter test` 里两样都没有
/// （没有 dll、也不该出网、更不该往真实钥匙串写东西）
/// ⇒ 表单的判据（"填了什么就传什么""成功后真的刷新了状态"）只能靠替身喂。
/// ```
/// # 一条纪律（与上面几个替身同）
/// 替身只替**传输**，不替**判断**：账号/密码逐字转发给替身，
/// 界面自己不改写、不 trim 掉用户的输入（服务端/实现层才是权威）。
@visibleForTesting
Future<PanPasswordLoginResult> Function(
  String kind,
  String account,
  String password,
)?
debugPasswordLogin;

/// 站点源登录状态查询替身（生产恒 null）
@visibleForTesting
Future<List<SiteAccountStatus>> Function()? debugSiteAccountStatusFetcher;

/// 站点源账号密码登录替身（生产恒 null）
@visibleForTesting
Future<Map<String, dynamic>> Function(
  String kind,
  String account,
  String password,
)?
debugSiteAccountLoginCaller;

/// 站点源 Token/Cookie 保存替身（生产恒 null）
@visibleForTesting
Future<Map<String, dynamic>> Function(
  String kind,
  String account,
  String secret,
)?
debugSiteAccountSaveCaller;

/// 站点源登出替身（生产恒 null）
@visibleForTesting
Future<void> Function(String kind)? debugSiteAccountLogoutCaller;

/// 插件源登录管理列表替身（生产恒 null）
@visibleForTesting
Future<List<LoginProviderAccount>> Function()? debugLoginProvidersFetcher;

/// 123 云盘的 kind 码（`PanKind::Pan123.code()`）—— 表单只挂在这一行上
const String pan123KindCode = '123';

/// 打开站点源登录弹窗；登录或保存凭据成功返回 true。
Future<bool> showSiteAccountLoginDialog(
  BuildContext context, {
  SiteAccountStatus? site,
  String? siteKind,
}) async {
  final target = site ?? siteAccountPresetOf(siteKind ?? '');
  return await showAppDialog<bool>(
        context: context,
        builder: (_) => _SiteAccountLoginDialog(site: target),
      ) ??
      false;
}

// ═══════════════════════════════════════════════════════════════════════
//  页面本体
// ═══════════════════════════════════════════════════════════════════════

/// 页面内容体（公开：widget test 直接挂载驱动，不经过弹窗外壳）
class PanSettingsBody extends StatefulWidget {
  const PanSettingsBody({super.key});

  @override
  State<PanSettingsBody> createState() => _PanSettingsBodyState();
}

class _PanSettingsBodyState extends State<PanSettingsBody> {
  // ── ① 登录状态 ──
  bool _statusLoading = true;
  String _statusError = '';
  List<PanAccountStatus> _accounts = const <PanAccountStatus>[];
  List<SiteAccountStatus> _siteAccounts = const <SiteAccountStatus>[];
  List<LoginProviderAccount> _providerAccounts =
      const <LoginProviderAccount>[];

  /*
   * ★★★ 2026-10-27（R2-#3，Owner 当场实测「点击获取二维码 报错」）：
   *   **后端这条链路还没实现** —— 不是配置错、不是网络问题。
   *
   * # 现场读数（`.probe/r2-pan-qr-reading.log`，真核心、走生产路径）
   * ```text
   * pan_auth_status / pan_qr_login_start / pan_qr_login_poll / pan_logout
   *   ⇒ 每一条都回 kind=unsupported
   *      文案：这个功能（`pan_xxx`）在当前版本还没有接入…
   *   阳性对照（一条瞎编的命令）回同样的 unsupported ⇒ 判据有判别力。
   * ★ 根因：`grep -c` 这四个命令名在 ffi.rs 里**全是 0**（命令没注册），
   *   而 `pan_auth.rs` 头部自己就写着「未做：调网盘 API 换 token ← 需要真账号」。
   * ```
   *
   * # 所以本页要做的**只有两件**（Lead 裁定，不实现扫码协议）
   * ```text
   * ① 把"点了只会报错"变成"**先如实说这条路还没通**"（不画假入口）
   * ② 入口本身保留：一旦后端接上，**不用改 UI 就自动可用**（不许写死成永久禁用）
   * ```
   * ⇒ 判据用**真命令的返回**，不靠编译期常量/版本号猜（那种"猜"正是本仓反复踩的坑）。
   *   `null` = 还没探测过（首屏就是它）⇒ 入口照常画，点了自然走真命令。
   */
  bool? _qrBackendAvailable;
  /*
   * 网页登录可用性探测结果。
   * ```text
   * null  = 还没探完（首屏）⇒ 按钮先照常画，点了走 startPanWebLogin 的双保险；
   * false = 「网页登录」不可用，仅 Windows 提示安装 WebView2。
   * true  = 可用，按钮正常。
   * ```
   */
  bool? _webLoginAvailable;

  /// 网页登录只放**三家**（其余盘没有条目：115 已撤、天翼/阿里如实不放、
  /// 123 走密码表单、光鸭/迅雷走设备码 —— 与 Rust 侧 pan_login.rs 白名单
  /// 同一口径）
  ///
  /// # ★★ 115 为什么撤（2026-11-01，Owner 报"115 网页登录没反应"）
  /// ```text
  /// 根因见 lib/ui/widgets/pan_web_login.dart 文件头「115 为什么被撤掉」：
  /// 115 的登录态 UID/CID/SEID/KID 是**扫码协议**从服务端响应体里下发的，
  /// 网页 cookie 里没有；而 Rust 侧判登录只看 cookie 含不含 UID=
  /// （csp/pan115.rs is_logged）⇒ 网页登录那套"捕获 cookie 落盘"的路
  /// **拿不到能过判据的凭据**，存进去也会被显示成未登录（读数说谎）。
  /// 加上入口 URL www.115.com 实测只是个跳到官网首页的壳页 ⇒ 用户在首页上
  /// 根本没有登录页可进 ⇒ 静默转圈。故撤，不在本行放按钮。
  ///
  /// 网页入口与扫码弹窗统一读取 PanWebLoginSpec，没有第二份盘种名单。
  /// ```
  static const Set<String> _qrKinds = <String>{
    'quark',
    'uc',
    'baidu',
    'aliyun',
    '115',
    'tianyi',
    'guangya',
    'xunlei',
  };

  static const Map<String, String> _tvQrKindLabels = <String, String>{
    'quark': '夸克网盘',
    'aliyun': '阿里云盘',
    '115': '115 网盘',
    'xunlei': '迅雷云盘',
    'tianyi': '天翼云盘',
    'uc': 'UC 网盘',
    'baidu': '百度网盘',
    'guangya': '光鸭网盘',
  };

  static bool _isExemptLoginPanKind(String kind) {
    final lower = kind.trim().toLowerCase();
    return lower == 'mobile' || lower == 'caiyun' || lower == '139';
  }

  // ── ② 扫码登录 ──
  String _qrKind = 'quark';
  bool _qrBusy = false;
  bool _webBusy = false;
  bool get _loginBusy => _qrBusy || _webBusy;

  // ── TV 端优先内联大号二维码状态 ──
  Timer? _tvQrTimer;
  Timer? _tvQrDeadline;
  int _tvQrGeneration = 0;
  bool _tvQrBusy = false;
  bool _tvQrPollBusy = false;
  String _tvQrKey = '';
  String _tvQrSvg = '';
  String _tvQrState = '';
  String _tvQrHint = '';
  String _webError = '';
  String _qrError = '';
  final _baiduToken = TextEditingController();
  bool? _baiduConfigured;
  bool _baiduBusy = false;
  String _baiduError = '';

  // ── ③ 分享文件浏览 ──
  final TextEditingController _shareText = TextEditingController();
  bool _identifyBusy = false;
  String _shareError = '';
  PanShareStatus? _shareStatus;

  /// 列目录的结果（null = 还没列 / 列失败）
  PanShareListing? _listing;

  /// 列目录失败的人话原因（空 = 没失败）
  String _listError = '';

  /// 列目录进行中
  bool _listBusy = false;

  // ── ④ 123 账号密码登录（只给 123：它没有扫码这条路）──
  bool _pwdBusy = false;

  /// 最近一次 123 登录成功文案（空 = 还没成功过）
  String _pwdOkText = '';

  String _linkError = '';

  @override
  void initState() {
    super.initState();
    _loadStatuses();
    if (!Device.isTv) {
      _probeWebLogin();
    }
  }

  @override
  void dispose() {
    _cancelTvInlineQr();
    _shareText.dispose();
    _baiduToken.dispose();
    super.dispose();
  }

  void _cancelTvInlineQr() {
    _tvQrGeneration++;
    _tvQrTimer?.cancel();
    _tvQrTimer = null;
    _tvQrDeadline?.cancel();
    _tvQrDeadline = null;
  }

  Future<void> _startTvInlineQr({String? kind}) async {
    final target = kind ?? _qrKind;
    if (_tvQrBusy && target == _qrKind) return;
    _cancelTvInlineQr();
    final generation = _tvQrGeneration;
    setState(() {
      _qrKind = target;
      _tvQrBusy = true;
      _tvQrKey = '';
      _tvQrSvg = '';
      _tvQrState = '正在获取二维码…';
      _tvQrHint = '';
    });
    try {
      final result = await callPanLoginCommand(
        'pan_qr_login_start',
        <String, dynamic>{'kind': target},
        caller: _qrCommand,
      );
      if (!mounted || generation != _tvQrGeneration) return;
      final key = '${result['key'] ?? ''}';
      final svg = '${result['svg'] ?? ''}';
      if (key.isEmpty || svg.isEmpty) {
        setState(() {
          _tvQrBusy = false;
          _tvQrState = '';
          _tvQrHint = '二维码暂未就绪，请按「刷新二维码」重试';
        });
        return;
      }
      setState(() {
        _tvQrBusy = false;
        _tvQrKey = key;
        _tvQrSvg = svg;
        _tvQrState = '请使用手机扫描二维码完成登录';
        _tvQrHint = '';
      });
      _scheduleTvQrPoll(generation, const Duration(milliseconds: 800));
      _tvQrDeadline = Timer(const Duration(minutes: 3), () {
        if (!mounted || generation != _tvQrGeneration) return;
        _cancelTvInlineQr();
        setState(() {
          _tvQrKey = '';
          _tvQrSvg = '';
          _tvQrState = '';
          _tvQrHint = '二维码已过期，请按「刷新二维码」重新获取';
        });
      });
    } catch (error) {
      if (!mounted || generation != _tvQrGeneration) return;
      if (panCommandMissing(error)) {
        _qrBackendAvailable = false;
      }
      setState(() {
        _tvQrBusy = false;
        _tvQrKey = '';
        _tvQrSvg = '';
        _tvQrState = '';
        _tvQrHint = _qrBackendAvailable == false
            ? '当前版本暂未接入该网盘扫码服务'
            : '暂时无法获取二维码，请检查网络后按「刷新二维码」重试';
      });
    }
  }

  void _scheduleTvQrPoll(int generation, Duration delay) {
    _tvQrTimer?.cancel();
    if (!mounted || generation != _tvQrGeneration) return;
    _tvQrTimer = Timer(delay, () {
      if (mounted && generation == _tvQrGeneration) {
        unawaited(_pollTvInlineQr(generation));
      }
    });
  }

  Future<void> _pollTvInlineQr(int generation) async {
    if (_tvQrPollBusy || _tvQrKey.isEmpty || generation != _tvQrGeneration) {
      return;
    }
    _tvQrPollBusy = true;
    try {
      final result = await callPanLoginCommand(
        'pan_qr_login_poll',
        <String, dynamic>{'kind': _qrKind, 'key': _tvQrKey},
        caller: _qrCommand,
      );
      if (!mounted || generation != _tvQrGeneration) return;
      switch (result['status']) {
        case 'confirmed':
          _cancelTvInlineQr();
          setState(() {
            _tvQrKey = '';
            _tvQrSvg = '';
            _tvQrState = '登录已确认，正在更新账号状态…';
            _tvQrHint = '';
          });
          await verifyPanLoginRecognition(_qrKind, caller: _qrCommand);
          if (!mounted) return;
          await _loadStatuses();
          if (mounted) {
            setState(() {
              _tvQrState = '已刷新${panKindDisplay(_qrKind)}账号状态';
            });
          }
        case 'scanned':
          setState(() => _tvQrState = '已扫码，请在手机上确认');
          _scheduleTvQrPoll(generation, const Duration(milliseconds: 500));
        case 'pending':
          setState(() => _tvQrState = '等待扫码…');
          _scheduleTvQrPoll(generation, const Duration(milliseconds: 1600));
        case 'expired':
          _cancelTvInlineQr();
          setState(() {
            _tvQrKey = '';
            _tvQrSvg = '';
            _tvQrState = '';
            _tvQrHint = '二维码已失效，请按「刷新二维码」重新获取';
          });
        default:
          _cancelTvInlineQr();
          setState(() {
            _tvQrKey = '';
            _tvQrSvg = '';
            _tvQrState = '';
            _tvQrHint = '扫码登录未完成，请按「刷新二维码」重试';
          });
      }
    } catch (_) {
      if (!mounted || generation != _tvQrGeneration) return;
      _cancelTvInlineQr();
      setState(() {
        _tvQrKey = '';
        _tvQrSvg = '';
        _tvQrState = '';
        _tvQrHint = '扫码状态刷新中断，请按「刷新二维码」重试';
      });
    } finally {
      _tvQrPollBusy = false;
    }
  }

  Future<void> _baiduAuthorization(String action, {String? token}) async {
    if (_baiduBusy) return;
    setState(() {
      _baiduBusy = true;
      _baiduError = '';
    });
    try {
      final result = await SourinCore.callAsync('pan_baidu_open_$action', {
        if (token != null) 'token': token,
      }).timeout(panLoginRequestTimeout);
      if (!mounted) return;
      setState(() {
        _baiduConfigured = result is Map && result['configured'] == true;
        if (action == 'save') _baiduToken.clear();
      });
    } catch (error) {
      if (!mounted || (action == 'status' && panCommandMissing(error))) return;
      setState(() => _baiduError = userErrorText(error, fallback: '无法读取或更新百度授权'));
    } finally {
      if (mounted) setState(() => _baiduBusy = false);
    }
  }

  void _saveBaiduAuthorization() {
    final token = _baiduToken.text.trim();
    if (token.isEmpty) {
      setState(() => _baiduError = '请输入百度开放平台授权令牌');
      return;
    }
    unawaited(_baiduAuthorization('save', token: token));
  }

  // ── ① 登录状态：只信钥匙串链路，读不到就如实说 ──
  Future<void> _loadStatuses() async {
    setState(() {
      _statusLoading = true;
      _statusError = '';
    });
    try {
      final f = debugPanCredentialStatusFetcher;
      final List<PanAccountStatus> accounts;
      List<SiteAccountStatus> siteAccounts = const <SiteAccountStatus>[];
      List<LoginProviderAccount> providerAccounts =
          const <LoginProviderAccount>[];
      bool? baiduConfigured;
      if (f != null) {
        accounts = await f().timeout(panLoginRequestTimeout);
        final siteFetcher = debugSiteAccountStatusFetcher;
        if (siteFetcher != null) {
          siteAccounts = await siteFetcher().timeout(panLoginRequestTimeout);
        }
        final providerFetcher = debugLoginProvidersFetcher;
        if (providerFetcher != null) {
          providerAccounts =
              await providerFetcher().timeout(panLoginRequestTimeout);
        }
      } else {
        final request = SourinCore.callAsync('pan_auth_status', const {});
        final r = await request.timeout(panLoginRequestTimeout);
        if (r is Map) baiduConfigured = r['baiduOpenConfigured'] == true;
        final raw = (r is Map ? r['accounts'] : null) as List?;
        accounts = <PanAccountStatus>[
          if (raw != null)
            for (final e in raw)
              if (e is Map)
                PanAccountStatus.fromJson(e.cast<String, dynamic>()),
        ];
        final siteFetcher = debugSiteAccountStatusFetcher;
        if (siteFetcher != null) {
          siteAccounts = await siteFetcher().timeout(panLoginRequestTimeout);
        } else {
          final rawSites = (r is Map ? r['siteAccounts'] : null) as List?;
          siteAccounts = <SiteAccountStatus>[
            if (rawSites != null)
              for (final e in rawSites)
                if (e is Map)
                  SiteAccountStatus.fromJson(e.cast<String, dynamic>()),
          ];
        }
        final providerFetcher = debugLoginProvidersFetcher;
        if (providerFetcher != null) {
          providerAccounts =
              await providerFetcher().timeout(panLoginRequestTimeout);
        } else {
          final rawProviders =
              (r is Map ? r['providerAccounts'] : null) as List?;
          providerAccounts = <LoginProviderAccount>[
            if (rawProviders != null)
              for (final e in rawProviders)
                if (e is Map)
                  LoginProviderAccount.fromJson(e.cast<String, dynamic>()),
          ];
        }
      }
      if (!mounted) return;
      setState(() {
        _accounts = accounts;
        _siteAccounts = siteAccounts;
        _providerAccounts = providerAccounts;
        _statusLoading = false;
        if (!_baiduBusy && baiduConfigured != null) _baiduConfigured = baiduConfigured;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        // 读不到就如实说：错误态 + 空列表。
        // 绝不在这里塞"看起来登录了"的假数据（t1050 ③ 反假绿钉死这条）。
        _accounts = const <PanAccountStatus>[];
        _siteAccounts = const <SiteAccountStatus>[];
        _providerAccounts = const <LoginProviderAccount>[];
        _statusError = panLoginErrorText(e, fallback: '没有读到网盘登录状态，请重新检测');
        // ★ R2-#3：`pan_auth_status` 都没接线 ⇒ 整条扫码登录链路不可用（实测同一条读数）
        if (panCommandMissing(e)) _qrBackendAvailable = false;
        _statusLoading = false;
      });
    }
  }

  Future<void> _logout(String kind) async {
    if (_loginBusy) return;
    setState(() => _statusError = '');
    try {
      final f = debugPanLogoutCaller;
      if (f != null) {
        await f(kind);
      } else {
        await SourinCore.callAsync('pan_logout', {'kind': kind});
      }
      await _loadStatuses();
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusError = userErrorText(e, fallback: '登出没有完成，请稍后重试'));
    }
  }

  Future<void> _openSiteAccountLogin(SiteAccountStatus site) async {
    if (_loginBusy || !site.keyringAvailable) return;
    final ok = await showSiteAccountLoginDialog(context, site: site);
    if (ok && mounted) await _loadStatuses();
  }

  Future<void> _openProviderAccountLogin(
    LoginProviderAccount provider,
    String displayName,
  ) async {
    if (_loginBusy) return;
    final ok = await showProviderLoginDialog(
      context,
      providerId: provider.id,
      providerName: displayName,
    );
    if (ok && mounted) await _loadStatuses();
  }

  Future<void> _logoutSiteAccount(String kind) async {
    if (_loginBusy) return;
    setState(() => _statusError = '');
    try {
      final caller = debugSiteAccountLogoutCaller;
      if (caller != null) {
        await caller(kind);
      } else {
        await SourinCore.callAsync('site_account_logout', {'kind': kind});
      }
      await _loadStatuses();
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusError = userErrorText(e, fallback: '登出没有完成，请稍后重试'));
    }
  }

  // ── ⑤ 网页登录（W1）：探测 Runtime → 弹独立浏览器窗口 → 捕获 cookie 落盘 ──
  Future<void> _probeWebLogin() async {
    final ok = await panWebviewRuntimeAvailable();
    if (!mounted) return;
    setState(() => _webLoginAvailable = ok);
  }

  /// 成功才刷新登录状态；启动窗口期间也保持 QR/Web 入口互斥。
  Future<void> _webLogin(String kind) async {
    if (_loginBusy) return;
    setState(() {
      _webBusy = true;
      _webError = '';
      _qrError = '';
    });
    try {
      final caller = debugPanWebLoginCaller;
      final ok = caller != null
          ? await caller(kind)
          : await showPanWebLogin(context, kind: kind);
      if (!mounted) return;
      if (ok) await _loadStatuses();
    } catch (error) {
      if (mounted) {
        setState(() {
          _webError = panLoginErrorText(
            error,
            fallback: '网页登录未完成，请重新登录或改用扫码登录',
          );
        });
      }
    } finally {
      if (mounted) setState(() => _webBusy = false);
    }
  }

  // ── ② 扫码登录：start → QrView → 2 秒轮询 → 终态停表 ──
  Future<void> _startQrLogin({String? kind}) async {
    if (_loginBusy) return;
    setState(() {
      _qrBusy = true;
      _qrError = '';
      _webError = '';
    });
    try {
      final ok = await showPanQrLoginDialog(
        context,
        kind: kind ?? _qrKind,
        commandCaller: _qrCommand,
        onFailure: (error) {
          if (!mounted) return;
          setState(() {
            if (panCommandMissing(error)) _qrBackendAvailable = false;
            _qrError = panLoginErrorText(error, fallback: '扫码登录未完成，请重新获取');
          });
        },
      );
      if (ok && mounted) await _loadStatuses();
    } finally {
      if (mounted) setState(() => _qrBusy = false);
    }
  }

  Future<dynamic> _qrCommand(
    String command,
    Map<String, dynamic> arguments,
  ) async {
    if (command == 'pan_qr_login_start' && debugPanQrLoginStarter != null) {
      return debugPanQrLoginStarter!(arguments['kind'] as String);
    }
    if (command == 'pan_qr_login_poll' && debugPanQrLoginPoller != null) {
      return debugPanQrLoginPoller!(
        arguments['kind'] as String,
        arguments['key'] as String,
      );
    }
    if (command == 'pan_auth_status' &&
        debugPanCredentialStatusFetcher != null) {
      final rows = await debugPanCredentialStatusFetcher!();
      return {
        'accounts': [
          for (final row in rows)
            {
              'kind': row.kind,
              'loggedIn': row.loggedIn,
              'expired': row.expired,
              'keyringAvailable': row.keyringAvailable,
              'account': row.account,
            },
        ],
      };
    }
    return SourinCore.callAsync(command, arguments);
  }

  // ── ④ 123 账号密码登录：弹窗输入 → 校验 → 调命令 → 刷新登录状态 ──
  Future<void> _openPan123LoginDialog(PanAccountStatus account) async {
    if (_pwdBusy || _loginBusy || !account.keyringAvailable) return;
    setState(() => _pwdBusy = true);
    try {
      final result = await showAppDialog<PanPasswordLoginResult>(
        context: context,
        builder: (_) => _Pan123PasswordLoginDialog(
          initialAccount: account.account,
        ),
      );
      if (!mounted || result == null || !result.ok) return;
      final displayAccount = result.account.isNotEmpty
          ? result.account
          : account.account.trim();
      setState(() {
        _pwdOkText = displayAccount.isEmpty
            ? '登录成功'
            : '登录成功：$displayAccount';
      });
      await _loadStatuses();
    } finally {
      if (mounted) setState(() => _pwdBusy = false);
    }
  }

  // ── ③ 分享文件浏览：识别 → 列目录（复用既有匿名链路）──
  Future<void> _identify() async {
    final t = _shareText.text.trim();
    if (t.isEmpty) {
      setState(() => _shareError = '请先粘贴网盘分享链接或整段分享文字');
      return;
    }
    setState(() {
      _identifyBusy = true;
      _shareError = '';
      _shareStatus = null;
      // 换了输入 ⇒ 上一次的目录结果不再对应当前链接，必须清掉
      _listing = null;
      _listError = '';
    });
    try {
      final f = debugPanIdentifyFetcher;
      final s = f != null ? await f(t) : await SourinApi.identifyPanShare(t);
      if (!mounted) return;
      setState(() => _shareStatus = s);
    } catch (e) {
      if (!mounted) return;
      setState(() => _shareError = userErrorText(e, fallback: '识别没有完成，请稍后重试'));
    } finally {
      if (mounted) setState(() => _identifyBusy = false);
    }
  }

  Future<void> _listFiles() async {
    final s = _shareStatus;
    if (s == null || !s.recognized) return;
    setState(() {
      _listBusy = true;
      _listError = '';
      _listing = null;
    });
    try {
      final l = await SourinApi.panListShare(
        _shareText.text.trim(),
        pwd: s.pwd,
      );
      if (!mounted) return;
      setState(() => _listing = l);
    } catch (e) {
      if (!mounted) return;
      setState(() => _listError = userErrorText(e, fallback: '列目录没有完成，请稍后重试'));
    } finally {
      if (mounted) setState(() => _listBusy = false);
    }
  }

  Future<void> _openAccountSite(String rawUrl) async {
    if (_linkError.isNotEmpty) setState(() => _linkError = '');
    final ok = await openExternalUrl(rawUrl);
    if (!mounted || ok) return;
    setState(() => _linkError = '无法打开网址（$rawUrl），请检查系统默认浏览器设置');
  }

  static const double _baseCardHeight = 208;
  static final BorderRadius _cardRadius = BorderRadius.circular(Radii.xs);

  static double _resolvedCardHeight(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.35);
    return _baseCardHeight * scale;
  }

  static const EdgeInsets _compactButtonPadding = EdgeInsets.symmetric(
    horizontal: Sp.x3,
    vertical: 7,
  );
  static const Size _compactButtonMinSize = Size(58, 34);
  static const TextStyle _compactButtonTextStyle = TextStyle(
    fontSize: 13,
    fontWeight: FontWeights.semibold,
  );

  Widget _compactActionButton({
    Key? key,
    required VoidCallback? onPressed,
    Color? foregroundColor,
    required Widget child,
  }) {
    final button = AppTextButton(
      key: key,
      onPressed: onPressed,
      foregroundColor: foregroundColor,
      padding: _compactButtonPadding,
      minimumSize: _compactButtonMinSize,
      textStyle: _compactButtonTextStyle,
      child: child,
    );
    if (!Device.isTv) return button;
    return TvFocusSurface(
      borderRadius: Radii.rSm,
      focusScale: 1.04,
      enabled: onPressed != null,
      excludeChildFocus: true,
      onActivate: onPressed,
      child: button,
    );
  }

  static Color _actionLinkColor(ColorScheme colors) =>
      colors.brightness == Brightness.dark
          ? const Color(0xFF7FB3FF)
          : colors.primary;

  static Color _activeAccent(ColorScheme colors) =>
      colors.brightness == Brightness.dark
          ? const Color(0xFF34D399)
          : const Color(0xFF0E7C5B);

  static Color _expiredAccent(ColorScheme colors) =>
      colors.brightness == Brightness.dark
          ? const Color(0xFFFBBF24)
          : const Color(0xFFB45309);

  static Widget _panBrandTile(
    ColorScheme colors,
    String kind, {
    double size = 36,
  }) {
    final dark = colors.brightness == Brightness.dark;
    final accent = panBrandColor(kind, brightness: colors.brightness);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: accent.withValues(alpha: dark ? 0.16 : 0.10),
        borderRadius: BorderRadius.circular(Radii.xs),
        border: Border.all(
          color: accent.withValues(alpha: dark ? 0.34 : 0.22),
        ),
      ),
      child: PanDriveIcon(labelOrKind: kind, size: 22),
    );
  }

  static _BrandMark _siteBrandMark(String kind) => switch (kind.toLowerCase()) {
    'juying' => const _BrandMark('聚', Color(0xFF0D9488)),
    'wn4k' => const _BrandMark('蜗', Color(0xFFD97706)),
    'renren' => const _BrandMark('人', Color(0xFFE11D48)),
    'bili_ys' => const _BrandMark('B', Color(0xFFDB2777)),
    _ => const _BrandMark('站', Color(0xFF2563EB)),
  };

  static _BrandMark _providerBrandMark(String displayName) {
    final trimmed = displayName.trim();
    final label = trimmed.isEmpty ? '源' : trimmed.substring(0, 1).toUpperCase();
    return _BrandMark(label, const Color(0xFF059669));
  }

  BoxDecoration _surfacePanelDecoration(
    ColorScheme colors, {
    Color? borderColor,
  }) {
    final dark = colors.brightness == Brightness.dark;
    return BoxDecoration(
      color: colors.surface,
      borderRadius: _cardRadius,
      border: Border.all(
        color:
            borderColor ??
            colors.outlineVariant.withValues(alpha: dark ? 0.65 : 0.85),
      ),
      boxShadow: dark
          ? null
          : const <BoxShadow>[
              BoxShadow(
                color: Color(0x0A101828),
                blurRadius: 8,
                offset: Offset(0, 2),
              ),
            ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final cardHeight = _resolvedCardHeight(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final hasBaiduOpen = _accounts.any(
          (a) => a.kind == 'baidu' && a.keyringAvailable,
        );
        return SingleChildScrollView(
          child: DefaultTextStyle.merge(
            textAlign: TextAlign.left,
            child: Column(
              key: const ValueKey<String>('pan-settings-body'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                _overviewBar(colors, maxWidth),
                if (_linkError.isNotEmpty) ...<Widget>[
                  const SizedBox(height: Sp.x2),
                  _inlineNoticeBanner(
                    colors,
                    key: const ValueKey<String>('account-link-error'),
                    message: _linkError,
                    isError: true,
                    onDismiss: () => setState(() => _linkError = ''),
                  ),
                ],
                const SizedBox(height: Sp.x3),

                // ── ① 网盘账号 ──
                _sectionHeader(
                  colors,
                  icon: AppIcons.cloud_outlined,
                  title: '网盘账号',
                  badgeKey: const ValueKey<String>('pan-status-title'),
                  badgeText: '登录状态',
                  countText: _accounts.isEmpty ? null : '${_accounts.length} 项',
                  subtitle:
                      '网盘登录态在个人盘与各网盘分享源之间自动复用；这里显示应用读取到的账号状态，远端会话是否有效由实际请求确认',
                ),
                const SizedBox(height: Sp.x3),
                if (!Device.isTv &&
                    panWebLoginUsesWebView2 &&
                    _webLoginAvailable == false) ...<Widget>[
                  _inlineNoticeBanner(
                    colors,
                    key: const ValueKey<String>('pan-weblogin-unavailable'),
                    message:
                        '本机没有可用的 WebView2 运行时，「网页登录」不可用；'
                    '请安装 Microsoft Edge WebView2 Runtime'
                    '（https://go.microsoft.com/fwlink/p/?LinkId=2124703）'
                    '后重启应用再试。',
                    isError: true,
                  ),
                  const SizedBox(height: Sp.x3),
                ],
                if (Device.isTv) ...<Widget>[
                  _buildTvQrPrioritySection(colors, maxWidth),
                  const SizedBox(height: Sp.x3),
                ],
                _statusSection(colors, maxWidth, cardHeight),
                if (_webError.isNotEmpty) ...<Widget>[
                  const SizedBox(height: Sp.x2),
                  _inlineNoticeBanner(
                    colors,
                    key: const ValueKey('pan-web-login-start-error'),
                    message: _webError,
                    isError: true,
                  ),
                ],
                if (_pwdOkText.isNotEmpty) ...<Widget>[
                  const SizedBox(height: Sp.x2),
                  _inlineNoticeBanner(
                    colors,
                    key: const ValueKey<String>('pan-password-123-ok'),
                    message: _pwdOkText,
                    isError: false,
                    onDismiss: () => setState(() => _pwdOkText = ''),
                  ),
                ],
                if (!_statusLoading &&
                    _statusError.isEmpty &&
                    hasBaiduOpen) ...<Widget>[
                  const SizedBox(height: Sp.x3),
                  _credentialFormsSection(
                    colors,
                    showBaiduOpen: hasBaiduOpen,
                  ),
                ],
                const SizedBox(height: Sp.x5),

                // ── ② 站点源账号 ──
                _siteAccountsSection(colors, maxWidth, cardHeight),
                const SizedBox(height: Sp.x5),

                // ── ③ 扫码登录 & ④ 分享文件浏览 ──
                _toolsSection(colors, maxWidth),
                SizedBox(height: Sp.bottomBarInset),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _overviewBar(ColorScheme colors, double maxWidth) {
    final dark = colors.brightness == Brightness.dark;
    final panActive = _accounts
        .where((a) => a.tier == PanAccountTier.loggedInNoDirectLink)
        .length;
    final siteActive = _siteAccounts
        .where((s) => s.tier == PanAccountTier.loggedInNoDirectLink)
        .length;
    final expiredCount =
        _accounts.where((a) => a.tier == PanAccountTier.expired).length +
        _siteAccounts.where((s) => s.tier == PanAccountTier.expired).length;

    final metrics = Wrap(
      spacing: Sp.x2,
      runSpacing: Sp.x2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        _metricChip(
          colors,
          icon: AppIcons.cloud_outlined,
          label: '网盘有效凭据',
          value: _statusLoading ? '检测中' : '$panActive / ${_accounts.length}',
          accent: panActive > 0 ? _activeAccent(colors) : null,
        ),
        _metricChip(
          colors,
          icon: AppIcons.travel_explore_outlined,
          label: '站点有效凭据',
          value: _statusLoading
              ? '检测中'
              : '$siteActive / ${_siteAccounts.length}',
          accent: siteActive > 0 ? _activeAccent(colors) : null,
        ),
        if (_providerAccounts.isNotEmpty)
          _metricChip(
            colors,
            icon: AppIcons.extension_outlined,
            label: '插件登录源',
            value: '${_providerAccounts.length}',
          ),
        if (expiredCount > 0)
          _metricChip(
            colors,
            icon: AppIcons.warning_amber_outlined,
            label: '需刷新凭据',
            value: '$expiredCount',
            accent: _expiredAccent(colors),
          ),
      ],
    );

    final recheckButton = _compactActionButton(
      key: const ValueKey('pan-status-recheck'),
      onPressed: _statusLoading ? null : _loadStatuses,
      foregroundColor: _actionLinkColor(colors),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            AppIcons.refresh,
            size: 15,
            color: _statusLoading
                ? colors.onSurfaceVariant
                : _actionLinkColor(colors),
          ),
          const SizedBox(width: Sp.x1),
          const Text('重新检测'),
        ],
      ),
    );

    return Container(
      key: const ValueKey<String>('account-center-overview'),
      padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: Sp.x2),
      decoration: BoxDecoration(
        color: dark
            ? colors.surfaceContainerHighest.withValues(alpha: 0.42)
            : colors.surface,
        borderRadius: _cardRadius,
        border: Border.all(
          color: colors.outlineVariant.withValues(alpha: dark ? 0.55 : 0.8),
        ),
      ),
      child: maxWidth >= 600
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                Expanded(child: metrics),
                const SizedBox(width: Sp.x3),
                recheckButton,
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                metrics,
                const SizedBox(height: Sp.x2),
                Align(alignment: Alignment.centerRight, child: recheckButton),
              ],
            ),
    );
  }

  Widget _metricChip(
    ColorScheme colors, {
    required IconData icon,
    required String label,
    required String value,
    Color? accent,
  }) {
    final dark = colors.brightness == Brightness.dark;
    final tint = accent ?? colors.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Sp.x2 + 2, vertical: 5),
      decoration: BoxDecoration(
        color: (accent ?? colors.onSurface).withValues(
          alpha: accent != null ? (dark ? 0.14 : 0.09) : (dark ? 0.06 : 0.045),
        ),
        borderRadius: BorderRadius.circular(Radii.xs),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 14, color: tint),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            value,
            style: TextStyle(
              fontSize: FontSizes.cap,
              fontWeight: FontWeights.semibold,
              color: accent ?? colors.onSurface,
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionHeader(
    ColorScheme colors, {
    required IconData icon,
    required String title,
    required String subtitle,
    Key? badgeKey,
    String? badgeText,
    String? countText,
  }) {
    final dark = colors.brightness == Brightness.dark;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          spacing: Sp.x2,
          runSpacing: Sp.x1,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Icon(icon, size: 18, color: _actionLinkColor(colors)),
            Text(
              title,
              style: TextStyle(
                fontSize: FontSizes.base,
                fontWeight: FontWeights.semibold,
                color: colors.onSurface,
              ),
            ),
            if (badgeText != null)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: Sp.x2,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: colors.onSurface.withValues(alpha: dark ? 0.08 : 0.06),
                  borderRadius: Radii.rFull,
                ),
                child: Text(
                  badgeText,
                  key: badgeKey,
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    fontWeight: FontWeights.semibold,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            if (countText != null)
              Text(
                countText,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
          ],
        ),
        const SizedBox(height: Sp.x1),
        Text(
          subtitle,
          style: TextStyle(
            fontSize: FontSizes.cap,
            color: colors.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _inlineNoticeBanner(
    ColorScheme colors, {
    Key? key,
    required String message,
    required bool isError,
    VoidCallback? onDismiss,
  }) {
    final tone = isError ? colors.error : _actionLinkColor(colors);
    final dark = colors.brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: Sp.x2),
      decoration: BoxDecoration(
        color: tone.withValues(alpha: dark ? 0.14 : 0.08),
        borderRadius: _cardRadius,
        border: Border.all(color: tone.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              isError ? AppIcons.error_outline : AppIcons.info_outline,
              size: 16,
              color: tone,
            ),
          ),
          const SizedBox(width: Sp.x2),
          Expanded(
            child: Text(
              message,
              key: key,
              style: TextStyle(fontSize: FontSizes.cap, color: tone),
            ),
          ),
          if (onDismiss != null)
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: onDismiss,
                child: Padding(
                  padding: const EdgeInsets.only(left: Sp.x2),
                  child: Icon(AppIcons.close, size: 15, color: tone),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _credentialFormsSection(
    ColorScheme colors, {
    required bool showBaiduOpen,
  }) {
    if (!showBaiduOpen) return const SizedBox.shrink();
    final baiduPanel = Container(
      padding: const EdgeInsets.all(Sp.x4),
      decoration: _surfacePanelDecoration(colors),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _panelHeaderWithSite(
            colors,
            leading: _panBrandTile(colors, 'baidu', size: 34),
            title: '百度开放平台授权',
            subtitle: '用于补充百度网盘接口取流授权，令牌仅保存在系统钥匙串中',
            siteUrl: panOfficialSiteUrl('baidu'),
            urlKey: const ValueKey<String>('pan-baidu-form-url'),
          ),
          _baiduOpenPlatformForm(colors),
        ],
      ),
    );

    return Column(
      key: const ValueKey<String>('pan-credential-forms-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[baiduPanel],
    );
  }

  Widget _panelHeaderWithSite(
    ColorScheme colors, {
    required Widget leading,
    required String title,
    required String subtitle,
    required String siteUrl,
    required Key urlKey,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        leading,
        const SizedBox(width: Sp.x3),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Wrap(
                spacing: Sp.x2,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: FontSizes.sm,
                      fontWeight: FontWeights.semibold,
                      color: colors.onSurface,
                    ),
                  ),
                  if (siteUrl.isNotEmpty)
                    _AccountWebsiteLink(
                      key: urlKey,
                      url: siteUrl,
                      color: _actionLinkColor(colors),
                      onTap: () => unawaited(_openAccountSite(siteUrl)),
                    ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _baiduOpenPlatformForm(ColorScheme colors) {
    return Padding(
      padding: const EdgeInsets.only(top: Sp.x3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (_baiduConfigured == true) ...<Widget>[
            Row(
              children: <Widget>[
                Icon(
                  AppIcons.check_circle,
                  size: 14,
                  color: _activeAccent(colors),
                ),
                const SizedBox(width: Sp.x1),
                Text(
                  '已保存百度开放平台授权',
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    fontWeight: FontWeights.semibold,
                    color: _activeAccent(colors),
                  ),
                ),
              ],
            ),
            const SizedBox(height: Sp.x2),
          ],
          Material(
            type: MaterialType.transparency,
            child: ui.TextField(
              key: const ValueKey('pan-baidu-open-token'),
              controller: _baiduToken,
              enabled: !_baiduBusy,
              obscureText: true,
              keyboardType: TextInputType.visiblePassword,
              decoration: const InputDecoration(
                labelText: '百度开放平台授权令牌',
                isDense: true,
              ),
              onSubmitted: (_) => _saveBaiduAuthorization(),
            ),
          ),
          const SizedBox(height: Sp.x2),
          Wrap(
            spacing: Sp.x1,
            runSpacing: Sp.x1,
            children: <Widget>[
              AppTextButton(
                key: const ValueKey('pan-baidu-open-save'),
                onPressed: _baiduBusy ? null : _saveBaiduAuthorization,
                foregroundColor: _actionLinkColor(colors),
                child: Text(_baiduBusy ? '正在处理…' : '校验并保存'),
              ),
              if (_baiduConfigured == true)
                AppTextButton(
                  key: const ValueKey('pan-baidu-open-clear'),
                  onPressed: _baiduBusy
                      ? null
                      : () => unawaited(_baiduAuthorization('clear')),
                  foregroundColor: colors.error,
                  child: const Text('移除授权'),
                ),
            ],
          ),
          if (_baiduError.isNotEmpty) ...<Widget>[
            const SizedBox(height: Sp.x1),
            Text(
              _baiduError,
              style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
            ),
          ],
        ],
      ),
    );
  }

  Widget _toolsSection(ColorScheme colors, double maxWidth) {
    final qrBlock = Container(
      key: const ValueKey<String>('pan-tools-qr-panel'),
      padding: const EdgeInsets.all(Sp.x4),
      decoration: _surfacePanelDecoration(colors),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(AppIcons.login, size: 16, color: _actionLinkColor(colors)),
              const SizedBox(width: Sp.x2),
              Text(
                '扫码登录',
                key: const ValueKey<String>('pan-qr-title'),
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  fontWeight: FontWeights.semibold,
                  color: colors.onSurface,
                ),
              ),
            ],
          ),
          const SizedBox(height: Sp.x1),
          Text(
            '选择网盘后拉起独立二维码窗口完成扫码或设备码确认',
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Sp.x3),
          _qrSection(colors),
        ],
      ),
    );
    final shareBlock = Container(
      key: const ValueKey<String>('pan-tools-share-panel'),
      padding: const EdgeInsets.all(Sp.x4),
      decoration: _surfacePanelDecoration(colors),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                AppIcons.folder_open_outlined,
                size: 16,
                color: _actionLinkColor(colors),
              ),
              const SizedBox(width: Sp.x2),
              Text(
                '分享文件浏览',
                key: const ValueKey<String>('pan-share-title'),
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  fontWeight: FontWeights.semibold,
                  color: colors.onSurface,
                ),
              ),
            ],
          ),
          const SizedBox(height: Sp.x1),
          Text(
            '粘贴别人分享的网盘链接，可以查看里面的文件；本版本还不能用它播放',
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Sp.x3),
          _shareSection(colors),
        ],
      ),
    );
    final Widget panels;
    if (maxWidth >= 760) {
      panels = IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Expanded(child: qrBlock),
            const SizedBox(width: Sp.x4),
            Expanded(child: shareBlock),
          ],
        ),
      );
    } else {
      panels = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          qrBlock,
          const SizedBox(height: Sp.x4),
          shareBlock,
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _sectionHeader(
          colors,
          icon: AppIcons.tune,
          title: '登录与分享工具',
          subtitle: '快速拉起扫码流程或识别外部网盘分享链接',
        ),
        const SizedBox(height: Sp.x3),
        panels,
      ],
    );
  }

  Widget _buildTvQrPrioritySection(ColorScheme colors, double maxWidth) {
    final linkColor = _actionLinkColor(colors);
    final selectedLabel = _tvQrKindLabels[_qrKind] ?? panKindDisplay(_qrKind);
    final qrDisabled = _tvQrBusy || _loginBusy || _qrBackendAvailable == false;
    final hasQr = _tvQrSvg.isNotEmpty;

    final qrBox = Container(
      width: 244,
      padding: const EdgeInsets.all(Sp.x3),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: _cardRadius,
        border: Border.all(
          color: colors.outlineVariant.withValues(alpha: 0.55),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 220,
            height: 220,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: hasQr
                  ? Colors.white
                  : colors.surfaceContainerHigh.withValues(alpha: 0.7),
              borderRadius: Radii.rSm,
            ),
            child: _tvQrBusy
                ? const AppInlineSpinner(size: 26)
                : hasQr
                ? QrView(
                    key: const ValueKey<String>('pan-tv-qr-view'),
                    svg: _tvQrSvg,
                    size: 220,
                    fallback: Center(
                      child: Text(
                        '二维码不可用',
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  )
                : Padding(
                    padding: const EdgeInsets.all(Sp.x3),
                    child: Text(
                      '选择网盘后按「获取 / 刷新二维码」即可大屏扫码登录',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        color: colors.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ),
          ),
          const SizedBox(height: Sp.x2),
          Text(
            selectedLabel,
            style: TextStyle(
              fontSize: FontSizes.cap,
              fontWeight: FontWeights.semibold,
              color: colors.onSurface,
            ),
          ),
        ],
      ),
    );

    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(AppIcons.login, size: 18, color: linkColor),
            const SizedBox(width: Sp.x2),
            Expanded(
              child: Text(
                'TV 扫码快捷登录',
                style: TextStyle(
                  fontSize: FontSizes.base,
                  fontWeight: FontWeights.semibold,
                  color: colors.onSurface,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: Sp.x2),
        Wrap(
          key: const ValueKey<String>('pan-tv-qr-kind-bar'),
          spacing: Sp.x2,
          runSpacing: Sp.x2,
          children: <Widget>[
            for (final entry in _tvQrKindLabels.entries)
              _buildTvQrKindChip(
                colors,
                kind: entry.key,
                label: entry.value,
                selected: _qrKind == entry.key,
              ),
          ],
        ),
        const SizedBox(height: Sp.x3),
        Wrap(
          spacing: Sp.x2,
          runSpacing: Sp.x2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            TvFocusSurface(
              borderRadius: Radii.rSm,
              focusScale: 1.04,
              enabled: !qrDisabled,
              excludeChildFocus: true,
              onActivate: qrDisabled ? null : () => unawaited(_startTvInlineQr()),
              child: ui.FilledButton(
                key: const ValueKey<String>('pan-tv-qr-refresh'),
                onPressed: qrDisabled
                    ? null
                    : () => unawaited(_startTvInlineQr()),
                child: Text(
                  _tvQrBusy
                      ? '正在获取二维码…'
                      : (hasQr ? '刷新二维码' : '获取 / 刷新二维码'),
                ),
              ),
            ),
            if (_tvQrState.isNotEmpty)
              Text(
                _tvQrState,
                key: const ValueKey<String>('pan-tv-qr-state'),
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  fontWeight: FontWeights.semibold,
                  color: linkColor,
                ),
              ),
          ],
        ),
        if (_tvQrHint.isNotEmpty) ...<Widget>[
          const SizedBox(height: Sp.x2),
          Text(
            _tvQrHint,
            key: const ValueKey<String>('pan-tv-qr-hint'),
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.error,
              height: 1.35,
            ),
          ),
        ],
        const SizedBox(height: Sp.x3),
        Text(
          '移动云盘默认免登播放，无需在此登录；123 云盘需使用账号密码登录，其他仅支持网页或 Cookie 的站点建议在电脑端配置',
          key: const ValueKey<String>('pan-tv-qr-guide'),
          style: TextStyle(
            fontSize: FontSizes.cap,
            color: colors.onSurfaceVariant,
            height: 1.45,
          ),
        ),
      ],
    );

    return Container(
      key: const ValueKey<String>('pan-tv-qr-priority'),
      padding: const EdgeInsets.all(Sp.x4),
      decoration: _surfacePanelDecoration(
        colors,
        borderColor: linkColor.withValues(alpha: 0.35),
      ),
      child: maxWidth >= 680
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                qrBox,
                const SizedBox(width: Sp.x4),
                Expanded(child: controls),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Center(child: qrBox),
                const SizedBox(height: Sp.x3),
                controls,
              ],
            ),
    );
  }

  Widget _buildTvQrKindChip(
    ColorScheme colors, {
    required String kind,
    required String label,
    required bool selected,
  }) {
    final linkColor = _actionLinkColor(colors);
    void selectKind() {
      if (_qrKind != kind) {
        _cancelTvInlineQr();
        setState(() {
          _qrKind = kind;
          _tvQrKey = '';
          _tvQrSvg = '';
          _tvQrState = '';
          _tvQrHint = '';
        });
      }
      unawaited(_startTvInlineQr(kind: kind));
    }

    return TvFocusSurface(
      key: ValueKey<String>('pan-tv-qr-kind-$kind'),
      borderRadius: Radii.rSm,
      focusScale: 1.05,
      excludeChildFocus: true,
      onActivate: selectKind,
      child: Material(
        color: selected
            ? linkColor.withValues(alpha: 0.18)
            : colors.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: Radii.rSm,
        child: InkWell(
          borderRadius: Radii.rSm,
          onTap: selectKind,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: 6),
            decoration: BoxDecoration(
              borderRadius: Radii.rSm,
              border: Border.all(
                color: selected
                    ? linkColor
                    : colors.outlineVariant.withValues(alpha: 0.55),
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: FontSizes.cap,
                fontWeight: selected ? FontWeights.semibold : FontWeight.w500,
                color: selected ? linkColor : colors.onSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ───────────────────────────────────────────────────────────────
  //  ① 登录状态区
  // ───────────────────────────────────────────────────────────────
  Widget _statusSection(ColorScheme colors, double maxWidth, double cardHeight) {
    if (_statusLoading) {
      return Text(
        '正在读取登录状态…',
        key: const ValueKey<String>('pan-status-loading'),
        style: TextStyle(
          fontSize: FontSizes.cap,
          color: colors.onSurfaceVariant,
        ),
      );
    }
    if (_statusError.isNotEmpty) {
      return _inlineNoticeBanner(
        colors,
        key: const ValueKey<String>('pan-status-error'),
        message: _statusError,
        isError: true,
      );
    }
    if (_accounts.isEmpty) {
      return Text(
        '还没有登录任何网盘账号',
        key: const ValueKey<String>('pan-status-empty'),
        style: TextStyle(
          fontSize: FontSizes.cap,
          color: colors.onSurfaceVariant,
        ),
      );
    }
    return _UniformCardGrid(
      key: const ValueKey<String>('pan-status-accounts'),
      maxWidth: maxWidth,
      cardHeight: cardHeight,
      spacing: Sp.x3,
      runSpacing: Sp.x3,
      children: <Widget>[
        for (final a in _accounts) _accountRow(colors, a),
      ],
    );
  }

  Widget _accountRow(ColorScheme colors, PanAccountStatus a) {
    final tier = a.tier;
    final ok = tier == PanAccountTier.loggedInNoDirectLink;
    final expired = tier == PanAccountTier.expired;
    final statusAccent = !a.keyringAvailable
        ? colors.error
        : ok
        ? _activeAccent(colors)
        : expired
        ? _expiredAccent(colors)
        : colors.onSurfaceVariant;
    final statusLabel = !a.keyringAvailable
        ? '钥匙串不可用'
        : ok
        ? '已生效'
        : expired
        ? '已过期'
        : '未登录';
    final isTv = Device.isTv;
    final isExemptLogin = _isExemptLoginPanKind(a.kind);
    final siteUrl = a.effectiveSiteUrl;
    final retiredReason = !isTv && PanWebLoginSpec.panWebLoginRetired(a.kind)
        ? PanWebLoginSpec.panWebLoginUnsupportedReason(a.kind)
        : null;
    final linkColor = _actionLinkColor(colors);

    final leadingActions = <Widget>[
      if (_qrKinds.contains(a.kind))
        _compactActionButton(
          key: ValueKey('pan-account-qrlogin-${a.kind}'),
          foregroundColor: linkColor,
          onPressed:
              _loginBusy || !a.keyringAvailable || _qrBackendAvailable == false
              ? null
              : () {
                  unawaited(_startQrLogin(kind: a.kind));
                },
          child: isTv
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(AppIcons.login, size: 14, color: linkColor),
                    const SizedBox(width: 4),
                    Text(
                      a.kind == 'guangya' || a.kind == 'xunlei'
                          ? '设备码登录'
                          : '扫码登录',
                    ),
                  ],
                )
              : Text(
                  a.kind == 'guangya' || a.kind == 'xunlei' ? '设备码登录' : '扫码登录',
                ),
        ),
      if (!isTv && PanWebLoginSpec.of(a.kind) != null)
        _compactActionButton(
          key: ValueKey('pan-account-weblogin-${a.kind}'),
          foregroundColor: linkColor,
          onPressed:
              _loginBusy || _webLoginAvailable == false || !a.keyringAvailable
              ? null
              : () => unawaited(_webLogin(a.kind)),
          child: const Text('网页登录'),
        ),
      if (a.kind == pan123KindCode)
        _compactActionButton(
          key: const ValueKey('pan-account-pwdjump-123'),
          foregroundColor: linkColor,
          onPressed: _pwdBusy || _loginBusy || !a.keyringAvailable
              ? null
              : () => unawaited(_openPan123LoginDialog(a)),
          child: Text(a.hasCredential ? '重新登录' : '登录'),
        ),
    ];
    final trailingAction = a.hasCredential
        ? _compactActionButton(
            key: ValueKey('pan-account-logout-${a.kind}'),
            foregroundColor: colors.error,
            onPressed: _loginBusy ? null : () => _logout(a.kind),
            child: const Text('登出'),
          )
        : null;

    return _AccountCardFrame(
      key: ValueKey<String>('pan-account-${a.kind}'),
      decoration: _surfacePanelDecoration(
        colors,
        borderColor: ok
            ? _activeAccent(colors).withValues(alpha: 0.45)
            : expired
            ? _expiredAccent(colors).withValues(alpha: 0.45)
            : null,
      ),
      header: _AccountCardHeader(
        leading: _panBrandTile(colors, a.kind),
        title: a.kindName,
        statusLabel: statusLabel,
        statusColor: statusAccent,
        siteUrl: siteUrl,
        urlKey: ValueKey<String>('pan-account-url-${a.kind}'),
        linkColor: linkColor,
        fallbackSubtitle: '网盘账号',
        onOpenUrl: siteUrl.isEmpty
            ? null
            : () => unawaited(_openAccountSite(siteUrl)),
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _ellipsisLine(
            panAccountTierText(a.tier, a.kindName),
            textKey: ValueKey<String>('pan-account-tier-${a.kind}'),
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: ok || expired ? statusAccent : colors.onSurface,
              height: 1.35,
            ),
            maxLines: 2,
          ),
          if (a.account.isNotEmpty) ...<Widget>[
            const SizedBox(height: Sp.x1),
            _ellipsisLine(
              '账号：${a.account}',
              textKey: ValueKey<String>('pan-account-name-${a.kind}'),
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
                height: 1.3,
              ),
            ),
          ],
          if (!a.keyringAvailable) ...<Widget>[
            const SizedBox(height: Sp.x1),
            _ellipsisLine(
              '本机没有可用的系统钥匙串，登录状态存不住',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.error,
                height: 1.3,
              ),
            ),
          ],
          if (isTv && isExemptLogin) ...<Widget>[
            const SizedBox(height: Sp.x1),
            _ellipsisLine(
              '默认免登播放，无需在此登录',
              textKey: ValueKey<String>('pan-account-exempt-${a.kind}'),
              style: TextStyle(
                fontSize: FontSizes.cap,
                fontWeight: FontWeights.semibold,
                color: _activeAccent(colors),
                height: 1.3,
              ),
            ),
          ],
          if (retiredReason != null) ...<Widget>[
            const SizedBox(height: Sp.x1),
            _ellipsisLine(
              retiredReason,
              textKey: ValueKey<String>('pan-account-weblogin-retired-${a.kind}'),
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.error,
                height: 1.3,
              ),
              maxLines: 2,
            ),
          ] else if (isTv &&
              !isExemptLogin &&
              !_qrKinds.contains(a.kind) &&
              a.kind != pan123KindCode) ...<Widget>[
            const SizedBox(height: Sp.x1),
            _ellipsisLine(
              '建议在电脑端配置网页或 Cookie 凭据',
              textKey: ValueKey<String>('pan-account-tv-guide-${a.kind}'),
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
                height: 1.3,
              ),
            ),
          ],
          if (a.kind == pan123KindCode &&
              a.keyringAvailable &&
              a.account.isEmpty) ...<Widget>[
            const SizedBox(height: Sp.x1),
            _ellipsisLine(
              '123 云盘暂不提供扫码协议，请点击登录输入账号与密码',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
                height: 1.3,
              ),
            ),
          ],
          if (a.kind == 'caiyun' &&
              a.keyringAvailable &&
              !a.hasCredential) ...<Widget>[
            const SizedBox(height: Sp.x1),
            _ellipsisLine(
              '移动云盘分享默认免登播放，登录可解锁原画直链',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
                height: 1.3,
              ),
            ),
          ],
          if (a.kind == 'baidu' &&
              _baiduConfigured == true &&
              a.keyringAvailable) ...<Widget>[
            const SizedBox(height: Sp.x1),
            _ellipsisLine(
              '已配置开放平台令牌',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: _activeAccent(colors),
                height: 1.3,
              ),
            ),
          ],
        ],
      ),
      footer: _CardActionFooter(
        dividerColor: colors.outlineVariant.withValues(alpha: 0.45),
        leading: leadingActions,
        trailing: trailingAction,
      ),
    );
  }

  Widget _ellipsisLine(
    String text, {
    Key? textKey,
    required TextStyle style,
    int maxLines = 1,
  }) {
    return ui.Tooltip(
      message: text,
      child: Text(
        text,
        key: textKey,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        style: style,
      ),
    );
  }

  // ───────────────────────────────────────────────────────────────
  //  ② 站点源账号区（内置站点源 + 需登录的插件源）
  // ───────────────────────────────────────────────────────────────
  Widget _siteAccountsSection(
    ColorScheme colors,
    double maxWidth,
    double cardHeight,
  ) {
    final totalCount = _siteAccounts.length + _providerAccounts.length;
    return Column(
      key: const ValueKey<String>('site-accounts-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _sectionHeader(
          colors,
          icon: AppIcons.travel_explore_outlined,
          title: '站点源账号',
          countText: totalCount == 0 ? null : '$totalCount 项',
          subtitle: '内置站点源与插件源登录态集中管理，同类或关联源自动复用',
        ),
        const SizedBox(height: Sp.x3),
        if (_statusLoading)
          Text(
            '正在读取站点源账号状态…',
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          )
        else if (_statusError.isNotEmpty)
          Text(
            '暂未读取到站点源登录状态',
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          )
        else if (_siteAccounts.isEmpty && _providerAccounts.isEmpty)
          Text(
            '当前没有需要单独登录的站点源',
            key: const ValueKey<String>('site-accounts-empty'),
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          )
        else
          _UniformCardGrid(
            key: const ValueKey<String>('site-accounts-grid'),
            maxWidth: maxWidth,
            cardHeight: cardHeight,
            spacing: Sp.x3,
            runSpacing: Sp.x3,
            children: <Widget>[
              for (final s in _siteAccounts)
                _siteAccountCard(colors, s),
              for (final p in _providerAccounts)
                _providerAccountCard(colors, p),
            ],
          ),
      ],
    );
  }

  Widget _siteAccountCard(ColorScheme colors, SiteAccountStatus s) {
    final tier = s.tier;
    final ok = tier == PanAccountTier.loggedInNoDirectLink;
    final expired = tier == PanAccountTier.expired;
    final statusAccent = !s.keyringAvailable
        ? colors.error
        : ok
        ? _activeAccent(colors)
        : expired
        ? _expiredAccent(colors)
        : colors.onSurfaceVariant;
    final statusLabel = !s.keyringAvailable
        ? '钥匙串不可用'
        : ok
        ? '已生效'
        : expired
        ? '已过期'
        : '未登录';
    final siteUrl = s.effectiveSiteUrl;
    final linkColor = _actionLinkColor(colors);

    return _AccountCardFrame(
      key: ValueKey<String>('site-account-${s.kind}'),
      decoration: _surfacePanelDecoration(
        colors,
        borderColor: ok
            ? _activeAccent(colors).withValues(alpha: 0.45)
            : expired
            ? _expiredAccent(colors).withValues(alpha: 0.45)
            : null,
      ),
      header: _AccountCardHeader(
        brand: _siteBrandMark(s.kind),
        title: s.kindName,
        statusLabel: statusLabel,
        statusColor: statusAccent,
        siteUrl: siteUrl,
        urlKey: ValueKey<String>('site-account-url-${s.kind}'),
        linkColor: linkColor,
        fallbackSubtitle: '内置站点源',
        onOpenUrl: siteUrl.isEmpty
            ? null
            : () => unawaited(_openAccountSite(siteUrl)),
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _ellipsisLine(
            panAccountTierText(s.tier, s.kindName),
            textKey: ValueKey<String>('site-account-tier-${s.kind}'),
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: ok || expired ? statusAccent : colors.onSurface,
              height: 1.35,
            ),
            maxLines: 2,
          ),
          if (s.account.isNotEmpty) ...<Widget>[
            const SizedBox(height: 3),
            _ellipsisLine(
              '账号：${s.account}',
              textKey: ValueKey<String>('site-account-name-${s.kind}'),
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
                height: 1.3,
              ),
            ),
          ],
          if (s.reuseScope.isNotEmpty) ...<Widget>[
            const SizedBox(height: 3),
            _ellipsisLine(
              s.reuseScope,
              maxLines: 2,
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
                height: 1.3,
              ),
            ),
          ],
          if (s.matchedNames.isNotEmpty) ...<Widget>[
            const SizedBox(height: 3),
            _ellipsisLine(
              '关联源（${s.matchedNames.length}）：${_formatMatchedSiteNames(s).join('、')}',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
                height: 1.3,
              ),
            ),
          ],
          if (!s.keyringAvailable) ...<Widget>[
            const SizedBox(height: 3),
            _ellipsisLine(
              '本机没有可用的系统钥匙串，登录状态存不住',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.error,
                height: 1.3,
              ),
            ),
          ],
        ],
      ),
      footer: _CardActionFooter(
        dividerColor: colors.outlineVariant.withValues(alpha: 0.45),
        leading: <Widget>[
          _compactActionButton(
            key: ValueKey<String>('site-account-login-${s.kind}'),
            foregroundColor: linkColor,
            onPressed: _loginBusy || !s.keyringAvailable
                ? null
                : () => unawaited(_openSiteAccountLogin(s)),
            child: Text(s.supportsPasswordLogin ? '账号登录' : '凭据登录'),
          ),
        ],
        trailing: s.hasCredential
            ? _compactActionButton(
                key: ValueKey<String>('site-account-logout-${s.kind}'),
                foregroundColor: colors.error,
                onPressed: _loginBusy
                    ? null
                    : () => unawaited(_logoutSiteAccount(s.kind)),
                child: const Text('登出'),
              )
            : null,
      ),
    );
  }

  List<String> _formatMatchedSiteNames(SiteAccountStatus s) {
    return <String>[
      for (var i = 0; i < s.matchedNames.length; i++)
        formatProviderDisplayName(
          s.matchedNames[i],
          providerId: i < s.matchedProviders.length
              ? s.matchedProviders[i]
              : null,
          includeRemark: true,
        ),
    ];
  }

  Widget _providerAccountCard(ColorScheme colors, LoginProviderAccount p) {
    final displayName = formatProviderDisplayName(p.name, providerId: p.id);
    final badge = p.loginRequired ? '插件源 · 需登录' : '插件源';
    final siteUrl = p.effectiveSiteUrl;
    final linkColor = _actionLinkColor(colors);
    final loginCapability = p.loginQrSupported && p.loginNeedsUsername
        ? '支持扫码与账号登录'
        : p.loginQrSupported
        ? '支持扫码登录'
        : p.loginNeedsUsername
        ? '支持账号密码登录'
        : '支持凭据登录';
    return _AccountCardFrame(
      key: ValueKey<String>('provider-account-${p.id}'),
      decoration: _surfacePanelDecoration(colors),
      header: _AccountCardHeader(
        brand: _providerBrandMark(displayName),
        title: displayName,
        statusLabel: p.loginRequired ? '需登录' : '可选登录',
        statusColor: p.loginRequired
            ? _expiredAccent(colors)
            : colors.onSurfaceVariant,
        siteUrl: siteUrl,
        urlKey: ValueKey<String>('provider-account-url-${p.id}'),
        linkColor: linkColor,
        fallbackSubtitle: p.enabled ? '本地插件源' : '插件源（未启用）',
        onOpenUrl: siteUrl.isEmpty
            ? null
            : () => unawaited(_openAccountSite(siteUrl)),
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _ellipsisLine(
            badge,
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurface,
              height: 1.35,
            ),
          ),
          const SizedBox(height: Sp.x1),
          _ellipsisLine(
            loginCapability,
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
              height: 1.3,
            ),
          ),
        ],
      ),
      footer: _CardActionFooter(
        dividerColor: colors.outlineVariant.withValues(alpha: 0.45),
        leading: <Widget>[
          _compactActionButton(
            key: ValueKey<String>('provider-account-login-${p.id}'),
            foregroundColor: linkColor,
            onPressed: _loginBusy
                ? null
                : () => unawaited(_openProviderAccountLogin(p, displayName)),
            child: const Text('登录管理'),
          ),
        ],
      ),
    );
  }

  // ───────────────────────────────────────────────────────────────
  //  ② 扫码登录区
  // ───────────────────────────────────────────────────────────────
  Widget _qrSection(ColorScheme colors) {
    /*
     * ★★★ R2-#3：后端没接线时**如实说明**，不画"点了只会报错"的假入口。
     *
     * # 为什么不是"把按钮禁掉"
     * ```text
     * 禁用按钮的语义是"当前条件不满足"（如没填链接），用户会去找条件。
     * 而这里是**功能不存在**（命令没注册）—— 该说的是一句实话，不是把按钮变灰。
     * ⇒ 所以：**整区替换成一句说明**，连选择网盘的下拉一起收掉
     *   （它此刻也选不出任何结果）。
     * ```
     *
     * # 为什么不是删掉整区
     * ```text
     * 后端接上那天，这段代码**不用改**就该自动恢复可用
     *   ⇒ 判据来自**真命令的返回**（`_qrBackendAvailable`），不是写死的常量。
     *     探测只发生在"用户真的点过"之后 ⇒ 首屏（null）照常画入口，零额外请求。
     * ```
     */
    if (_qrBackendAvailable == false) {
      return Container(
        key: const ValueKey<String>('pan-qr-unavailable'),
        width: double.infinity,
        padding: const EdgeInsets.all(Sp.x3),
        decoration: BoxDecoration(
          color: colors.surfaceContainerHighest.withValues(alpha: 0.35),
          borderRadius: _cardRadius,
          border: Border.all(color: colors.outlineVariant),
        ),
        child: Text(
          '本版本还没有接入网盘扫码登录（这条链路还缺后端实现），'
          '所以这里暂时拿不到二维码。登录状态一栏仍可用。',
          key: const ValueKey<String>('pan-qr-unavailable-text'),
          style: TextStyle(
            fontSize: FontSizes.cap,
            color: colors.onSurfaceVariant,
          ),
        ),
      );
    }
    return Column(
      key: const ValueKey<String>('pan-qr-section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SettingsDropdown<String>(
          key: const ValueKey<String>('pan-qr-kind'),
          value: _qrKind,
          hint: '选择网盘',
          options: [
            for (final entry in const <String, String>{
              'quark': '夸克网盘',
              'uc': 'UC 网盘',
              'baidu': '百度网盘',
              'aliyun': '阿里云盘',
              '115': '115 网盘',
              'tianyi': '天翼云盘',
              'guangya': '光鸭网盘',
              'xunlei': '迅雷云盘',
            }.entries)
              SettingsDropdownOption(entry.key, entry.value),
          ],
          onChanged: _loginBusy
              ? null
              : (value) => setState(() => _qrKind = value),
        ),
        const SizedBox(height: Sp.x2),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: Sp.x2,
          runSpacing: Sp.x1,
          children: <Widget>[
            AppTextButton(
              key: const ValueKey<String>('pan-qr-start'),
              onPressed: _loginBusy ? null : _startQrLogin,
              foregroundColor: _actionLinkColor(colors),
              child: Text(_loginBusy ? '登录进行中…' : '获取登录二维码'),
            ),
          ],
        ),
        if (_qrError.isNotEmpty) ...<Widget>[
          const SizedBox(height: Sp.x1),
          Text(
            _qrError,
            key: const ValueKey<String>('pan-qr-error'),
            style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
          ),
        ],
      ],
    );
  }

  // ───────────────────────────────────────────────────────────────
  //  ③ 分享文件浏览区
  // ───────────────────────────────────────────────────────────────
  Widget _shareSection(ColorScheme colors) {
    final s = _shareStatus;
    return Column(
      key: const ValueKey<String>('pan-share-section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        // ★ 含 TextField ⇒ 就地补透明 Material 宿主（外壳规矩）
        Material(
          type: MaterialType.transparency,
          child: ui.TextField(
            key: const ValueKey<String>('pan-share-input'),
            controller: _shareText,
            maxLines: 3,
            minLines: 2,
            decoration: const InputDecoration(
              labelText: '分享链接或整段文字',
              hintText: 'https://…  （提取码在正文里也可以）',
              isDense: true,
            ),
            onSubmitted: (_) => _identify(),
          ),
        ),
        const SizedBox(height: Sp.x2),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: Sp.x2,
          runSpacing: Sp.x1,
          children: <Widget>[
            AppTextButton(
              key: const ValueKey<String>('pan-share-identify'),
              onPressed: _identifyBusy ? null : _identify,
              foregroundColor: _actionLinkColor(colors),
              child: Text(_identifyBusy ? '识别中…' : '识别'),
            ),
            if (s != null && s.recognized)
              AppTextButton(
                key: const ValueKey<String>('pan-share-list'),
                onPressed: _listBusy ? null : _listFiles,
                foregroundColor: _actionLinkColor(colors),
                child: Text(_listBusy ? '正在列出文件…' : '列出分享里的文件'),
              ),
          ],
        ),
        if (_shareError.isNotEmpty) ...<Widget>[
          const SizedBox(height: Sp.x1),
          Text(
            _shareError,
            key: const ValueKey<String>('pan-share-error'),
            style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
          ),
        ],
        if (s != null) ...<Widget>[
          const SizedBox(height: Sp.x2),
          _identifyResult(colors, s),
        ],
        if (_listError.isNotEmpty || _listing != null) ...<Widget>[
          const SizedBox(height: Sp.x2),
          // ★ 列目录三态容器是**复用**的（pan_share_dialog.dart），不重造
          PanShareListingSection(listing: _listing, error: _listError),
        ],
      ],
    );
  }

  /// 识别结果的紧凑面板（kindName + 分层原因 + 登录状态；与对话框同信息，不重造判档）
  Widget _identifyResult(ColorScheme colors, PanShareStatus s) {
    final bad = !s.recognized;
    final accent = bad ? colors.error : colors.primary;
    return Container(
      key: const ValueKey<String>('pan-identify-result'),
      padding: const EdgeInsets.all(Sp.x2),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: _cardRadius,
        border: Border.all(color: accent.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            s.kindName,
            style: TextStyle(
              fontSize: FontSizes.cap,
              fontWeight: FontWeight.w600,
              color: accent,
            ),
          ),
          const SizedBox(height: 2),
          // ★ 分层的真实原因原样透出（这是识别面板的重点）
          Text(
            s.reason,
            style: TextStyle(fontSize: FontSizes.cap, color: colors.onSurface),
          ),
          const SizedBox(height: 2),
          Text(
            s.loggedIn
                ? '登录状态：已登录${s.account != null && s.account!.isNotEmpty ? '（${s.account}）' : ''}'
                      '${s.expired ? '，但已过期' : ''}'
                : '登录状态：未登录',
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          ),
          // 能力边界：能列 ≠ 能播（resolvable 恒 false 时必须显式说）
          if (!s.resolvable) ...<Widget>[
            const SizedBox(height: 2),
            Text(
              '当前版本还不能用它播放（取直链需要登录账号）',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _BrandMark {
  const _BrandMark(this.glyph, this.color);

  final String glyph;
  final Color color;
}

class _BrandTile extends StatelessWidget {
  const _BrandTile({required this.brand});

  final _BrandMark brand;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final foreground = dark
        ? Color.lerp(brand.color, const Color(0xFFFFFFFF), 0.32)!
        : brand.color;
    return Container(
      width: 36,
      height: 36,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: brand.color.withValues(alpha: dark ? 0.2 : 0.12),
        borderRadius: BorderRadius.circular(Radii.xs),
        border: Border.all(
          color: brand.color.withValues(alpha: dark ? 0.38 : 0.24),
        ),
      ),
      child: Text(
        brand.glyph,
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontSize: brand.glyph.length >= 3 ? 11 : 13,
          fontWeight: FontWeights.semibold,
          color: foreground,
        ),
      ),
    );
  }
}

class _UniformCardGrid extends StatelessWidget {
  const _UniformCardGrid({
    super.key,
    required this.maxWidth,
    required this.cardHeight,
    required this.spacing,
    required this.runSpacing,
    required this.children,
  });

  final double maxWidth;
  final double cardHeight;
  final double spacing;
  final double runSpacing;
  final List<Widget> children;

  static int columnsForWidth(double width) {
    if (width >= 960) return 3;
    if (width >= 620) return 2;
    return 1;
  }

  @override
  Widget build(BuildContext context) {
    final cols = columnsForWidth(maxWidth);
    final rows = <Widget>[];
    for (var start = 0; start < children.length; start += cols) {
      if (rows.isNotEmpty) rows.add(SizedBox(height: runSpacing));
      final rowChildren = <Widget>[];
      for (var col = 0; col < cols; col++) {
        if (col > 0) rowChildren.add(SizedBox(width: spacing));
        final idx = start + col;
        if (idx < children.length) {
          rowChildren.add(
            Expanded(
              child: SizedBox(height: cardHeight, child: children[idx]),
            ),
          );
        } else {
          rowChildren.add(const Expanded(child: SizedBox.shrink()));
        }
      }
      rows.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: rowChildren,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: rows,
    );
  }
}

class _AccountCardFrame extends StatelessWidget {
  const _AccountCardFrame({
    super.key,
    required this.decoration,
    required this.header,
    required this.body,
    required this.footer,
  });

  final BoxDecoration decoration;
  final Widget header;
  final Widget body;
  final Widget footer;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(Sp.x4, Sp.x3, Sp.x4, Sp.x3),
      decoration: decoration,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          header,
          const SizedBox(height: Sp.x2),
          Expanded(
            child: ClipRect(
              child: Align(alignment: Alignment.topLeft, child: body),
            ),
          ),
          footer,
        ],
      ),
    );
  }
}

class _AccountCardHeader extends StatelessWidget {
  const _AccountCardHeader({
    this.brand,
    this.leading,
    required this.title,
    required this.statusLabel,
    required this.statusColor,
    required this.siteUrl,
    required this.urlKey,
    required this.linkColor,
    required this.fallbackSubtitle,
    required this.onOpenUrl,
  }) : assert(brand != null || leading != null);

  final _BrandMark? brand;
  final Widget? leading;
  final String title;
  final String statusLabel;
  final Color statusColor;
  final String siteUrl;
  final Key urlKey;
  final Color linkColor;
  final String fallbackSubtitle;
  final VoidCallback? onOpenUrl;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        leading ?? _BrandTile(brand: brand!),
        const SizedBox(width: Sp.x3),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        fontWeight: FontWeights.semibold,
                        color: colors.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: Sp.x2),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Sp.x2,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: statusColor.withValues(alpha: dark ? 0.16 : 0.1),
                      borderRadius: Radii.rFull,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: statusColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          statusLabel,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeights.semibold,
                            color: statusColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              if (siteUrl.isNotEmpty && onOpenUrl != null)
                _AccountWebsiteLink(
                  key: urlKey,
                  url: siteUrl,
                  color: linkColor,
                  onTap: onOpenUrl!,
                )
              else
                Text(
                  fallbackSubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _AccountWebsiteLink extends StatefulWidget {
  const _AccountWebsiteLink({
    super.key,
    required this.url,
    required this.color,
    required this.onTap,
  });

  final String url;
  final Color color;
  final VoidCallback onTap;

  @override
  State<_AccountWebsiteLink> createState() => _AccountWebsiteLinkState();
}

class _AccountWebsiteLinkState extends State<_AccountWebsiteLink> {
  bool _hovered = false;

  String get _displayHost {
    final uri = parseExternalHttpUrl(widget.url);
    if (uri == null) return widget.url;
    final path = uri.path;
    if (path.isNotEmpty && path != '/') return '${uri.host}$path';
    return uri.host;
  }

  @override
  Widget build(BuildContext context) {
    return ui.Tooltip(
      message: '在浏览器中打开 ${widget.url}',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
            decoration: BoxDecoration(
              color: _hovered
                  ? widget.color.withValues(alpha: 0.1)
                  : const Color(0x00000000),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Flexible(
                  child: Text(
                    _displayHost,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: widget.color,
                      decoration: _hovered
                          ? TextDecoration.underline
                          : TextDecoration.none,
                      decorationColor: widget.color,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(AppIcons.open_in_new, size: 12, color: widget.color),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CardActionFooter extends StatelessWidget {
  const _CardActionFooter({
    required this.dividerColor,
    required this.leading,
    this.trailing,
  });

  final Color dividerColor;
  final List<Widget> leading;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final hasActions = leading.isNotEmpty || trailing != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(height: 1, color: dividerColor),
        const SizedBox(height: Sp.x2),
        SizedBox(
          height: 36,
          child: !hasActions
              ? const SizedBox.shrink()
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: <Widget>[
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            for (var i = 0; i < leading.length; i++) ...<Widget>[
                              if (i > 0) const SizedBox(width: Sp.x1),
                              leading[i],
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (trailing != null) ...<Widget>[
                      const SizedBox(width: Sp.x1),
                      trailing!,
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

/// 站点源登录弹窗（私有：通过顶层函数 `showSiteAccountLoginDialog` 暴露）
class _SiteAccountLoginDialog extends StatefulWidget {
  const _SiteAccountLoginDialog({required this.site});

  final SiteAccountStatus site;

  @override
  State<_SiteAccountLoginDialog> createState() =>
      _SiteAccountLoginDialogState();
}

class _SiteAccountLoginDialogState extends State<_SiteAccountLoginDialog> {
  late bool _usePasswordMode;
  final TextEditingController _account = TextEditingController();
  final TextEditingController _password = TextEditingController();
  final TextEditingController _secret = TextEditingController();
  bool _busy = false;
  String _error = '';

  @override
  void initState() {
    super.initState();
    _usePasswordMode = widget.site.supportsPasswordLogin;
    if (widget.site.account.isNotEmpty) {
      _account.text = widget.site.account;
    }
  }

  @override
  void dispose() {
    _account.dispose();
    _password.dispose();
    _secret.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final account = _account.text.trim();
    if (_usePasswordMode) {
      final password = _password.text;
      if (account.isEmpty) {
        setState(() => _error = '请输入${widget.site.kindName}账号');
        return;
      }
      if (password.isEmpty) {
        setState(() => _error = '请输入密码');
        return;
      }
      setState(() {
        _busy = true;
        _error = '';
      });
      try {
        final caller = debugSiteAccountLoginCaller;
        if (caller != null) {
          await caller(widget.site.kind, _account.text, password);
        } else {
          await SourinCore.callAsync('site_account_login', {
            'kind': widget.site.kind,
            'account': _account.text,
            'password': password,
          }).timeout(panLoginRequestTimeout);
        }
        if (!mounted) return;
        _password.clear();
        Navigator.of(context).pop(true);
      } catch (e) {
        if (!mounted) return;
        setState(() => _error = userErrorText(e, fallback: '登录未完成，请稍后重试'));
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      return;
    }

    final secret = _secret.text.trim();
    if (secret.isEmpty) {
      setState(() => _error = '请输入 ${widget.site.secretLabel}');
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final caller = debugSiteAccountSaveCaller;
      if (caller != null) {
        await caller(widget.site.kind, account, secret);
      } else {
        await SourinCore.callAsync('site_account_save', {
          'kind': widget.site.kind,
          'account': account,
          'secret': secret,
        }).timeout(panLoginRequestTimeout);
      }
      if (!mounted) return;
      _secret.clear();
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = userErrorText(e, fallback: '凭据保存未完成，请稍后重试'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final linkColor = colors.brightness == Brightness.dark
        ? const Color(0xFF7FB3FF)
        : colors.primary;
    final site = widget.site;
    final siteUrl = site.effectiveSiteUrl;
    return AppGlassDialog(
      title: '登录 ${site.kindName}',
      maxWidth: 460,
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: <Widget>[
          AppTextButton(
            key: const ValueKey<String>('site-login-cancel'),
            onPressed: _busy ? null : () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          const SizedBox(width: Sp.x1),
          AppTextButton(
            key: const ValueKey<String>('site-login-submit'),
            onPressed: _busy ? null : _submit,
            foregroundColor: linkColor,
            child: Text(
              _busy
                  ? '正在提交…'
                  : (_usePasswordMode ? '登录' : '保存凭据'),
            ),
          ),
        ],
      ),
      content: DefaultTextStyle.merge(
        textAlign: TextAlign.left,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (site.reuseScope.isNotEmpty) ...<Widget>[
              Text(
                site.reuseScope,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: Sp.x2),
            ],
            if (siteUrl.isNotEmpty) ...<Widget>[
              Row(
                children: <Widget>[
                  Text(
                    '站点网址：',
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  Expanded(
                    child: _AccountWebsiteLink(
                      key: ValueKey<String>('site-login-url-${site.kind}'),
                      url: siteUrl,
                      color: linkColor,
                      onTap: () => unawaited(_openSiteUrl(siteUrl)),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Sp.x2),
            ],
            if (site.supportsPasswordLogin) ...<Widget>[
              Wrap(
                spacing: Sp.x2,
                runSpacing: Sp.x1,
                children: <Widget>[
                  ui.ChoiceChip(
                    key: const ValueKey<String>('site-login-mode-password'),
                    label: const Text('账号密码登录'),
                    selected: _usePasswordMode,
                    onSelected: _busy
                        ? null
                        : (_) => setState(() {
                              _usePasswordMode = true;
                              _error = '';
                            }),
                  ),
                  ui.ChoiceChip(
                    key: const ValueKey<String>('site-login-mode-secret'),
                    label: Text('${site.secretLabel} 保存'),
                    selected: !_usePasswordMode,
                    onSelected: _busy
                        ? null
                        : (_) => setState(() {
                              _usePasswordMode = false;
                              _error = '';
                            }),
                  ),
                ],
              ),
              const SizedBox(height: Sp.x3),
            ],
            Material(
              type: MaterialType.transparency,
              child: ui.TextField(
                key: const ValueKey<String>('site-login-account'),
                controller: _account,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: _usePasswordMode ? '账号' : '账号备注（可选）',
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(height: Sp.x2),
            if (_usePasswordMode)
              Material(
                type: MaterialType.transparency,
                child: ui.TextField(
                  key: const ValueKey<String>('site-login-password'),
                  controller: _password,
                  enabled: !_busy,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: '密码',
                    isDense: true,
                  ),
                  onSubmitted: (_) => _submit(),
                ),
              )
            else
              Material(
                type: MaterialType.transparency,
                child: ui.TextField(
                  key: const ValueKey<String>('site-login-secret'),
                  controller: _secret,
                  enabled: !_busy,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: site.secretLabel,
                    isDense: true,
                  ),
                  onSubmitted: (_) => _submit(),
                ),
              ),
            if (_error.isNotEmpty) ...<Widget>[
              const SizedBox(height: Sp.x2),
              Text(
                _error,
                key: const ValueKey<String>('site-login-error'),
                style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _openSiteUrl(String url) async {
    final ok = await openExternalUrl(url);
    if (!mounted || ok) return;
    setState(() => _error = '无法打开网址（$url），请检查系统默认浏览器设置');
  }
}

/// 123 云盘账号密码登录弹窗（账号/密码逐字透传给后端，不 trim 改写用户输入）
class _Pan123PasswordLoginDialog extends StatefulWidget {
  const _Pan123PasswordLoginDialog({this.initialAccount = ''});

  final String initialAccount;

  @override
  State<_Pan123PasswordLoginDialog> createState() =>
      _Pan123PasswordLoginDialogState();
}

class _Pan123PasswordLoginDialogState
    extends State<_Pan123PasswordLoginDialog> {
  final TextEditingController _account = TextEditingController();
  final TextEditingController _password = TextEditingController();
  bool _busy = false;
  bool _obscurePassword = true;
  String _error = '';

  @override
  void initState() {
    super.initState();
    if (widget.initialAccount.isNotEmpty) {
      _account.text = widget.initialAccount;
    }
  }

  @override
  void dispose() {
    _account.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final account = _account.text;
    final password = _password.text;
    if (account.trim().isEmpty) {
      setState(() => _error = '请先填 123 云盘的账号（手机号或邮箱）');
      return;
    }
    if (password.isEmpty) {
      setState(() => _error = '请先填 123 云盘的密码');
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final f = debugPasswordLogin;
      final PanPasswordLoginResult r = f != null
          ? await f(pan123KindCode, account, password)
          : await SourinApi.panPasswordLogin(pan123KindCode, account, password);
      if (!mounted) return;
      _password.clear();
      Navigator.of(context).pop(
        PanPasswordLoginResult(
          ok: r.ok,
          account: r.account.isEmpty ? account.trim() : r.account,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = userErrorText(e, fallback: '登录没有完成，请稍后重试'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final linkColor = _PanSettingsBodyState._actionLinkColor(colors);
    return AppGlassDialog(
      title: '123 云盘账号密码登录',
      maxWidth: 440,
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: <Widget>[
          AppTextButton(
            key: const ValueKey<String>('pan-password-123-cancel'),
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          const SizedBox(width: Sp.x1),
          AppTextButton(
            key: const ValueKey<String>('pan-password-123-submit'),
            onPressed: _busy ? null : _submit,
            foregroundColor: linkColor,
            child: Text(_busy ? '正在登录…' : '登录'),
          ),
        ],
      ),
      content: DefaultTextStyle.merge(
        textAlign: TextAlign.left,
        child: Column(
          key: const ValueKey<String>('pan-password-123-form'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                _PanSettingsBodyState._panBrandTile(
                  colors,
                  pan123KindCode,
                  size: 34,
                ),
                const SizedBox(width: Sp.x3),
                Expanded(
                  child: Text(
                    '123 云盘暂不提供扫码协议，直接输入账号与密码保存凭据',
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: Sp.x3),
            Material(
              type: MaterialType.transparency,
              child: ui.TextField(
                key: const ValueKey<String>('pan-password-123-account'),
                controller: _account,
                enabled: !_busy,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: '123 账号（手机号或邮箱）',
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(height: Sp.x2),
            Material(
              type: MaterialType.transparency,
              child: ui.TextField(
                key: const ValueKey<String>('pan-password-123-password'),
                controller: _password,
                enabled: !_busy,
                obscureText: _obscurePassword,
                decoration: InputDecoration(
                  labelText: '密码',
                  isDense: true,
                  suffixIcon: AppTextButton(
                    key: const ValueKey<String>(
                      'pan-password-123-toggle-visibility',
                    ),
                    onPressed: _busy
                        ? null
                        : () => setState(
                            () => _obscurePassword = !_obscurePassword,
                          ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: Sp.x2,
                      vertical: 4,
                    ),
                    minimumSize: const Size(44, 28),
                    child: Text(
                      _obscurePassword ? '显示' : '隐藏',
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                onSubmitted: (_) => _submit(),
              ),
            ),
            if (_error.isNotEmpty) ...<Widget>[
              const SizedBox(height: Sp.x2),
              Text(
                _error,
                key: const ValueKey<String>('pan-password-123-error'),
                style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
