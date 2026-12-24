// ═══════════════════════════════════════════════════════════════════════
//  完整 API 层 —— 覆盖原版全部 87 个命令（2026-09-22）
// ═══════════════════════════════════════════════════════════════════════
//
// # 这个文件的作用
//
// 把 FFI 的「命令名字符串 + 松散 JSON」包装成**类型安全的 Dart API**：
// ```text
// 之前：SourinCore.callAsync('get_progress', {'provider': p, 'id': i})
// 之后：SourinApi.getProgress(provider: p, id: i)   → Progress?
// ```
//
// # 为什么值得单独一层（而不是 UI 里直接 call）
//
// ```text
// ① 参数名只在**一处**出现 —— 原版是 camelCase，Rust 读 snake_case，
//    Args 会自动回退；但 Dart 侧如果每个调用点各写各的，容易漏
// ② 返回类型明确 —— UI 拿到的不是 dynamic，编译器能查出笔误
// ③ 默认值集中 —— 比如 list_history 的 limit 默认 100
// ```
//
// # 命名约定
//
// ```text
// 命令名          get_progress
// Dart 方法名     getProgress        （小驼峰，Dart 惯例）
// 命令名里的 _    去掉，段首字母大写
// ```
// ⚠️ **命令名字符串本身不能改** —— 那是与 Rust 的契约。
//
// # 同步 vs 异步
//
// Rust 侧把命令分成两类（见 ffi.rs）：
// ```text
// with_state        → 纯本地（SQLite / 文件），微秒级
// with_state_async  → 走网络或要起线程
// ```
// Dart 侧**统一返回 Future** —— 因为即使本地命令也不该阻塞 UI 线程。
// `call` 走同步路径（快），`callAsync` 走线程池（慢/网络）。

import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, visibleForTesting;

import 'dart:async' show Timer, scheduleMicrotask, unawaited;
import 'dart:convert' show jsonEncode;

import 'disk_cache.dart' show DiskCache;
import 'ffi.dart';
import 'json_utils.dart';
import 'models.dart';
import 'playback_resume.dart' show PlaybackResumeMetadata;
import 'stream_prepare.dart';
import 'source_health.dart';
import 'source_origin_display.dart' show CatalogOnlyProviderStore;
import 'douban_autoplay_resolver.dart' show DoubanAutoPlayResolver;
import 'ui_prefs.dart' show UiSecretBackend;
import 'work_search_cache.dart' show WorkSearchCache;

/*
 * ★ 把模型一起 export（2026-09-22）
 *
 * 调用方只需 import 'core/sourin_api.dart' 就能拿到
 * SourinApi + 全部模型类型（ProviderManifest / Progress ...）。
 *
 * 为什么这么做：几乎所有调用点都是「拿 API 顺便拿返回类型」——
 * 强迫每个文件写两行 import 只会让人漏掉第二行，
 * 而漏掉的症状是 The name 'X' isn't a type（看不出该 import 什么）。
 */
export 'models.dart';

/// 走 Rust FFI (`secret_get`/`secret_set`/`secret_delete`) 的 UI 安全凭据后端。
class SourinUiSecretBackend implements UiSecretBackend {
  const SourinUiSecretBackend();

  @override
  Future<String?> get(String key) => SourinApi.secretGet(key);

  @override
  Future<void> set(String key, String value) => SourinApi.secretSet(key, value);

  @override
  Future<void> delete(String key) => SourinApi.secretDelete(key);
}

/// A cover projection keeps its native identity, including aggregate child IDs.
class SnapshotCoverItem {
  const SnapshotCoverItem({
    required this.provider,
    required this.id,
    required this.cover,
  });

  final String provider;
  final String id;
  final String? cover;

  Map<String, dynamic> toJson() => {
    'provider': provider,
    'id': id,
    'cover': cover,
  };
}

/// Independently persisted plugin inputs and the active selection.
class PluginEditorConfig {
  const PluginEditorConfig({required this.useLink, required this.link, required this.source});
  final bool useLink;
  final String link;
  final String source;
}

/// 源影核心 API。静态方法共享同一个核心实例。
class SourinApi {
  SourinApi._();

  static const int snapshotCoverBatchLimit = 4096;

  /// Resolve current wrappers to durable origins without loading media metadata.
  static Future<List<SnapshotCoverItem>> coversToDurable(
    List<SnapshotCoverItem> items,
  ) => _convertSnapshotCovers('covers_to_durable', items);

  /// Register display covers under the current core's proxy/header policy.
  static Future<List<SnapshotCoverItem>> coversToDisplay(
    List<SnapshotCoverItem> items,
  ) => _convertSnapshotCovers('covers_to_display', items);

  static Future<List<SnapshotCoverItem>> _convertSnapshotCovers(
    String command,
    List<SnapshotCoverItem> items,
  ) async {
    if (items.length > snapshotCoverBatchLimit) {
      throw ArgumentError('Snapshot cover batch exceeds the item limit');
    }
    if (items.isEmpty) return const [];
    final requested = List<SnapshotCoverItem>.of(items, growable: false);
    final response = await SourinCore.callAsync(command, {
      'items': [for (final item in requested) item.toJson()],
    });
    final rows = response is Map ? response['items'] : null;
    if (rows is! List || rows.length != requested.length) {
      throw const FormatException('Invalid snapshot cover response');
    }
    final converted = <SnapshotCoverItem>[];
    for (var index = 0; index < requested.length; index++) {
      final row = rows[index];
      final expected = requested[index];
      if (row is! Map ||
          row['provider'] != expected.provider ||
          row['id'] != expected.id ||
          !row.containsKey('cover') ||
          (row['cover'] != null && row['cover'] is! String)) {
        throw const FormatException('Invalid snapshot cover response');
      }
      converted.add(
        SnapshotCoverItem(
          provider: expected.provider,
          id: expected.id,
          cover: row['cover'] as String?,
        ),
      );
    }
    return List<SnapshotCoverItem>.unmodifiable(converted);
  }

  // ═══════════════════════════════════════════════════════════════════
  //  探针 / 生命周期
  // ═══════════════════════════════════════════════════════════════════

  /// 启动核心（建库、恢复源、起流代理）
  ///
  /// # dataDir 由调用方决定
  ///
  /// 核心层不该知道各平台的路径 API：
  /// ```text
  /// Windows → %APPDATA%\app.sourin.player
  /// Android → /data/data/<pkg>/files/
  /// ```
  static Future<Map<String, dynamic>> start(String dataDir) =>
      SourinCore.startAsync(dataDir);

  // ═══════════════════════════════════════════════════════════════════
  //  ★★ 探针钩子：让**真进程**探针包住三个取数函数来数调用次数
  // ═══════════════════════════════════════════════════════════════════
  //
  // # 为什么必须包住真函数（而不是让探针另写一份计数逻辑）
  //
  // 本项目踩过两次「仪器与被测对象不是同一个东西」：
  // ```text
  // ① fix-autoscroll 用「日志文本计数」当判据 ⇒ binding 接管 debugPrint ⇒ 恒 0
  // ② 探针自己循环取流，而产品走的是 probe() 的并发池 ⇒ 数的是另一条路
  // ```
  // ⇒ 判据必须与判据对象**同源**：要数「首页切源发了几次列表请求」，
  //   就包住**首页真正调的那两个函数**（getList / getRank）。
  //
  // ⚠️ 默认全为 null ⇒ 生产路径**逐字不变**（只是多一次判空）。
  //   探针进程退出即恢复默认（进程级），不会影响别的入口。
  // ⚠️ 真机探针的实测结论见 `.probe/t11-cache.txt`。

  /// 探针注入点：`get_home`（首页分区骨架）
  ///
  /// ⚠️ **生产路径永不为非 null** —— 只有真机探针（`lib/t11_cache_probe.dart`）
  ///    会在启动时装一次，进程退出即消失。产品代码里没有任何地方写它。
  @visibleForTesting
  static Future<List<ProviderGroup>> Function()? debugHomeFetcher;

  /// 探针注入点：`get_list` / `get_rank`（首页区块内容）
  ///
  /// ⚠️ 同上：**生产路径永不为非 null**，只给探针数「切源那一刻发了几次请求」。
  @visibleForTesting
  static Future<Page<MediaItem>> Function(
    String provider,
    String categoryId, {
    int page,
  })?
  debugListFetcher;
  @visibleForTesting
  static Future<Page<MediaItem>> Function(
    String provider,
    String rankId, {
    int page,
  })?
  debugRankFetcher;

  /// 装/卸这两个注入点（`null` = 恢复真实实现）
  static void debugSetListFetchers({
    Future<Page<MediaItem>> Function(String, String, {int page})? getList,
    Future<Page<MediaItem>> Function(String, String, {int page})? getRank,
  }) {
    debugListFetcher = getList;
    debugRankFetcher = getRank;
  }

  static void debugSetHomeFetcher(
    Future<List<ProviderGroup>> Function()? getHome,
  ) {
    debugHomeFetcher = getHome;
  }

  /// 探针注入点：`get_live_stream`（T27-06 门禁用）
  ///
  /// ⚠️ 与上面的探针同一纪律：**生产路径永不为非 null**（默认全 null ⇒
  ///    生产路径逐字不变）。
  /// ⚠️ 语义：fake 顶替的是**核心层传输**（`SourinCore.callAsync`），
  ///    不是缓存 —— 装上后缓存逻辑**照常生效**，门禁数的
  ///    「真取次数」是缓存之下真实打到 fake 的次数（仪器与被测对象同源）。
  @visibleForTesting
  static Future<List<StreamCandidate>> Function(
    String provider,
    String channelId,
  )?
  debugLiveStreamFetcher;

  /// 门禁注入点：`resolve_stream`（PR#22 切集续播提示门禁用）
  ///
  /// ⚠️ 与上面的探针同一纪律：**生产路径永不为非 null**（默认 null ⇒
  ///    生产路径逐字不变，只是多一次判空）。
  /// ⚠️ 语义：fake 顶替的是**核心层传输**（`SourinCore.callAsync`），
  ///    不是缓存 —— [resolveStream] 本来就没有缓存。
  ///
  /// # 为什么需要它（门禁必须能造出「起播成功」的世界）
  ///
  /// `flutter test` 里没有核心层（`sourin_core.dll` 未加载），真实的
  /// `resolve_stream` 会抛 `SourinCoreException(other): 无法路由: <provider>:<id>`。
  /// 播放页 `_reload()` 把这条异常写进 `_error`，于是「切集续播提示」
  /// 新增的 `_error == null` 守卫**在门禁里恒为假** —— 提示永远弹不出来，
  /// 门禁无法区分「守卫正确工作」与「守卫写错了」。装上这个 fake 就能
  /// 让 `_reload()` 走完 `_startPlayback()`（它会清 `_error`），
  /// 把世界还原成「起播成功」，从而真正检验守卫。
  @visibleForTesting
  static Future<List<StreamCandidate>> Function(
    String provider,
    String id, {
    PlayRequest? req,
  })?
  debugResolveStreamFetcher;

  /// 清空直播取址缓存（T27-06）
  ///
  /// 换源 / 手动重试后的出口 —— 不留 30 秒内的旧地址。
  /// 也被测试用来保证用例之间互不污染（tearDown）。
  ///
  /// ★ CodeRabbit PR#5 N1：**代次也要一起抬**（不只是清表）。
  ///   清表只让**将来**的命中失败，却拦不住**此刻正在飞**的那次取址：
  ///   它在 `await` 期间被清、返回后照样把旧地址写回（见 [_liveStreamGen]
  ///   的长注释）—— 于是「清缓存」在竞态窗口内**恰好白做**。
  ///   清，意味着「此前发起的取址结果一律作废」⇒ 每个键的代次都得前进。
  @visibleForTesting
  static void debugClearLiveStreamCache() => _clearLiveStreamCache();

  static void _clearLiveStreamCache() {
    _liveStreamCache.clear();
    _liveStreamMissOwners.clear();
    // ★ CodeRabbit PR#5 N1：表里没有的键（正在飞、尚未写回）也必须作废
    //   ⇒ 抬「全局代次基准」一次作废所有键。见 [_liveStreamGenBase]。
    _liveStreamGenBase++;
  }

  /// 让**某一个**直播频道（`provider|channelId`）的缓存立即失效（生产出口）
  ///
  /// ★ 这是一个**非测试专用**的 API（不加 `@visibleForTesting`）—— 直播
  ///   取址有 30 秒 TTL，但 TTL 内地址仍可能先坏掉：代理重启、上游换址、
  ///   核心层探测出的地址在租期内失效。这时用户点「重试」若还命中同一份
  ///   坏地址，就会**永远重试同一个坏结果直到 TTL 到期**（表现为"点重试
  ///   没用"）；切回一个刚缓存过的频道也会拿到旧地址。
  ///   ⇒ 直播**播放失败**与**手动重试**入口都应先调它，把该频道的缓存
  ///   踢掉再重新取址。
  ///
  /// ⚠️ **只删对应的 `provider|channelId` 条目，不清空全部** ——
  ///    其他频道的缓存（预取邻居台的成果）必须留着，否则一次失败就把
  ///    "切台≈0ms" 的收益全丢掉。
  static void invalidateLiveStream(String provider, String channelId) {
    final baseKey = '$provider|$channelId';
    final prefix = '$baseKey|';
    final keysToInvalidate = <String>{
      baseKey,
      ..._liveStreamCache.keys.where((k) => k == baseKey || k.startsWith(prefix)),
      ..._liveStreamMissOwners.keys.where((k) => k == baseKey || k.startsWith(prefix)),
    };
    for (final key in keysToInvalidate) {
      _liveStreamCache.remove(key);
      _liveStreamMissOwners.remove(key);
      // ★ CodeRabbit PR#5 N1：**只删条目是不够的** —— 见 [_liveStreamGen]。
      _liveStreamGen[key] = (_liveStreamGen[key] ?? 0) + 1;
    }
  }

  /// 测试可见的缓存条目数（门禁断言「空结果不缓存」用）
  @visibleForTesting
  static int get debugLiveStreamCacheSize => _liveStreamCache.length;

  /// 测试可见的某键**代次**（CodeRabbit PR#5 N1 门禁用）
  ///
  /// 断言「失效真的抬了代次」—— 这是行为门禁的**阴性对照**：
  /// 只测「缓存里没有旧条目」会被「本来就没缓存」蒙混过关，
  /// 代次前进才证明失效**确实作用于在飞的那次取址**。
  @visibleForTesting
  static int debugLiveStreamGen(String provider, String channelId) =>
      _liveStreamGenOf('$provider|$channelId');

  /// 核心是否已启动
  static bool get isStarted => SourinCore.isStarted;

  /// 核心版本
  static String get version => SourinCore.version;

  /// 连通性探针
  static Future<bool> ping() async {
    final r = await SourinCore.callAsync('ping');
    return r is Map && r['pong'] == true;
  }

  // ═══════════════════════════════════════════════════════════════════
  //  内容源（Provider）
  // ═══════════════════════════════════════════════════════════════════

  /// 全部源（含启用状态与能力位）
  // ── TVBox 聚合（A′）────────────────────────────────────────────────
  //
  // 契约：`.probe/ffi-contract-tvbox-aggregate.md`
  // 命令：`tvbox_aggregate_get` / `tvbox_aggregate_set`
  // 落盘：`<数据目录>/tvbox-aggregate.json`
  //
  // ★ `site.id` **就是** provider id（= `third-party-providers.json` 的
  //   `PersistedProvider::Tvbox.id` = `tvbox-sources.json` 的 key =
  //   `MediaId.provider`）⇒ 聚合不引入新 id，收藏/进度/弹幕绑定零迁移。

  /// 读取聚合配置（含全部子站与其 `implemented`/`enabled`）
  static Future<TvboxAggregate> tvboxAggregateGet() async {
    final f = debugTvboxAggregateFetcher;
    if (f != null) return f();
    final r = await SourinCore.callAsync('tvbox_aggregate_get', const {});
    return TvboxAggregate.fromJson(jmap(r));
  }

  /// Real subscription origins and the selected providers for each shared site.
  static Future<SourceCatalog> sourceCatalogGet() async =>
      SourceCatalog.fromJson(
        jmap(await SourinCore.callAsync('source_catalog_get', const {})),
      );

  static Future<SourceCatalog> getSourceCatalog() => sourceCatalogGet();

  static Future<ProviderManifest> importLiveSource(
    String url, {
    String? name,
    List<String> backupUrls = const [],
  }) async {
    final manifest = ProviderManifest.fromJson(
      jmap(
        await SourinCore.callAsync('import_live_source', {
          'url': url,
          'name': name ?? '',
          'backupUrls': backupUrls,
        }),
      ),
    );
    _notifyProvidersChanged();
    return manifest;
  }

  static Future<SourceCatalog> sourceCatalogSetOrigin(
    String id, {
    String? name,
    String? primaryUrl,
    List<String>? backupUrls,
  }) async {
    final catalog = SourceCatalog.fromJson(
      jmap(
        await SourinCore.callAsync('source_catalog_set_origin', {
          'id': id,
          if (name != null) 'name': name,
          if (primaryUrl != null) 'primaryUrl': primaryUrl,
          if (backupUrls != null) 'backupUrls': backupUrls,
        }),
      ),
    );
    if (primaryUrl != null || backupUrls != null) {
      _searchHealthEpoch++;
      for (final origin in catalog.origins.where((origin) => origin.id == id)) {
        for (final provider in {
          ...origin.providerIds,
          ...origin.relatedProviderIds,
        }) {
          SourceHealthStore.instance.invalidateProvider(provider);
        }
      }
    }
    _notifyProvidersChanged();
    return catalog;
  }

  static Future<SourceCatalog> sourceCatalogSelectProviders(
    String groupId,
    List<String> providerIds,
  ) async {
    final catalog = SourceCatalog.fromJson(
      jmap(
        await SourinCore.callAsync('source_catalog_select_providers', {
          'groupId': groupId,
          'providerIds': providerIds,
        }),
      ),
    );
    _notifyProvidersChanged();
    return catalog;
  }

  /// 保存聚合配置（**部分更新**：只传要改的字段）
  ///
  /// `enabledSiteIds` 是整体替换。
  /// 非法 id ⇒ Rust 侧返回可读错误（不许静默丢弃）。
  ///
  /// # `note`（2026-10-29，Owner："聚合源应该可以自己起名字"）
  /// ```text
  /// 契约（Rust 侧已实装）：
  ///   · 不传 / null ⇒ **不改**（部分更新语义）
  ///   · ""          ⇒ **清空**
  ///   · >60 字      ⇒ 服务端截到 60（界面不重复截，避免"我截了它也截"两套口径）
  /// ⇒ 本方法只做"把调用方给的值原样带过去"，不在 Dart 侧做长度裁剪。
  /// ```
  /// # `solo`（2026-10-29，Owner："其他源暂时全部关闭，只保留 tvbox 聚合源用来测试"）
  /// ```text
  /// 契约（Rust 侧已实装）：
  ///   · 不传 / null ⇒ **不改**
  ///   · true  ⇒ 源列表**只显示聚合源**（子站的搜索/扇出**照旧**参与）
  ///   · false ⇒ 恢复
  /// ⚠️ 语义是"列表里藏起来"，**不是**把子站停用 —— 真停用会让聚合源变空（正好相反）。
  /// ```
  static Future<TvboxAggregate> tvboxAggregateSet({
    List<String>? enabledSiteIds,
    String? note,
    bool? solo,
  }) async {
    final dbg = debugTvboxAggregateUpdater?.call(
      enabledSiteIds: enabledSiteIds,
      note: note,
      solo: solo,
    );
    if (dbg != null) {
      final res = await dbg;
      _notifyProvidersChanged();
      return res;
    }
    final r = await SourinCore.callAsync('tvbox_aggregate_set', {
      if (enabledSiteIds != null) 'enabledSiteIds': enabledSiteIds,
      if (note != null) 'note': note,
      if (solo != null) 'solo': solo,
    });
    final aggregate = TvboxAggregate.fromJson(jmap(r));
    _notifyProvidersChanged();
    return aggregate;
  }

  /// 去重聚合子源（**站名 + api** 都相同才算重复；保留第一个，其余**停用**）
  ///
  /// # 契约（Rust 侧 `tvbox_aggregate_dedupe_sites`，已实装）
  /// ```text
  /// 响应：{ "duplicates": N, "disabled": [ids], "kept": M }
  ///   · duplicates = 本次停用的重复条数（**幂等**：没有重复 ⇒ 0）
  ///   · disabled   = 被停用的子站 id（不是删除 —— 用户还能手工勾回来）
  ///   · kept       = 当前仍启用的子站数
  /// ```
  /// ⚠️ 判据是"站名 + api"，**不是**"名字相同就删"：同名不同 api 的两个源
  ///    （比如一个 csp、一个 appleCms）是**两个不同的内容源**，不许合。
  static Future<TvboxDedupeResult> tvboxAggregateDedupeSites() async {
    final f = debugTvboxAggregateDedupe;
    if (f != null) {
      final res = await f();
      _notifyProvidersChanged();
      return res;
    }
    final r = await SourinCore.callAsync(
      'tvbox_aggregate_dedupe_sites',
      const {},
    );
    final result = TvboxDedupeResult.fromJson(jmap(r));
    _notifyProvidersChanged();
    return result;
  }

  /// 配置里的 TVBox site 总数（**只读 sidecar**，毫秒级零网络）
  ///
  /// 用途：聚合页底部那句「另有 N 个源在本机未实现」（N = 总数 - sites[] 长度）。
  /// 取不到 ⇒ 返回 null（界面据此**不画**那一行，绝不写死数字）。
  static Future<int?> tvboxConfigSiteTotal() async {
    final f = debugTvboxConfigSiteTotalFetcher;
    if (f != null) return f();
    try {
      final src = await listTvboxSources().timeout(
        const Duration(milliseconds: 600),
      );
      return src.total > 0 ? src.total : null;
    } catch (_) {
      return null;
    }
  }

  /// 门禁注入点：site 总数的替身（**生产恒 null**）
  @visibleForTesting
  static Future<int?> Function()? debugTvboxConfigSiteTotalFetcher;

  /// 门禁注入点：`tvbox_aggregate_get` 的替身（**生产恒 null**）
  @visibleForTesting
  static Future<TvboxAggregate> Function()? debugTvboxAggregateFetcher;

  /// 门禁注入点：`tvbox_aggregate_set` 的替身（**生产恒 null**）
  @visibleForTesting
  static Future<TvboxAggregate> Function({
    List<String>? enabledSiteIds,
    String? note,
    bool? solo,
  })? debugTvboxAggregateUpdater;

  /// 门禁注入点：`tvbox_aggregate_dedupe_sites` 的替身（**生产恒 null**）
  ///
  /// 去重是**改磁盘状态**的命令（会停用子源）⇒ 门禁绝不许真打核心。
  @visibleForTesting
  static Future<TvboxDedupeResult> Function()? debugTvboxAggregateDedupe;

  static Future<List<ProviderManifest>> listProviders() async {
    final store = SourceHealthStore.instance;
    final reloadTicket = store.beginConfigurationReload();
    final r = await SourinCore.callAsync('list_providers', {
      'with_health_config': true,
    });
    final manifests = jlist<ProviderManifest>(r, ProviderManifest.fromJson);
    CatalogOnlyProviderStore.sync(manifests);
    if (r is List) {
      store.setCurrentConfigurations(
        manifests.map(
          (m) => (
            id: m.id,
            managed: m.healthConfigManaged,
            tag: m.healthConfigTag,
          ),
        ),
        reloadTicket: reloadTicket,
        retryAllowed: {
          for (final m in manifests)
            m.id: m.enabled && m.working && !m.hidden && m.capabilities.vod,
        },
      );
    }
    final visible = manifests.where((m) => !m.hidden).toList();
    WorkSearchCache.observeProviders(visible);
    return visible;
  }

  /// 源的显示顺序
  static Future<List<String>> getProviderOrder() async {
    final r = await SourinCore.callAsync('get_provider_order');
    return jstrList(r);
  }

  // ── 源个性化覆盖层（第 06 项 P2）────────────────────────────────────
  //
  // 三条命令只读写 `<数据目录>/overrides/`，**绝不改插件与声明式源文件**。
  // 覆盖层不可用（损坏/无权限）时，Rust 侧会原样透出原始数据，
  // 所以这里读失败也只当作"未个性化"，不让整个源不可用。

  /// 读取某源的覆盖层；`null` = 尚未个性化（正常状态，不是错误）
  static Future<Map<String, dynamic>?> getOverrideLayer(String id) async {
    final r = await SourinCore.callAsync('get_override_layer', {'id': id});
    if (r is! Map) return null;
    final layer = r['layer'];
    return layer is Map ? Map<String, dynamic>.from(layer) : null;
  }

  /// 保存覆盖层（只写 overrides 目录）
  static Future<String> saveOverrideLayer(Map<String, dynamic> layer) async {
    final r = await SourinCore.callAsync('save_override_layer', {
      'layer': jsonEncode(layer),
    });
    _notifyProvidersChanged();
    if (r is Map && r['path'] is String) return r['path'] as String;
    return '';
  }

  /// 删除覆盖层 = 完全回到原行为；返回是否真的删掉了
  static Future<bool> deleteOverrideLayer(String id) async {
    final r = await SourinCore.callAsync('delete_override_layer', {'id': id});
    final existed = r is Map && r['existed'] == true;
    if (existed) _notifyProvidersChanged();
    return existed;
  }

  /// 某个源是否启用
  static Future<bool> getProviderEnabled(String id) async {
    final r = await SourinCore.callAsync('get_provider_enabled', {'id': id});
    return r == true;
  }

  /// 门禁注入点：`set_provider_enabled`（直播页筛选的反向守卫用）
  ///
  /// ⚠️ 与 `debugLiveStreamFetcher` 同一纪律：**生产路径永不为非 null**
  ///   （默认 null ⇒ 生产路径逐字不变，只多一次判空）。
  ///
  /// # 为什么需要它
  /// ```text
  /// task-53 用户**否定**了"点直播页的源 tag 就去启停源"那个形态
  /// （配置该在设置页）。task-1013 给直播页加了"按源筛选" ——
  /// 它**看起来**又像可点的源标签 ⇒ 必须能**机器证明**它不启停源。
  /// 装一个探针数调用次数即可（调用为 0 才合格）。
  /// 没有这个钩子时，测试只能断言"没抛异常" —— 那**区分不了**
  /// 「没调」与「调了但恰好没抛」，属于假绿。
  /// ```
  @visibleForTesting
  static Future<bool> Function(String id, bool enabled)?
  debugProviderEnabledHook;

  /// 启用/停用某个源（**会落盘**，重启后保持）
  static Future<bool> setProviderEnabled(String id, bool enabled) async {
    // ★ 探针注入点（默认 null ⇒ 生产路径逐字不变）
    final hook = debugProviderEnabledHook;
    if (hook != null) {
      final res = await hook(id, enabled);
      _notifyProvidersChanged();
      return res;
    }
    final r = await SourinCore.callAsync('set_provider_enabled', {
      'id': id,
      'enabled': enabled,
    });
    _notifyProvidersChanged();
    return r == true;
  }

  /// 设置源顺序 —— 返回**实际生效**的顺序（不是回显入参）
  ///
  /// ⚠️ 入参里可能有过期/不存在的 id，返回值才是真相。
  /// UI 应该用返回值刷新自己的列表。
  static Future<List<String>> setProviderOrder(List<String> ids) async {
    final r = await SourinCore.callAsync('set_provider_order', {'ids': ids});
    _notifyProvidersChanged();
    return jstrList(r);
  }

  /// 取第三方源的持久化配置（JSON 原文）
  static Future<Map<String, dynamic>?> getProviderConfig(String id) async {
    final r = await SourinCore.callAsync('get_provider_config', {'id': id});
    return jmap(r);
  }

  /// 移除第三方源（内存 + 清单都清，否则重启后「幽灵源」复活）
  static Future<bool> removeProvider(String id) async {
    final r = await SourinCore.callAsync('remove_provider', {'id': id});
    _notifyProvidersChanged();
    return r == true;
  }

  /// 全源健康检查 —— id → 是否可用
  static Future<Map<String, bool>> healthSweep() async {
    final r = await SourinCore.callAsync('health_sweep');
    final m = jmap(r);
    if (m == null) return {};
    return m.map((k, v) => MapEntry(k, v == true));
  }

  @visibleForTesting
  static Future<List<SourceAvailabilityResult>> Function({
    List<String>? ids,
    required bool includeHidden,
    int? timeoutMs,
  })?
  debugCheckSourcesAvailability;

  static Future<List<SourceAvailabilityResult>> checkSourcesAvailability({
    List<String>? ids,
    bool includeHidden = false,
    int? timeoutMs,
  }) async {
    final hook = debugCheckSourcesAvailability;
    if (hook != null) {
      return hook(ids: ids, includeHidden: includeHidden, timeoutMs: timeoutMs);
    }
    final args = <String, dynamic>{
      if (ids != null) 'ids': ids,
      'includeHidden': includeHidden,
      if (timeoutMs != null) 'timeoutMs': timeoutMs,
    };
    final raw = await SourinCore.callAsync('check_sources_availability', args);
    final listRaw = raw is List
        ? raw
        : (raw is Map ? (raw['results'] ?? raw['items']) : null);
    return jlist<SourceAvailabilityResult>(
      listRaw,
      SourceAvailabilityResult.fromJson,
    );
  }

  /// ★★★ 2026-10-18（第 66 轮 N10 取证）：运行期开关并行预取
  ///
  /// # 为什么需要它
  /// ```text
  /// 环境变量 `SOURIN_PREFETCH_DISABLE` 只在 StreamProxy::new() 里读一次
  /// ⇒ 进程内改环境变量无效，必须重启进程
  /// 而 streamproxy.rs 的注释自己写明：CDN 吞吐每分钟在变，
  ///   跨进程对照里两个变量同时在变 ⇒ 量不出真实差值
  /// ⇒ 只有**同进程内交替 ON/OFF** 才能做单变量 A/B
  /// ```
  ///
  /// # 安全性
  /// 只改一个 AtomicBool；下一次请求生效（plan_prefetch 每次请求都读）
  /// ⇒ 不影响已在飞的请求，不碰任何连接/缓存状态。
  ///
  /// # ⚠️⚠️ 仅实验用：生产代码**不调用**这三个方法
  ///
  /// ```text
  /// 真实调用点（全部在 .probe/n10_real/，gitignore，不随包发布）：
  ///   .probe/n10_real/accept_ab.dart:247,346   setPrefetchDisabled
  ///   .probe/n10_real/real_ab.dart:227,306     setPrefetchDisabled
  ///   .probe/n10_real/real_ab.dart:228,309     prefetchDisabled
  ///   .probe/n10_real/accept_ab.dart:349       inYieldWindow
  ///   .probe/probe_tests/t66_n10_*_probe.dart  prefetchDisabled
  /// ```
  ///
  /// **生产路径走的是另一对**：
  /// ```text
  /// `beginYieldForSeek()` / `endYieldForSeek()`
  ///   ⇒ 由 `player_page.dart::_beginPrefetchYield()` 在 seek 后调用
  ///   ⇒ 它们是**已接线**的生产 API，与这里的三个"强制开关"不是一回事：
  ///      · begin/end ：seek 后**自动**让路 2 秒，产品行为
  ///      · set/get   ：**人工**强制 ON/OFF，只为 A/B 对照
  /// ```
  ///
  /// # ★ 为什么保留（而不是删掉）
  /// ```text
  /// ① N10（拖动转圈）的**根因验证**依赖它们：
  ///    「同进程内交替 ON/OFF 量出真实差值」这个实验，
  ///    必须能人为控制开关 ⇒ 删掉以后重验要重写整套探针。
  /// ② 它们是**只读探针 + 一个开关**，不参与任何产品决策 ——
  ///    `prefetchDisabled()` / `inYieldWindow()` 纯查询，
  ///    `setPrefetchDisabled()` 只在探针里被调用。
  /// ③ 将来若做用户可选的"省流模式"，这里就是现成的入口
  ///    （但**现在没有**任何 UI 接它）。
  /// ```
  ///
  /// # ★ 仓库硬约束的例外声明
  /// ```text
  /// 本仓要求「新增公开 API 必须同时给出调用点」。
  /// ⇒ 这三个是**例外**：调用点在 `.probe/`（不进版本库发布范围）。
  /// ⇒ 例外理由就是上面「为什么保留」三条，写在这里以备审计。
  /// ⚠️ 若将来 `.probe/` 被整体删除，这三个方法应一并删除。
  /// ```
  static Future<void> setPrefetchDisabled(bool disabled) async {
    await SourinCore.callAsync('set_prefetch_disabled', {'disabled': disabled});
  }

  /// 读当前并行预取开关 —— ⚠️ **仅实验用**（详见上方 [setPrefetchDisabled] 的例外声明）
  ///
  /// 调用点：`.probe/n10_real/real_ab.dart:228,309`、
  ///         `.probe/probe_tests/t66_n10_cold_seek_probe.dart:175` 等。
  /// 生产代码**不调用**。
  static Future<bool> prefetchDisabled() async {
    final r = await SourinCore.callAsync('prefetch_disabled');
    return jmap(r)['disabled'] == true;
  }

  /*
   * ═══════════════════════════════════════════════════════════════════
   *  ★★★ N10：seek 让路窗口
   * ═══════════════════════════════════════════════════════════════════
   *
   * # 背景（真机实测，2026-10-18，详见 streamproxy.rs 的 `yield_until_ms`）
   * ```text
   * 预取 ON   seek 到某位置后（逐 500ms 采样）：
   *   t+500ms    demuxer-cache-time 读不到
   *   t+1000ms   播放位置**卡死不动**
   *   t+1500ms   才恢复
   * 预取 OFF  同一位置：t+500ms 立刻有缓存
   *
   * ⇒ 4 路并行预取在 seek 后与"当前播放点"抢同一条上行，
   *   当前点排在后面 ⇒ mpv 手里没有可播数据 ⇒ 转圈亮起，
   *   而底栏缓冲条画的是预取拉回来的**别处**数据 ⇒ 用户看到"条满了还在转"。
   * ```
   *
   * # 为什么只在 seek 后短暂让路，不一刀切关掉
   * ```text
   * 实测远端 seek(85%)：预取 ON 162ms vs OFF 190ms
   * ⇒ 预取在远处是**有益的**，关掉是用一个 bug 换另一个 bug
   * ```
   */

  /// 让路窗口长度（与 Rust 侧 `StreamProxy::YIELD_WINDOW_MS` 保持一致）
  ///
  /// 2 秒 —— 实测 seek 后恢复 500ms~1500ms，留 33% 余量。
  /// ⚠️ 两侧必须同步修改；`zz_t66_prefetch_yield_test.dart` 有源码字面量校验。
  static const int yieldWindowMs = 2000;

  /// 进入让路窗口：接下来 [yieldWindowMs] 内预取让路给前台读取
  ///
  /// 返回 `true` 表示**本次是首次进入**窗口
  /// ⇒ 调用方据此决定要不要起恢复定时器。
  /// 连续 seek 时返回 `false`（Rust 侧已重置截止时刻），**不要**再起第二个定时器。
  static Future<bool> beginYieldForSeek() async {
    final r = await SourinCore.callAsync('begin_yield_for_seek');
    return jmap(r)['first'] == true;
  }

  /// 结束让路窗口：**恢复**进入前的开关状态（不是无条件打开预取）
  ///
  /// ⚠️ 页面销毁时必须调用，否则预取会一直处于让路状态。
  static Future<void> endYieldForSeek() async {
    await SourinCore.callAsync('end_yield_for_seek');
  }

  /// 开启/关闭流代理弱网按需并发提速（仅稳态弱网时启用，起播/seek/限流冷却期间由 Rust 侧自动抑制）。
  static Future<void> setWeakNetworkBoost(bool enabled) async {
    await SourinCore.callAsync('set_weak_network_boost', {'enabled': enabled});
  }

  /// 查询当前流代理弱网并发提速与限流熔断状态。
  static Future<Map<String, dynamic>> weakNetworkBoostStatus() async {
    final r = await SourinCore.callAsync('weak_network_boost_status');
    return jmap(r);
  }

  @visibleForTesting
  static Future<StreamProxyFailure?> Function(String url)?
      debugStreamProxyFailureFetcher;

  /// Queries the local stream proxy for the latest redacted upstream failure
  /// recorded for [url]. Returns null when [url] is not a local proxy stream
  /// URL or no upstream failure was recorded.
  static Future<StreamProxyFailure?> streamProxyLastFailure(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.scheme != 'http') return null;
    final host = uri.host.toLowerCase();
    if (host != '127.0.0.1' && host != 'localhost' && host != '::1') {
      return null;
    }
    if (!uri.path.startsWith('/s/') && !uri.path.startsWith('/p/')) {
      return null;
    }
    final override = debugStreamProxyFailureFetcher;
    if (override != null) {
      try {
        return await override(url);
      } catch (_) {
        return null;
      }
    }
    try {
      final raw = await SourinCore.callAsync('stream_proxy_last_failure', {
        'url': url,
      });
      return StreamProxyFailure.fromJson(raw);
    } catch (_) {
      return null;
    }
  }

  /// 当前是否处于让路窗口内 —— ⚠️ **仅实验/门禁用**
  ///
  /// 调用点：`.probe/n10_real/accept_ab.dart:349`（A/B 跑完复位时打印）。
  /// 生产代码**不调用**（生产侧不需要"问"，它只在 seek 时主动 begin/end）。
  ///
  /// ★ 保留理由见 [setPrefetchDisabled] 的例外声明 —— 同一组三个方法。
  static Future<bool> inYieldWindow() async {
    final r = await SourinCore.callAsync('in_yield_window');
    return jmap(r)['inWindow'] == true;
  }

  /// 导入声明式源（JSON 配置）
  static Future<ProviderManifest> importDeclarativeProvider(String json) async {
    final r = await SourinCore.callAsync('import_declarative_provider', {
      'json': json,
    });
    final manifest = ProviderManifest.fromJson(jmap(r));
    _notifyProvidersChanged();
    return manifest;
  }

  static void _notifyProvidersChanged() {
    WorkSearchCache.invalidateForProvidersChanged();
    DoubanAutoPlayResolver.invalidateEnabledProvidersCache();
  }

  static void _invalidateProviderHealth(Iterable<String> providerIds) {
    final ids = providerIds.where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return;
    _searchHealthEpoch++;
    for (final id in ids) {
      SourceHealthStore.instance.invalidateProvider(id);
    }
  }

  /// 安装 HTTP 源（连上去读契约，自动生成 manifest）
  static Future<ProviderManifest> installHttpProvider(
    String baseUrl, {
    Map<String, String>? headers,
  }) async {
    final r = await SourinCore.callAsync('install_http_provider', {
      'base_url': baseUrl,
      if (headers != null) 'headers': headers,
    });
    final manifest = ProviderManifest.fromJson(jmap(r));
    _invalidateProviderHealth([manifest.id]);
    _notifyProvidersChanged();
    return manifest;
  }

  // ═══════════════════════════════════════════════════════════════════
  //  内容浏览
  // ═══════════════════════════════════════════════════════════════════

  /// 跨源聚合首页（每个源一个分区组）
  ///
  /// ⚠️ **sections 里没有 items 是正常的**（原版设计）：
  /// 首页只列出「有哪些分类区块」，具体内容等用户切过去时再拉。
  /// 见 `Section.items` 的说明。
  static Future<List<ProviderGroup>> getHome() async {
    // ★ 探针注入点（默认 null ⇒ 生产路径逐字不变）
    final hook = debugHomeFetcher;
    if (hook != null) return hook();
    return getHomeReal();
  }

  /// Homepage selection fetches one enabled provider, without aggregate fan-out.
  static Future<List<ProviderGroup>> getProviderHome(String provider) =>
      SourceHealthStore.instance.track(
        provider,
        SourceOperation.home,
        () async {
          final hook = debugHomeFetcher;
          if (hook != null) {
            return (await hook())
                .where((group) => group.provider == provider)
                .toList();
          }
          final result = await SourinCore.callAsync('get_provider_home', {
            'provider': provider,
          });
          return jlist<ProviderGroup>(result, ProviderGroup.fromJson).toList();
        },
      );

  /// **真实实现**（不经 hook）—— 只给探针在计数包装里"转发"用
  ///
  /// ⚠️ 为什么必须单独暴露它（第一版踩到的硬 bug，实测炸过）
  /// ```text
  /// 探针的计数包装里写的是 `SourinApi.getHome()` —— 而 getHome 又调 hook
  ///   （= 那个计数包装）⇒ **自己调自己**：
  ///   Unhandled Exception: Stack Overflow（15200+ 帧）
  ///   countingGetHome → getHome → hook(=countingGetHome) → …
  /// ```
  /// ⇒ 计数包装必须调 **Real**。★ 这也修掉了"仪器与被测对象不同源"：
  ///   探针转发到的就是**生产走的那段代码**，外面只多包了一层计数。
  @visibleForTesting
  static Future<List<ProviderGroup>> getHomeReal() async {
    final r = await SourinCore.callAsync('get_home');
    return jlist<ProviderGroup>(r, ProviderGroup.fromJson).toList();
  }

  /// 某源的分类列表
  static Future<List<Category>> getCategories(String provider) =>
      SourceHealthStore.instance.track(
        provider,
        SourceOperation.categories,
        () async {
          final r = await SourinCore.callAsync('get_categories', {
            'provider': provider,
          });
          return jlist<Category>(r, Category.fromJson).toList();
        },
        rejectReplacedConfiguration: true,
      );

  /// 某源的排行榜
  static Future<Page<MediaItem>> getRank(
    String provider,
    String rankId, {
    int page = 1,
    void Function(HealthLease?)? onHealthLease,
  }) async {
    // ★ 探针注入点（默认 null ⇒ 生产路径逐字不变）
    return SourceHealthStore.instance.track(
      provider,
      SourceOperation.rank,
      () async {
        final hook = debugRankFetcher;
        if (hook != null) return hook(provider, rankId, page: page);
        return getRankReal(provider, rankId, page: page);
      },
      resource: rankId,
      onHealthLease: onHealthLease,
      rejectReplacedConfiguration: true,
    );
  }

  /// 真实实现（不经 hook）—— 理由同 [getHomeReal]
  @visibleForTesting
  static Future<Page<MediaItem>> getRankReal(
    String provider,
    String rankId, {
    int page = 1,
  }) async {
    final r = await SourinCore.callAsync('get_rank', {
      'provider': provider,
      'rank_id': rankId,
      'page': page,
    });
    return Page.fromJson(jmap(r) ?? {}, MediaItem.fromJson);
  }

  /// 分类内容列表
  ///
  /// ⚠️ 参数名 `category_id` —— 原版前端传 `categoryId`，
  /// Rust 的 `Args::get` 会自动回退到 camelCase。
  static Future<Page<MediaItem>> getList(
    String provider,
    String categoryId, {
    int page = 1,
    Map<String, String> filters = const {},
    void Function(HealthLease?)? onHealthLease,
  }) async {
    // ★ 探针注入点（默认 null ⇒ 生产路径逐字不变）
    return SourceHealthStore.instance.track(
      provider,
      SourceOperation.list,
      () async {
        final hook = debugListFetcher;
        if (hook != null && filters.isEmpty) {
          return hook(provider, categoryId, page: page);
        }
        return getListReal(provider, categoryId, page: page, filters: filters);
      },
      resource: categoryId,
      onHealthLease: onHealthLease,
      rejectReplacedConfiguration: true,
    );
  }

  /// 真实实现（不经 hook）—— 理由同 [getHomeReal]
  @visibleForTesting
  static Future<Page<MediaItem>> getListReal(
    String provider,
    String categoryId, {
    int page = 1,
    Map<String, String> filters = const {},
  }) async {
    final r = await SourinCore.callAsync('get_list', {
      'provider': provider,
      'category_id': categoryId,
      'page': page,
      if (filters.isNotEmpty) 'filters': filters,
    });
    return Page.fromJson(jmap(r) ?? {}, MediaItem.fromJson);
  }

  /// 作品详情（含剧集列表）
  static Future<MediaDetail> getDetail(String provider, String id) =>
      SourceHealthStore.instance.track(
        provider,
        SourceOperation.detail,
        () async {
          final r = await SourinCore.callAsync('get_detail', {
            'provider': provider,
            'id': id,
          });
          return MediaDetail.fromJson(jmap(r) ?? {});
        },
        resource: id,
        rejectReplacedConfiguration: true,
      );

  /// 播放源列表（一个作品可能有多个源）
  static Future<List<PlaySource>> getSources(String provider, String id) =>
      SourceHealthStore.instance.track(
        provider,
        SourceOperation.sources,
        () async {
          final r = await SourinCore.callAsync('get_sources', {
            'provider': provider,
            'id': id,
          });
          return jlist<PlaySource>(r, PlaySource.fromJson).toList();
        },
        resource: id,
        rejectReplacedConfiguration: true,
      );

  /// 某源下的剧集列表
  static Future<List<Episode>> getEpisodes(
    String provider,
    String id,
    String sourceCode,
  ) => SourceHealthStore.instance.track(
    provider,
    SourceOperation.episodes,
    () async {
      final r = await SourinCore.callAsync('get_episodes', {
        'provider': provider,
        'id': id,
        'source_code': sourceCode,
      });
      return jlist<Episode>(r, Episode.fromJson).toList();
    },
    resource: jsonEncode([id, sourceCode]),
    rejectReplacedConfiguration: true,
  );

  static Future<Map<String, ({int height, bool declared, int latencyMs, bool failed})>>
  probeLineQualities(String provider, String id, Map<String, String> lines) async {
    final result = jmap(await SourinCore.callAsync('probe_line_qualities', {
      'provider': provider,
      'id': id,
      'lines': lines,
    }));
    final out =
        <String, ({int height, bool declared, int latencyMs, bool failed})>{};
    for (final entry in result.entries) {
      final value = entry.value;
      if (value is! Map) continue;
      final height = value['height'];
      final declared = value['declared'];
      final latency = value['latency_ms'];
      final failed = value['failed'] == true;
      if (height is! int ||
          declared is! bool ||
          latency is! int ||
          latency < 0) {
        continue;
      }
      if (failed) {
        out[entry.key] = (
          height: 0,
          declared: false,
          latencyMs: latency,
          failed: true,
        );
      } else if (height > 0) {
        out[entry.key] = (
          height: height,
          declared: declared,
          latencyMs: latency,
          failed: false,
        );
      }
    }
    return out;
  }

  /// 解析出**可直接播放的地址**（返回候选列表，不是一个）
  ///
  /// # ⚠️ 返回的是**列表**
  ///
  /// 我第一版写成了返回单个 `StreamCandidate` —— 那是错的。
  /// 原版签名是 `Result<Vec<StreamCandidate>, String>`：
  /// ```text
  /// 一个作品可能有多个可播候选（不同清晰度 / 不同线路）
  /// ```
  /// UI 应该用 [firstPlayable] 挑第一个能播的。
  ///
  /// # 返回值已经是本地代理地址
  ///
  /// 核心层会处理防盗链（Referer/UA 等），返回
  /// `http://127.0.0.1:<port>/s/...` 这样的本地地址 ——
  /// Flutter 侧拿到直接交给 media_kit 播即可，
  /// **不需要再处理请求头**（那已由本地代理负责）。
  static Future<List<StreamCandidate>> resolveStream(
    String provider,
    String id, {
    PlayRequest? req,
    bool forceRefresh = false,
  }) => SourceHealthStore.instance.track(
    provider,
    SourceOperation.resolve,
    () async {
      final fake = debugResolveStreamFetcher;
      if (fake != null) {
        // 门禁注入：fake 顶替核心层传输（生产路径永为 null）
        // —— 见 [debugResolveStreamFetcher] 的说明。
        return await fake(provider, id, req: req);
      }
      final r = await SourinCore.callAsync('resolve_stream', {
        'provider': provider,
        'id': id,
        if (req != null) 'req': req.toJson(),
        if (forceRefresh) 'force_refresh': true,
      });
      /*
     * ★★ task-33：出口处过一遍预处理
     *
     * # 为什么挂在这里（而不是 player_page）
     * ```text
     * ① resolveStream 是点播获取候选的**唯一出口**，
     *    挂这里就能保证「不管谁调、都会过一遍」；
     *    挂在 UI 层则要每个调用点各自记得调。
     * ② 保持分层：「解析编排」不是 UI 职责。
     * ③ player_page.dart 当前有另一位同事在改（弹幕面板）。
     * ```
     *
     * ⚠⚠ 这一步**不改任何现有行为**：
     *    老插件不传 needs_host_resolve ⇒ 列表原样返回（prepare 内部直接 return list）。
     */
      final raw = jlist<StreamCandidate>(r, StreamCandidate.fromJson).toList();
      return StreamPreparer.prepare(raw, allowCoreLocalFiles: true);
    },
    resource: jsonEncode([id, req?.toJson()]),
    rejectReplacedConfiguration: true,
    failureOf: (streams) => streams.any((stream) => stream.isPlayable)
        ? null
        : const SourceFailure(kind: 'no_playable'),
  );

  /// 挑第一个**能播**的候选
  ///
  /// # 为什么不按清晰度排序
  ///
  /// 原版是取第一个非 DRM 的候选。**排序是产品决定** ——
  /// 如果这里偷偷按清晰度重排，用户看到的默认清晰度就会和原版不一致
  ///（违反「操作逻辑保持一致」）。所以只跳过 DRM，顺序完全保留。
  static Future<StreamCandidate?> firstPlayable(
    String provider,
    String id, {
    PlayRequest? req,
  }) async {
    final list = await resolveStream(provider, id, req: req);
    for (final s in list) {
      if (s.isPlayable) return s;
    }
    return null;
  }

  // ═══════════════════════════════════════════════════════════════════
  //  搜索
  // ═══════════════════════════════════════════════════════════════════

  static int _searchHealthEpoch = 0;

  @visibleForTesting
  static Future<void> Function(
    String cmd,
    Map<String, dynamic> args,
    bool Function(dynamic event) onEvent,
  )?
  debugSearchStreamTransport;

  /// 跨源搜索（等全部源返回后一次性给结果）
  ///
  /// ⚠️ 慢 —— 最慢的源决定整体等待时间（实测可达 30 秒以上）。
  /// UI 应该优先用 `searchAllStream`（流式，边搜边显示）。
  static Future<SearchAllResult> searchAll(
    String keyword, {
    int page = 1,
  }) async {
    final r = await SourinCore.callAsync('search_all', {
      'keyword': keyword,
      'page': page,
    });
    return SearchAllResult.fromJson(jmap(r) ?? {});
  }

  /// 流式跨源搜索 —— 每完成一个源就回调一次
  ///
  /// # 为什么需要流式版（实测数据）
  ///
  /// ```text
  /// 非流式 searchAll  → 用户干等 37 秒才看到第一批结果
  /// 流式 searchAllStream → 首个结果 0.25 秒到达
  /// ```
  ///
  /// # 回调返回 false = 用户关掉了搜索页
  ///
  /// 这会**立刻中止**剩余源的搜索（实测 0.66 秒返回，而不是等 30 秒）。
  /// 用户已经离开页面了，还在后台跑几十个网络请求是纯浪费。
  ///
  /// # 用法
  ///
  /// ```dart
  /// await SourinApi.searchAllStream('庆余年', (ev) {
  ///   switch (ev) {
  ///     case SearchHit(:final providerName, :final items):
  ///       setState(() => _addResults(providerName, items));
  ///     case SearchMiss(:final provider, :final reason):
  ///       setState(() => _addMiss(provider, reason));
  ///   }
  ///   return !_pageClosed;   // 返回 false 即取消
  /// });
  /// ```
  static Future<void> searchAllStream(
    String keyword,
    bool Function(SearchStreamEvent) onEvent, {
    int page = 1,
  }) {
    final healthEpoch = ++_searchHealthEpoch;
    final store = SourceHealthStore.instance;
    final healthTicket = store.issueTicket();
    final observations = <Future<void>>[];
    bool handleEvent(dynamic ev) {
      /*
           * ★★ 必须先把 JSON Map 转成 SearchStreamEvent（2026-09-22 实测踩到）
           *
           * 我第一版直接写 `ev.kind` —— 但 `callStream` 交过来的是
           * **解码后的 Map**，不是模型对象。实测报：
           * ```text
           * NoSuchMethodError: Class '_Map<String, dynamic>'
           *                   has no instance getter 'kind'
           * ```
           * 这个错误 `flutter analyze` 查不出来（`ev` 是 dynamic）。
           *
           * 教训：**dynamic 的边界要立刻收窄成具体类型**，
           * 否则拼写/类型错误全留到运行时。
           */
      final event = SearchStreamEvent.fromJson(jmap(ev));
      // done / error 是流结束信号，不交给业务回调
      // （callStream 内部已识别并处理，这里再兜一次以防字段名不一致）
      if (event.kind == SearchEventKind.done) return true;
      if (event.kind == SearchEventKind.error) {
        // ⚠️ SourinCoreException 是 (message, kind) 两个参数
        throw SourinCoreException(event.error ?? '流式搜索失败', 'other');
      }
      final accepted = onEvent(event);
      if (accepted && event.provider.isNotEmpty) {
        // The native stream also reports successful empty pages as Miss with
        // an empty reason. Only a Miss carrying a reason is a request failure.
        final requestFailed = event.kind == SearchEventKind.miss &&
            (event.reason?.isNotEmpty ?? false);
        final lease = ev is Map && ev['_sourin_health'] == 1
            ? HealthLease.fromJson(ev['health_lease'])
            : null;
        observations.add(
          store
              .observe(
                event.provider,
                SourceOperation.search,
                failure: requestFailed
                    ? SourceFailure.fromError(
                        SourinCoreException(event.reason ?? '搜索请求未完成', event.errorKind ?? 'other'),
                      )
                    : null,
                healthLease: lease,
                issueTicket: healthTicket,
                isCurrent: () =>
                    lease != null || healthEpoch == _searchHealthEpoch,
              )
              .then<void>(
                (_) {},
                onError: (Object _, StackTrace __) {
                  // A diagnostic-store failure must not fail the business stream.
                },
              ),
        );
      }
      return accepted;
    }

    void finishHealth() {
      if (observations.isEmpty) {
        store.releaseTicket(healthTicket);
      } else {
        // Keep the ticket through observation, but let the business stream
        // complete as soon as the native stream finishes.
        unawaited(
          Future.wait(observations).whenComplete(() {
            store.releaseTicket(healthTicket);
          }),
        );
      }
    }

    try {
      final callStream = debugSearchStreamTransport ?? SourinCore.callStream;
      return callStream('search_all_stream', {
        'keyword': keyword,
        'page': page,
        'with_health_lease': true,
      }, handleEvent).whenComplete(finishHealth);
    } catch (_) {
      finishHealth();
      rethrow;
    }
  }

  // ═══════════════════════════════════════════════════════════════════
  //  直播
  // ═══════════════════════════════════════════════════════════════════

  /*
   * ★★ T27-06：`get_live_stream` 的 30 秒结果缓存
   *
   * 业主原话：> 切换到直播播放页总是要反应很长时间才出现画面
   *
   * # 根因
   * ```text
   * 每次切台 `_adoptLiveChannel` 都同步 `await getLiveStream(...)`：
   * 切回一个刚看过的台（↑↓ 按回去是最常见的动作）也要重新打穿核心层
   * ⇒ 上游取址慢多少，切台就黑屏/转圈多少秒。
   * ```
   *
   * # 为什么 TTL 是 30 秒
   * ```text
   * 直播地址不是恒久的（核心层探测/代理都有租期），不能永久缓存；
   * 但切台↔切台的间隔远小于 30 秒，30s 窗口已覆盖「看 A → 看 B → 看 A」。
   * 预取相邻台（player_page 侧）与这里共用同一份缓存 ⇒ 点选邻居 = 0 次取数。
   * ```
   *
   * # 为什么空结果不缓存
   * ```text
   * 空结果多半是「探测暂时失败」，缓存它 = 把一次失败放大成 30 秒失败。
   * ```
   *
   * # 为什么返回同一份 List（不拷贝）
   * ```text
   * 上游（player_page）对列表只做只读遍历/`where` 过滤，从不 mutate；
   * 拷贝一份只会制造「两次结果 != identical」的假差异，还会多占内存。
   * ```
   */
  static const Duration _liveStreamCacheTtl = Duration(seconds: 30);
  static final Map<String, (DateTime, List<StreamCandidate>)> _liveStreamCache =
      {};

  /// ★★★ CodeRabbit PR#5 N1：缓存键的**代次** —— 失效与「在飞取址」之间的竞态保护
  ///
  /// # 缺陷（真问题，改前实测可复现）
  /// ```text
  /// t0: getLiveStream(A) 命中未缓存 ⇒ 发请求、await（核心层取址，几十 ms~秒级）
  /// t1: （await 期间）用户起播失败点「重试」⇒ invalidateLiveStream(A)
  ///     ⇒ 表里那条被删。**但此时根本没有条目可删**（上次取址还没写回！
  ///       而且这次 await 更早的命中若已过期，条目也已 remove）⇒ 删了个空气。
  /// t2: t0 那次 await 返回 ⇒ `_liveStreamCache[key] = (now, list)`
  ///     ⇒ **把用户刚作废的旧地址又写回了缓存**，30 秒 TTL 重新开始计时。
  /// ⇒ invalidateLiveStream 的语义是「重试必须拿到新地址」，却在
  ///   **最容易命中的时刻**（重试与上一次取址在飞重叠）**恰好失效** ——
  ///   用户点重试，取回的仍是同一份坏地址，直到 TTL 到期，表现为"点重试没用"。
  /// ```
  ///
  /// # 修法（最小面：只碰缓存这一层，不重构）
  /// ```text
  /// 每个键一个代次计数：失效 ⇒ 该键代次 +1；取址**发起前**记下当时的代次；
  /// `await` 回来后**只有代次未变**才允许写回。代次变了 = 这次取址的结果
  /// 已被期间发生的失效作废 ⇒ 丢弃（不写缓存），调用方仍拿到本次结果自用。
  /// ```
  static final Map<String, int> _liveStreamGen = {};

  // Only the newest in-flight cache miss for a key may publish its result.
  // Keep this separate from explicit invalidation and clean up on failure.
  static final Map<String, Object> _liveStreamMissOwners = {};

  /// 全局代次基准：`debugClearLiveStreamCache()` 用它一次作废**所有**键，
  /// 包括「正在飞、还没写回」的那些（它们不在 [_liveStreamCache] 里，
  /// 按键抬不到）。
  static int _liveStreamGenBase = 0;

  /// 读某键的当前代次（键代次 + 全局基准；两者都单调 ⇒ 和也单调）
  static int _liveStreamGenOf(String key) =>
      (_liveStreamGen[key] ?? 0) + _liveStreamGenBase;

  /// 全部直播频道（按源分组）
  static Future<List<LiveGroup>> getLiveChannels() async {
    final r = await SourinCore.callAsync('get_live_channels');
    return jlist<LiveGroup>(r, LiveGroup.fromJson).toList();
  }

  /// 取某频道的播放地址（可能多个候选；30s 内同台命中缓存）
  static const Duration _liveCatalogCacheTtl = Duration(minutes: 5);
  static const Duration _liveCategoryPageCacheTtl = Duration(seconds: 60);
  static final Map<String, (DateTime, List<LiveCatalogNode>)> _liveCatalogCache =
      {};
  static final Map<String, (DateTime, Page<LiveChannel>)>
      _liveCategoryPageCache = {};

  @visibleForTesting
  static Future<List<LiveCatalogNode>> Function(
    String provider,
    String? parentId,
  )? debugLiveCatalogFetcher;

  @visibleForTesting
  static Future<Page<LiveChannel>> Function(
    String provider,
    String nodeId,
    int page,
  )? debugLiveCategoryChannelsFetcher;

  @visibleForTesting
  static void debugClearLiveCatalogCache() {
    _liveCatalogCache.clear();
    _liveCategoryPageCache.clear();
  }

  /// 清理某直播源的目录与分页缓存（刷新时调用）
  static void invalidateLiveCatalog(String provider) {
    final prefix = '$provider|';
    _liveCatalogCache.removeWhere((k, _) => k.startsWith(prefix));
    _liveCategoryPageCache.removeWhere((k, _) => k.startsWith(prefix));
  }

  /// 取直播源的多级目录节点（parentId 为空返回根节点，如平台或一级分类；5 分钟内存缓存）
  static Future<List<LiveCatalogNode>> getLiveCatalog(
    String provider, {
    String? parentId,
    bool forceRefresh = false,
  }) async {
    final trimmedParent = parentId?.trim() ?? '';
    final key = '$provider|$trimmedParent';
    if (!forceRefresh) {
      final hit = _liveCatalogCache[key];
      if (hit != null) {
        final (at, cached) = hit;
        if (DateTime.now().difference(at) < _liveCatalogCacheTtl) {
          return cached;
        }
        _liveCatalogCache.remove(key);
      }
    }
    final fake = debugLiveCatalogFetcher;
    final List<LiveCatalogNode> nodes;
    if (fake != null) {
      nodes = await fake(provider, trimmedParent.isEmpty ? null : trimmedParent);
    } else {
      final r = await SourinCore.callAsync('get_live_catalog', {
        'provider': provider,
        if (trimmedParent.isNotEmpty) 'parent_id': trimmedParent,
      });
      nodes = jlist<LiveCatalogNode>(r, LiveCatalogNode.fromJson).toList();
    }
    if (nodes.isNotEmpty) {
      _liveCatalogCache[key] = (DateTime.now(), nodes);
    }
    return nodes;
  }

  /// 按目录节点分页拉取直播间列表（60 秒内存缓存）
  static Future<Page<LiveChannel>> getLiveCategoryChannels(
    String provider,
    String nodeId, {
    int page = 1,
    bool forceRefresh = false,
  }) async {
    final safePage = page < 1 ? 1 : page;
    final key = '$provider|$nodeId|$safePage';
    if (!forceRefresh) {
      final hit = _liveCategoryPageCache[key];
      if (hit != null) {
        final (at, cached) = hit;
        if (DateTime.now().difference(at) < _liveCategoryPageCacheTtl) {
          return cached;
        }
        _liveCategoryPageCache.remove(key);
      }
    }
    final fake = debugLiveCategoryChannelsFetcher;
    final Page<LiveChannel> result;
    if (fake != null) {
      result = await fake(provider, nodeId, safePage);
    } else {
      final r = await SourinCore.callAsync('get_live_category_channels', {
        'provider': provider,
        'node_id': nodeId,
        'page': safePage,
      });
      result = Page<LiveChannel>.fromJson(jmap(r) ?? {}, LiveChannel.fromJson);
    }
    if (result.items.isNotEmpty) {
      _liveCategoryPageCache[key] = (DateTime.now(), result);
    }
    return result;
  }

  /// 取某频道的播放地址（可能多个候选；30s 内同台命中缓存）
  static Future<List<StreamCandidate>> getLiveStream(
    String provider,
    String channelId, {
    String? line,
    String? quality,
  }) async {
    final trimmedLine = line?.trim() ?? '';
    final trimmedQuality = quality?.trim() ?? '';
    final key = trimmedLine.isEmpty && trimmedQuality.isEmpty
        ? '$provider|$channelId'
        : '$provider|$channelId|l:$trimmedLine|q:$trimmedQuality';
    // ★ `|` 只是可读的分隔符 —— provider/channelId 由核心层保证非空且
    //    不含 `|`（callAsync 的参数表）；即使含，也只影响可读性，
    //    不影响正确性（两个分量拼在同一字符串里，'(a|bc,b)' 与
    //    '(a,b|c)' 唯一性由核心层入参约束兜底）。
    final hit = _liveStreamCache[key];
    if (hit != null) {
      final (at, cached) = hit;
      if (DateTime.now().difference(at) < _liveStreamCacheTtl) {
        return _liveStreamsForPolicy(provider, cached);
      }
      _liveStreamCache.remove(key);
    }
    // ★★★ CodeRabbit PR#5 N1：记下**发起取址前**的代次。
    //   之后的 await 期间若有 invalidateLiveStream / debugClearLiveStreamCache
    //   发生，代次就会前进 ⇒ 这次的结果属于「已被作废的旧世界」，不许写回。
    final gen = _liveStreamGenOf(key);
    final owner = Object();
    _liveStreamMissOwners[key] = owner;
    try {
      final fake = debugLiveStreamFetcher;
      final List<StreamCandidate> list;
      if (fake != null) {
        // 门禁/探针注入：fake 顶替核心层传输，**缓存逻辑照常生效**
        // （仪器在缓存之下 —— 见 [debugLiveStreamFetcher] 的说明）。
        // 生产路径永为 null。
        list = await fake(provider, channelId);
      } else {
        final r = await SourinCore.callAsync('get_live_stream', {
          'provider': provider,
          'channel_id': channelId,
          if (trimmedLine.isNotEmpty) 'line': trimmedLine,
          if (trimmedQuality.isNotEmpty) 'quality': trimmedQuality,
        });
        list = jlist<StreamCandidate>(r, StreamCandidate.fromJson).toList();
      }
      // ★ N1：只有代次未变才写回 —— 变了说明这次取址已被期间的失效作废，
      //   写回就等于把旧地址又塞回缓存（失效白做）。丢弃 ≠ 错：
      //   调用方本次照样拿到 list，只是它不进缓存。
      /*
       * ★★ task-33：直播出口同样过一遍预处理
       *
       * 点播与直播是**两条独立代码路径**（player_page 里按 _isLive 分叉），
       * 只挂一条会留下「另一边静默黑屏」的口子 ——
       * 本仓历史上正是这么漏的（见 live_audio_only_notice_test 里那条“两条通道都要有”）。
       *
       * ⚠⚠ 必须在**写缓存之前**预处理：否则缓存里存的是「没解的播放页 URL」，
       * 30s 内再次切台会直接拿到它并当成可播地址。
       */
      final prepared = await StreamPreparer.prepare(list, allowLiveRtmp: true);
      final available = await _liveStreamsForPolicy(provider, prepared);
      if (available.isNotEmpty &&
          _liveStreamGenOf(key) == gen &&
          identical(_liveStreamMissOwners[key], owner)) {
        _liveStreamCache[key] = (DateTime.now(), available);
      }
      return available;
    } finally {
      // An older completion cannot release a newer request's owner.
      if (identical(_liveStreamMissOwners[key], owner)) {
        _liveStreamMissOwners.remove(key);
      }
    }
  }

  static Future<List<StreamCandidate>> _liveStreamsForPolicy(
    String provider,
    List<StreamCandidate> streams,
  ) async {
    if (!streams.any((s) => StreamPreparer.isLiveRtmp(s.url)) ||
        !await liveRtmpBlockedByProxy(provider)) {
      return streams;
    }
    final available = streams.where((s) => !StreamPreparer.isLiveRtmp(s.url)).toList();
    if (available.isEmpty) throw StateError(liveRtmpProxyMessage);
    return available;
  }

  /// 电子节目单（EPG）
  static Future<List<EpgEntry>> getEpg(
    String provider,
    String channelId,
  ) async {
    final r = await SourinCore.callAsync('get_epg', {
      'provider': provider,
      'channel_id': channelId,
    });
    return jlist<EpgEntry>(r, EpgEntry.fromJson).toList();
  }

  /// 时移回看（start/end 是 Unix 时间戳，秒）
  static Future<StreamCandidate> getTimeshift(
    String provider,
    String channelId,
    int start,
    int end,
  ) async {
    final r = await SourinCore.callAsync('get_timeshift', {
      'provider': provider,
      'channel_id': channelId,
      'start': start,
      'end': end,
    });
    return StreamCandidate.fromJson(jmap(r) ?? {});
  }

  // ═══════════════════════════════════════════════════════════════════
  //  收藏 / 追更
  // ═══════════════════════════════════════════════════════════════════

  /// 收藏列表 / 追更列表
  ///
  /// # ★★★ 参数是 `followingOnly`，**不是** `includeDeleted`
  ///     （2026-09-23 修正的移植错误）
  ///
  /// 原版签名是 `list_favorites(following_only: bool)` ——
  /// 一个**二选一的分派**：
  /// ```text
  /// followingOnly = true  → 追更列表（按最近更新排）
  /// followingOnly = false → 收藏列表（只含 favorited=1）
  /// ```
  ///
  /// ⚠️ 我第一版把它当成 `includeDeleted` 直接透传 ——
  ///    两个参数都是 bool，**编译期看不出传错**。
  ///    表现是「追更页显示一堆已删除的内容」，只有真跑界面才发现。
  ///
  /// # 列表过滤用 `favorited` 而不是 `deleted`
  ///
  /// ```text
  /// deleted=0      "行还活着"（可能只是追更、没收藏）
  /// favorited=1    ★ "在收藏列表里"
  /// ```
  static Future<int> repairLibraryCovers() async {
    final result = await SourinCore.callAsync('repair_library_covers', {});
    return result is num ? result.toInt() : 0;
  }

  static Future<List<Favorite>> listFavorites({
    bool followingOnly = false,
  }) async {
    final r = await SourinCore.callAsync('list_favorites', {
      'following_only': followingOnly,
    });
    return jlist<Favorite>(r, Favorite.fromJson).toList();
  }

  /// 追更列表（UI 形态，带未读计数）
  static Future<List<Favorite>> listFollowingForUi() async {
    final r = await SourinCore.callAsync('list_following_for_ui');
    return jlist<Favorite>(r, Favorite.fromJson).toList();
  }

  /// 未读总数（底栏徽章用）
  static Future<int> totalUnread() async {
    final r = await SourinCore.callAsync('total_unread');
    return r is int ? r : 0;
  }

  /// ★ 明确地设置收藏状态（`on = true` 收藏 / `false` 取消）
  ///
  /// # 这是真正做收藏/取消的命令
  ///
  /// ⚠️ 不要用 `toggleFavorite` —— 那个名字骗人，它**不切换**
  ///（见该方法的说明）。
  ///
  /// # 两条 Owner 纠正过的语义
  ///
  /// ```text
  /// ① 取消收藏**只清 favorited，不动 following**
  ///    「不收藏了，但还想盯着看它更新」是正常诉求
  /// ② 封面会在核心层被 unproxy 还原成原始地址
  ///    否则下次启动端口变了 → 必然裂图
  /// ```
  static Future<Favorite> setFavorite(
    String provider,
    String id, {
    required bool on,
    String? title,
    String? cover,
    String? kind,
    bool? following,
  }) async {
    final r = await SourinCore.callAsync('set_favorite', {
      'provider': provider,
      'id': id,
      'on': on,
      if (title != null) 'title': title,
      if (cover != null) 'cover': cover,
      if (kind != null) 'kind': kind,
      if (following != null) 'following': following,
    });
    return Favorite.fromJson(jmap(r) ?? {});
  }

  /// ★★ 设置/取消追更
  ///
  /// # 追更**不要求先收藏**（Owner 明确纠正过）
  ///
  /// > 追更并不代表就要收藏，这是独立的状态
  ///
  /// 所以「只追更不收藏」会新建一行但 `favorited: false` ——
  /// 它出现在追更列表里，**不出现在收藏列表里**。
  ///
  /// # 开启时会自动记基准集数
  ///
  /// 「更新了」的判据是 `平台当前集数 > 基准集数`。
  /// 若不记基准，用户刚点追更就会收到"更新了 10 集"的误报。
  /// 抓基准失败不阻断（断网也得能追更），首次巡检会补记。
  static Future<Favorite?> setFollowing(
    String provider,
    String id, {
    required bool following,
    String? title,
    String? cover,
    String? kind,
  }) async {
    final r = await SourinCore.callAsync('set_following', {
      'provider': provider,
      'id': id,
      'following': following,
      if (title != null) 'title': title,
      if (cover != null) 'cover': cover,
      if (kind != null) 'kind': kind,
    });
    // 关一个本来就不存在的追更 → 返回 null（幂等空操作）
    final m = jmap(r);
    return m == null ? null : Favorite.fromJson(m);
  }

  /// 取消收藏（写墓碑，不是真删）
  ///
  /// # 为什么写墓碑
  ///
  /// 真删了，另一端（或云端）还以为这条存在，下次同步会把它**复活**。
  /// 墓碑是一条 `deleted=1` 的记录，能把这个删除动作同步出去。
  static Future<void> removeFavorite(String key) =>
      SourinCore.callAsync('remove_favorite', {'key': key});

  /// 把收藏标记为已读（清未读计数）
  static Future<void> markFavoriteRead(String key) =>
      SourinCore.callAsync('mark_favorite_read', {'key': key});

  /// ⚠️ **名字骗人：这个命令不切换收藏状态**
  ///
  /// # 原版真实语义
  ///
  /// ```text
  /// 库里没有 → 新建，favorited = true
  /// 库里已有 → favorited **保持不变**（只复活 deleted、更新元信息）
  /// ```
  /// 已收藏的再调一次**还是收藏**，不会取消。
  ///
  /// # 为什么保留这个"坏"命令
  ///
  /// Owner 要求「操作逻辑和原版完全一致」，所以照抄。
  /// 但它原版就是**死代码**（全项目无调用点）——
  /// 一个"叫 toggle 但不 toggle"的命令没法用。
  ///
  /// **UI 请用 [setFavorite]**。
  static Future<Favorite> toggleFavorite(
    String provider,
    String id, {
    required String title,
    String? cover,
    String? kind,
    bool? following,
  }) async {
    final r = await SourinCore.callAsync('toggle_favorite', {
      'provider': provider,
      'id': id,
      'title': title,
      if (cover != null) 'cover': cover,
      if (kind != null) 'kind': kind,
      if (following != null) 'following': following,
    });
    return Favorite.fromJson(jmap(r) ?? {});
  }

  /// 手动触发追更检查 —— 返回本次发现的更新
  static Future<List<UpdateInfo>> checkUpdates({int maxItems = 50}) async {
    final r = await SourinCore.callAsync('check_updates', {
      'max_items': maxItems,
    });
    return jlist<UpdateInfo>(r, UpdateInfo.fromJson).toList();
  }

  // ═══════════════════════════════════════════════════════════════════
  //  进度 / 历史
  // ═══════════════════════════════════════════════════════════════════

  /// 某作品的播放进度（null = 没看过）
  static Future<Progress?> getProgress(String provider, String id) async {
    final r = await SourinCore.callAsync('get_progress', {
      'provider': provider,
      'id': id,
    });
    /*
     * ★★★ 必须用 `jmapOrNull` 而不是 `jmap`（2026-09-23 实测发现的真 bug）
     *
     * 后端签名是 `Result<Option<Progress>, String>` ——
     * **没有进度时返回 JSON null**，这是正常情况（不是错误）。
     *
     * 而 `jmap` 对 null 会**抛异常**：
     * ```text
     * SourinCoreException(other): 期望对象，实际收到 Null
     * ```
     * 后果：任何"还没看过这部片"的调用都会炸 ——
     * 也就是**第一次打开任何详情页都会报错**。
     */
    final m = jmapOrNull(r);
    return m == null ? null : Progress.fromJson(m);
  }

  /// 继续观看列表
  static Future<List<Progress>> continueWatching({int limit = 20}) async {
    final r = await SourinCore.callAsync('continue_watching', {'limit': limit});
    return jlist<Progress>(r, Progress.fromJson).toList();
  }

  /// 同一续播筛选口径的总数，不受首页和追更页的预览条数限制。
  static Future<int> continueWatchingCount() async {
    final count = await SourinCore.callAsync('continue_watching_count');
    return (count as num).toInt();
  }

  /// 全部进度（同步/备份用）
  static Future<List<Progress>> listAllProgress() async {
    final r = await SourinCore.callAsync('list_all_progress');
    return jlist<Progress>(r, Progress.fromJson).toList();
  }

  /// 观看历史
  static Future<List<HistoryEntry>> listHistory({int limit = 100}) async {
    final r = await SourinCore.callAsync('list_history', {'limit': limit});
    return jlist<HistoryEntry>(r, HistoryEntry.fromJson).toList();
  }

  /// 清空历史 —— ⚠️ **会连进度一起清**
  ///
  /// # 这是原版既定行为（不是 bug）
  ///
  /// 原版注释：
  /// > progress 表同时承担"续播位置"这个职责 ——
  /// > 清空历史时一并清掉才符合用户预期
  /// > （否则点开一个看过的片子还会从上次的位置续播）。
  ///
  /// 所以「两套数据」的说法只在**写入时**成立（`saveProgress` 会同时
  /// 写 history 和 progress 两张表），**清除时是要一起清的**。
  static Future<void> clearHistory() async {
    await SourinCore.callAsync('clear_history');
    await PlaybackResumeMetadata.invalidate();
  }

  /// Conditionally fills metadata on an existing episode without saving playback.
  static Future<void> patchProgressMetadata(
    Progress expected, {
    required String title,
    String? cover,
  }) => SourinCore.callAsync('patch_progress_metadata', {
    'provider': expected.provider,
    'id': expected.nativeId,
    'episode_id': expected.episodeId,
    'expected_title': expected.title,
    'expected_cover': expected.cover,
    'title': title,
    'cover': cover,
  });

  /// 保存播放进度（**同时写一条历史**）
  ///
  /// # 自动判定「看完」
  ///
  /// 观看超过 95% 时自动标记 `finished: true`。
  /// 也可用 `finished` 参数显式覆盖。
  static Future<void> saveProgress(
    String provider,
    String id, {
    required String title,
    String? cover,
    String? episodeId,
    String? episodeTitle,
    required int position,
    required int duration,
    bool? finished,
  }) => SourinCore.callAsync('save_progress', {
    'provider': provider,
    'id': id,
    'title': title,
    if (cover != null) 'cover': cover,
    if (episodeId != null) 'episode_id': episodeId,
    if (episodeTitle != null) 'episode_title': episodeTitle,
    'position': position,
    'duration': duration,
    if (finished != null) 'finished': finished,
  });

  /// ★★★ task-67 需求⑤：换源时把记录**搬到**新源
  ///
  /// # Owner 原话（逐字）
  ///
  /// ```text
  /// 追更收藏历史，当我换源之后，这三个记录却没有更新，
  /// 返回再进去却还是老的源，这也是错误的
  /// ```
  ///
  /// # 根因
  ///
  /// 四张表（`favorites` / `progress` / `history` / `skip_markers`）的 key
  /// 都是 `<provider>:<id>`（Rust 侧 `commands_write::item_key`）：
  /// ```text
  /// 换源 ⇒ provider 变 ⇒ ★ key 变 ⇒ 写入是【新行】，旧行原样留着
  /// ⇒ 列表里那一条仍指向**旧源**（点进去是旧源的详情页）
  /// ```
  ///
  /// # 为什么要做成一个命令（而不是 Dart 侧删+写）
  ///
  /// ```text
  /// 两步之间崩溃/断电 ⇒ 记录**直接丢失**（删了但没写成功）
  /// ⇒ Rust 侧在一个事务里做完四张表（见 `Db::repoint_item`）
  /// ```
  ///
  /// # ★ 只在**跨源**时调用
  ///
  /// ```text
  /// fromProvider == toProvider ⇒ 不迁移
  /// ```
  /// 同一个 provider 内换**线路**（`switch_source`）不是换源；
  /// 而"同 provider 不同 id"是**另一部作品**，迁移会把两部的记录混在一起。
  /// ⇒ Rust 侧也有一道同样的守卫（两道都要，不能只靠调用方）。
  ///
  /// # 失败语义
  ///
  /// 抛异常。⚠️ 调用方**必须** catch 住并继续 —— 记录搬不动也得让用户能看。
  static Future<void> repointItem({
    required String fromProvider,
    required String fromId,
    required String toProvider,
    required String toId,
  }) => SourinCore.callAsync('repoint_item', {
    'fromProvider': fromProvider,
    'fromId': fromId,
    'toProvider': toProvider,
    'toId': toId,
  });

  // ═══════════════════════════════════════════════════════════════════
  //  片头 / 片尾跳过点
  // ═══════════════════════════════════════════════════════════════════

  /// 读某作品的跳过点
  /// 探针注入点：`get_skip_marker`（PR #10 的「过期标记响应」门禁用）
  ///
  /// ⚠️ 与 `debugLiveStreamFetcher` 同一纪律：**生产路径永不为非 null**
  ///    （默认 null ⇒ 生产路径逐字不变）。
  /// ⚠️ 语义：fake 顶替的是**核心层传输**（`SourinCore.callAsync`）。
  ///    ★ 它让门禁能在**不加载 libmpv** 的前提下驱动真实的 `_loadSkipMarker()`
  ///      竞态路径（否则只能打 `native-media` 标签、在 CI 里被默认跳过）。
  @visibleForTesting
  static Future<SkipMarker?> Function(String provider, String id)?
  debugSkipMarkerFetcher;

  static Future<SkipMarker?> getSkipMarker(String provider, String id) async {
    final fake = debugSkipMarkerFetcher;
    if (fake != null) {
      // 门禁/探针注入：fake 顶替核心层传输。生产路径永为 null。
      return fake(provider, id);
    }
    final r = await SourinCore.callAsync('get_skip_marker', {
      'provider': provider,
      'id': id,
    });
    /*
     * ★★★ 同 `getProgress` —— 后端是 `Result<Option<SkipMarker>, String>`，
     *     没设过跳过点时返回 null。用 `jmap` 会抛异常。
     *
     * 实测表现：播放器页读跳过点时报
     * `期望对象，实际收到 Null`，然后整个跳过功能静默失效。
     */
    final m = jmapOrNull(r);
    return m == null ? null : SkipMarker.fromJson(m);
  }

  /// 读「生效」跳过点：声明式 ⊕ 记忆式（T7；合并在 Rust 侧 `merge_skip`）
  ///
  /// ★ `_loadSkipMarker` 一换一从 [getSkipMarker] 换到这里（批复③）：
  /// 同异步模式、同会话守卫 ⇒ 起播路径零新增调用、零首帧延迟。
  ///
  /// ⚠️ 复用 [debugSkipMarkerFetcher] 注入点：老门禁（t27 等）靠它驱动
  /// `_loadSkipMarker`，换了命令注入口必须跟上，否则所有老用例红。
  /// ⚠️ 跳过弹窗草稿预填**继续用 [getSkipMarker]**（纯声明）——
  /// 记忆值混进弹窗 = 把记忆当声明展示。
  static Future<SkipMarker?> getEffectiveSkipMarker(
    String provider,
    String id,
  ) async {
    final fake = debugSkipMarkerFetcher;
    if (fake != null) {
      // 门禁/探针注入：fake 顶替核心层传输。生产路径永为 null。
      return fake(provider, id);
    }
    final r = await SourinCore.callAsync('get_effective_skip_marker', {
      'provider': provider,
      'id': id,
    });
    final m = jmapOrNull(r);
    return m == null ? null : SkipMarker.fromJson(m);
  }

  /// 列出全部跳过点
  static Future<List<SkipMarker>> listSkipMarkers() async {
    final r = await SourinCore.callAsync('list_skip_markers');
    return jlist<SkipMarker>(r, SkipMarker.fromJson).toList();
  }

  /// 设置跳过点
  ///
  /// # ⚠️ 后端会做区间校验（不是只靠前端）
  ///
  /// 原版注释记录的真实事故：
  /// > 前端会挡，但**遥控端可能直接发命令**，不经过前端校验 ——
  /// > 上一版就是这样漏掉了防呆，结果把整个视频（1420 秒）设成了片头。
  ///
  /// 规则：
  /// ```text
  /// ① 每个区间内部：start < end
  /// ② 片头整体在片尾之前：intro_end <= outro_start
  /// ```
  /// 违反会返回错误（`SourinCoreException`）。
  /// 写跳过点 —— ⚠️ 与 [debugSkipMarkerFetcher] 同一纪律：
  /// **生产路径永不为非 null**（默认 null ⇒ 生产路径逐字不变）。
  ///
  /// ★ 为什么要它：门禁要能构造「保存超时 / 保存失败」这两种情形。
  ///   否则只能等真实核心层不可用 —— 那既不可控也不可复跑。
  @visibleForTesting
  static Future<void> Function({
    String? title,
    int? introStart,
    int? introEnd,
    int? outroStart,
    int? outroEnd,
    bool? autoSkip,

    /// 中插区间（与 `setSkipMarker` 的 `midrolls` 同形状）
    ///
    /// ★ 注入口必须跟着真入口长（今天反复踩过"注入口没跟上 ⇒ 门禁盖不到"）
    List<({int startSec, int endSec})>? midrolls,
  })?
  debugSkipMarkerWriter;

  /// 清空跳过点 —— 同上，生产路径永不为非 null
  @visibleForTesting
  static Future<void> Function()? debugSkipMarkerClearer;

  static Future<void> setSkipMarker(
    String provider,
    String id, {
    String? title,
    int? introStart,
    int? introEnd,
    int? outroStart,
    int? outroEnd,
    bool? autoSkip,

    /// Complete dialog snapshot: absent points are cleared atomically.
    /// Other callers keep the existing partial-update behavior.
    bool replaceExisting = false,

    /// 中插广告区间（秒，半开 `[startSec, endSec)`）
    ///
    /// 不传 ⇒ 后端保持旧行为（空数组）。传 `[]` ⇒ 明确清空。
    List<({int startSec, int endSec})>? midrolls,
  }) {
    final fake = debugSkipMarkerWriter;
    if (fake != null) {
      // 门禁注入：fake 顶替核心层传输。生产路径永为 null。
      return fake(
        title: title,
        midrolls: midrolls,
        introStart: introStart,
        introEnd: introEnd,
        outroStart: outroStart,
        outroEnd: outroEnd,
        autoSkip: autoSkip,
      );
    }
    return SourinCore.callAsync('set_skip_marker', {
      'provider': provider,
      'id': id,
      if (replaceExisting) 'replace': true,
      if (title != null) 'title': title,
      if (introStart != null) 'intro_start': introStart,
      if (introEnd != null) 'intro_end': introEnd,
      if (outroStart != null) 'outro_start': outroStart,
      if (outroEnd != null) 'outro_end': outroEnd,
      if (autoSkip != null) 'auto_skip': autoSkip,
      // ★ 中插：只有"明确给了"才传（`[]` 表示清空；不传 ⇒ 后端保持旧值/空数组）
      if (midrolls != null)
        'midrolls': [
          for (final m in midrolls) {'start': m.startSec, 'end': m.endSec},
        ],
    });
  }

  /// 清除跳过点
  static Future<void> clearSkipMarker(String provider, String id) {
    final fake = debugSkipMarkerClearer;
    if (fake != null) {
      // 门禁注入：fake 顶替核心层传输。生产路径永为 null。
      return fake();
    }
    return SourinCore.callAsync('clear_skip_marker', {
      'provider': provider,
      'id': id,
    });
  }

  // ═══════════════════════════════════════════════════════════════════
  //  记忆式片头（T7）
  // ═══════════════════════════════════════════════════════════════════

  /// 记忆一条片头终点
  ///
  /// # ⚠️ 返回 `false` = 被 Rust 侧「声明优先」拦截
  ///
  /// `set_skip_memory` 在库里核对该字段是否已有声明值——有则**不写**并返回
  /// false（库级兜底；Dart 分类器已先拦一道，这里防遥控端/脚本直发命令）。
  /// 返回 false 时调用方**不得**给 flash（用户什么都没发生）。
  ///
  /// 写路径注入点：与 [debugSkipMarkerWriter] 同一纪律
  /// （生产路径永不为非 null，默认 null ⇒ 生产路径逐字不变）。
  @visibleForTesting
  static Future<bool> Function({required int introEnd})? debugSkipMemoryWriter;

  static Future<bool> setSkipMemory(
    String provider,
    String id, {
    String? title,
    required int introEnd,
  }) {
    final fake = debugSkipMemoryWriter;
    if (fake != null) {
      // 门禁注入：fake 顶替核心层传输。生产路径永为 null。
      return fake(introEnd: introEnd);
    }
    return SourinCore.callAsync('set_skip_memory', {
      'provider': provider,
      'id': id,
      if (title != null) 'title': title,
      'intro_end': introEnd,
    }).then((v) => v == true);
  }

  // ═══════════════════════════════════════════════════════════════════
  //  插件管理
  // ═══════════════════════════════════════════════════════════════════

  /// 插件列表（含**配置声明**，设置页据此渲染表单）
  ///
  /// # ⚠️ 配置声明来自已注册的 Provider，不是静态解析
  ///
  /// 原版踩过的坑：用 `load_plugins()`（只做静态解析、不执行脚本）
  /// 拿到的 `config` **永远是空数组** —— 表现是「插件明明声明了配置，
  /// 但设置页死活不显示『配置』按钮」，而且不报任何错。
  static Future<PluginListResult> listPlugins() async {
    final r = await SourinCore.callAsync('list_plugins');
    return PluginListResult.fromJson(jmap(r) ?? {});
  }

  /// 重新加载全部 JS 插件 —— 返回加载成功的数量
  static Future<int> reloadPlugins() async {
    // Capture the registered instances before reload, including plugins which
    // disappear or fail to load. An unchanged manifest cannot identify their
    // replacement; pending work must not survive a successful native reload.
    final previous = await listProviders();
    final r = await SourinCore.callAsync('reload_plugins');
    _invalidateProviderHealth(
      previous.where((provider) => provider.kind == 'js').map((p) => p.id),
    );
    _notifyProvidersChanged();
    return r is int ? r : 0;
  }

  /// 读插件源码
  static Future<String> readPlugin(String file) async {
    final r = await SourinCore.callAsync('read_plugin', {'file': file});
    return r is String ? r : '';
  }

  /// 删除插件（同时从 registry 摘掉）
  static Future<void> removePlugin(String file) async {
    await SourinCore.callAsync('remove_plugin', {'file': file});
    _notifyProvidersChanged();
  }

  /// 保存插件源码（带元信息 + 语法校验，成功后热重载）
  ///
  /// ⚠️ 这个命令是「编辑**已有**插件」，不是「新建」——
  /// 文件不存在会报错。新建请用 [installPluginSource]。
  static Future<int> savePluginSource(
    String file,
    String source, {
    String? providerId,
  }) async {
    final r = await SourinCore.callAsync('save_plugin_source', {
      'file': file,
      'source': source,
    });
    if (providerId != null && providerId.isNotEmpty) {
      _searchHealthEpoch++;
      SourceHealthStore.instance.invalidateProvider(providerId);
    }
    _notifyProvidersChanged();
    return r is int ? r : 0;
  }

  static Future<PluginEditorConfig> readPluginEditor(String file, String id) async {
    final value = jmap(await SourinCore.callAsync('read_plugin_editor', {'file': file, 'id': id}));
    if (value['link'] is! String || value['source'] is! String ||
        (value['kind'] != 'link' && value['kind'] != 'source')) {
      throw StateError('无法读取插件编辑配置');
    }
    return PluginEditorConfig(useLink: value['kind'] == 'link', link: value['link'] as String, source: value['source'] as String);
  }

  static Future<PluginInstallResult> savePluginEditor({
    required bool useLink, required String link, required String source,
    String? expectedId, String? expectedFile,
  }) async {
    final value = await SourinCore.callAsync('save_plugin_editor', {
      'kind': useLink ? 'link' : 'source', 'link': link, 'source': source,
      if (expectedId != null) 'expectedId': expectedId,
      if (expectedFile != null) 'expectedFile': expectedFile,
    });
    final result = PluginInstallResult.fromJson(jmap(value));
    if (result.id.isNotEmpty) {
      _searchHealthEpoch++;
      SourceHealthStore.instance.invalidateProvider(result.id);
    }
    _notifyProvidersChanged();
    return result;
  }

  /// 单仓预览不要求先保存市场源，也接受公开 HTTPS 清单和单文件链接。
  static Future<List<GithubPluginEntry>> listGithubRepoPlugins(
    String repo, {
    String? branch,
  }) async {
    final result = await SourinCore.callAsync('list_github_repo_plugins', {
      'repo': repo.trim(),
      if (branch != null && branch.trim().isNotEmpty) 'branch': branch.trim(),
    });
    return _pluginEntries(result);
  }

  static Future<List<PluginRegistry>> pluginRegistriesList() async {
    final rows = await SourinCore.callAsync('plugin_registries_list');
    if (rows is! List) throw const FormatException('无法读取市场源');
    return jlist(rows, _pluginRegistry);
  }

  static Future<PluginRegistry> pluginRegistriesAdd(
    String input, {
    String? name,
    bool private = false,
    String? authKind,
    String? token,
    String? username,
  }) async {
    final row = await SourinCore.callAsync('plugin_registries_add', {
      'input': input.trim(),
      if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
      if (private) 'private': true,
      if (authKind != null && authKind.trim().isNotEmpty) 'authKind': authKind.trim(),
      if (token != null && token.trim().isNotEmpty) 'token': token.trim(),
      if (username != null && username.trim().isNotEmpty) 'username': username.trim(),
    });
    return _pluginRegistry(jmap(row));
  }

  static Future<void> pluginRegistriesRemove(String id) async {
    await SourinCore.callAsync('plugin_registries_remove', {'id': id});
  }

  static Future<void> pluginRegistriesSetEnabled(String id, bool enabled) async {
    await SourinCore.callAsync('plugin_registries_set_enabled', {
      'id': id,
      'enabled': enabled,
    });
  }

  static Future<String> pluginMarketplaceMirrorGet() async {
    final res = jmap(await SourinCore.callAsync('plugin_marketplace_mirror_get'));
    return jstr(res, 'mirrorPrefix');
  }

  static Future<String> pluginMarketplaceMirrorSet(String mirrorPrefix) async {
    final res = jmap(
      await SourinCore.callAsync('plugin_marketplace_mirror_set', {
        'mirrorPrefix': mirrorPrefix.trim(),
      }),
    );
    return jstr(res, 'mirrorPrefix');
  }

  static Future<PluginMarketplaceIndex> pluginMarketplacePreview(
    String input, {
    String? branch,
  }) async {
    final result = jmap(
      await SourinCore.callAsync('plugin_marketplace_preview', {
        'input': input.trim(),
        if (branch != null && branch.trim().isNotEmpty) 'branch': branch.trim(),
      }),
    );
    return (
      plugins: _pluginEntries(result['plugins'] ?? const []),
      sources: _sourceEntries(result['sources']),
      lives: _liveEntries(result['lives']),
      registries: _linkedRegistryEntries(result['registries']),
      warnings: jstrList(result['warnings']),
      failures: const <({String id, String name, String message})>[],
    );
  }

  static Future<Map<String, dynamic>> pluginMarketplaceInstallSource({
    required String url,
    String? name,
    String? sha256,
    String? registryId,
  }) async {
    final res = jmap(
      await SourinCore.callAsync('plugin_marketplace_install_source', {
        'url': url,
        if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
        if (sha256 != null && sha256.trim().isNotEmpty) 'sha256': sha256.trim(),
        if (registryId != null && registryId.trim().isNotEmpty) 'registryId': registryId.trim(),
      }),
    );
    _notifyProvidersChanged();
    return res;
  }

  static Future<Map<String, dynamic>> pluginMarketplaceInstallLive({
    required String url,
    String? name,
    String? sha256,
    String? registryId,
  }) async {
    final res = jmap(
      await SourinCore.callAsync('plugin_marketplace_install_live', {
        'url': url,
        if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
        if (sha256 != null && sha256.trim().isNotEmpty) 'sha256': sha256.trim(),
        if (registryId != null && registryId.trim().isNotEmpty) 'registryId': registryId.trim(),
      }),
    );
    _notifyProvidersChanged();
    return res;
  }

  static Future<PluginMarketplaceIndex> pluginMarketplaceIndex({
    bool refresh = false,
  }) async {
    final result = jmap(await SourinCore.callAsync('plugin_marketplace_index', {
      'refresh': refresh,
    }));
    return (
      plugins: _pluginEntries(result['plugins']),
      sources: _sourceEntries(result['sources']),
      lives: _liveEntries(result['lives']),
      registries: _linkedRegistryEntries(result['registries']),
      warnings: jstrList(result['warnings']),
      failures: jlist(result['failures'], (j) => (
        id: jstr(j, 'id'),
        name: jstr(j, 'name'),
        message: jstr(j, 'message'),
      )),
    );
  }

  static Future<PluginRepositorySearch> pluginMarketplaceSearchGithub(
    String query, {
    int page = 1,
  }) async {
    final result = jmap(await SourinCore.callAsync(
      'plugin_marketplace_search_github',
      {'query': query.trim(), 'page': page},
    ));
    if (result['items'] is! List) throw const FormatException('无法读取搜索结果');
    return (
      totalCount: (result['total_count'] as num?)?.toInt() ?? 0,
      items: jlist(result['items'], (j) => (
        fullName: jstr(j, 'full_name'),
        description: j['description'] as String? ?? '',
        stars: (j['stargazers_count'] as num?)?.toInt() ?? 0,
        defaultBranch: j['default_branch'] as String? ?? '',
        updatedAt: j['updated_at'] as String? ?? '',
      )),
    );
  }


  static Future<PluginInstallResult> installPlugin(
    String url, {
    List<String>? backupUrls,
    String? name,
    String? expectedId,
    String? expectedFile,
    bool newOnly = false,
    String? manifestId,
    String? manifestVersion,
    String? sha256,
    String? registryId,
  }) async {
    final r = await SourinCore.callAsync('install_plugin', {
      'url': url,
      if (newOnly) 'newOnly': true,
      if (manifestId != null) 'manifestId': manifestId,
      if (manifestVersion != null && manifestVersion.isNotEmpty) 'manifestVersion': manifestVersion,
      if (sha256 != null && sha256.trim().isNotEmpty) 'sha256': sha256.trim(),
      if (registryId != null && registryId.trim().isNotEmpty) 'registryId': registryId.trim(),
      if (backupUrls != null) 'backupUrls': backupUrls,
      if (name != null) 'name': name,
      if (expectedId != null) 'expectedId': expectedId,
      if (expectedFile != null) 'expectedFile': expectedFile,
    });
    final result = PluginInstallResult.fromJson(jmap(r) ?? {});
    if (result.id.isNotEmpty) {
      _searchHealthEpoch++;
      SourceHealthStore.instance.invalidateProvider(result.id);
    }
    _notifyProvidersChanged();
    return result;
  }

  /// 从本地内容安装插件
  static Future<PluginInstallResult> installPluginSource(
    String source, {
    String? nameHint,
  }) async {
    final r = await SourinCore.callAsync('install_plugin_source', {
      'source': source,
      if (nameHint != null) 'name_hint': nameHint,
    });
    final result = PluginInstallResult.fromJson(jmap(r) ?? {});
    if (result.id.isNotEmpty) {
      _searchHealthEpoch++;
      SourceHealthStore.instance.invalidateProvider(result.id);
    }
    _notifyProvidersChanged();
    return result;
  }

  /// 单个或批量安装本地 `.js` 插件文件（支持文件路径或直接传入文件名+源码）
  static Future<LocalPluginBatchResult> installLocalPluginFiles({
    List<String> paths = const [],
    List<LocalPluginSourceEntry> entries = const [],
  }) async {
    final r = await SourinCore.callAsync('install_local_plugin_files', {
      if (paths.isNotEmpty) 'paths': paths,
      if (entries.isNotEmpty)
        'entries': [for (final e in entries) e.toJson()],
    });
    final result = LocalPluginBatchResult.fromJson(jmap(r));
    if (result.changed) {
      _invalidateProviderHealth(result.mutatedIds);
      _notifyProvidersChanged();
    }
    return result;
  }

  /// 递归扫描本地目录导入 `.js` 插件，或执行本地开发热重载同步
  static Future<LocalPluginBatchResult> syncLocalPluginDirectory(
    String directory, {
    bool devWatch = false,
    bool syncDeletes = false,
  }) async {
    final r = await SourinCore.callAsync('sync_local_plugin_directory', {
      'directory': directory,
      'devWatch': devWatch,
      'syncDeletes': syncDeletes,
    });
    final result = LocalPluginBatchResult.fromJson(jmap(r));
    if (result.changed) {
      _invalidateProviderHealth(result.mutatedIds);
      _notifyProvidersChanged();
    }
    return result;
  }

  /// 导入 TVBox 配置（task-5）
  ///
  /// [config] 既可以是 TVBox 配置的 **JSON 文本**，也可以是配置的 **URL**
  /// （http/https）—— 两种都收，用户不用先想「我手上这个算哪种」。
  ///
  /// 返回结构：
  /// ```text
  /// totalSites → 配置里一共几个 sites
  /// imported[] → 成功导入的源 {id,name,api,categories,total}
  /// skipped[]  → 没导入的 {name,type,stage,reason}（stage: type=类型不支持 / probe=探测失败）
  /// lives[]    → 配置里的直播源（**本版本不导入**，只如实回报）
  /// ```
  static Future<TvboxImportResult> importTvboxConfig(
    String config, {
    String? name,
    List<String> backupUrls = const [],
  }) async {
    final r = await SourinCore.callAsync('import_tvbox_config', {
      'config': config,
      if (name != null) 'name': name,
      if (backupUrls.isNotEmpty) 'backupUrls': backupUrls,
    });
    // ⚠️ 这里**不用** `jmap(r) ?? {}`：`jmap` 返回非空类型（null 直接抛），
    //    加 `?? {}` 会多出两条 dead_code 告警。同文件的旧写法是历史遗留，
    //    新代码不再跟着抄。
    final result = TvboxImportResult.fromJson(jmap(r));
    _invalidateProviderHealth(result.imported.map((source) => source.id));
    _notifyProvidersChanged();
    return result;
  }

  static Future<TvboxImportResult> importLocalDirectory(String path) async {
    final response = await SourinCore.callAsync('import_local_directory', {
      'path': path,
    });
    final result = TvboxImportResult.fromJson(jmap(response));
    _invalidateProviderHealth(result.imported.map((source) => source.id));
    _notifyProvidersChanged();
    return result;
  }

  // ═══════════════════════════════════════════════════════════════════
  //  TVBox「订阅链接 / 检测更新 / 一键更新」（task-12）
  // ═══════════════════════════════════════════════════════════════════
  //
  // 用户拍板：
  // > 填入 tvbox 源的链接，然后他有更新我们也能收得到，不至于更新失效了
  //
  // 与插件那套（[checkPluginUpdate]）**同构**，只差一处：
  // ```text
  // 插件    1 个 .js  ↔ 1 个安装链接 → 一个 id 一个 sidecar 文件
  // TVBox   1 份配置  ↔ 1 个订阅链接 → 一份配置产出几十个源
  //                                  → sidecar 是单文件 map {id: meta}
  // ```
  //
  // ★★ 同一条产品原则：**没有的能力不假装有**
  // ```text
  // 直接贴 JSON 文本导入的源 → 没有链接可查
  //   → needsSource=true，界面不显示「检测更新」按钮，只如实说明「无订阅链接」
  //   → 绝不显示成「已是最新」（那是假装查过了）
  // ```

  /// 列出全部 TVBox 源 + 它们有没有订阅链接（**纯本地读，零网络**）
  ///
  /// # ★ 为什么必须是独立命令（与 [listPluginSources] 同一个理由）
  ///
  /// 界面要在打开设置页时就知道「哪张卡该显示检测更新按钮」。
  /// 若用 [checkTvboxUpdates] 来判断 → 打开设置页会对每个订阅链接发一次 HTTP。
  ///
  /// 联网检测只在用户**真的点按钮**时才跑。
  static Future<TvboxSourceList> listTvboxSources() async {
    final r = await SourinCore.callAsync('list_tvbox_sources');
    return TvboxSourceList.fromJson(jmap(r));
  }

  /// ★ 上次启动**哪些源没恢复 + 为什么**（第19项第 4 处"不告知"的补口）
  ///
  /// # 这条命令解决什么
  /// csp 源重启恢复失败时，以前只有日志一句 warn + 磁盘一个文件，
  /// **界面什么都不说** —— 用户只知道"我的源没了"。
  /// 现在把清单读回来，由 [TvboxRestoreFailuresView] 在源对话框/更新结果里点名。
  ///
  /// # 纯本地读
  /// Rust 侧直接读 sidecar（`restore-failures.json`），不发任何网络请求。
  static Future<List<RestoreFailure>> restoreFailures() async {
    final f = debugRestoreFailuresFetcher;
    if (f != null) return f();
    final r = await SourinCore.callAsync('restore_failures');
    return parseRestoreFailures(jmap(r));
  }

  /// 把 Rust 的 `{"count":N,"items":[…]}` 解析成清单
  ///
  /// ⚠️ 拆成独立函数（而不是藏在 [restoreFailures] 里）是为了**可单测**：
  ///    `flutter test` 里没有 dll，`callAsync` 必然失败，行为判据只能靠喂 JSON。
  @visibleForTesting
  static List<RestoreFailure> parseRestoreFailures(Map<String, dynamic> j) {
    final raw = j['items'];
    if (raw is! List) return const <RestoreFailure>[];
    return raw
        .whereType<Map>()
        .map((m) => RestoreFailure.fromJson(m.cast<String, dynamic>()))
        .where((f) => f.id.isNotEmpty || f.api.isNotEmpty)
        .toList(growable: false);
  }

  /// 清理恢复失败的持久化条目（不传 `ids` 清空全部；传 `ids` 按 ID 逐条清理）。
  static Future<({int removed, int remaining, List<RestoreFailure> items})>
  clearRestoreFailures({List<String>? ids}) async {
    final handler = debugClearRestoreFailuresHandler;
    if (handler != null) return handler(ids: ids);
    final normalized = ids
        ?.map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    final payload = (normalized != null && normalized.isNotEmpty)
        ? <String, dynamic>{'ids': normalized}
        : const <String, dynamic>{};
    final r = await SourinCore.callAsync('clear_restore_failures', payload);
    return parseClearRestoreFailures(jmap(r));
  }

  /// 把 Rust `clear_restore_failures` 的返回解析为强类型结果（供单测直接驱动）。
  @visibleForTesting
  static ({int removed, int remaining, List<RestoreFailure> items})
  parseClearRestoreFailures(Map<String, dynamic> j) {
    final items = parseRestoreFailures(j);
    final removedRaw = j['removed'];
    final remainingRaw = j['remaining'];
    final removed = removedRaw is num ? removedRaw.toInt() : 0;
    final remaining = remainingRaw is num
        ? remainingRaw.toInt()
        : items.length;
    return (removed: removed, remaining: remaining, items: items);
  }

  /// 读取 UI 安全凭据（仅允许 `ui.` 白名单前缀，返回 null 表示不存在）。
  static Future<String?> secretGet(String key) async {
    final r = await SourinCore.callAsync('secret_get', {'key': key});
    final v = jmapOrNull(r)?['value'];
    return v is String && v.isNotEmpty ? v : null;
  }

  /// 写入 UI 安全凭据（仅允许 `ui.` 白名单前缀；空串视为删除）。
  static Future<void> secretSet(String key, String value) async {
    await SourinCore.callAsync('secret_set', {'key': key, 'value': value});
  }

  /// 删除 UI 安全凭据（仅允许 `ui.` 白名单前缀）。
  static Future<void> secretDelete(String key) async {
    await SourinCore.callAsync('secret_delete', {'key': key});
  }

  /// 给某个 TVBox 源指定/清除订阅链接
  ///
  /// ```text
  /// 贴文本导入的源本来查不了更新。用户的合理诉求是：
  /// 「我这个源其实来自这个链接，以后就按它检测更新」→ 传 url 即可。
  /// 传空字符串 = 清除链接（回到"贴文本导入"状态）。
  /// ```
  static Future<void> setTvboxSource(String id, String url) =>
      SourinCore.callAsync('set_tvbox_source', {'id': id, 'url': url});

  /// 检测订阅链接有没有更新（`id` 不传 = 查全部有链接的源）
  ///
  /// # 三种结局都不许静默（与 [checkPluginUpdate] 同一条）
  ///
  /// ```text
  /// ① 没有订阅链接     → 进 skipped，如实说「查不了」
  /// ② 网络/解析失败     → 该条 error != null
  /// ③ 查到了           → added / removed / changed / unchanged
  /// ```
  ///
  /// ⚠️ 一份配置产出几十个源，它们共用同一个链接 —— 后端按链接分组，
  ///    一次下载对比全部，而不是每个源各下一遍。
  static Future<TvboxUpdateCheck> checkTvboxUpdates({String? id}) async {
    final r = await SourinCore.callAsync('check_tvbox_updates', {
      if (id != null) 'id': id,
    });
    return TvboxUpdateCheck.fromJson(jmap(r));
  }

  /// 一键应用订阅链接上的更新
  ///
  /// # 默认值就是"最保守"的那一侧（很重要）
  ///
  /// ```text
  /// applyNew      = true  → 远端新增的站也一起注册（这是用户点"更新"想要的）
  /// deleteMissing = false → 远端已经没有的站**只报告、不删**
  /// ```
  /// 配置作者临时删掉一个站又加回来是常事；静默删掉用户本地的东西
  /// 是不可逆的伤害。要删必须由用户明确勾选（`deleteMissing=true`）。
  static Future<TvboxSourceUpdate> updateTvboxSource(
    String id, {
    bool applyNew = true,
    bool deleteMissing = false,
  }) async {
    final r = await SourinCore.callAsync('update_tvbox_source', {
      'id': id,
      'applyNew': applyNew,
      'deleteMissing': deleteMissing,
    });
    final result = TvboxSourceUpdate.fromJson(jmap(r));
    if (result.updated) {
      _invalidateProviderHealth([
        ...result.added.map((source) => source.id),
        ...result.changed.map((source) => source.id),
        ...result.deleted.map((source) => source.id),
      ]);
      _notifyProvidersChanged();
    }
    return result;
  }

  /// 移除一个 TVBox 源，并**同时忘掉它的订阅链接**
  ///
  /// ⚠️ 不要用通用的 removeProvider 代替：那只删源、留下孤儿 sidecar，
  ///    将来任何一份配置若恰好产出同一个 id，新源就会**继承**那条陈旧的
  ///    订阅链接（表现为「刚导入的源却显示有更新可查」）。
  static Future<bool> removeTvboxSource(String id) async {
    final r = await SourinCore.callAsync('remove_tvbox_source', {'id': id});
    final removed = r is Map && r['removed'] == true;
    if (removed) _notifyProvidersChanged();
    return removed;
  }

  // ── TVBox 订阅定时自动更新（T5）────────────────────────────────────
  //
  // 后台循环在 Rust 侧（state.rs bootstrap 起的 60s 轮询）；这两个命令
  // 只是读/写那份配置（`tvbox-update-schedule.json`），给设置页的
  // 开关 + 间隔下拉用。默认（没有配置文件）= 开 + 24h。

  /// 门禁注入点：订阅自动更新配置的替身（生产恒 null）
  static Future<TvboxUpdateSchedule> Function()? debugTvboxScheduleFetcher;

  /// 门禁注入点：写订阅自动更新配置的替身（生产恒 null）
  static Future<TvboxUpdateSchedule> Function(bool enabled, int intervalSecs)?
  debugTvboxScheduleSetter;

  /// 读订阅自动更新配置
  static Future<TvboxUpdateSchedule> tvboxUpdateScheduleGet() async {
    final f = debugTvboxScheduleFetcher;
    if (f != null) return f();
    final r = await SourinCore.callAsync('tvbox_update_schedule_get', const {});
    return TvboxUpdateSchedule.fromJson(jmap(r) ?? {});
  }

  /// 写订阅自动更新配置
  ///
  /// ⚠️ 间隔走**档位白名单**（6h/12h/24h，互检 P3-1）：其它值 Rust 侧
  /// 直接拒绝并返回错误 —— UI 只发这三个值；「关」由 enabled=false 表达。
  static Future<TvboxUpdateSchedule> tvboxUpdateScheduleSet({
    required bool enabled,
    required int intervalSecs,
  }) async {
    final s = debugTvboxScheduleSetter;
    if (s != null) return s(enabled, intervalSecs);
    final r = await SourinCore.callAsync('tvbox_update_schedule_set', {
      'enabled': enabled,
      'intervalSecs': intervalSecs,
    });
    return TvboxUpdateSchedule.fromJson(jmap(r) ?? {});
  }

  /// 读插件的配置项（声明 + 当前值）
  ///
  /// 返回的两部分：
  /// ```text
  /// fields → 插件声明的配置项（设置页据此渲染表单）
  /// values → 每项的当前值（用户设过的，或声明里的默认值）
  /// ```
  /// 一起返回是为了避免"先画表单再跳一下"的中间态。
  static Future<PluginConfig> pluginConfigGet(String id) async {
    final r = await SourinCore.callAsync('plugin_config_get', {'id': id});
    return PluginConfig.fromJson(jmap(r) ?? {});
  }

  // ═══════════════════════════════════════════════════════════════════
  //  插件「检测更新 / 更新 / 回滚」（task-23）
  // ═══════════════════════════════════════════════════════════════════
  //
  // 用户拍板：
  // > 通过链接检测更新,可以进行回滚
  // > 插件市场暂时不做  github raw 暂时不做
  //
  // 数据来源**只有一条**：当初安装它的那个链接（`plugins/.meta/<id>.json`）。
  //
  // ★★ 最重要的一条：**没有的能力不假装有**
  // ```text
  // 用户手动丢进 plugins/ 的 .js 没有安装链接 → 永远查不了更新。
  // 后端返回 needsSource=true（而不是"已是最新"），
  // 界面据此**不显示**「检测更新」按钮，只如实说明"无安装链接"。
  // ```

  /// 检测**单个**插件是否有更新
  ///
  /// 三种结局都如实返回（见 [PluginUpdateInfo]）：
  /// ```text
  /// needsSource  → 没有安装链接（手动放入的），**查不了**
  /// error != null → 查了但失败（网络/链接失效/不是 JS/无 @version）
  /// 否则          → hasUpdate / remoteVersion
  /// ```
  static Future<PluginUpdateInfo> checkPluginUpdate(String id) async {
    final r = await SourinCore.callAsync('check_plugin_update', {'id': id});
    return PluginUpdateInfo.fromJson(jmap(r) ?? {});
  }

  /// 批量检测（**用户真正会用的**：26 个插件不可能一个个点）
  ///
  /// 返回 `(每个插件的结果, 跳过的数量)`。
  ///
  /// ⚠️ "跳过"= 没有安装链接的（以及个别出错的）。
  ///    界面要显示这个数 —— 否则用户看到列表安安静静，
  ///    会以为"功能坏了"，实际是"这些插件本来就没链接可查"。
  static Future<(List<PluginUpdateInfo>, int)> checkAllPluginUpdates() async {
    final r = await SourinCore.callAsync('check_all_plugin_updates');
    if (r is Map && r['items'] is List) {
      final items = (r['items'] as List)
          .map((e) => PluginUpdateInfo.fromJson(jmap(e) ?? {}))
          .toList();
      final skipped = r['skipped'];
      return (items, skipped is int ? skipped : 0);
    }
    return (<PluginUpdateInfo>[], 0);
  }

  /// 更新到远端最新版（**用户点了才执行** —— 绝不自动覆盖）
  ///
  /// 内部会：下载 → 校验 @id 一致 → 归档旧版到 `.versions/` → 写盘 → 热重载。
  /// `updated == false` 表示"内容一致，无需更新"（不是错误）。
  static Future<PluginUpdateResult> updatePluginFromSource(
    String id, {
    String? expectedSourceUrl,
    String? expectedVersion,
    String? expectedSha256,
    String? registryId,
  }) async {
    final r = await SourinCore.callAsync('update_plugin_from_source', {
      'id': id,
      if (expectedSourceUrl != null) 'expected_source_url': expectedSourceUrl,
      if (expectedVersion != null) 'expected_version': expectedVersion,
      if (expectedSha256 != null && expectedSha256.trim().isNotEmpty)
        'expected_sha256': expectedSha256.trim(),
      if (registryId != null && registryId.trim().isNotEmpty) 'registry_id': registryId.trim(),
    });
    final result = PluginUpdateResult.fromJson(jmap(r) ?? {});
    if (result.updated) {
      _invalidateProviderHealth([id]);
      _notifyProvidersChanged();
    }
    return result;
  }

  /// 列出某个插件的**历史版本档**（新的在前）—— 回滚弹窗的数据源
  ///
  /// 没有历史时返回空列表（**不是错误**）。
  static Future<List<PluginVersionEntry>> listPluginVersions(String id) async {
    final r = await SourinCore.callAsync('list_plugin_versions', {'id': id});
    if (r is List) {
      return r.map((e) => PluginVersionEntry.fromJson(jmap(e) ?? {})).toList();
    }
    return <PluginVersionEntry>[];
  }

  /// 回滚到指定历史版本
  ///
  /// ⚠️ 会**先把当前版本也归档一份**（对称性）——
  /// 否则"回滚错了想再回来"就回不去了。
  /// ⚠️ 只换 `.js`，**不碰 `plugins/.data/`**（用户配置）。
  static Future<PluginUpdateResult> rollbackPlugin(
    String id,
    String version,
  ) async {
    final r = await SourinCore.callAsync('rollback_plugin', {
      'id': id,
      'version': version,
    });
    final result = PluginUpdateResult.fromJson(jmap(r) ?? {});
    if (result.rolledBack) {
      _invalidateProviderHealth([id]);
      _notifyProvidersChanged();
    }
    return result;
  }

  /// 给插件指定/清除安装来源链接
  ///
  /// # 为什么这是**真实功能**而不是测试开关
  ///
  /// ```text
  /// 本机现有 26 个插件全是手动放入的（没有任何 meta）
  /// → 做完功能后界面上一个「检测更新」按钮都不会出现。
  /// 而用户的合理诉求是：「我这个手动放的插件其实来自这个链接，
  /// 以后就按它检测更新」—— 传 url 即可。
  /// 传空字符串 = 清除来源（回到"手动放入"状态）。
  /// ```
  static Future<void> setPluginSource(String id, String url) =>
      SourinCore.callAsync('set_plugin_source', {'id': id, 'url': url});

  /// 列出**哪些插件有安装来源**（`{ id: sourceUrl }`）
  ///
  /// # ★ 为什么必须是独立命令（界面不能用 checkAllPluginUpdates 代替）
  ///
  /// ```text
  /// 界面要在**页面加载时**就知道"哪张卡该显示「检测更新」按钮"。
  /// 若用批量检测来判断 → 打开设置页会对每个插件发一次 HTTP 请求
  /// → 设置页要等几秒、还可能被 CDN 限流。
  /// ```
  /// 本命令**纯本地读 sidecar**（毫秒级、零网络），
  /// 联网检测只在用户**真的点按钮**时才跑。
  ///
  /// ⚠️ 只包含**有来源**的插件 —— 查到 null 就是"查不了"，
  ///    界面据此**不显示**按钮（如实，不假装）。
  static Future<Map<String, String>> listPluginSources() async {
    final r = await SourinCore.callAsync('list_plugin_sources');
    final raw = r is Map ? r['sources'] : null;
    if (raw is Map) {
      return raw.map((k, v) => MapEntry('$k', '$v'));
    }
    return <String, String>{};
  }

  /// 写插件的配置项
  static Future<int> pluginConfigSet(
    String id,
    Map<String, dynamic> values,
  ) async {
    final r = await SourinCore.callAsync('plugin_config_set', {
      'id': id,
      'values': values,
    });
    final written = r is int ? r : 0;
    if (written > 0) {
      _invalidateProviderHealth([id]);
      _notifyProvidersChanged();
    }
    return written;
  }

  // ═══════════════════════════════════════════════════════════════════
  //  登录 / 会话
  // ═══════════════════════════════════════════════════════════════════

  /// 用账号密码登录某个源
  static Future<Map<String, dynamic>> providerLogin(
    String provider,
    String username,
    String password,
  ) async {
    final r = await SourinCore.callAsync('provider_login', {
      'provider': provider,
      'username': username,
      'password': password,
    });
    return jmap(r) ?? {};
  }

  /// 登出
  static Future<void> providerLogout(String provider) =>
      SourinCore.callAsync('provider_logout', {'provider': provider});

  /// 取当前会话（null = 未登录）
  static Future<Map<String, dynamic>?> providerSession(String provider) async {
    final r = await SourinCore.callAsync('provider_session', {
      'provider': provider,
    });
    /*
     * ★★★ 必须用 `jmapOrNull`（2026-09-23 同类 bug 的第二处）
     *
     * 后端签名是 `Result<Option<Session>, String>` ——
     * **未登录时返回 JSON null**，这是正常状态，不是错误。
     *
     * 用 `jmap` 会抛 `期望对象，实际收到 Null`，
     * 表现是「设置页一打开就报错」而不是「显示未登录」。
     */
    return jmapOrNull(r);
  }

  /// 确保会话可用（必要时自动登录）
  static Future<bool> ensureProviderSession(String provider) async {
    final r = await SourinCore.callAsync('ensure_provider_session', {
      'provider': provider,
    });
    return r == true;
  }

  /// 忘记凭据
  ///
  /// 优先走插件的 `forgetCredentials()` —— 插件把凭据存在自己的
  /// 私有存储里（`plugins/.data/<id>.json`），不是系统钥匙串。
  static Future<void> forgetProviderCredentials(String provider) =>
      SourinCore.callAsync('forget_provider_credentials', {
        'provider': provider,
      });

  /// ★ 申请一个登录二维码（扫码登录第一步）
  ///
  /// 返回 `{ key, url, svg, hint? }`：
  /// - `key` —— 轮询凭据，交给 `providerQrLoginPoll`
  /// - `url` —— 二维码里编的原始链接（渲染失败时可当文本兜底显示）
  /// - `svg` —— **宿主渲染好的**二维码 SVG，直接喂给 `QrView`
  ///
  /// ⚠️ 源不支持扫码时后端返回错误「该源不支持扫码登录」——
  /// 调用方应据此**不显示**扫码入口（先看 `caps.loginQrSupported`
  /// 更省事，那正是它存在的理由）。
  static Future<Map<String, dynamic>> providerQrLoginStart(
    String provider,
  ) async {
    final r = await SourinCore.callAsync('provider_qr_login_start', {
      'provider': provider,
    });
    return jmap(r) ?? {};
  }

  /// ★ 轮询扫码状态（扫码登录第二步）
  ///
  /// ⚠️ **调用方按约 2 秒的间隔调**，直到 `status` 变成
  /// `confirmed` / `expired` / `failed` 之一为止。
  /// 后端一次调用只问一次、不循环 —— 弹窗关掉就自然停了。
  ///
  /// 返回 `{ status, message, session? }`，`status` 取值：
  /// `pending` 未扫 / `scanned` 已扫待确认 / `confirmed` 成功 /
  /// `expired` 已失效（要重新 `providerQrLoginStart`）/ `failed` 出错。
  static Future<Map<String, dynamic>> providerQrLoginPoll(
    String provider,
    String key,
  ) async {
    final r = await SourinCore.callAsync('provider_qr_login_poll', {
      'provider': provider,
      'key': key,
    });
    return jmap(r) ?? {};
  }

  // ═══════════════════════════════════════════════════════════════════
  //  插件弹幕（task-T2，2026-10-16）
  // ═══════════════════════════════════════════════════════════════════

  /// 取某一集的弹幕列表（插件提供）
  ///
  /// # ⚠️ 当前**还没有 UI 调用点**（这是有意的，不是漏接）
  ///
  /// 本仓规矩「新增公开 API 必须同时给出调用点，否则按死代码处理；
  /// 例外要写明为什么现在不接」—— 这里就是那个例外，理由：
  /// ```text
  /// ① 取弹幕是主体价值，发送是增强；先交付主体（已交付）
  /// ② 发送入口要落在弹幕面板上，而 lib/ui/widgets/danmaku_settings_dialog.dart
  ///    正在被另一个并行任务改（统一弹窗外壳）
  /// ③ 现在硬接 UI 会与那个改动互相踩 —— 等它收工再派入口
  /// ```
  /// ⇒ 本方法目前只被 `.probe/plugin-work/e2e_danmaku_chain_test.dart`
  ///    端到端验证覆盖（真插件 → 真桥接 → 真解析器）。
  ///
  /// # ★ 返回值语义 —— 调用方**必须**区分这三件事
  /// ```text
  /// 非空 items        这一集有弹幕
  /// 空 items          ★ 这一集**真的**没人发弹幕（合法结果，不是错误）
  /// 抛异常(Unsupported) ★ 这个源**不支持**弹幕（另一件事）
  /// ```
  /// 混起来用户就无法判断「是源不支持还是真没弹幕」—— 这是明确的设计要求。
  ///
  /// # ⚠️ cid 由**宿主**补位（不要以为插件一定会给）
  ///
  /// 契约里 `cid` 是**可选**的（外部视频源弹幕 XML 没有这个概念）。
  /// 而 `DanmakuComment.fromJson` 在 `cid == null` 时**整条丢弃且不报错** ——
  /// 所以 Rust 桥接层会按下标 + 1 补位（`DanmakuBundle::fill_missing_cids`）。
  /// ⇒ 到这里时每条都该有 cid；若仍缺，说明桥接层被绕过，那是个 bug。
  static Future<PluginDanmakuBundle> providerDanmakuList(
    String provider, {
    String mediaId = '',
    String episodeId = '',
    String? workId,
    String? title,
    String? episodeTitle,
    int? duration,
  }) async {
    final r = await SourinCore.callAsync('provider_danmaku_list', {
      'provider': provider,
      /*
       * ★★★ 键名必须是 **snake_case**，不是 Dart 侧的驼峰（2026-10-17 修正）
       *
       * # 为什么（真 bug，会静默丢字段）
       *
       * `req` 这一层是**嵌套对象**，FFI 那边直接走：
       * ```text
       * serde_json::from_value::<DanmakuRequest>(v["args"]["req"])
       * ```
       * 而 serde **只认 Rust 字段名（snake_case）**。
       * 关键：`DanmakuRequest` 的字段**全都带 `#[serde(default)]`** ——
       * 所以驼峰的键**不会报错**，而是被**当作不存在的字段静默丢弃**：
       * ```text
       * Dart 发 { mediaId: "m1", episodeId: "ep1" }
       *   ⇒ Rust 收到 media_id: "" / episode_id: ""  ← 空串，**零报错**
       *   ⇒ 插件拿到的剧集 id 是空 ⇒ 取弹幕全失败，且看不出原因
       * ```
       *
       * ⚠️ **注意与 `Args` 的区别**：外层具名参数（如 `provider`）走
       *    `crate::args::Args`，它**自动兼容** camelCase（那是为照搬原版
       *    前端代码保留的隐式契约，见 args.rs 的说明）。
       *    但嵌套 `req` 这一层**没经过 Args**，所以没有那层兼容。
       *
       * ⚠️ 别再"顺手"改回驼峰 —— 有跨语言门禁钉着：
       *    `test/zz_danmaku_ffi_keys_test.dart` 会从 **Rust 源码**里
       *    读取真实字段名来比对，改错即红。
       */
      'req': {
        'media_id': mediaId,
        'episode_id': episodeId,
        if (workId != null && workId.isNotEmpty) 'work_id': workId,
        if (title != null) 'title': title,
        if (episodeTitle != null) 'episode_title': episodeTitle,
        if (duration != null) 'duration': duration,
      },
    });
    // `jmap` 非空（解不出会抛）—— 不要写 `?? const {}`，那是死代码
    return PluginDanmakuBundle.fromJson(jmap(r));
  }

  /// 搜索独立弹幕插件候选列表。
  static Future<PluginDanmakuSearchResult> providerDanmakuSearch(
    String provider, {
    required String keyword,
    String? mediaType,
    int? year,
    int? episodeCount,
  }) async {
    final r = await SourinCore.callAsync('provider_danmaku_search', {
      'provider': provider,
      'req': {
        'keyword': keyword,
        if (mediaType != null && mediaType.isNotEmpty) 'media_type': mediaType,
        if (year != null) 'year': year,
        if (episodeCount != null) 'episode_count': episodeCount,
      },
    });
    return PluginDanmakuSearchResult.fromJson(jmap(r));
  }

  /// 按当前剧集信息在独立弹幕插件中自动匹配候选列表。
  static Future<PluginDanmakuSearchResult> providerDanmakuMatch(
    String provider, {
    required String title,
    String? episodeTitle,
    int? episodeIndex,
    int? episodeNumber,
    int? episodeCount,
    String? mediaType,
    int? year,
    int? duration,
  }) async {
    final r = await SourinCore.callAsync('provider_danmaku_match', {
      'provider': provider,
      'req': {
        'title': title,
        if (episodeTitle != null && episodeTitle.isNotEmpty)
          'episode_title': episodeTitle,
        if (episodeIndex != null) 'episode_index': episodeIndex,
        if (episodeNumber != null) 'episode_number': episodeNumber,
        if (episodeCount != null) 'episode_count': episodeCount,
        if (mediaType != null && mediaType.isNotEmpty) 'media_type': mediaType,
        if (year != null) 'year': year,
        if (duration != null) 'duration': duration,
      },
    });
    return PluginDanmakuSearchResult.fromJson(jmap(r));
  }

  /// 返回已启用且可用的独立弹幕插件列表。
  static Future<List<ProviderManifest>> listStandaloneDanmakuProviders() async {
    final all = await listProviders();
    return all
        .where((p) => p.enabled && p.working && p.isStandaloneDanmaku)
        .toList(growable: false);
  }

  /// 发送一条弹幕（插件提供）
  ///
  /// # ★★ 纪律：不支持的站点会**如实抛异常**，不会假装成功
  ///
  /// 返回 `true` 是「**上游确实收下了**」的承诺。
  /// 未实现 / 上游拒绝 ⇒ 抛异常（`unsupported:` / `unauthorized:`）。
  ///
  /// ⚠️ 调用方**不要**做自动重试：发错撤不回，多数站点不支持删除。
  ///    发送中要禁用按钮（防连点），失败要**原样透出上游理由**。
  static Future<PluginDanmakuSendResult> providerDanmakuSend(
    String provider, {
    required String episodeId,
    required String text,
    double? time,
    int? mode,
    int? color,
    int? progressMs,
  }) async {
    final r = await SourinCore.callAsync('provider_danmaku_send', {
      'provider': provider,
      // 同样必须 snake_case（理由见 providerDanmakuList 里的长注释）
      'req': {
        'episode_id': episodeId,
        'text': text,
        if (time != null) 'time': time,
        if (mode != null) 'mode': mode,
        if (color != null) 'color': color,
        /*
         * ★ 2026-10-17（Lead 修，原 dlg-provider 笔误）：
         *   这里**判断式**误写成了 JSON 的 key 名 `progress_ms`，
         *   而形参名是 camelCase 的 `progressMs` ⇒ `undefined_identifier`，
         *   全仓编译不过（连带阻塞了 resume-fix 的 T9 验收）。
         *
         * ⇒ 删掉这个 if 分支，直接放进 map（见下）。
         *   理由是**语义更对**：`progress_ms` 是「以毫秒计的播放进度」，
         *   **0 是合法值**（从头开始发弹幕），
         *   写成 `if (x != null)` 会把 0 和 null 混为一谈。
         *   改为由后端按 `Option<i64>` 处理（Rust 侧已支持）。
         */
        'progress_ms': progressMs,
      },
    });
    return PluginDanmakuSendResult.fromJson(jmap(r));
  }

  // ═══════════════════════════════════════════════════════════════════
  //  站点代理
  // ═══════════════════════════════════════════════════════════════════

  /// 全部源的代理配置
  static Future<Map<String, ProxyConfig>> listProxyConfigs() async {
    final r = await SourinCore.callAsync('list_proxy_configs');
    final m = jmap(r);
    if (m == null) return {};
    return m.map((k, v) => MapEntry(k, ProxyConfig.fromJson(jmap(v) ?? {})));
  }

  static const globalProxyProvider = '__global__';

  static const liveRtmpProxyMessage = '当前全部流量代理无法转发这条直播线路（RTMP）';

  /// Check the active policy immediately before handing RTMP to the player.
  static Future<bool> liveRtmpBlockedByProxy(String provider) async {
    while (true) {
      final epoch = ProxyCache._configEpoch;
      final config = await effectiveProxyConfigFor(provider);
      if (epoch == ProxyCache._configEpoch) {
        return config.isActive && config.scope == ProxyScope.all;
      }
    }
  }

  /// 设置某源的代理
  ///
  /// ★ 写后**主动失效缓存**（原版注释：用户改了代理设置时主动失效）——
  ///   漏掉的话用户改完再进来看到的是旧值。
  static Future<void> setProxyConfig(
    String provider,
    ProxyConfig config,
  ) async {
    await SourinCore.callAsync('set_proxy_config', {
      'provider': provider,
      'config': config.toJson(),
    });
    ProxyCache.invalidate();
    _clearLiveStreamCache();
    await _invalidateHealthForProxyChange(provider);
  }

  /// 清除某源的代理（写后失效缓存）
  static Future<void> clearProxyConfig(String provider) async {
    await SourinCore.callAsync('clear_proxy_config', {'provider': provider});
    ProxyCache.invalidate();
    _clearLiveStreamCache();
    await _invalidateHealthForProxyChange(provider);
  }

  /// 设置代理密码（存系统钥匙串，不落库）
  ///
  /// ★ 写后失效**该源的密码标记** —— 全量配置没变，不必整份丢掉。
  static Future<void> setProxyPassword(String provider, String password) async {
    await SourinCore.callAsync('set_proxy_password', {
      'provider': provider,
      'password': password,
    });
    ProxyCache.invalidatePassword(provider);
    _clearLiveStreamCache();
    await _invalidateHealthForProxyChange(provider);
  }

  static Future<void> _invalidateHealthForProxyChange(String provider) async {
    if (provider == globalProxyProvider) {
      await SourceHealthStore.instance.invalidateAll(includeTagged: true);
    } else if (provider.isNotEmpty) {
      await SourceHealthStore.instance.invalidateProvider(
        provider,
        includeTagged: true,
      );
    }
  }

  /// 主动失效 Rust 侧短时解析结果缓存（用于切换代理/手动刷新等场景）
  static Future<void> invalidateResolveStreamCache() =>
      SourinCore.callAsync('invalidate_resolve_stream_cache');

  /// 是否已设置代理密码（**不返回密码本身**）
  static Future<bool> hasProxyPassword(String provider) async {
    final r = await SourinCore.callAsync('has_proxy_password', {
      'provider': provider,
    });
    final m = jmap(r);
    return m?['has'] == true;
  }

  /// 测试代理连通性
  static Future<ProxyTestResult> testProxy(String provider) async {
    final r = await SourinCore.callAsync('test_proxy', {'provider': provider});
    return ProxyTestResult.fromJson(jmap(r) ?? {});
  }

  /// 系统代理提示（检测到系统代理时给用户一条提示）
  static Future<String?> systemProxyHint() async {
    final r = await SourinCore.callAsync('system_proxy_hint');
    // ★ 后端是 `Result<Option<String>, String>` —— 用 jmapOrNull
    final m = jmapOrNull(r);
    final h = m?['hint'];
    return h is String && h.isNotEmpty ? h : null;
  }

  // ═══════════════════════════════════════════════════════════════════
  //  备份
  // ═══════════════════════════════════════════════════════════════════

  /// 备份预览（不写盘，只报告"会导出什么"）
  static Future<BackupPreview> backupPreview() async {
    final r = await SourinCore.callAsync('backup_preview');
    return BackupPreview.fromJson(jmap(r) ?? {});
  }

  /// 备份的默认文件名（含设备 id 与日期）
  static Future<String> backupDefaultName() async {
    final r = await SourinCore.callAsync('backup_default_name');
    return r is String ? r : 'sourin-backup.zip';
  }

  /// 导出备份到指定路径
  ///
  /// # ★ 登录态（CS-1）
  ///
  /// 传了 [passphrase] ⇒ 用**与云同步完全同一套**加密把登录态打进包里
  /// （`credentials::encrypt`，不是第二套格式）。
  /// 不传 ⇒ 包里**不含登录态**，且返回值里 `credentialsIncluded == false`
  /// + 一句 `credentialsNote` —— **界面必须显示它**，
  /// 不许让用户以为"备份了全部数据"。
  ///
  /// ⚠️ 口令**不进包**（包是用户会分发的东西）：导入时要重新输入。
  static Future<BackupExportResult> backupExport(
    String path, {
    String? passphrase,
  }) async {
    final r = await SourinCore.callAsync('backup_export', {
      'path': path,
      if (passphrase != null && passphrase.isNotEmpty) 'passphrase': passphrase,
    });
    return BackupExportResult.fromJson(jmap(r) ?? {});
  }

  /// 检视一个备份文件（不导入，只报告内容）
  static Future<BackupPreview> backupInspect(String path) async {
    final r = await SourinCore.callAsync('backup_inspect', {'path': path});
    return BackupPreview.fromJson(jmap(r) ?? {});
  }

  /// ★ 导入备份 —— **按时间戳合并，不是覆盖**
  ///
  /// # 六类数据的策略各不相同
  ///
  /// ```text
  /// ① 收藏/追更  按 updated_at 取新；保留本机的分组/别名
  /// ② 进度       按 updated_at 取新（不倒退）
  /// ③ 历史       直接追加（"看过"的记录无冲突概念）
  /// ④ 片头片尾   按 updated_at 取新
  /// ⑤ 源配置     只补新的，同 id 保留本机的
  /// ⑥ 插件       同名内容相同则跳过（幂等，重复导入不产生副本）
  /// ```
  /// **不能简化成"导入即覆盖"** —— 那会把用户本机较新的进度打回旧值
  ///（备份可能是三天前的，而用户这两天又看了几集）。
  ///
  /// # ★ 登录态（CS-1）
  ///
  /// 包里含登录态时**必须**给对 [passphrase]，否则后端返回
  /// 「口令不正确（或这个备份包已被改动），登录态没有导入」。
  ///
  /// ★★ 后端**不会**静默跳过凭据只导入其它平面 ——
  ///    那会让用户以为"恢复成功"，而每个源其实都要重新登。
  static Future<ImportSummary> backupImport(
    String path, {
    String? passphrase,
  }) async {
    final r = await SourinCore.callAsync('backup_import', {
      'path': path,
      if (passphrase != null && passphrase.isNotEmpty) 'passphrase': passphrase,
    });
    final summary = ImportSummary.fromJson(jmap(r));
    _notifyProvidersChanged();
    return summary;
  }

  /// 抓取平台自带历史并保存为备份镜像（**只读，不回写平台**）
  static Future<int> backupPlatformHistory(
    String provider, {
    String? deviceId,
  }) async {
    final r = await SourinCore.callAsync('backup_platform_history', {
      'provider': provider,
      if (deviceId != null) 'device_id': deviceId,
    });
    return r is int ? r : 0;
  }

  /// 平台历史镜像列表
  static Future<List<Map<String, dynamic>>> listPlatformHistory({
    int limit = 100,
  }) async {
    final r = await SourinCore.callAsync('list_platform_history', {
      'limit': limit,
    });
    // 元素本身就是对象 → 用 jlist<Map<String, dynamic>> 直接透传
    return jlist<Map<String, dynamic>>(r, (m) => m);
  }

  // ═══════════════════════════════════════════════════════════════════
  //  云盘同步（WebDAV）
  // ═══════════════════════════════════════════════════════════════════

  /// 配置 WebDAV 并**立即自检**
  ///
  /// # 密码为空时沿用钥匙串里已存的
  ///
  /// 支持"用户只改地址"的场景 —— 否则改地址就得重新输密码。
  ///
  /// # 内部顺序：先建目录再自检
  ///
  /// 原版 2026-09-15 修的 bug：`test()` 会 PROPFIND 含 `remote_dir`
  /// 的完整路径，目录不存在就 404 → 报「路径不存在：请确认 WebDAV
  /// 地址包含目标目录」，**用户明明填对了地址却被告知路径错**。
  static Future<String> configureWebdav({
    required String baseUrl,
    required String username,
    String password = '',
    String? remoteDir,
  }) async {
    final r = await SourinCore.callAsync('configure_webdav', {
      'base_url': baseUrl,
      'username': username,
      'password': password,
      if (remoteDir != null) 'remote_dir': remoteDir,
    });
    return r is String ? r : '已配置';
  }

  /// 断开云盘（不动钥匙串里的凭据）
  static Future<void> disconnectSync() =>
      SourinCore.callAsync('disconnect_sync');

  // ═══════════════════════════════════════════════════════════════════
  //  云盘同步 · 探针注入点
  // ═══════════════════════════════════════════════════════════════════
  //
  // ⚠️ **生产路径永不为非 null** —— 只有 widget 测试会装一次，
  //    测试结束即复原。产品代码里没有任何地方写它们。
  //
  // # 为什么需要（这是实测逼出来的）
  //
  // 面板**绝大部分 UI 只在「已连接」时存在**：
  //
  // ```text
  // 连接详情（服务/地址/账号/目录/上次同步/上次备份）  ← 只有已连接才有
  // 四个动作按钮（测试连接/立即同步/立即备份/断开）   ← 只有已连接才有
  // 自动同步设置区                                  ← 只有已连接才有
  // 云端备份列表（含删除按钮）                       ← 只有已连接才有
  // ```
  //
  // 而 `flutter test` 环境里**加载不了核心库**（worktree 根目录没有
  // `sourin_core.dll`）⇒ `syncStatus()` 抛异常 ⇒ 面板走降级分支
  // ⇒ 永远停在「未配置」态 ⇒ 上面那些**一条都渲染不出来**。
  //
  // 结果就是：这块 UI 既没有截图、也没有布局断言，等于没测。
  // 有了下面这几个注入点，测试就能造出「已连接 + 有备份列表」的形态，
  // 把真正会被用户看到的界面**渲染出来并量它**。
  //
  // # 纪律：只给**只读**的三个接口
  //
  // 注入点只覆盖 `sync_status` / `sync_settings_get` / `sync_backup_list`
  // —— 它们都只是读。写接口（configure / test / sync / 备份 / 删除）
  // **不给注入点**：测试不需要它们，而且注入了就等于把「按钮点了会发生什么」
  // 从测试里拿掉，那正是最该测的部分（真跑由 t94 在 Rust 侧端到端覆盖）。
  @visibleForTesting
  static Future<SyncStatus> Function()? debugSyncStatusFetcher;

  @visibleForTesting
  static Future<SyncSettings> Function()? debugSyncSettingsFetcher;

  @visibleForTesting
  static Future<List<SyncBackupEntry>> Function()? debugSyncBackupListFetcher;

  /// 凭据同步状态的注入点（同上面三个的理由 —— 只读接口才给注入）
  @visibleForTesting
  /// ★ 恢复失败清单的注入点（`null` = 走真核心）
  ///
  /// 为什么需要：`flutter test` 里没有 dll ⇒ `callAsync('restore_failures')` 必失败，
  /// 而"有清单要画提示 / 没清单不许画"这两条**渲染**判据必须能在测试里驱动。
  @visibleForTesting
  static Future<List<RestoreFailure>> Function()? debugRestoreFailuresFetcher;

  /// ★ 清理恢复失败清单的注入点（`null` = 走真核心 `clear_restore_failures`）
  @visibleForTesting
  static Future<({int removed, int remaining, List<RestoreFailure> items})>
  Function({List<String>? ids})?
  debugClearRestoreFailuresHandler;

  static Future<CredentialsStatus> Function()? debugCredentialsStatusFetcher;

  /// 装/卸这三个注入点（`null` = 恢复真实实现）
  @visibleForTesting
  static void installSyncDebugFetchers({
    Future<SyncStatus> Function()? status,
    Future<SyncSettings> Function()? settings,
    Future<List<SyncBackupEntry>> Function()? backups,
    Future<CredentialsStatus> Function()? credentials,
  }) {
    debugSyncStatusFetcher = status;
    debugSyncSettingsFetcher = settings;
    debugSyncBackupListFetcher = backups;
    debugCredentialsStatusFetcher = credentials;
  }

  /// 同步状态（设置页据此显示「已连接 / 未配置」）
  static Future<SyncStatus> syncStatus() async {
    final f = debugSyncStatusFetcher;
    if (f != null) return f();
    final r = await SourinCore.callAsync('sync_status');
    return SyncStatus.fromJson(jmap(r) ?? {});
  }

  /// 测试云盘连通性
  static Future<String> testSync() async {
    final r = await SourinCore.callAsync('test_sync');
    return r is String ? r : 'OK';
  }

  /// 立即同步 —— 返回每一步的汇总
  ///
  /// ★ 返回里**一定有一条 `plane == "credentials"`**（CS-1）。
  ///   没有口令时它的 `note` 是「凭据未同步：…」——
  ///   [SyncSummary.note] 必须显示出来，不许只报"同步完成"。
  static Future<List<SyncSummary>> syncNow() async {
    final r = await SourinCore.callAsync('sync_now');
    final summaries = jlist<SyncSummary>(r, SyncSummary.fromJson).toList();
    _notifyProvidersChanged();
    return summaries;
  }

  // ── ★ 凭据同步（CS-1，2026-10-19）────────────────────────────────
  //
  // 登录态随云同步：口令存**系统钥匙串**（不落盘、不进导出包），
  // 凭据用 PBKDF2(600k) + AES-256-GCM 加密后传 `data/credentials.enc`。
  //
  // ⚠️ 下面三个接口**都不需要已连接** —— 纯本地读 / 只写钥匙串与设置文件。

  /// 读凭据同步状态
  ///
  /// ★★ **永不失败**（纯本地读），且返回里带一个**派生**字段
  ///    `willSync = enabled && passphraseSet`。
  ///    界面**只看 `willSync`** 就不可能假绿 ——
  ///    自己拼 `enabled && passphraseSet` 必然有人漏一个条件。
  static Future<CredentialsStatus> credentialsStatus() async {
    final f = debugCredentialsStatusFetcher;
    if (f != null) return f();
    final r = await SourinCore.callAsync('credentials_status');
    return CredentialsStatus.fromJson(jmap(r) ?? {});
  }

  /// 设 / 改 / 清凭据同步口令（空串 = 清除）
  ///
  /// 返回改完之后的完整状态（同 [credentialsStatus]），可直接刷 UI。
  static Future<CredentialsStatus> setCredentialsPassphrase(
    String passphrase,
  ) async {
    final r = await SourinCore.callAsync('set_credentials_passphrase', {
      'passphrase': passphrase,
    });
    return CredentialsStatus.fromJson(jmap(r) ?? {});
  }

  /// 开关凭据同步
  ///
  /// ⚠️ 允许「开着但没口令」—— 但状态里 `willSync` 会是 `false`，
  ///    界面必须显示「凭据未同步」，**不许**显示「同步完成」。
  static Future<CredentialsStatus> setCredentialsEnabled(bool enabled) async {
    final r = await SourinCore.callAsync('set_credentials_enabled', {
      'enabled': enabled,
    });
    return CredentialsStatus.fromJson(jmap(r) ?? {});
  }

  /// 只同步凭据这一个平面（不等整轮同步）
  static Future<SyncSummary> syncCredentialsNow() async {
    final r = await SourinCore.callAsync('sync_credentials_now');
    return SyncSummary.fromJson(jmap(r) ?? {});
  }

  // ── 云盘设置 + 整体备份（2026-09-29 新增，契约 §1/§2/§5）────────────

  /// 读云盘设置 + 自动备份设置
  ///
  /// # ★ 这个接口**永远不会失败**（后端契约 §3.3）
  ///
  /// 纯本地文件读，不碰网络。文件不存在 / JSON 坏了 / 字段缺失 ⇒
  /// 后端返回**默认值**（`retainCount: 10`、`autoIntervalMinutes: 30`、
  /// `autoBackupIntervalMinutes: 1440`、`autoEnabled: false`）。
  /// 因为它比「用户配云盘」早得多就会被调用（一进「备份与恢复」页就调）。
  static Future<SyncSettings> syncSettings() async {
    final f = debugSyncSettingsFetcher;
    if (f != null) return f();
    final r = await SourinCore.callAsync('sync_settings_get');
    return SyncSettings.fromJson(jmap(r) ?? {});
  }

  /// 改云盘设置 / 自动备份设置
  ///
  /// 只传要改的字段（`null` = 保持不动）；返回改完之后的**完整**设置。
  /// ★ 不需要已连接 —— 这些是本地偏好，可以先设再连。
  static Future<SyncSettings> setSyncSettings({
    int? retainCount,
    bool? autoEnabled,
    int? autoIntervalMinutes,
    bool? autoOnChange,
    int? autoBackupIntervalMinutes,
  }) async {
    final r = await SourinCore.callAsync('sync_settings_set', {
      if (retainCount != null) 'retain_count': retainCount,
      if (autoEnabled != null) 'auto_enabled': autoEnabled,
      if (autoIntervalMinutes != null)
        'auto_interval_minutes': autoIntervalMinutes,
      if (autoOnChange != null) 'auto_on_change': autoOnChange,
      if (autoBackupIntervalMinutes != null)
        'auto_backup_interval_minutes': autoBackupIntervalMinutes,
    });
    return SyncSettings.fromJson(jmap(r) ?? {});
  }

  /// 立即上传一份整体备份（按日期时间命名），并按保留份数清理旧份
  static Future<SyncBackupResult> syncBackupNow() async {
    final r = await SourinCore.callAsync('sync_backup_now');
    return SyncBackupResult.fromJson(jmap(r) ?? {});
  }

  /// 列出云端的整体备份
  ///
  /// ★ 没配云盘时后端返回**空列表**（不是报错）—— 界面会无条件调它。
  static Future<List<SyncBackupEntry>> syncBackupList() async {
    final f = debugSyncBackupListFetcher;
    if (f != null) return f();
    final r = await SourinCore.callAsync('sync_backup_list');
    return jlist<SyncBackupEntry>(r, SyncBackupEntry.fromJson).toList();
  }

  /// 删掉云端的一份整体备份
  ///
  /// ⚠️ WebDAV 上删除通常**不进回收站**（坚果云/Yandex 都是直接永久删除）。
  static Future<void> syncBackupDelete(String name) =>
      SourinCore.callAsync('sync_backup_delete', {'name': name});

  /// 同步某源的平台历史（同时存本地镜像）
  static Future<int> syncPlatformHistory(String provider) async {
    final r = await SourinCore.callAsync('sync_platform_history', {
      'provider': provider,
    });
    return r is int ? r : 0;
  }

  // ═══════════════════════════════════════════════════════════════════
  //  局域网遥控
  // ═══════════════════════════════════════════════════════════════════

  /// 读遥控状态（不改任何东西 —— UI 轮询用这个）
  static Future<RemoteStatus> remoteStatus() async {
    final r = await SourinCore.callAsync('remote_status_cmd');
    return RemoteStatus.fromJson(jmap(r) ?? {});
  }

  /// 开启遥控
  ///
  /// # 手动开启 = 用户希望它开着 → 会自动记住「开机自启」
  ///
  /// 这样用户不必再去别处找开关：开着的时候重启，它自己就回来了。
  static Future<RemoteStatus> remoteStart({int? port}) async {
    final r = await SourinCore.callAsync('remote_start', {
      if (port != null) 'port': port,
    });
    return RemoteStatus.fromJson(jmap(r) ?? {});
  }

  /// 关闭遥控
  ///
  /// # 会记住「不自动开启」
  ///
  /// 遥控默认开机自启；如果用户明确关掉了、下次开机又被拉起来，
  /// 那是直接无视用户的意愿 —— 比「不默认开」更烦人。
  ///
  /// 返回值里的 `stopped` 字段如实反映是否真的停了
  ///（超时可能没停干净，UI 应提示）。
  static Future<RemoteStatus> remoteStop() async {
    final r = await SourinCore.callAsync('remote_stop');
    return RemoteStatus.fromJson(jmap(r) ?? {});
  }

  /// 换一个随机配对码
  static Future<RemoteStatus> remoteRefreshPin() async {
    final r = await SourinCore.callAsync('remote_refresh_pin');
    return RemoteStatus.fromJson(jmap(r) ?? {});
  }

  /// 设置/清除固定配对码（传空串 = 清除）
  ///
  /// # 与随机码重合会被拒绝
  ///
  /// 否则「换一个随机码」之后用户会以为固定码还有效，
  /// 实际两个码变成同一个了。
  static Future<RemoteStatus> remoteSetFixedPin(String pin) async {
    final r = await SourinCore.callAsync('remote_set_fixed_pin', {'pin': pin});
    return RemoteStatus.fromJson(jmap(r) ?? {});
  }

  /// 设置开机自启（只改偏好，不影响当前是否在跑）
  static Future<bool> remoteSetAutoStart(bool enabled) async {
    final r = await SourinCore.callAsync('remote_set_auto_start', {
      'enabled': enabled,
    });
    return r == true;
  }

  /// 读「开机是否自启」偏好
  static Future<bool> remoteAutoStart() async {
    final r = await SourinCore.callAsync('remote_auto_start');
    return r == true;
  }

  /// 上报本机播放状态给遥控服务（手机端据此显示"正在播什么"）
  static Future<void> remoteReportState(Map<String, dynamic> state) =>
      SourinCore.callAsync('remote_report_state', {'state': state});

  /// 取待执行的遥控命令（宿主轮询这个）
  static Future<List<Map<String, dynamic>>> remoteTakeCommands() async {
    final r = await SourinCore.callAsync('remote_take_commands');
    // 元素本身就是对象 → 用 jlist<Map<String, dynamic>> 直接透传
    return jlist<Map<String, dynamic>>(r, (m) => m);
  }

  /// 上报搜索结果给遥控服务（手机端显示）
  static Future<void> remoteSetSearch(Map<String, dynamic> payload) =>
      SourinCore.callAsync('remote_set_search', {'payload': payload});

  /// 上报首页数据给遥控服务（手机端显示）
  static Future<void> remoteSetHome(Map<String, dynamic> payload) =>
      SourinCore.callAsync('remote_set_home', {'payload': payload});

  /// 更新本机局域网遥控设备名称与设备类型（`tv` / `desktop` / `mobile`）
  static Future<RemoteStatus> remoteSetDeviceInfo({
    String? deviceName,
    String? deviceType,
  }) async {
    final r = await SourinCore.callAsync('remote_set_device_info', {
      if (deviceName != null && deviceName.trim().isNotEmpty)
        'deviceName': deviceName.trim(),
      if (deviceType != null && deviceType.trim().isNotEmpty)
        'deviceType': deviceType.trim(),
    });
    return RemoteStatus.fromJson(jmap(r));
  }

  /// 探测同局域网在线的 Sourin 设备列表（只读，不含 PIN）
  static Future<List<RemoteLanPeer>> remoteDiscoverPeers({
    int timeoutMs = 600,
  }) async {
    final r = await SourinCore.callAsync('remote_discover_peers', {
      'timeoutMs': timeoutMs,
    });
    return jlist<RemoteLanPeer>(r, RemoteLanPeer.fromJson);
  }

  // ═══════════════════════════════════════════════════════════════════
  //  Provider 导入 / 编辑（任务 R 追加）
  // ═══════════════════════════════════════════════════════════════════
  //
  // # 这一段为什么是**追加**在文件末尾
  //
  // 同一轮里有多个代理在改这个文件（内容源区块 / 备份面板 / 动画）。
  // 往中间插会和别人的 hunk 撞车，所以统一往末尾追加。
  //
  // # 先说清一件事：**六个命令的包装本来就都在**
  //
  // 审计把 `import_declarative_provider` / `install_http_provider` /
  // `get_provider_config` / `get_provider_order` 列为「缺口」，指的是
  // **UI 入口缺失**，不是包装缺失。逐个核对（避免重复造轮子）：
  // ```text
  // listProviders()             :97    ✓ 已有
  // getProviderOrder()          :103   ✓ 已有（返回 List<String>）
  // getProviderConfig()         :133   ✓ 已有（返回 Map<String,dynamic>?）
  // healthSweep()               :145   ✓ 已有
  // importDeclarativeProvider() :153   ✓ 已有
  // installHttpProvider()       :162   ✓ 已有（base_url + headers）
  // reloadPlugins()             :780   ✓ 已有
  // ```
  // 所以这里**只补一个真正缺的东西**：`PersistedProvider` 的**类型化模型**。
  //
  // # 为什么非要有这个模型（`getProviderConfig` 的返回不够用）
  //
  // `getProviderConfig` 返回裸 `Map<String,dynamic>?`，调用方要自己：
  // ```text
  // ① 判 kind（"declarative" / "http"）决定回填哪个表单
  // ② 声明式：jsonDecode 那串 json 才能 pretty 打印
  // ③ HTTP：headers 缺失时是 null 还是 {}（两种都会出现）
  // ```
  // 这三件事分散在 UI 里做，就是「重复的契约逻辑」——
  // 后端加第三种持久化形态时会改到一处、漏掉另一处。
  // 收进一个 `fromJson` 里，UI 只面对一个**封闭的** switch。

  /// ★ 读第三方源的**原始配置**（「编辑」回填表单用）
  ///
  /// 后端签名是 `Result<Option<PersistedProvider>, String>`，
  /// 返回 JSON null 表示**这个 id 不是第三方源**（内置源 / JS 插件）——
  /// 那是**正常情况不是错误**。
  ///
  /// ⚠️ 必须用 `jmapOrNull`：`jmap` 对 null 会抛
  ///    「期望对象，实际收到 Null」。这个坑本文件已踩过三次
  ///    （见 [getProgress] / [getSkipMarker] / [providerSession] 的注释）。
  static Future<ProviderImportSeed?> getProviderImportSeed(String id) async {
    final r = await SourinCore.callAsync('get_provider_config', {'id': id});
    final m = jmapOrNull(r);
    return m == null ? null : ProviderImportSeed.fromJson(m);
  }

  /// 读取持久化第三方源（TVBox / M3U 直播 / HTTP）的原始配置
  static Future<ProviderRawConfig?> getProviderRawConfig(String id) async {
    final r = await SourinCore.callAsync('get_provider_config', {'id': id});
    final m = jmapOrNull(r);
    return m == null ? null : ProviderRawConfig.fromJson(m);
  }

  /// 在线更新持久化第三方源（TVBox / M3U 直播）配置并保持原有启用态与顺序
  static Future<ProviderManifest> updateProviderConfig({
    required String id,
    String? name,
    String? api,
    String? url,
    String? ext,
    bool? searchable,
  }) async {
    final r = await SourinCore.callAsync('update_provider_config', {
      'id': id,
      if (name != null) 'name': name,
      if (api != null) 'api': api,
      if (url != null) 'url': url,
      if (ext != null) 'ext': ext,
      if (searchable != null) 'searchable': searchable,
    });
    _notifyProvidersChanged();
    return ProviderManifest.fromJson(jmap(r)!);
  }

  // ═══════════════════════════════════════════════════════════════════
  //  站点代理 —— 便捷读写（任务 P2 追加）
  // ═══════════════════════════════════════════════════════════════════
  //
  // # 为什么这里还要补东西（上面 8 个代理方法本来就有）
  //
  // 上面那 8 个（`listProxyConfigs` / `setProxyConfig` / …）**签名都是对的**，
  // 错的是它们依赖的 `models.dart::ProxyConfig` —— 那个类的字段
  // 是 `{enabled, url, username, hasPassword}`，而 Rust 是
  // `{mode, url, bypass, scope, username}`。于是：
  // ```text
  // 写：`enabled` 被 serde 静默丢弃 + `mode` 缺省 Direct
  //     → `uses_proxy()` false → **代理永远不生效且不报错**
  // 读：从不下发的 `enabled` 键 → UI 永远显示"未启用"
  // ```
  // `models.dart` 已按 Rust 修好（见那里的类文档）。
  //
  // 这一段的**唯一新增**是 [proxyConfigFor]：面板只需要"某一个源的配置"，
  // 而 `list_proxy_configs` 返回的是 `HashMap<providerId, ProxyConfig>`
  // （Rust 签名，不是"当前 provider 的配置"）。让每个调用方自己
  // `all[id]` + `ProxyConfig.fromJson`，就是又一份私有契约 ——
  // 收在这里，字段变更只改一处。
  //
  // ⚠️ 这一段是**追加**在类末尾的（不插进中间）：同一轮有多个代理
  //    在改这个文件，往中间插会和别人的 hunk 撞车。

  /// 读**某一个源**的代理配置
  ///
  /// # 为什么不是 `get_proxy_config`
  ///
  /// 因为**那个命令不存在** —— 原版与我们的 Rust 核心都只注册了
  /// `list_proxy_configs`（全量 Map）+ `set_proxy_config` +
  /// `clear_proxy_config`（见 `rust/sourin_core/src/ffi.rs:1372-1403`）。
  /// 调一个不存在的命令会抛「命令不存在」，所以这里老老实实读全量再取。
  ///
  /// 没配过（Map 里没有这个 id）→ 返回 `const ProxyConfig()`（= 直连），
  /// 这**不是错误**：Rust 的 `ProxyStore::all()` 只返回配过的项。
  ///
  /// ★ 走 [ProxyCache]（任务 AE）—— 26 张卡片各拉一次全量 Map
  ///   是原版那次「15 次 IPC」在我们这里的放大版，见类文档。
  static Future<ProxyConfig> proxyConfigFor(String provider) async {
    final all = await ProxyCache.configs();
    return all[provider] ?? const ProxyConfig();
  }

  /// 解析某个源**实际生效**的代理配置：
  /// - 传 [globalProxyProvider] 时返回全局代理自身；
  /// - 插件/视频源默认直连；仅当其 mode 为 [ProxyMode.global] 时继承全局代理连接配置并保留自身 scope。
  static Future<ProxyConfig> effectiveProxyConfigFor(String provider) async {
    final all = await ProxyCache.configs();
    if (provider == globalProxyProvider) {
      return all[globalProxyProvider] ?? const ProxyConfig();
    }
    final own = all[provider] ?? const ProxyConfig();
    if (own.mode != ProxyMode.global) return own;
    final global = all[globalProxyProvider] ?? const ProxyConfig();
    if (!global.isActive) return const ProxyConfig();
    return global.copyWith(scope: own.scope);
  }

  /// 读一个源的代理配置 **+ 密码标记**（面板一次拿全，少一次往返）
  ///
  /// ★ 两个读都走共享缓存（任务 AE）—— 这是**每张源卡片**都会调的那个，
  ///   所以它是"26 张卡片 × 3 次 IPC"里最主要的两个来源。
  static Future<ProxyConfig> proxyConfigWithPassword(String provider) async {
    final results = await Future.wait([
      proxyConfigFor(provider),
      ProxyCache.hasPassword(provider),
    ]);
    return (results[0] as ProxyConfig).copyWith(
      hasPassword: results[1] as bool,
    );
  }

  /// 只改模式（UI 上那三个 pill 就是调它）
  ///
  /// 保留其余字段 —— 用 [ProxyConfig.copyWith] 而不是整份重建，
  /// 避免"改模式时把地址/范围/用户名弄丢"。
  static Future<void> setProxyMode(String provider, ProxyMode mode) async {
    final cur = await proxyConfigFor(provider);
    await setProxyConfig(provider, cur.copyWith(mode: mode));
  }

  // ═══════════════════════════════════════════════════════════════════
  //  会话状态 —— 修正**返回类型写错**的包装（任务 P2 追加）
  // ═══════════════════════════════════════════════════════════════════
  //
  // # 这里补的是一个真 bug（与 bug ① 同类：**静默失效**）
  //
  // 曾经有一个签名写错的包装：
  // ```dart
  // static Future<Map<String, dynamic>?> providerSessionState(String provider)
  // ```
  // ★ 它已于任务 AF 删除（旧签名**永远拿不到正确结果**，见下面的链条）。
  //   当时不敢动是因为它在文件中间，同一轮有 3 个代理在改这个文件，
  //   往中间插会和别人的 hunk 撞车；AF 那一轮已确认**零生产调用者**
  //   （唯一调用者是 `lib/nullpath_probe.dart`，随探针一起删除），
  //   所以直接删掉，不再保留转发壳。
  //
  // 后端 `provider_session_state` 的真实返回类型是：
  // ```rust
  // Result<Option<SessionState>, String>
  // #[serde(rename_all = "snake_case")]
  // pub enum SessionState { NotRequired, Active, Expiring, Expired }
  // ```
  // 也就是**一个字符串**（`"active"` / `"not_required"` / `"expiring"` /
  // `"expired"`）或 `null`，**不是对象**。
  // 依据：`rust/sourin_core/src/provider.rs:383-395` +
  //      `commands_backup.rs:81-86` + `ffi.rs:1343-1351`。
  //
  // 后果链条（每一环都静默）：
  // ```text
  // ① jmapOrNull("active") 抛「期望对象，实际收到 String」
  // ② 调用方（登录面板）用 catchError 吞掉 → 拿到 null
  // ③ → _state 永远是 null → UI 永远显示「无需登录」
  // ④ → 连 `expired`（登录已失效）都不提示 —— 用户不知道要重新登录
  // ```
  // 而登录面板的"清除本机凭据"按钮**只在 `expired` 时显示**，
  // 所以那个按钮也是死的（用户想清掉坏凭据都点不到）。
  //
  // ⚠️ 教训：**返回类型写错**不会报编译错（调用方都在 catchError 里），
  //    它只会让功能静默失效。改包装时**必须对着 Rust 的签名核**，
  //    不能照着旧注释/旧用法猜。
  //
  // 为什么这里回传 `String?` 而不是解析成枚举：
  // `SessionState` 枚举定义在 `ui/widgets/provider_login_panel.dart`（UI 层），
  // core 层不该反向依赖 UI 层。core 只保证"把后端的原始值**不丢失**地
  // 交出去"，语义映射留给消费方。

  /// 会话状态（**正确的返回类型** —— `snake_case` 字符串或 null）
  ///
  /// ```text
  /// "active"        已登录且可用
  /// "expiring"      已登录但即将过期（宿主会尝试自动续期）
  /// "not_required"  该源不需要登录
  /// "expired"       登录已失效，**需要用户去设置页人工登录**
  /// null            源不存在（**不是错误** —— 原版如此）
  /// ```
  static Future<String?> providerSessionStateWire(String provider) async {
    final r = await SourinCore.callAsync('provider_session_state', {
      'provider': provider,
    });
    // 后端是 `Result<Option<SessionState>, String>` —— 原始值就是字符串
    return r is String ? r : null;
  }

  // ═══════════════════════════════════════════════════════════════════
  //  站点代理 —— **共享缓存**（任务 AE 追加）
  // ═══════════════════════════════════════════════════════════════════
  //
  // # 为什么必须有这一层（原版实测的教训，直接抄进注释）
  //
  // 原版 `SettingsView.vue:482-495` 的注释原文：
  // > ★ 代理配置的缓存（性能优化，Owner 报「操作卡顿」后加）
  // >
  // > 实测：一次 5 次切页的操作里 `has_proxy_password` 被调了 **15 次**
  // > （每次进设置页都要逐个源问一遍）。而这些数据**极少变化** ——
  // > 只在用户自己改代理设置时才会变。
  // >
  // > 做法：加载过一次就标记，之后进设置页直接用缓存；
  // > 用户改了代理设置时主动失效（见 `proxyDirty`）。
  //
  // # 我们这边的**放大倍数比原版更大**（这才是真缺口）
  //
  // 原版是「进设置页时，父组件对 N 个源各问一遍」→ 一次进页 N 次。
  // 而我们把代理面板**嵌进了每个源卡片**（照原版 `ProviderProxy` 的设计），
  // 于是**每个 `ProxyPanel` 各自**在 `initState` 里拉一次：
  // ```text
  // 每张卡片  → proxyConfigWithPassword() → listProxyConfigs()   ← 全量 Map！
  //                                     → hasProxyPassword()
  //          → systemProxyHint()
  // ```
  // 本机 26 个源 ⇒ **一次进设置页 26 × (1 全量 + 1 密码 + 1 系统提示)**
  // = 78 次 IPC，而且其中 26 次是把**同一份全量 Map** 拉了 26 遍。
  //
  // 所以三样东西都收进 [ProxyCache] 那个**进程级共享缓存**：
  // ```text
  // · configs    list_proxy_configs   —— 全量 Map，一次拉够所有卡片用
  // · hasPw      has_proxy_password   —— 逐源，但**只问一次**
  // · sysHint    system_proxy_hint    —— 全局唯一值，问一次就够
  // ```
  //
  // # 失效（与原版 `proxyLoaded = false` 同语义）
  //
  // ```text
  // ProxyCache.invalidate()          任何写操作后调（set / clear / setPassword）
  // ProxyCache.invalidatePassword(id) 只改了某个源的密码标记
  // ```
  // ⚠️ **写路径必须主动失效** —— 原版注释里那句「用户改了代理设置时
  //    主动失效」就是这个意思。漏掉的话用户改完密码再进来看到的是旧值。
  //
  // # 为什么状态放在 [ProxyCache] 而不是这里的私有字段
  //
  // 一是**本轮多个代理在改这个文件**，新增的类冲突面最小；
  // 二是**可测**：缓存有没有生效只能靠"底层命令被调了几次"证明，
  // 计数器需要从测试里读得到（见 `ProxyCache.configFetches`）。
  //
  // ⚠️ 缓存的是**后端状态**，与"哪个页面在看"无关 —— 所以放 core 层。
  //    放 UI 层的话设置页与播放页各存一份，改一处漏一处，
  //    正是当初那个 `ProxyConfig` 双模型 bug 的形态。

  /// 全量代理配置 —— 走共享缓存（**不再每次 IPC 拉全量**）
  static Future<Map<String, ProxyConfig>> listProxyConfigsCached() =>
      ProxyCache.configs();

  /// 是否已存代理密码 —— 走共享缓存
  static Future<bool> hasProxyPasswordCached(String provider) =>
      ProxyCache.hasPassword(provider);

  /// 系统代理提示 —— 走共享缓存（全局唯一值）
  static Future<String?> systemProxyHintCached() => ProxyCache.systemHint();

  /// ★ 代理缓存失效（**任何写操作后都必须调**）
  ///
  /// 对应原版 `invalidateProxy()`：
  /// ```ts
  /// let proxyLoaded = false;
  /// function invalidateProxy() { proxyLoaded = false; }
  /// ```
  static void invalidateProxyCache() => ProxyCache.invalidate();
}

/// 站点代理的**进程级共享缓存**（任务 AE）
///
/// # 为什么单独一个类（而不是 `SourinApi` 的私有字段）
///
/// ```text
/// ① 冲突面 —— `sourin_api.dart` 本轮有多个代理在改，
///    新增一个类不会和别人往中间插的 hunk 撞车
/// ② 可测   —— 「有没有缓存」只能靠**底层命令的调用次数**证明，
///    计数器必须能从测试里读到
/// ```
///
/// # ★ 为什么必须有计数器（本轮 5 次「断言在错误范围上跑」的教训）
///
/// ```text
/// ✗ 断言「调两次 proxyConfigFor 都拿到配置」 → **恒真**，缓存坏了也过
/// ✓ 断言「底层 list_proxy_configs 只被调了 1 次」 → 真的能抓到没缓存
/// ```
/// 所以 [configFetches] / [passwordFetches] / [sysHintFetches] 是
/// **公开的**，单测直接断言它们。
///
/// ⚠️ 只在**单 isolate** 下正确（本应用如此：FFI 调用都在主 isolate）。
class ProxyCache {
  ProxyCache._();

  static final _revision = ValueNotifier<int>(0);
  static ValueListenable<int> get revision => _revision;
  static Object? _pendingNotification;
  static int _configEpoch = 0;

  /// 底层 `list_proxy_configs` 真正被调用的次数（**测试探针**）
  static int configFetches = 0;

  /// 底层 `has_proxy_password` 真正被调用的次数（**测试探针**）
  static int passwordFetches = 0;

  /// 底层 `system_proxy_hint` 真正被调用的次数（**测试探针**）
  static int sysHintFetches = 0;

  static Map<String, ProxyConfig>? _configs;
  static final Map<String, bool> _hasPw = {};
  static String? _sysHint;
  static bool _sysHintLoaded = false;

  /*
   * ── ★ 可注入的取值函数（**测试接缝**）──
   *
   * # 为什么需要它（本轮「断言在错误范围上跑」的第 6 种形态）
   *
   * 「缓存有没有生效」的硬判据是**底层被调了几次**。但如果缓存直接
   * 写死调 `SourinApi.listProxyConfigs()`，那在 `flutter test` 里
   * **根本跑不起来**（没有 `sourin_core.dll`）—— 于是只能退化成
   * 「断言计数器这个字段存在」，那是**恒真**的废断言。
   *
   * 把取值函数做成可替换的，测试就能：
   * ```text
   * ① 塞一个假的 fetcher（返回固定值 + 自己计数）
   * ② 连调 3 次 configs()
   * ③ 断言假 fetcher 只被调了 **1** 次   ← 这才是真的在测缓存
   * ```
   *
   * ⚠️ 生产路径**永远**是默认值（真 `SourinApi` 调用）——
   *    只有测试会替换它，且必须用 [reset] 还原。
   */
  static Future<Map<String, ProxyConfig>> Function() _fetchConfigs =
      SourinApi.listProxyConfigs;

  static Future<bool> Function(String) _fetchHasPassword =
      SourinApi.hasProxyPassword;

  static Future<String?> Function() _fetchSysHint = SourinApi.systemProxyHint;

  /// 替换三个取值函数（**只给测试用**）
  ///
  /// 传 null 的项保持默认实现。
  static void overrideFetchers({
    Future<Map<String, ProxyConfig>> Function()? configs,
    Future<bool> Function(String)? hasPassword,
    Future<String?> Function()? sysHint,
  }) {
    _fetchConfigs = configs ?? SourinApi.listProxyConfigs;
    _fetchHasPassword = hasPassword ?? SourinApi.hasProxyPassword;
    _fetchSysHint = sysHint ?? SourinApi.systemProxyHint;
  }

  /// 清空缓存**并归零计数**（每个用例开始前调，避免用例互相污染）
  static void reset() {
    _configEpoch++;
    _pendingNotification = null;
    _configs = null;
    _hasPw.clear();
    _sysHint = null;
    _sysHintLoaded = false;
    configFetches = 0;
    passwordFetches = 0;
    sysHintFetches = 0;
    _fetchConfigs = SourinApi.listProxyConfigs;
    _fetchHasPassword = SourinApi.hasProxyPassword;
    _fetchSysHint = SourinApi.systemProxyHint;
  }

  /// 全量配置（缓存命中时**不产生 IPC**）
  static Future<Map<String, ProxyConfig>> configs() async {
    final hit = _configs;
    if (hit != null) return hit;
    final epoch = _configEpoch;
    configFetches++;
    final v = await _fetchConfigs();
    if (epoch == _configEpoch) _configs = v;
    return v;
  }

  /// 某个源是否已存密码（缓存命中时**不产生 IPC**）
  static Future<bool> hasPassword(String provider) async {
    final hit = _hasPw[provider];
    if (hit != null) return hit;
    passwordFetches++;
    final v = await _fetchHasPassword(provider);
    _hasPw[provider] = v;
    return v;
  }

  /// 系统代理提示（全局唯一值 —— 问一次就够）
  static Future<String?> systemHint() async {
    if (_sysHintLoaded) return _sysHint;
    sysHintFetches++;
    final v = await _fetchSysHint();
    _sysHint = v;
    _sysHintLoaded = true;
    return v;
  }

  /// 写操作后失效（原版 `invalidateProxy()` 的等价物）
  static void invalidate() {
    _configEpoch++;
    _configs = null;
    _hasPw.clear();
    _sysHint = null;
    _sysHintLoaded = false;
    // Several writes can finish together. Notify mounted summaries once,
    // outside the caller's build stack, after the shared cache is cleared.
    if (_pendingNotification != null) return;
    final pending = Object();
    _pendingNotification = pending;
    scheduleMicrotask(() {
      if (!identical(_pendingNotification, pending)) return;
      _pendingNotification = null;
      _revision.value++;
    });
  }

  /// 只失效某个源的密码标记（改密码后调 —— 不必把全量配置也丢掉）
  static void invalidatePassword(String provider) => _hasPw.remove(provider);

  /// 只失效系统提示
  static void invalidateSystemHint() {
    _sysHint = null;
    _sysHintLoaded = false;
  }
}

/// ★ 一份「可编辑的第三方源原始配置」（对应 Rust 的 `PersistedProvider`）
///
/// # 为什么只有两种形态
///
/// ```text
/// Declarative { id, json }                  ← 存原始 JSON 描述
/// Http        { id, base_url, headers }     ← 存基址与自定义头
/// ```
/// 后端注释解释了为什么**存原始配置而不是实例**：
/// > 声明式源存原始 JSON、HTTP 源存 base URL，启动时**重新构造**。
/// > 这样上游改了契约/数据格式，重启即生效。
///
/// 这正是「编辑」能实现的前提 —— 原始配置在，就能回填给用户改。
///
/// # ⚠️ `headers` 可能含凭据
///
/// 后端注释明确写着：
/// > HTTP 源的 `headers` 可能含 `Authorization` 之类的凭据……
/// > 调用方必须只在设置页展示，**不得写入日志或上报**。
///
/// 所以这个类**故意不实现 `toString()`**（Dart 默认的 `toString` 是
/// `Instance of ...`，不会漏字段）—— 防止有人顺手 `print(seed)`
/// 把令牌打进日志。
class ProviderImportSeed {
  const ProviderImportSeed({
    required this.kind,
    required this.id,
    this.json,
    this.baseUrl,
    this.headers = const {},
  });

  /// `declarative` 或 `http`（后端 `#[serde(tag = "kind")]`）
  final String kind;

  final String id;

  /// 声明式源的原始 JSON **文本**（未解析 —— 回填时要先 pretty 再显示）
  final String? json;

  /// HTTP 源的基址
  final String? baseUrl;

  /// HTTP 源的自定义请求头（后端 `#[serde(default)]`，缺失时是空 Map）
  final Map<String, String> headers;

  bool get isDeclarative => kind == 'declarative';
  bool get isHttp => kind == 'http';

  /// 解析后端返回。**kind 不认识时返回 null** ——
  ///
  /// 为什么要正向列举而不是"默认当成声明式"：
  /// 后端将来加了第三种形态时，误当成声明式会让用户看到一个
  /// 空白的 JSON 编辑框，点保存就把原源覆盖成一个坏配置。
  /// 返回 null → UI 不给「编辑」按钮，是**安全**的失败方式。
  static ProviderImportSeed? fromJson(Map<String, dynamic> j) {
    final kind = j['kind'];
    final id = j['id'];
    if (kind is! String || id is! String) return null;

    switch (kind) {
      case 'declarative':
        final json = j['json'];
        if (json is! String) return null;
        return ProviderImportSeed(kind: kind, id: id, json: json);

      case 'http':
        final base = j['base_url'];
        if (base is! String) return null;
        final raw = j['headers'];
        return ProviderImportSeed(
          kind: kind,
          id: id,
          baseUrl: base,
          headers: raw is Map
              ? raw.map((k, v) => MapEntry('$k', '$v'))
              : const {},
        );

      default:
        return null;
    }
  }
}

/// 持久化第三方源的完整原始配置（支持 tvbox、m3u_live、http）
///
/// 不重写 toString()，避免 ext 或 headers 中的凭据进入调试日志。
class ProviderRawConfig {
  const ProviderRawConfig({
    required this.kind,
    required this.id,
    this.name = '',
    this.api = '',
    this.url = '',
    this.ext,
    this.searchable = true,
    this.parsers = const <String>[],
    this.baseUrl,
    this.headers = const <String, String>{},
  });

  final String kind;
  final String id;
  final String name;
  final String api;
  final String url;
  final String? ext;
  final bool searchable;
  final List<String> parsers;
  final String? baseUrl;
  final Map<String, String> headers;

  bool get isTvbox => kind == 'tvbox';
  bool get isM3uLive => kind == 'm3u_live';
  bool get isHttp => kind == 'http';

  static ProviderRawConfig? fromJson(Map<String, dynamic> j) {
    final kind = j['kind'];
    final id = j['id'];
    if (kind is! String || id is! String || id.isEmpty) return null;
    switch (kind) {
      case 'tvbox':
        final rawSearchable = j['searchable'];
        final searchable = switch (rawSearchable) {
          final num n => n.toInt() == 1,
          final bool b => b,
          _ => true,
        };
        final rawParsers = j['parsers'];
        return ProviderRawConfig(
          kind: kind,
          id: id,
          name: j['name'] is String ? j['name'] as String : '',
          api: j['api'] is String ? j['api'] as String : '',
          ext: j['ext'] is String ? j['ext'] as String : null,
          searchable: searchable,
          parsers: rawParsers is List
              ? rawParsers.whereType<String>().toList(growable: false)
              : const <String>[],
        );
      case 'm3u_live':
        return ProviderRawConfig(
          kind: kind,
          id: id,
          name: j['name'] is String ? j['name'] as String : '',
          url: j['url'] is String ? j['url'] as String : '',
        );
      case 'http':
        final rawHeaders = j['headers'];
        return ProviderRawConfig(
          kind: kind,
          id: id,
          baseUrl: j['base_url'] is String ? j['base_url'] as String : null,
          headers: rawHeaders is Map
              ? rawHeaders.map((k, v) => MapEntry('$k', '$v'))
              : const <String, String>{},
        );
      default:
        return null;
    }
  }
}

// ═══════════════════════════════════════════════════════════════════════
//  TVBox 配置导入的数据模型（task-5）
// ═══════════════════════════════════════════════════════════════════════
//
// 权威定义在 Rust 侧：`rust/sourin_core/src/tvbox.rs::import_tvbox_config`
// 返回的 `serde_json::Value`：
// ```text
// { totalSites, imported: [...], skipped: [...], lives: [...] }
// ```
// ⚠️ Rust 侧用 `serde_json::json!` **手写字段名**（camelCase），
//    不是 derive 出来的 —— 所以两边对不上时**编译期发现不了**，
//    只能靠这里的解析 + 单测/实机覆盖。

// ═══════════════════════════════════════════════════════════════════════
//  TVBox「本次可用、但重启后需重新导入」的**共用文案**（唯一来源）
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么这条文案必须共用（而不是两处各写一遍）
// ```text
// 它有两个消费者，走的是**两个不同入口**：
//   ① 首次导入结果面板 —— provider_import_dialog.dart / TvboxImportResultView
//   ② 订阅应用更新结果面板 —— tvbox_source_panel.dart / TvboxUpdateResultView
// 各写一遍的必然结局：一处说「重启后需要重新导入」、另一处说「重启会丢」，
// 用户在两个入口看到两种说法，会以为是**两件不同的事**。
// （同款理由见 rust 侧 `csp::unimplemented_reason`：文案漂移不是排版问题，
//   而是让用户对同一件事建立两套预期。）
// ⇒ 措辞只在这里出现；改一句话只改这一处。
// ```

/// 逐源后缀（列表行尾的短标记）
const String kTvboxUnpersistedRowSuffix = '（重启后需重新导入）';

/// 副提示：**会发生什么 + 怎么恢复 + 原件不动**（三件事缺一不可）
const String kTvboxUnpersistedHint = '这些源的数据没有随程序保存；重新导入同一份配置即可恢复，配置文件本身不会被改动。';

/// 警示标题 —— 必须**点名**（用户要靠名字判断"是不是我正在用的那个源"）
String tvboxUnpersistedWarningText(List<String> names) =>
    '⚠ 以下源本次可用，但重启后需要重新导入：${names.join('、')}';

/// 关窗后的提示后缀（导入路径的 toast 用；更新路径没有 toast，只有面板）
String tvboxUnpersistedToastSuffix(int count) => '，其中 $count 个重启后需重新导入';

/// 从一批「远端站」里挑出**本次可用但不会落盘**的名字（订阅更新路径用）
///
/// ⚠️ 空名字不进清单：清单是给用户看的，混进 `''` 会变成「甲乙、、丙」。
List<String> tvboxUnpersistedNames(Iterable<TvboxRemoteSite> sites) => <String>[
  for (final s in sites)
    if (!s.persisted && s.name.trim().isNotEmpty) s.name,
];

/// 导入成功的一个源
class TvboxImportedSource {
  const TvboxImportedSource({
    required this.id,
    required this.name,
    required this.api,
    this.categories = 0,
    this.total = 0,
    this.persisted = true,
    this.kindTag = '',
    this.probeFailed,
    this.reusedExisting = false,
  });

  final String id;
  final String name;

  /// 探测成功后固化的接口地址（**已去掉 query 段**，见 Rust `normalize_api_url`）
  final String api;

  /// 探到的分类数
  final int categories;

  /// 探到的影片总数（后端给的 `total`，可能为 0）
  final int total;

  /// ★ 这个源**重启后还在不在**（Rust 侧 `"persisted"`）
  ///
  /// # 为什么必须有这一位（2026-10-25，第 19 项 P2 修复）
  /// ```text
  /// TVBox 里 `type:3 + api:"csp_Bili"` 的源，由 Rust 重写实现（不嵌 JVM）。
  /// 但 `PersistedProvider::Tvbox` 没有 `ext` 字段、restore 也只建苹果CMS，
  /// 所以这一批**本次可用、重启后消失**（见 rust/sourin_core/src/tvbox.rs 的长注释）。
  ///
  /// 改前：Rust 已经诚实吐了 `"persisted": false`，而这里**根本不解析**
  ///       ⇒ 界面只会说「已导入 N 个源」⇒ 用户重启后找不到源，
  ///       且没有任何解释。那是本仓明令禁止的「不告知」。
  /// ```
  /// ⚠️ **缺字段按 `true` 兼容旧核心**：老 dll 没有这个键，那时所有源
  ///    确实都是落盘的（csp 分支还没实现），按 true 才是当时的真话。
  final bool persisted;

  /// Rust 侧给的来源标记（`"csp"` / `"appleCms"` / 缺省空串）
  ///
  /// 只用于界面提示与排查，**不参与任何逻辑判断** —— 逻辑一律看 [persisted]。
  final String kindTag;

  /// 已加入源列表但探测失败。零分类也可能是正常结果。
  final String? probeFailed;
  final bool reusedExisting;
  bool get hasProbeFailure => probeFailed?.trim().isNotEmpty ?? false;

  factory TvboxImportedSource.fromJson(Map<String, dynamic> j) =>
      TvboxImportedSource(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        api: j['api'] as String? ?? '',
        categories: (j['categories'] as num?)?.toInt() ?? 0,
        total: (j['total'] as num?)?.toInt() ?? 0,
        // ⚠️ 用 `is bool` 而不是 `as bool?`：字段是字符串/数字时后者抛类型错误，
        //    把整份导入结果解析打挂（与下面 liveImported 同一类坑）。
        persisted: j['persisted'] is bool ? j['persisted'] as bool : true,
        kindTag: j['kindTag'] as String? ?? '',
        probeFailed: j['probeFailed'] is String ? j['probeFailed'] as String : null,
        reusedExisting: j['reusedExisting'] is bool
            ? j['reusedExisting'] as bool
            : false,
      );
}

/// 被跳过的 site
class TvboxSkippedSite {
  const TvboxSkippedSite({
    required this.name,
    this.type,
    this.stage = '',
    this.reason = '',
  });

  final String name;

  /// 配置里的 `type`（type0/1/3/4，可能缺失 → null）
  final int? type;

  /// `type` = 类型就不支持，没发请求；`probe` = 发了探测请求但失败
  final String stage;

  final String reason;

  factory TvboxSkippedSite.fromJson(Map<String, dynamic> j) => TvboxSkippedSite(
    name: j['name'] as String? ?? '',
    type: (j['type'] as num?)?.toInt(),
    stage: j['stage'] as String? ?? '',
    reason: j['reason'] as String? ?? '',
  );
}

/// 配置里的直播源（**本版本不导入**，只如实回报）
class TvboxLiveSource {
  const TvboxLiveSource({required this.name, required this.url});

  final String name;
  final String url;

  factory TvboxLiveSource.fromJson(Map<String, dynamic> j) => TvboxLiveSource(
    name: j['name'] as String? ?? '',
    url: j['url'] as String? ?? '',
  );
}

class TvboxToolEntry {
  const TvboxToolEntry({required this.name, required this.action});

  final String name;
  final String action;

  bool get opensPushLink => action == 'pushLink';

  static List<TvboxToolEntry> supportedFromJson(Object? raw) => raw is List
      ? jlist(raw, TvboxToolEntry.fromJson)
          .where((tool) => tool.opensPushLink)
          .toList(growable: false)
      : const [];

  factory TvboxToolEntry.fromJson(Map<String, dynamic> json) => TvboxToolEntry(
    name: json['name'] as String? ?? '',
    action: json['action'] as String? ?? '',
  );
}

/// TVBox 配置导入的结果
///
/// # ★ 为什么要把 skipped / lives 一路带到 UI
///
/// TVBox 配置里 site 的 `type` 有 0/1/3/4 等好几种，其中**只有 type1
/// （苹果 CMS）**能在本机跑 —— type3 要 Java JAR / drpy 引擎，type0/4
/// 是别的协议。另一个常见情况是探测请求本身失败（站点挂了 / 被墙）。
///
/// 如果我们只显示"导入成功 N 个"，用户会以为「我这份配置就该有这么多源」，
/// 永远不知道自己少了什么、为什么少。所以三份清单**全部**回传，
/// 界面逐条列出原因。
class TvboxImportResult {
  const TvboxImportResult({
    this.totalSites = 0,
    this.imported = const [],
    this.skipped = const [],
    this.tools = const [],
    this.lives = const [],
    this.liveImportedCount = 0,
    this.multiRepo = false,
    this.repos = const [],
    this.notPersisted = const [],
  });

  /// 配置里 `sites` 数组的长度
  final int totalSites;

  final List<TvboxImportedSource> imported;
  final List<TvboxSkippedSite> skipped;
  final List<TvboxToolEntry> tools;
  final List<TvboxLiveSource> lives;

  /// **实际导入成功**的直播源个数（`liveImported` 的长度）
  ///
  /// 与 `lives`（配置里识别到的）不是一回事：`lives` 是"配置里有几个"，
  /// 这个才是"真正注册成直播源、重启后还在"的个数。
  /// UI 必须用这个数说"已导入 N 个"，不能用 `lives.length` ——
  /// 后者会让人以为识别到就等于能用。
  final int liveImportedCount;

  /// ★ 这是一份**多仓**配置（只有 `urls`，没有 `sites`）
  ///
  /// task-12 之前这种情况直接抛错误（把子仓清单塞进错误文案里）；
  /// 现在改成结构化返回 —— 界面据此列出子仓，用户点一个就能继续。
  ///
  /// ⚠️ 多仓本身**不会**产出任何源（`imported` 必为空）：
  ///    后端没有"把多仓展开成一份配置"的能力，就不假装有。
  final bool multiRepo;

  /// 多仓配置里的子仓清单（`multiRepo` 为 true 时才有）
  final List<TvboxSubRepo> repos;

  /// ★ **本次可用、但重启后需要重新导入**的源名（Rust 侧 `"notPersisted"`）
  ///
  /// # 这条清单存在的唯一理由：不骗人
  /// ```text
  /// csp 源（`api: "csp_Bili"`）目前不落盘（原因见 TVBox 侧的注释）。
  /// 若界面只说「已导入 2 个源」，用户下次启动会以为源被自己弄丢了。
  /// ⇒ Rust 每次导入都吐这份清单，界面必须**逐名列出来**并说明要重新导入。
  /// ```
  ///
  /// ⚠️ 没有这个键（旧核心）⇒ 空列表 = 「没有这种源」，与事实一致。
  final List<String> notPersisted;

  /// 有没有「重启后要重新导入」的源（界面据此决定要不要画警示）
  bool get hasNotPersisted => notPersisted.isNotEmpty;

  factory TvboxImportResult.fromJson(Map<String, dynamic> j) =>
      TvboxImportResult(
        totalSites: (j['totalSites'] as num?)?.toInt() ?? 0,
        imported: _listOf(j['imported'], TvboxImportedSource.fromJson),
        skipped: _listOf(j['skipped'], TvboxSkippedSite.fromJson),
        tools: TvboxToolEntry.supportedFromJson(j['tools']),
        lives: _listOf(j['lives'], TvboxLiveSource.fromJson),
        // ★ 用 `is List` 而不是 `as List?`：后者在字段是字符串时会**抛类型错误**，
        //   把整个导入结果解析打挂（实测被 zz_t1035 抓到）。缺字段/类型异常都退化为 0。
        liveImportedCount: j['liveImported'] is List
            ? (j['liveImported'] as List).length
            : 0,
        multiRepo: j['multiRepo'] == true,
        repos: _listOf(j['repos'], TvboxSubRepo.fromJson),
        notPersisted: _stringsOf(j['notPersisted']),
      );

  static List<T> _listOf<T>(Object? raw, T Function(Map<String, dynamic>) f) =>
      raw is List
      ? raw
            .whereType<Map>()
            .map((e) => f(e.cast<String, dynamic>()))
            .toList(growable: false)
      : const [];

  /// 只收**非空字符串**：Rust 侧是 `Vec<String>`，但旧版本/将来改动可能
  /// 出现 null 或非字符串 —— 那种情况退化成"没有这一项"，而不是把整份
  /// 结果解析打挂（同 `_listOf` 的纪律）。
  static List<String> _stringsOf(Object? raw) => raw is List
      ? raw
            .whereType<String>()
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList(growable: false)
      : const [];
}

/// 多仓配置里的一个子仓（task-12）
///
/// 多仓配置长这样：`{"urls":[{"name":"子仓甲","url":"..."}]}` ——
/// 它本身没有 `sites`，所以**不能直接导入**。界面把这份清单列出来，
/// 用户点一个就把它的地址填回输入框，再导一次即可。
class TvboxSubRepo {
  const TvboxSubRepo({required this.name, required this.url});

  final String name;
  final String url;

  factory TvboxSubRepo.fromJson(Map<String, dynamic> j) => TvboxSubRepo(
    name: (j['name'] as String?)?.trim() ?? '',
    url: (j['url'] as String?)?.trim() ?? '',
  );

  /// 界面直接显示用（名字缺了就显示地址）
  String get label => name.isEmpty ? url : '$name（$url）';
}

// ═══════════════════════════════════════════════════════════════════════
//  TVBox「订阅链接 / 检测更新」的数据模型（task-12）
// ═══════════════════════════════════════════════════════════════════════
//
// 权威定义在 Rust 侧 `rust/sourin_core/src/tvbox.rs`：
// ```text
// TvboxSourceMeta  订阅来源 sidecar（data_dir/tvbox-sources.json）
// SiteDiff         diff_sites 的返回值（added/removed/changed/unchanged）
// ```
// Rust 侧全部用 `#[serde(rename_all = "camelCase")]` —— 与插件那套
// （snake_case）**不一样**，别照着插件抄字段名。

/// 一个 TVBox 源 + 它的订阅来源信息
class TvboxSourceInfo {
  const TvboxSourceInfo({
    required this.id,
    required this.name,
    required this.api,
    this.sourceUrl,
    this.needsSource = true,
    this.siteKey = '',
    this.installedAt = 0,
    this.lastUpdateAt = 0,
    this.lastUpdateOk = false,
    this.lastUpdateError,
  });

  final String id;
  final String name;
  final String api;

  /// 当初导入它的配置链接（null = 贴文本导入的，查不了更新）
  final String? sourceUrl;

  /// ★ 界面据此决定**要不要显示**「检测更新」按钮
  ///
  /// true → 不显示按钮，只如实说明「无订阅链接」（不是"已是最新"）
  final bool needsSource;

  /// 站点在配置 `sites[]` 里的 key（更新对比时用来认出"还是同一个站"）
  final String siteKey;

  /// Unix 秒（0 = 未知）
  final int installedAt;

  /// ★ 上次订阅更新的时间（Unix 秒；0 = 从未更新 —— 界面据此显示「从未更新」）
  final int lastUpdateAt;

  /// 上次更新是否成功（`lastUpdateAt > 0 && !lastUpdateOk` = 上次失败）
  final bool lastUpdateOk;

  /// 上次失败的原因（成功 / 从未更新为 null）
  final String? lastUpdateError;

  factory TvboxSourceInfo.fromJson(Map<String, dynamic> j) => TvboxSourceInfo(
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? '',
    api: j['api'] as String? ?? '',
    sourceUrl: (j['sourceUrl'] as String?)?.trim().isEmpty ?? true
        ? null
        : (j['sourceUrl'] as String).trim(),
    needsSource: j['needsSource'] != false,
    siteKey: j['siteKey'] as String? ?? '',
    installedAt: (j['installedAt'] as num?)?.toInt() ?? 0,
    lastUpdateAt: (j['lastUpdateAt'] as num?)?.toInt() ?? 0,
    lastUpdateOk: j['lastUpdateOk'] == true,
    lastUpdateError: (j['lastUpdateError'] as String?)?.trim().isEmpty ?? true
        ? null
        : (j['lastUpdateError'] as String).trim(),
  );
}

/// 一条「上次启动没能恢复的源」
///
/// 字段与 Rust 侧 `persist::RestoreFailure` **逐字对应**（`id` / `api` / `reason`）。
/// `reason` 是**实现层的原文**（例如「csp_X 尚未实现」），Dart 侧只展示、不改写 ——
/// 「尚未实现」和「网络失败」是两件事，用户据此决定该等版本还是重试。
class RestoreFailure {
  const RestoreFailure({
    required this.id,
    required this.api,
    required this.reason,
  });

  factory RestoreFailure.fromJson(Map<String, dynamic> j) {
    final api = (j['api'] ?? '').toString();
    final name = (j['name'] ?? '').toString();
    return RestoreFailure(
      id: (j['id'] ?? '').toString(),
      api: api.isNotEmpty ? api : name,
      reason: (j['reason'] ?? '').toString(),
    );
  }

  final String id;
  final String api;
  final String reason;

  /// 给用户看的名字：优先 `api`，没有就退回 id。
  String get displayName => api.isNotEmpty ? api : id;
}

/// [SourinApi.listTvboxSources] 的返回
class TvboxSourceList {
  const TvboxSourceList({
    this.sources = const [],
    this.total = 0,
    this.withSource = 0,
    this.aggregate,
  });

  final List<TvboxSourceInfo> sources;

  /// 全部 TVBox 源数
  final int total;

  /// 其中**有订阅链接**的个数（= 能检测更新的个数）
  final int withSource;

  /// ★ T5：聚合源（`tvbox_agg`）的上次更新（Rust 侧顶层 `aggregate` 字段）
  ///
  /// # 为什么单独一个字段，而不是塞进 [sources]
  /// ```text
  /// 卡片上的「检测更新」按钮判据是"这个 id 在 sources 里出现过"。
  /// tvbox_agg 是 Rust **内置** provider（不在 third_party 里），
  /// update_tvbox_source 认不出它 ⇒ 塞进 sources 会让它多出一个
  /// 点了必然报「没有找到 TVBox 源 tvbox_agg」的按钮。
  /// ⇒ 它是**附加信息**，不是一条源。
  /// ```
  ///
  /// null = 后端没给（旧核心）⇒ 调用方按「没有聚合信息」处理。
  final TvboxSourceInfo? aggregate;

  factory TvboxSourceList.fromJson(Map<String, dynamic> j) => TvboxSourceList(
    sources: jlist(j['sources'], TvboxSourceInfo.fromJson),
    total: (j['total'] as num?)?.toInt() ?? 0,
    withSource: (j['withSource'] as num?)?.toInt() ?? 0,
    aggregate: j['aggregate'] is Map
        ? TvboxSourceInfo.fromJson(
            Map<String, dynamic>.from(j['aggregate'] as Map),
          )
        : null,
  );

  /// 没有链接的源（界面如实说明"查不了"的那些）
  List<TvboxSourceInfo> get withoutSource =>
      sources.where((s) => s.needsSource).toList(growable: false);
}

/// TVBox 订阅自动更新配置（[SourinApi.tvboxUpdateScheduleGet] / Set 的返回）
///
/// 权威定义在 Rust 侧 `tvbox.rs::TvboxUpdateSchedule`（camelCase 一致）。
/// 默认（没有配置文件）= 开 + 24h；`intervalSecs <= 0` 由 Rust 侧按「关」收口。
class TvboxUpdateSchedule {
  const TvboxUpdateSchedule({this.enabled = true, this.intervalSecs = 86400});

  final bool enabled;
  final int intervalSecs;

  factory TvboxUpdateSchedule.fromJson(Map<String, dynamic> j) =>
      TvboxUpdateSchedule(
        enabled: j['enabled'] != false,
        intervalSecs: (j['intervalSecs'] as num?)?.toInt() ?? 86400,
      );
}

/// 一条**新增**的远端站点（本地还没有）
class TvboxRemoteSite {
  const TvboxRemoteSite({
    this.id = '',
    this.key = '',
    this.name = '',
    this.api = '',
    this.persisted = true,
    this.kindTag = '',
    this.reason,
    this.probeFailed,
    this.reusedExisting = false,
  });

  /// Applied update rows carry the actual local identity; remote-only rows do not.
  final String id;
  final String key;
  final String name;
  final String api;

  /// ★ 这个源**重启后还在不在**（Rust 侧 `update_tvbox_source` 的
  /// `added` / `changed` 行里有 `"persisted": job.csp.is_none()`）
  ///
  /// # 为什么订阅更新这条路也要这一位（2026-10-25，第 19 项 P2 第二次）
  /// ```text
  /// 首次导入那条路已经会提示「重启后需重新导入」；
  /// 但订阅「检测更新 → 应用更新」这条路**也能新增 csp 源**（远端配置里多了一条
  /// csp_Bili），而那些源同样不落盘（原因见 rust/sourin_core/src/tvbox.rs）。
  /// ⇒ 只在导入路径提示 = 换个入口又变成「不告知」。
  /// ```
  /// ⚠️ **缺字段按 `true` 兼容旧核心**（老 dll 这条路上没有这个键，
  ///    那时确实都是落盘的；按 false 才是说谎）。
  final bool persisted;

  /// 来源标记（`"csp"` / `"appleCms"` / 缺省空串）
  ///
  /// ⚠️ Rust 的**更新**响应目前只给 `persisted`、没有 `kindTag`；
  ///    这里照样容错解析，将来补上时不用再改 Dart。
  final String kindTag;

  /// Failed updates retain the old source; accepted configurations may still
  /// fail their availability probe. Neither outcome means the source is ready.
  final String? reason;
  final String? probeFailed;
  final bool reusedExisting;

  factory TvboxRemoteSite.fromJson(Map<String, dynamic> j) => TvboxRemoteSite(
    id: j['id'] as String? ?? '',
    key: j['key'] as String? ?? '',
    name: j['name'] as String? ?? '',
    api: j['api'] as String? ?? '',
    // ⚠️ 同 TvboxImportedSource：`is bool` 容错，非 bool 不当 true 处理会抛
    persisted: j['persisted'] is bool ? j['persisted'] as bool : true,
    kindTag: j['kindTag'] as String? ?? '',
    reason: j['reason'] as String?,
    probeFailed: j['probeFailed'] as String?,
    reusedExisting: j['reusedExisting'] is bool
        ? j['reusedExisting'] as bool
        : false,
  );
}

/// 一条**远端已消失**的本地站点（默认只报告，绝不自动删）
class TvboxLocalSite {
  const TvboxLocalSite({
    this.id = '',
    this.key = '',
    this.name = '',
    this.api = '',
  });

  final String id;
  final String key;
  final String name;
  final String api;

  factory TvboxLocalSite.fromJson(Map<String, dynamic> j) => TvboxLocalSite(
    id: j['id'] as String? ?? '',
    key: j['key'] as String? ?? '',
    name: j['name'] as String? ?? '',
    api: j['api'] as String? ?? '',
  );
}

/// 一条**变更**（同一个站，接口或名字变了）
class TvboxSiteChange {
  const TvboxSiteChange({
    this.id = '',
    this.key = '',
    this.oldName = '',
    this.newName = '',
    this.oldApi = '',
    this.newApi = '',
  });

  final String id;
  final String key;
  final String oldName;
  final String newName;
  final String oldApi;
  final String newApi;

  factory TvboxSiteChange.fromJson(Map<String, dynamic> j) => TvboxSiteChange(
    id: j['id'] as String? ?? '',
    key: j['key'] as String? ?? '',
    oldName: j['oldName'] as String? ?? '',
    newName: j['newName'] as String? ?? '',
    oldApi: j['oldApi'] as String? ?? '',
    newApi: j['newApi'] as String? ?? '',
  );

  /// 是不是换了接口（而不是只改了名字）
  bool get apiChanged => oldApi != newApi;
}

/// 一条直播订阅归属变化；播放列表地址不是点播站的 api。
/// 移除归属的响应可以省略 url；旧核心没有直播字段时保留空默认值。
class TvboxLiveMembershipChange {
  const TvboxLiveMembershipChange({
    this.id = '',
    this.name = '',
    this.url = '',
  });

  final String id;
  final String name;
  final String url;

  factory TvboxLiveMembershipChange.fromJson(Map<String, dynamic> j) =>
      TvboxLiveMembershipChange(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        url: j['url'] as String? ?? '',
      );
}

/// 一个订阅链接的检测结果
///
/// # ★★ 三种状态，界面必须区分对待（与 [PluginUpdateInfo] 同一条）
///
/// ```text
/// ok == false && multiRepo == true → 远端现在是一份多仓配置，列子仓给用户选
/// ok == false && error != null     → 查了但失败，**不能显示"已是最新"**
/// ok == true                       → 看 added / changed 决定要不要显示「更新」
/// ```
class TvboxUpdateItem {
  const TvboxUpdateItem({
    this.sourceUrl = '',
    this.originId = '',
    this.ids = const [],
    this.ok = false,
    this.error,
    this.multiRepo = false,
    this.repos = const [],
    this.remoteTotalSites = 0,
    this.remoteConvertible = 0,
    this.remoteUnsupported = 0,
    this.remoteNeedsConfiguration = 0,
    this.tools = const [],
    this.added = const [],
    this.removed = const [],
    this.changed = const [],
    this.liveHasChanges = false,
    this.liveAdded = const [],
    this.liveRemoved = const [],
    this.unchanged = 0,
    this.unchangedForeign = 0,
  });

  /// 这条结果对应的订阅链接
  final String sourceUrl;

  /// 父订阅身份；纯直播订阅可以有 originId 且 ids 为空。
  final String originId;

  /// 此订阅实际拥有的本地点播源 id；纯直播订阅可为空。
  final List<String> ids;

  /// 查询是否成功（false 时看 [error] / [multiRepo]）
  final bool ok;

  /// 失败原因（网络/解析/配置形状不对）
  final String? error;

  /// 远端链接现在是一份「多仓」配置（只有 urls，没有 sites）
  final bool multiRepo;

  /// 多仓里的子仓清单
  final List<TvboxSubRepo> repos;

  /// 远端配置里 sites 的总数
  final int remoteTotalSites;

  /// 其中**能转换**的（type=1 苹果 CMS）个数
  final int remoteConvertible;

  /// 其中**转不了**的（type3 需要 JAR / drpy 引擎）个数
  final int remoteUnsupported;

  final int remoteNeedsConfiguration;
  final List<TvboxToolEntry> tools;

  final List<TvboxRemoteSite> added;

  /// ★ 远端已经没有的本地站 —— 默认**只报告，不删**
  final List<TvboxLocalSite> removed;

  final List<TvboxSiteChange> changed;

  /// 此父订阅的直播归属有变化；检测不会注册或删除直播。
  final bool liveHasChanges;
  final List<TvboxLiveMembershipChange> liveAdded;

  /// 仅待解除父订阅归属，播放列表及其独立地址配置保留。
  final List<TvboxLiveMembershipChange> liveRemoved;

  bool get hasLiveChanges =>
      liveHasChanges || liveAdded.isNotEmpty || liveRemoved.isNotEmpty;

  /// 完全没变的条数（只算本订阅的）
  final int unchanged;

  /// 被认出来、但属于**别的订阅**的站（避免重复注册用）
  final int unchangedForeign;

  /// 有没有值得应用的变化（新增或变更）
  bool get hasChanges =>
      added.isNotEmpty || changed.isNotEmpty || hasLiveChanges;

  factory TvboxUpdateItem.fromJson(Map<String, dynamic> j) => TvboxUpdateItem(
    sourceUrl: j['sourceUrl'] as String? ?? '',
    originId: j['originId'] as String? ?? '',
    ids: jstrList(j['ids']),
    ok: j['ok'] == true,
    error: (j['error'] as String?)?.trim().isEmpty ?? true
        ? null
        : (j['error'] as String).trim(),
    multiRepo: j['multiRepo'] == true,
    repos: jlist(j['repos'], TvboxSubRepo.fromJson),
    remoteTotalSites: (j['remoteTotalSites'] as num?)?.toInt() ?? 0,
    remoteConvertible: (j['remoteConvertible'] as num?)?.toInt() ?? 0,
    remoteUnsupported: (j['remoteUnsupported'] as num?)?.toInt() ?? 0,
    remoteNeedsConfiguration: (j['remoteNeedsConfiguration'] as num?)?.toInt() ?? 0,
    tools: TvboxToolEntry.supportedFromJson(j['tools']),
    added: jlist(j['added'], TvboxRemoteSite.fromJson),
    removed: jlist(j['removed'], TvboxLocalSite.fromJson),
    changed: jlist(j['changed'], TvboxSiteChange.fromJson),
    liveHasChanges: j['liveHasChanges'] == true,
    liveAdded: jlist(j['liveAdded'], TvboxLiveMembershipChange.fromJson),
    liveRemoved: jlist(j['liveRemoved'], TvboxLiveMembershipChange.fromJson),
    unchanged: (j['unchanged'] as num?)?.toInt() ?? 0,
    unchangedForeign: (j['unchangedForeign'] as num?)?.toInt() ?? 0,
  );
}

/// [SourinApi.checkTvboxUpdates] 的返回
class TvboxUpdateCheck {
  const TvboxUpdateCheck({
    this.items = const [],
    this.checked = 0,
    this.skipped = 0,
    this.skippedIds = const [],
  });

  final List<TvboxUpdateItem> items;

  /// 真的发出去的链接数（一份配置一条，不是每个源一条）
  final int checked;

  /// 没有链接、**查不了**的源个数
  final int skipped;

  final List<String> skippedIds;

  /// 按父订阅 originId 或已有点播源 id 找检测结果。
  TvboxUpdateItem? itemOf(String id) {
    for (final it in items) {
      if ((it.originId.isNotEmpty && it.originId == id) ||
          it.ids.contains(id)) {
        return it;
      }
    }
    return null;
  }

  factory TvboxUpdateCheck.fromJson(Map<String, dynamic> j) => TvboxUpdateCheck(
    items: jlist(j['items'], TvboxUpdateItem.fromJson),
    checked: (j['checked'] as num?)?.toInt() ?? 0,
    skipped: (j['skipped'] as num?)?.toInt() ?? 0,
    skippedIds: jstrList(j['skippedIds']),
  );
}

/// 一键更新的结果（[SourinApi.updateTvboxSource]）
class TvboxSourceUpdate {
  const TvboxSourceUpdate({
    this.updated = false,
    this.reason,
    this.updateClockWarning,
    this.sourceUrl = '',
    this.added = const [],
    this.changed = const [],
    this.removed = const [],
    this.deleted = const [],
    this.detached = const [],
    this.notApplied = const [],
    this.failed = const [],
    this.liveAdded = const [],
    this.liveRemoved = const [],
    this.liveNotApplied = const [],
    this.liveDeleted = const [],
    this.liveMembershipChanged = false,
    this.unchanged = 0,
    this.unchangedForeign = 0,
    this.skippedByType = 0,
    this.unsupported = const [],
    this.needsConfiguration = const [],
    this.tools = const [],
  });

  /// 这次调用有没有真的改动本地
  final bool updated;

  /// 没有改动时的原因（如「远端配置与本地一致，无需更新」）
  final String? reason;

  /// 内容已应用，但父订阅更新时间未保存；核心只给安全固定提示。
  final String? updateClockWarning;

  final String sourceUrl;

  /// 新注册进来的源（{id,name,api,categories,total}）
  final List<TvboxRemoteSite> added;

  /// 原地更新了接口的源（id 沿用原值，保住用户的启用状态/排序）
  final List<TvboxRemoteSite> changed;

  /// 远端已消失的本地站（**只报告**）
  final List<TvboxLocalSite> removed;

  /// 真正被删掉的（只有 deleteMissing=true 才会有内容）
  final List<TvboxLocalSite> deleted;

  /// 仅解绑当前订阅归属、因仍归属其他聚合订阅而保留的共享源 ID 列表
  final List<String> detached;

  /// 用户没勾「同时加入新增站点」时被跳过的
  final List<TvboxRemoteSite> notApplied;

  /// 探测失败的（{name,api,reason}）
  final List<TvboxRemoteSite> failed;

  bool get hasFailures =>
      failed.isNotEmpty ||
      added.any((site) => site.probeFailed?.trim().isNotEmpty ?? false) ||
      changed.any((site) => site.probeFailed?.trim().isNotEmpty ?? false);

  final List<TvboxLiveMembershipChange> liveAdded;

  /// 已解除此父订阅归属；不代表播放列表被删除。
  final List<TvboxLiveMembershipChange> liveRemoved;

  /// applyNew=false 时没有加入此父订阅的直播。
  final List<TvboxLiveMembershipChange> liveNotApplied;

  /// 核心当前保留播放列表；只解析核心实际报告的删除。
  final List<TvboxLiveMembershipChange> liveDeleted;
  final bool liveMembershipChanged;

  bool get hasLiveOutcome =>
      liveMembershipChanged ||
      liveAdded.isNotEmpty ||
      liveRemoved.isNotEmpty ||
      liveNotApplied.isNotEmpty ||
      liveDeleted.isNotEmpty;

  final int unchanged;
  final int unchangedForeign;

  /// 远端配置里因为类型不支持而跳过的 site 数
  final int skippedByType;
  final List<TvboxRemoteSite> unsupported;
  final List<TvboxRemoteSite> needsConfiguration;
  final List<TvboxToolEntry> tools;

  factory TvboxSourceUpdate.fromJson(
    Map<String, dynamic> j,
  ) => TvboxSourceUpdate(
    updated: j['updated'] == true,
    reason: (j['reason'] as String?)?.trim().isEmpty ?? true
        ? null
        : (j['reason'] as String).trim(),
    updateClockWarning:
        (j['updateClockWarning'] as String?)?.trim().isEmpty ?? true
        ? null
        : (j['updateClockWarning'] as String).trim(),
    sourceUrl: j['sourceUrl'] as String? ?? '',
    added: jlist(j['added'], TvboxRemoteSite.fromJson),
    changed: jlist(j['changed'], TvboxRemoteSite.fromJson),
    removed: jlist(j['removed'], TvboxLocalSite.fromJson),
    deleted: jlist(j['deleted'], TvboxLocalSite.fromJson),
    detached: _parseDetachedIds(j['detached']),
    notApplied: jlist(j['notApplied'], TvboxRemoteSite.fromJson),
    failed: jlist(j['failed'], TvboxRemoteSite.fromJson),
    liveAdded: jlist(j['liveAdded'], TvboxLiveMembershipChange.fromJson),
    liveRemoved: jlist(j['liveRemoved'], TvboxLiveMembershipChange.fromJson),
    liveNotApplied: jlist(
      j['liveNotApplied'],
      TvboxLiveMembershipChange.fromJson,
    ),
    liveDeleted: jlist(j['liveDeleted'], TvboxLiveMembershipChange.fromJson),
    liveMembershipChanged: j['liveMembershipChanged'] == true,
    unchanged: (j['unchanged'] as num?)?.toInt() ?? 0,
    unchangedForeign: (j['unchangedForeign'] as num?)?.toInt() ?? 0,
    skippedByType: (j['skippedByType'] as num?)?.toInt() ?? 0,
    unsupported: jlist(j['unsupported'], TvboxRemoteSite.fromJson),
    needsConfiguration: jlist(j['needsConfiguration'], TvboxRemoteSite.fromJson),
    tools: TvboxToolEntry.supportedFromJson(j['tools']),
  );

  static List<String> _parseDetachedIds(Object? raw) {
    if (raw is! List) return const <String>[];
    final ids = <String>[];
    for (final item in raw) {
      if (item is String && item.trim().isNotEmpty) {
        ids.add(item.trim());
      } else if (item is Map) {
        final id = item['id'];
        if (id is String && id.trim().isNotEmpty) {
          ids.add(id.trim());
        }
      }
    }
    return ids;
  }
}

// ═══════════════════════════════════════════════════════════════════════
//  插件「检测更新 / 更新 / 回滚」的数据模型（task-23）
// ═══════════════════════════════════════════════════════════════════════
//
// ⚠️ 为什么放在 `sourin_api.dart` 而不是 `models.dart`：
//    `models.dart` 不在本次任务的写入范围（有并发改动），
//    而这几个模型**只被本次的 API + 设置页使用** —— 就近定义、
//    自包含，不跨文件制造依赖。
//
// 权威定义在 Rust 侧：
// ```text
// PluginUpdateInfo    commands_provider.rs  struct PluginUpdateInfo
// PluginUpdateResult  update_plugin_from_source / rollback_plugin 的返回值
// PluginVersionEntry  list_plugin_version_history 的每一项
// ```
// ⚠️ 字段名两边必须一致（Rust 用 `#[derive(Serialize)]` 的**原字段名**，
//    没有 `rename_all`，所以 JSON 里是 `snake_case`）。

/// 一个插件的「检测更新」结果
///
/// # ★★ 三种状态，界面必须区分对待（不能混成一个"没更新"）
///
/// ```text
/// needsSource == true   → 没有安装链接，**查不了**
///                         界面**不显示**「检测更新」按钮，如实说明原因
/// error != null         → 查了但失败（网络/链接失效/不是 JS/无 @version）
///                         界面显示失败原因，**不能显示"已是最新"**
/// 否则                  → hasUpdate 决定要不要显示「更新到 vX」
/// ```
/// ⚠️ 把前两种当成"已是最新"就是**假装有能力** —— 用户会以为
///    "点了没反应 = 没问题"，实际我们从没查过。
class PluginUpdateInfo {
  const PluginUpdateInfo({
    required this.id,
    this.file = '',
    this.version = '',
    this.needsSource = false,
    this.sourceUrl,
    this.remoteVersion,
    this.hasUpdate = false,
    this.sameContent = false,
    this.error,
  });

  final String id;
  final String file;

  /// 本地当前版本（插件声明的 `@version`）
  final String version;

  /// ★ 没有安装链接 = 无法检测（**不是错误**，是如实的能力缺失）
  final bool needsSource;

  /// 安装来源链接（[needsSource] 时为 null）
  final String? sourceUrl;

  /// 远端版本（查不到时为 null）
  final String? remoteVersion;

  /// 是否有新版（`remote > local`，按数字段比较）
  final bool hasUpdate;

  /// 远端内容与本地**逐字节相同**（"内容没变"）
  ///
  /// 与 [hasUpdate] 是**两件事**：作者改了内容但忘了改版本号时
  /// `hasUpdate=false / sameContent=false` —— 我们不提示更新（保守），
  /// 但用户至少能从历史弹窗看到差异。
  final bool sameContent;

  /// 失败原因（网络错 / 链接失效 / 不是 JS / 解析不出版本）
  final String? error;

  /// 界面用：这个插件**能不能**检测更新
  ///
  /// = 有来源链接。没有来源的插件不该出现「检测更新」按钮。
  bool get canCheck => !needsSource && sourceUrl != null;

  /// 界面用：检测是否**成功完成**（有结论，不管有没有新版）
  bool get checked => canCheck && error == null;

  factory PluginUpdateInfo.fromJson(Map<String, dynamic> j) => PluginUpdateInfo(
    id: j['id'] as String? ?? '',
    file: j['file'] as String? ?? '',
    version: j['version'] as String? ?? '',
    needsSource: j['needs_source'] as bool? ?? false,
    sourceUrl: j['source_url'] as String?,
    remoteVersion: j['remote_version'] as String?,
    hasUpdate: j['has_update'] as bool? ?? false,
    sameContent: j['same_content'] as bool? ?? false,
    error: j['error'] as String?,
  );
}

/// 更新 / 回滚的结果
class PluginUpdateResult {
  const PluginUpdateResult({
    this.updated = false,
    this.rolledBack = false,
    this.version = '',
    this.fromVersion = '',
    this.file = '',
    this.reason,
    this.archived = '',
    this.pruned = 0,
  });

  /// 真的更新了（`false` = 内容一致，无需更新 —— **不是错误**）
  final bool updated;

  /// 真的回滚了
  final bool rolledBack;

  /// 更新/回滚**之后**的版本
  final String version;

  /// 更新/回滚**之前**的版本
  final String fromVersion;

  final String file;

  /// `updated == false` 时的原因（"内容与本地一致，无需更新"）
  final String? reason;

  /// 归档的历史文件名（`154@1.0.0.js`）
  final String archived;

  /// 本次清理掉的旧档数量
  final int pruned;

  factory PluginUpdateResult.fromJson(Map<String, dynamic> j) =>
      PluginUpdateResult(
        updated: j['updated'] as bool? ?? false,
        rolledBack: j['rolledBack'] as bool? ?? false,
        version: j['version'] as String? ?? '',
        fromVersion: j['fromVersion'] as String? ?? '',
        file: j['file'] as String? ?? '',
        reason: j['reason'] as String?,
        archived: j['archived'] as String? ?? '',
        pruned: (j['pruned'] as num?)?.toInt() ?? 0,
      );
}

/// 一个历史版本档（回滚弹窗的一行）
class PluginVersionEntry {
  const PluginVersionEntry({
    required this.version,
    this.file = '',
    this.bytes = 0,
    this.mtime = 0,
  });

  final String version;

  /// 归档文件名（`154@1.0.0.js`）
  final String file;

  final int bytes;

  /// Unix 秒
  final int mtime;

  /// 归档时间（本地时区，给弹窗显示）
  DateTime get at => DateTime.fromMillisecondsSinceEpoch(mtime * 1000);

  factory PluginVersionEntry.fromJson(Map<String, dynamic> j) =>
      PluginVersionEntry(
        version: j['version'] as String? ?? '',
        file: j['file'] as String? ?? '',
        bytes: (j['bytes'] as num?)?.toInt() ?? 0,
        mtime: (j['mtime'] as num?)?.toInt() ?? 0,
      );
}

// ═══════════════════════════════════════════════════════════════════════
//  插件弹幕（task-T2，2026-10-16）
// ═══════════════════════════════════════════════════════════════════════
//
// 这三个类对应 Rust 侧的 `WireComment` / `DanmakuBundle` / `DanmakuSendResult`。
//
// # ★ 为什么 wire 格式与 dandanplay 的 `{cid, p, m}` 逐字一致
//
// 因为宿主渲染层**已经有**解析器：`lib/core/danmaku.dart` 的
// `DanmakuComment.parse({cid, p, m})`。插件输出直接喂它 ⇒
// **零新增解析逻辑**，不存在「两套解析各写一半、结果不一致」的经典问题。
//
// 而且这个形状与**外部视频源弹幕 XML 天然同构**（颜色/模式语义一致），
// 也与**某些动画站的弹幕后端**对齐（它们直接走 dandanplay 协议）——
// 所以它是多方交集的**最小公倍数**，不是为某一个站点量身定的。

/// 插件返回的一条弹幕（wire 形态）
///
/// `p` 的分段（宿主 `DanmakuComment.parse` 逐字实现）：
/// ```text
/// "出现时间秒,模式,颜色,用户ID"
///   模式  1 = 滚动（右→左）   4 = 底部固定   5 = 顶部固定   其余 → 归滚动
///   颜色  十进制 24 位 RGB（0xFFFFFF = 16777215）
/// ```
class PluginWireComment {
  const PluginWireComment({this.cid, required this.p, required this.m});

  /// 弹幕唯一编号
  ///
  /// ⚠️ 契约里**可空**（外部视频源弹幕 XML 没有这个概念）。
  ///    Rust 桥接层已按下标 + 1 补位 —— 见 [PluginDanmakuBundle] 的说明。
  final int? cid;

  /// `"时间,模式,颜色,用户ID"`
  final String p;

  /// 弹幕正文
  final String m;

  factory PluginWireComment.fromJson(Map<String, dynamic> j) =>
      PluginWireComment(
        cid: (j['cid'] as num?)?.toInt(),
        p: j['p'] as String? ?? '',
        m: j['m'] as String? ?? '',
      );

  /// 转成 `DanmakuComment.fromJson` 能直接吃的 Map
  ///
  /// ★ 这里**必须**保证 `cid` 非空 —— 见 [PluginDanmakuBundle.fromJson] 的说明。
  Map<String, dynamic> toWireJson() => {
    if (cid != null) 'cid': cid,
    'p': p,
    'm': m,
  };
}

/// 插件取弹幕的返回
class PluginDanmakuBundle {
  const PluginDanmakuBundle({
    this.items = const [],
    this.source = '',
    this.truncated = false,
  });

  final List<PluginWireComment> items;

  /// 这条弹幕从哪来（如 `"bili:777"`）—— 排错时的唯一线索
  final String source;

  /// ★ 上游是否被**截断**（本版本不做分页，只如实告知）
  ///
  /// 必须让用户能看出「这是前 N 条」而不是假装全量 ——
  /// 与「如实说明这条弹幕怎么找到的」同一条纪律。
  final bool truncated;

  bool get isEmpty => items.isEmpty;

  factory PluginDanmakuBundle.fromJson(Map<String, dynamic> j) {
    final raw = j['items'];
    final out = <PluginWireComment>[];
    if (raw is List) {
      for (final e in raw) {
        /*
         * 用 `jmapOrNull` 而不是 `jmap`：**单条格式坏掉不该毁掉整批**。
         * 弹幕是「多一条少一条都能看」的数据，与登录态那种
         * 「解不出就必须报错」的语义相反。
         */
        final m = jmapOrNull(e);
        if (m != null) out.add(PluginWireComment.fromJson(m));
      }
    }
    /*
     * ★★★ 客户端兜底：缺 cid 就补「下标 + 1」
     *
     * 正常路径上 Rust 桥接层（`DanmakuBundle::fill_missing_cids`）已经补过，
     * 这里**不是**重复劳动 —— 它是**防绕过**：
     * ```text
     * DanmakuComment.fromJson 在 cid == null 时 return null（整条丢弃，不报错）
     * ⇒ 只要有一条漏网，用户就会看到「加载成功但少了几条」且无从排查
     * ```
     * 两处都补的成本是一次 `is None` 判断，收益是那条链路**不可能**静默丢弹幕。
     */
    for (var i = 0; i < out.length; i++) {
      if (out[i].cid == null) {
        out[i] = PluginWireComment(cid: i + 1, p: out[i].p, m: out[i].m);
      }
    }
    return PluginDanmakuBundle(
      items: out,
      source: j['source'] as String? ?? '',
      truncated: j['truncated'] as bool? ?? false,
    );
  }
}

/// 插件发送弹幕的返回
///
/// ⚠️ [ok] 为 true 是「**上游确实收下了**」的承诺，不是「我们试过了」。
///    未实现 / 上游拒绝时 Rust 侧**抛异常**（不会给 ok=false）——
///    调用方据此如实告知用户，**绝不**自行把失败当成功。
class PluginDanmakuSendResult {
  const PluginDanmakuSendResult({this.ok = false, this.id = ''});

  final bool ok;

  /// 上游回传的弹幕 id（有则给，便于用户核对）
  final String id;

  factory PluginDanmakuSendResult.fromJson(Map<String, dynamic> j) =>
      PluginDanmakuSendResult(
        ok: j['ok'] as bool? ?? false,
        id: j['id'] as String? ?? '',
      );
}

// ═══════════════════════════════════════════════════════════════════════
//  播放失败的**用户可见文案** —— 净化 + 归因（Owner 第 6 / 7 条）
// ═══════════════════════════════════════════════════════════════════════
//
// # 这个模块解决的两件事
//
// ```text
// 第 7 条  「就不要加上溯影自己的信息了，就只显示插件的报错信息就足够了」
//          ⇒ 剥掉宿主加的包装前缀，只留插件原文
//
// 第 6 条  「要优化报错信息，现在不知道是源的问题还是软件本身的问题」
//          ⇒ 把失败归到三类，并给出能照着做的下一步
// ```
//
// # 为什么必须单独一层（而不是在 player_page 里各写一句 if）
//
// ```text
// ① 赋值点有 9 处（_load / _startPlayback / _reload / 换源 / 换台 / 本地…），
//    每处各写一份判定 ⇒ 必然漂（本仓已有「两处同构必须一起改」的教训）
// ② 它是**纯函数**，可以脱离 UI 直接单测 —— 而 UI 层的判据只能靠渲染树间接验
// ③ 归因结论与「怎么显示」分开：将来换 UI 只改渲染，不动判据
// ```
//
// # ⚠️ 净化**只删宿主加的包装**，绝不删插件自己的话
//
// ```text
// 删  SourinCoreException(other):    ← ffi.dart 的 toString 拼的
// 删  插件报错:                       ← plugins/mod.rs 的 Other 分支包装
// 留  该内容需要大会员…               ← ★ 插件原文，一个字都不动
// ```
// 判据见 [PlaybackErrorText.stripHostErrorNoise]：只削**开头**的已知前缀，
// 中间出现的同名字样一律不碰（插件自己说的话里也可能有这些词）。

/// mpv `network-timeout` 的**实际取值**（秒）—— 双方共用的**唯一来源**。
///
/// # 为什么必须是一个常量（而不是判据里的字面量 `5.0`）
///
/// 这条值有两个消费者，它们**必须**始终一致：
/// ```text
/// ① 播放器：`player_page._setHwdec()` 起播前 `setProperty('network-timeout', …)`
///           —— 决定 mpv 到底等多久
/// ② 归因：`PlaybackErrorText.classify()` 的超时窗口
///           —— `[t - 0.5s, t + 0.5s]`，t 就是这个值
/// ```
/// 若②里写死 `5.0`：把①调到 15 之后，所有真超时都不再命中窗口 ⇒
/// `PlaybackFailureKind.timeout` 变成**死档**，用户看到的又回到「这一条流取不到」。
/// ⇒ 这是本计划里最容易踩空的一处（"改了一层忘了另一层"）。
///
/// # 为什么是 5（而不是计划里曾提的 15）
///
/// media_kit 1.2.6 的默认值就是 5
///（`media_kit-1.2.6/lib/src/player/native/player/real.dart:2394`：`'network-timeout': '5'`）。
/// 把它**显式**下发（而不是依赖库的默认）之后，"实际取值"就从"第三方默认"
/// 变成了本仓的一个常量 —— 归因窗口才有可依赖的参照。
/// ⚠️ 放大到 15 会延长**真正坏掉的流**的等待（用户对着黑屏多等 10 秒）；
///    本仓目前**没有**证据证明该放大（计划「实施前证据纠偏」已取消那个预设），
///    ⇒ 保持 5，把证据留给真实源/真机。
const int kPlaybackNetworkTimeoutSeconds = 5;

/// 超时窗口的容差：判定区间 = `[t - slack, t + slack]`
///
/// 为什么需要容差：mpv 的报错到达 Dart 侧还要经过事件队列与我们的日志，
/// 实测偏差在几十毫秒量级（Owner 日志里四次失败 5.129 / 5.132 / 5.133 / 5.133 秒）；
/// 0.5 秒足以覆盖这个抖动，又窄到不会把 0.2 秒的"打不开"误判成"等不及"。
const Duration kPlaybackTimeoutWindowSlack = Duration(milliseconds: 500);

/// 一次播放失败**归到哪一类**（决定给用户看什么、给什么按钮）
///
/// # 为什么要分类而不是一句话兜底
///
/// Owner 第 6 条的原话是「现在不知道是源的问题还是软件本身的问题」——
/// 用户要的是**能判断该找谁**。几类失败的处置完全不同：
/// ```text
/// source     这个源没给可播地址   → 换源 / 换集（用户能自己解决）
/// proxy      内置代理没起来       → 重试（软件侧，重试往往就好）
/// decode     这个格式解不了       → 换线路（这条线路的编码本机解不了）
/// permission 源站要会员/地区      → 换源（软件不绕过，也不该假装能修）
/// network    源站限流/临时故障     → 等一会儿重试
/// timeout    mpv 等不及（超时窗）   → 重试；反复出现就发日志（★ 新增，见下）
/// unknown    归不到上面任何一类   → 只显示原文，不猜
/// ```
///
/// ★★★ `timeout` 是**新增的第七档**（2026-10-25，缺陷⑧第三层）。
///
/// # 为什么必须与 `proxy` 分开（这是本次的核心）
/// ```text
/// mpv 报的原文只有一句：Failed to open http://127.0.0.1:52199/s/…/.
/// 它**不含耗时**，所以改前它必然落进 proxy ⇒ 文案「这一条流取不到」。
/// 而真实情况常常是：内置代理活着（同一端口 40 秒后就成功起播，Owner 日志实测），
/// 只是签名直链经代理首字节超过了 mpv 的 `network-timeout`。
/// ⇒ 把"等不及"说成"取不到"，会让用户以为软件坏了（与 2026-10-18 那次
///   「内置代理没起来」是同一类误归的复发）。
/// ```
/// # 判据从哪来
/// mpv 的 `Failed to open` 不带时间 ⇒ 只能由**播放器自己计时**：
/// `player_page.dart` 在起播时记下单调时钟起点，`stream.error` 到达时
/// 把 `elapsed` 一起传给 [PlaybackErrorText.classify]。
/// ⚠️ 窗口**必须**由 [kPlaybackNetworkTimeoutSeconds] 算出来，
///    不许写字面量 5.0 —— 否则哪天把 `network-timeout` 调大，这一档永远不命中。
enum PlaybackFailureKind {
  /// The request belongs to a source configuration that has been replaced.
  configurationChanged,

  /// Selected line catalogue has no episode matching the current episode.
  missingEpisode,

  /// 源解析失败：插件没返回可播地址 / 返回的地址本身不可用
  source,

  /// 第三方或远端解析器未能返回有效播放流，或返回的清单/分片上游失效
  parserFailure,

  /// 经本地流代理实证的源站直链/分片失效（如上游 HTTP 404/403）
  remoteMediaFailure,

  /// 内置代理没起来，或代理起来了但转发失败
  proxy,

  /// 媒体输入未能识别；可能尚未收到数据，不能据此归为本机解码失败。
  unreadableMedia,

  /// 取到了流，但本机解不了（编码/封装）
  decode,

  /// 源站明确要求会员 / 地区 / 版权
  permission,

  /// AList denied access using the credentials in its source configuration.
  alistAccessDenied,

  /// 源明确要求登录。
  accountSignIn,

  /// 源站限流 / 5xx / 超时
  network,

  /// The player could not resolve a hostname while opening the media URL.
  mediaDns,

  /// ★ 第七档（2026-10-25）：mpv 在 `network-timeout` 窗口内没等到首字节
  ///
  /// 与 [proxy] 的区别是**判据**而不是措辞：
  /// ```text
  /// proxy   环回地址被拒 / mpv 打不开（耗时不在超时窗内，或拿不到耗时）
  /// timeout 环回地址 + `Failed to open` + 耗时落在 [t-0.5s, t+0.5s]
  ///         （t = [kPlaybackNetworkTimeoutSeconds]）
  /// ```
  timeout,

  /// 归不到任何一类
  unknown,
}

/// 一次播放失败的**结构化描述**（UI 只读这个，不再自己解析字符串）
class PlaybackFailure {
  const PlaybackFailure({
    required this.kind,
    required this.detail,
    this.canRetry = true,
    this.canSwitchSource = true,
    this.specificReason,
    this.upstreamHost,
    this.httpStatus,
    this.stageLabel,
    this.reasonCode,
    this.proxyBypassSuggested = false,
  });

  final PlaybackFailureKind kind;

  /// 给用户看的**正文**（已净化：不含宿主前缀、不含内部代理地址）
  final String detail;

  /// 重试有没有意义（源站权限问题重试一万次都一样）
  final bool canRetry;

  /// 换源有没有意义（解码问题换源常常有用，代理问题重试更直接）
  final bool canSwitchSource;

  /// 已脱敏的具体原因摘要（上游提示、解析器原因、非媒体预检原因或播放器内核原因）
  final String? specificReason;

  /// 纯公开域名（已过滤 IP、localhost、端口与路径）
  final String? upstreamHost;

  /// 上游 HTTP 状态码（如有）
  final int? httpStatus;

  /// 用户可读的失败阶段名（如：播放列表 / 视频分片 / 媒体流 / 地址预检 / 插件取址 / 解析器 / 播放器内核）
  final String? stageLabel;

  /// 结构化原因码（如有，例如 geo_blocked / hotlink_blocked）
  final String? reasonCode;

  /// 是否建议在代理/VPN 环境中将 [upstreamHost] 加入直连或绕过规则
  ///
  /// 注意：[PlaybackFailureKind.timeout] 档永远不置为 true，也不提及代理。
  final bool proxyBypassSuggested;

  /// 生成结构化、已脱敏的纯文本反馈摘要，便于用户一键复制反馈问题。
  String buildFeedbackSummary({
    String? sourceName,
    String? lineName,
    String? episodeTitle,
  }) {
    String cleanField(String? value) {
      if (value == null) return '';
      return PlaybackErrorText.sanitizeReasonText(value, maxChars: 160);
    }

    final lines = <String>[
      '归属：${owner.label}',
      '标题：$headline',
    ];
    final src = cleanField(sourceName);
    if (src.isNotEmpty) lines.add('来源：$src');
    final line = cleanField(lineName);
    if (line.isNotEmpty) lines.add('线路：$line');
    final ep = cleanField(episodeTitle);
    if (ep.isNotEmpty) lines.add('剧集：$ep');

    final stageParts = <String>[
      if (stageLabel != null && stageLabel!.trim().isNotEmpty)
        cleanField(stageLabel),
      if (httpStatus != null) 'HTTP $httpStatus',
      if (reasonCode != null && reasonCode!.trim().isNotEmpty)
        cleanField(reasonCode),
    ].where((s) => s.isNotEmpty).toList();
    if (stageParts.isNotEmpty) {
      lines.add('阶段：${stageParts.join(' · ')}');
    }

    final safeHost = StreamProxyFailure.sanitizePublicHost(upstreamHost);
    if (safeHost != null) {
      lines.add('目标域名：$safeHost');
    }

    final rawReason = (specificReason != null && specificReason!.trim().isNotEmpty)
        ? specificReason!
        : detail;
    var reasonText = PlaybackErrorText.sanitizeReasonText(rawReason, maxChars: 240);
    if (kind == PlaybackFailureKind.timeout) {
      reasonText = PlaybackErrorText._stripProxyKeywordForTimeout(reasonText) ??
          '等待媒体响应超时';
    }
    if (reasonText.isNotEmpty) {
      lines.add('具体原因：$reasonText');
    }

    if (proxyBypassSuggested &&
        kind != PlaybackFailureKind.timeout &&
        safeHost != null) {
      lines.add('建议：如本机开启了系统代理/VPN（含 TUN 模式），可将域名 $safeHost 加入直连/绕过规则后重试');
    }
    return lines.join('\n');
  }

  /// 一行「这是什么」（**用户可见文案**）
  ///
  /// ⚠️ 不许出现：宿主类名、内部代理地址、开发过程用语。
  String get headline => switch (kind) {
    PlaybackFailureKind.configurationChanged => '内容源配置已更新',
    PlaybackFailureKind.missingEpisode => '这条线路没有当前集',
    PlaybackFailureKind.source => '这个源没有返回可播放地址',
    PlaybackFailureKind.parserFailure => '解析器未能返回有效播放流',
    PlaybackFailureKind.remoteMediaFailure => '源站视频流不可用',
    /*
     * ★★★ 2026-10-18（第 66 轮 R2，Owner 真机反馈）
     *
     * 原文案是「内置代理没起来」。**它在多数情况下是假话**：
     * ```text
     * Owner 实测日志（sourin-2026-10-18.log）：
     *   19:03:01  起播 OK   端口 57106
     *   19:03:06  起播失败  Failed to open http://127.0.0.1:57106/…
     *   19:03:48  起播 OK   端口 57106   ← 同一个端口，代理一直活着
     *   19:07:25  起播 OK   端口 57106
     * ⇒ 代理没"没起来"，是**那一条流**打不开。
     * ```
     * Owner 的原话是「内置代理没起来，这个要修复啊，很严重的 bug」——
     * 他看到这句话，合理地以为代理进程挂了。**措辞制造了一个不存在的故障。**
     *
     * ⇒ 改成如实描述「这一条流取不到」。它同时覆盖两种真实情况：
     *    · 代理真没起来（那就整页都播不了，用户能自己看出来）
     *    · 代理活着但这条流失败（这才是绝大多数）
     * ⚠️ 这里**不能**写具体端口 —— 那是内部地址，随进程退出就失效。
     */
    PlaybackFailureKind.proxy => '这一条流取不到',
    PlaybackFailureKind.unreadableMedia => '未能读取有效媒体数据',
    PlaybackFailureKind.decode => '这个格式解不了',
    PlaybackFailureKind.permission => '这个内容需要源站会员，或不在当前地区',
    PlaybackFailureKind.alistAccessDenied => 'AList 拒绝访问',
    PlaybackFailureKind.accountSignIn => '请先登录内容源',
    PlaybackFailureKind.network =>
      PlaybackErrorText._extractHttpStatus(detail.toLowerCase()) == 429 ||
              detail.startsWith('AList 上游限流（')
          ? '源站限制了请求频率'
          : '源站暂时连不上',
    PlaybackFailureKind.mediaDns => '无法解析播放地址的域名',
    /*
     * ★ 2026-10-25（缺陷⑧第三层）：新增档位。
     *
     * ⚠️ 文案里**不许出现「代理」二字**（门禁 `zz_t1024_player_failure_attribution_test`
     *    逐字断言）—— 这一档存在的全部意义就是**不再把锅甩给代理**。
     */
    PlaybackFailureKind.timeout => '这条流等太久了',
    PlaybackFailureKind.unknown => '播放失败',
  };

  /// 给用户的**下一步**（空串 = 没什么可说的，别硬凑）
  String get nextStep => switch (kind) {
    PlaybackFailureKind.configurationChanged => '点「重试」，使用当前配置重新获取播放地址。',
    PlaybackFailureKind.missingEpisode => '换一条线路，或从这条线路选择其他集。',
    PlaybackFailureKind.source => '换一个源，或者换一集再试。',
    PlaybackFailureKind.parserFailure => '换一条线路，或者切换其他来源再试。',
    PlaybackFailureKind.remoteMediaFailure => '换一条线路，或者切换其他来源再试。',
    /*
     * ★ 2026-10-18（R2 同批）：原文是「点『重试』。如果一直这样，重启客户端。」
     * 代理活着时重启客户端**没有用**（见 headline 那段实测日志），
     * 让用户去做一件无效的事，比不给建议更糟。
     */
    PlaybackFailureKind.proxy => '点「重试」，或者换一条线路。',
    PlaybackFailureKind.unreadableMedia => '点「重试」；仍然失败时，可换一条线路。',
    PlaybackFailureKind.decode => '换一条线路试试（右上角的线路列表）。',
    PlaybackFailureKind.permission => '换一个源。这不是客户端能绕过的东西。',
    PlaybackFailureKind.alistAccessDenied => '在内容源配置中检查账号、令牌和目录权限。',
    PlaybackFailureKind.accountSignIn => '点「登录」，登录后重新获取播放地址。',
    PlaybackFailureKind.network => '等一会儿再点「重试」。',
    PlaybackFailureKind.mediaDns => '点「重试」重新取址，或换一条线路。',
    PlaybackFailureKind.timeout => '点「重试」；一直这样就把日志发给我们。',
    PlaybackFailureKind.unknown => '',
  };

  @override
  String toString() => 'PlaybackFailure(${kind.name}: $detail)';
}

/// ★★★ N5b（2026-10-27）：失败的**归属方** —— 「是插件的问题还是播放器本体的问题」
///
/// # Owner 原话（逐字）
/// ```text
/// 播放失败定位与诊断，这个如果播放失败应该具体是谁的问题，
/// 在界面上显示出来是插件还是播放器本体的问题
/// ```
///
/// # 与 [PlaybackFailureKind] 的关系：**正交的第二维**
/// ```text
/// kind   回答「发生了什么」（七档，旧08 已完成）
/// owner  回答「该找谁」   （本项新增）
/// ⇒ 一个 kind 恒定映射到一个 owner（纯函数，可单测、无副作用）。
/// ```
///
/// # ★★ 纪律：归属判断错了比不显示更糟
/// ```text
/// 计划 N5b 明文：「source 档必须由插件真实错误驱动，不许"取不到就赖插件"」。
/// ⇒ `source` 只在**插件确实报错/返回了空列表**时才判插件（见 classify 里
///    的判据，不是"任何取流失败都算 source"）；
///   `proxy` / `timeout` 是**我们自己的服务层与网络**，如实认下来，
///   不许推给插件；
///   `network` / `unknown` **不冒认**——写「说不清」比写错强。
/// ```
enum PlaybackFailureOwner {
  /// A local source edit retired the request; no provider fault is established.
  configuration,

  /// A known catalogue mismatch; no media request or decoder failure occurred.
  catalogue,

  /// 需要登录内容源。
  account,

  /// 插件侧（源解析失败 / 插件返回空列表 / 插件抛错）
  plugin,

  /// 第三方或远端解析器（解析接口失败，或解析器返回的地址/分片失效）
  parser,

  /// 播放器本体（本机解码 / 权限之外的格式/封装问题）
  player,

  /// 内置播放服务或网络（环回取不到、等太久）
  service,

  /// 源站响应（明确的限流 / 5xx）
  remote,

  /// 说不清（不冒认 —— 冒认会把人引到错误的方向去查）
  unknown,
}

extension PlaybackFailureOwnerText on PlaybackFailureOwner {
  /// 归属徽标的**用户可见文案**（一行、短、不带开发用语）
  ///
  /// ⚠️ 不许出现：宿主类名、内部代理地址、"插件"以外的实现术语、
  ///    开发过程用语、具体端口。
  String get label => switch (this) {
    PlaybackFailureOwner.configuration => '内容源配置',
    PlaybackFailureOwner.catalogue => '线路目录',
    PlaybackFailureOwner.account => '内容源账号',
    PlaybackFailureOwner.plugin => '插件侧问题',
    PlaybackFailureOwner.parser => '解析器问题',
    PlaybackFailureOwner.player => '播放器问题',
    PlaybackFailureOwner.service => '播放服务/网络问题',
    PlaybackFailureOwner.remote => '源站问题',
    PlaybackFailureOwner.unknown => '说不清是哪一侧',
  };
}

/// ★ N5b：七档 → 归属 的**唯一映射表**（纯函数）
///
/// # 为什么写成顶层函数而不是 `PlaybackFailure` 的 getter
/// ```text
/// 单测要能在**不构造** PlaybackFailure（也就不用造 detail）的情况下
/// 把七档逐档断一遍 —— getter 必须先有实例，测起来要凑字符串。
/// ★ 与 `PlaybackErrorText.classify` 同一条纪律：判据只有一个来源，
///   不许 UI 里再写一份 switch。
/// ```
PlaybackFailureOwner ownerOf(PlaybackFailureKind kind) => switch (kind) {
  PlaybackFailureKind.configurationChanged => PlaybackFailureOwner.configuration,
  PlaybackFailureKind.missingEpisode => PlaybackFailureOwner.catalogue,
  PlaybackFailureKind.accountSignIn => PlaybackFailureOwner.account,
  // ── 插件侧 ──────────────────────────────────────────────
  // 「这个源没有返回可播放地址」= 插件取流失败 / 返回空列表 /
  // 返回的地址本身不可用 ⇒ 就是插件那一侧的事。
  PlaybackFailureKind.source => PlaybackFailureOwner.plugin,

  // ── 解析器侧 ─────────────────────────────────────────────
  PlaybackFailureKind.parserFailure => PlaybackFailureOwner.parser,

  // ── 我们自己的服务层与网络 ───────────────────────────────
  // proxy  = 环回地址被拒 / 转发失败（**内置代理**，是我们的组件）
  // timeout= 环回地址 + 等太久（同样发生在**内置代理**这一段）
  // ⇒ 这两档如实认在自己头上，不许推给插件
  //   （旧08 的教训正是"不要把代理的问题说成插件的问题"）。
  PlaybackFailureKind.proxy => PlaybackFailureOwner.service,
  PlaybackFailureKind.timeout => PlaybackFailureOwner.service,

  // ── 播放器本体 ──────────────────────────────────────────
  // decode   = 取到了流，本机解不了 ⇒ 播放器（libmpv）这一侧
  // permission = 源站明确要求会员/地区。它**不是**播放器的错，
  //   但也**不是**插件的错（插件把源站的拒绝如实转述了）——
  //   ⇒ 归 `player` 会把用户引去查播放器（无效方向），
  //     归 `plugin` 会把源站的限制说成插件缺陷（冤枉）。
  //   ⇒ 现落在 `unknown`（不冒认），并在下面的门禁里**逐档**钉住。
  PlaybackFailureKind.decode => PlaybackFailureOwner.player,
  PlaybackFailureKind.unreadableMedia => PlaybackFailureOwner.unknown,
  PlaybackFailureKind.permission => PlaybackFailureOwner.unknown,

  // ── 源站网络侧 ──────────────────────────────────────────
  PlaybackFailureKind.network => PlaybackFailureOwner.remote,
  PlaybackFailureKind.alistAccessDenied => PlaybackFailureOwner.remote,
  PlaybackFailureKind.remoteMediaFailure => PlaybackFailureOwner.remote,

  // ── 说不清 ──────────────────────────────────────────────
  PlaybackFailureKind.mediaDns => PlaybackFailureOwner.unknown,
  PlaybackFailureKind.unknown => PlaybackFailureOwner.unknown,
};

/// `PlaybackFailure` 上的归属快捷方式（UI 只读这一维）
extension PlaybackFailureOwnerView on PlaybackFailure {
  PlaybackFailureOwner get owner => ownerOf(kind);
}

/// Redacted upstream failure snapshot captured by the local stream proxy.
class StreamProxyFailure {
  const StreamProxyFailure({
    this.status,
    required this.stage,
    this.redirectedCrossHost = false,
    required this.origin,
    this.transport,
    this.recordedMs,
    this.reasonCode,
    this.upstreamHint,
    this.upstreamHost,
  });

  final int? status;
  final String stage;
  final bool redirectedCrossHost;
  final String origin;
  final String? transport;
  final int? recordedMs;
  final String? reasonCode;
  final String? upstreamHint;
  final String? upstreamHost;

  static final RegExp _domainAllowedChars = RegExp(r'^[a-z0-9.-]+$');
  static final RegExp _ipv4Host = RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$');
  static final RegExp _allDigits = RegExp(r'^\d+$');

  /// 纯域名白名单清洗：仅接受合法小写公开域名（`[a-z0-9.-]` 且含 `.`），
  /// 明确拒绝 IPv4/IPv6、`localhost`、`.local`/`.internal`、含端口/路径/query/协议的输入。
  static String? sanitizePublicHost(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty || trimmed.length > 253) return null;
    if (trimmed.contains('://') ||
        trimmed.contains('/') ||
        trimmed.contains('?') ||
        trimmed.contains('#') ||
        trimmed.contains(':') ||
        trimmed.contains('@') ||
        trimmed.contains('[') ||
        trimmed.contains(']')) {
      return null;
    }
    if (!_domainAllowedChars.hasMatch(trimmed)) return null;
    if (!trimmed.contains('.')) return null;
    if (trimmed.startsWith('.') ||
        trimmed.endsWith('.') ||
        trimmed.contains('..')) {
      return null;
    }
    if (trimmed == 'localhost' ||
        trimmed.endsWith('.localhost') ||
        trimmed.endsWith('.local') ||
        trimmed.endsWith('.internal') ||
        trimmed.endsWith('.lan') ||
        trimmed.endsWith('.home.arpa')) {
      return null;
    }
    if (_ipv4Host.hasMatch(trimmed)) return null;
    final labels = trimmed.split('.');
    if (labels.length < 2) return null;
    for (final label in labels) {
      if (label.isEmpty ||
          label.length > 63 ||
          label.startsWith('-') ||
          label.endsWith('-')) {
        return null;
      }
    }
    if (_allDigits.hasMatch(labels.last)) return null;
    return trimmed;
  }

  static StreamProxyFailure? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final stage = raw['stage'];
    final origin = raw['origin'];
    if (stage is! String || stage.isEmpty) return null;
    if (origin is! String || origin.isEmpty) return null;
    final statusRaw = raw['status'];
    final status = statusRaw is num ? statusRaw.toInt() : null;
    final transportRaw = raw['transport'];
    final transport =
        transportRaw is String && transportRaw.isNotEmpty ? transportRaw : null;
    final recordedRaw = raw['recorded_ms'];
    final recordedMs = recordedRaw is num ? recordedRaw.toInt() : null;
    final reasonCodeRaw = raw['reason_code'];
    final reasonCode =
        reasonCodeRaw is String && reasonCodeRaw.trim().isNotEmpty
            ? reasonCodeRaw.trim()
            : null;
    final hintRaw = raw['upstream_hint'];
    final sanitizedHint = hintRaw is String
        ? PlaybackErrorText.sanitizeReasonText(hintRaw)
        : '';
    final upstreamHint = sanitizedHint.isNotEmpty ? sanitizedHint : null;
    final hostRaw = raw['upstream_host'];
    final upstreamHost = hostRaw is String ? sanitizePublicHost(hostRaw) : null;
    return StreamProxyFailure(
      status: status,
      stage: stage,
      redirectedCrossHost: raw['redirected_cross_host'] == true,
      origin: origin,
      transport: transport,
      recordedMs: recordedMs,
      reasonCode: reasonCode,
      upstreamHint: upstreamHint,
      upstreamHost: upstreamHost,
    );
  }
}

/// 播放失败文案的净化与归因（**纯函数**，无副作用、可单测）
class PlaybackErrorText {
  const PlaybackErrorText._();

  static const mediaDnsMessage = '播放地址的域名解析失败。';

  /// 宿主在错误消息外面套的已知前缀 —— **只削开头**，只削这些
  ///
  /// ```text
  /// SourinCoreException(other):       ← lib/core/ffi.dart 的 toString()
  /// SourinCoreException(network):     ← 同上（kind 不同）
  /// 插件报错:                          ← rust/sourin_core/src/plugins/mod.rs 的 Other 包装
  /// Exception:                        ← Dart 自带的裸包装
  /// ```
  ///
  /// ⚠️ 顺序有讲究：先削 `SourinCoreException(...)` 再削 `插件报错:`，
  ///    因为真实消息是「类名 + 插件报错: + 原文」这个嵌套顺序。
  static final List<RegExp> _hostPrefixes = <RegExp>[
    // SourinCoreException(kind):    —— 只认宿主自己的类名，别的 Exception 不动
    RegExp(r'^SourinCoreException\s*\([^)]*\)\s*[:：]\s*'),
    // 插件报错:                     —— plugins/mod.rs 的 Other 分支包装
    RegExp(r'^插件报错\s*[:：]\s*'),
    // 裸 Exception:                —— Dart 默认包装（仅当后面还有内容时）
    RegExp(r'^Exception\s*[:：]\s*(?=\S)'),
  ];

  /// 剥掉**宿主加的**包装前缀，只留插件原文（Owner 第 7 条）
  ///
  /// # 判据
  /// ```text
  /// ① 只削**开头**：中间出现的同名字样一律不碰
  ///    （插件自己说的话里也可能有「插件报错:」）
  /// ② 反复削到不动为止：包装可能叠了两三层
  ///    （实测真实消息 = 「SourinCoreException(other): 插件报错: 该内容需要大会员…」）
  /// ③ 削完为空 ⇒ 退回原文（宁可显示一句带前缀的话，也不要显示空白）
  /// ```
  ///
  /// ⚠️ 不做任何「翻译」/「改写」：留下的就是插件说的那句话。
  ///    这是 Owner 的原话要求 —— 「只显示插件的报错信息就足够了」。
  static String stripHostErrorNoise(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return s;
    // 最多削 5 轮（防御无限循环；正常只有 2 层）
    for (var i = 0; i < 5; i++) {
      final before = s;
      for (final re in _hostPrefixes) {
        s = s.replaceFirst(re, '').trim();
      }
      if (s == before) break;
    }
    return s.isEmpty ? raw.trim() : s;
  }

  /// 内部代理地址的**特征** —— 这类地址绝不能出现在用户可见文案里
  ///
  /// # 为什么是「环回地址 + /s/ 路径」
  /// ```text
  /// 用户看到的原文是：
  ///   Failed to open http://127.0.0.1:57209/s/18df.../
  /// 其中 127.0.0.1:<随机端口> 是**内置代理**，随进程退出就失效。
  /// 把它显示给用户有三个问题：
  ///   ① 用户看不懂，也无法据此判断是源的问题还是软件的问题（第 6 条原话）
  ///   ② 那个端口事后无法回连，写进截图只会误导排查
  ///   ③ 它暴露了内部实现（与本仓 CWE-532 同一条纪律）
  /// ```
  ///
  /// ⚠️ 只用于**文案**：日志与 AppLog 照旧记完整地址（那是排查用的）。
  ///
  /// ★★ 2026-10-19（Lead 修，`r3-dns` 复核时查出）：原正则只认 `/s/<id>` **一种形态**
  /// ```text
  //  原：RegExp(r'https?://(?:127\.0\.0\.1|localhost|\[::1\]):\d+/s/\S*')
  //  实测（Lead 亲自跑，四条输入对照）：
  //    ok    '…http://127.0.0.1:57106/s/18df9acc/.'  ⇒ '内置代理取不到这条流'
  //    LEAK  'LEAK http://127.0.0.1:1/'              ⇒ 原样输出
  //    LEAK  'boom http://127.0.0.1:9999/api/v2/…' ⇒ 原样输出
  //    LEAK  '取流失败 http://localhost:2080/movie/x.mp4' ⇒ 原样输出
  //  ⇒ 换端口/换路径就直接漏，与本函数自己写的三条理由（用户看不懂 /
  //    端口失效会误导排查 / 暴露内部实现）**直接冲突**。
  //  ⇒ 修法：**不锚定任何路径**，环回 host + 端口后面一律吃掉。
  // ```
  ///
  /// ⚠️ 为什么不能贪吃过头：`\S*` 会把**紧跟其后的标点与后续文字**一起吞掉
  ///   （例如「取流失败(地址)后重试」里的 `)` 与「后重试」）。
  ///   而环回 URL 在句中几乎总是被空白、行尾或标点包围，所以**只吃 URL 自身的字符集**。
  ///
  /// ★★ 2026-10-19（Lead 第三次修）：字符类**只放 URL 真正可能出现的 ASCII 字符**
  /// ```text
  /// 放： A-Za-z0-9 - . _ ~ % : / ? # [ ] @ & = + ;
  /// 不放： ) ] } > ' " ` , ! * (   ← 这些是**句子结构**，不是 URL
  ///       其它一切（含全部 CJK）也**不在集合内** ⇒ 天然终止匹配
  /// ```
  /// ⇒ 好处有两层，不必再单独维护一份「中文标点」清单：
  ///   ① `)` 后面的正文**根本进不来**（不是进来了再剪掉）
  ///   ② query `?a=1&b=2` **保得住**（`? & =` 都在集合里）
  ///      —— 第一版把 ASCII 标点排掉是为了救 `)`，结果把 query 也吃掉了；
  ///      这里改为**精确列出 URL 字符**，两个问题一起消失。
  static final RegExp _loopbackProxyUrl = RegExp(
    r'https?://(?:127\.0\.0\.1|localhost|\[::1\])(?::\d+)?(?:[/?#][A-Za-z0-9\-._~%:/?#\[\]@&=+;,]*)?',
    caseSensitive: false,
  );

  /// 把内部代理地址从**用户可见文案**里抹掉
  ///
  /// 替换成一句中性说明，而不是留空 —— 留空会让句子读起来像被截断了。
  ///
  /// ★★ 2026-10-19（Lead 第二次修，`r4-dialog` 复核时查出的真缺陷）：
  /// 第一版只把 **CJK 标点**排除在字符类外，**ASCII 标点仍在射程内** ⇒
  /// ```text
  /// IN : '取流失败(http://127.0.0.1:8080/s/x)后重试'
  /// OUT: '取流失败(（内置代理地址）'      ← ')' 连同「后重试」三个字全没了
  /// IN : 'see http://127.0.0.1:8080/s/x, retry'
  /// OUT: 'see （内置代理地址） retry'    ← ', ' 被吃
  /// ```
  /// ★ 这正是本函数注释里说的那种「缺字句」，只是发生在 ASCII 上。
  ///
  /// # 为什么是「字符类 + 事后剪尾」两条一起上，而不是只改字符类
  /// ```text
  /// 只把 ASCII 标点排进字符类 ⇒ 修复上面两条，但 URL 的 query 会被吃掉：
  ///   '…/api?a=1&b=2' 里 '&'、'=' 一旦排掉 → 只剩 '?a'，信息错得**更隐蔽**。
  /// 而 `)` 这条**事后剪尾救不回来** —— 它已经被字符类吃进 match 里了。
  /// ⇒ 两条必须同时上：字符类负责「别多吞」，剪尾负责「别把尾随标点带走」。
  /// ```
  static String hideInternalUrls(String raw) {
    if (raw.isEmpty) return raw;

    // ① 正则逐字匹配，但每个 match 命中后**剪掉尾随标点**
    const tailPunct = '.,;:!?)]}>\'"`';
    final buf = StringBuffer();
    var last = 0;
    for (final m in _loopbackProxyUrl.allMatches(raw)) {
      var hit = m[0]!;
      var cut = 0;
      while (hit.length - cut > 1 &&
          tailPunct.contains(hit[hit.length - 1 - cut])) {
        cut++;
      }
      buf
        ..write(raw.substring(last, m.start))
        ..write('（内置代理地址）')
        ..write(hit.substring(hit.length - cut));
      last = m.end;
    }
    buf.write(raw.substring(last));
    var s = buf.toString();

    // 抹掉之后会剩下「Failed to open （内置代理地址）」这种英文尾巴，
    // 整句替换成中文（**只认这一种已知形态**，别的英文原样留着）
    s = s.replaceAll(
      RegExp(r'Failed to open\s*（内置代理地址）\.?', caseSensitive: false),
      '内置代理取不到这条流',
    );
    return s.trim();
  }

  static final RegExp _playbackUrls = RegExp(
    r'''(?:https?|rtmps?|rtsps?)://[^\s<>"]+''',
    caseSensitive: false,
  );
  static final RegExp _remoteOpenFailure = RegExp(
    r'''failed to open\s+(?:https?|rtmps?|rtsps?)://[^\s<>"]+'''
    r'''(?:\r?\n[ \t]*(?:[?&][^\s<>"]+|[A-Fa-f0-9]{32,}[^\s<>"]*))*''',
    caseSensitive: false,
  );
  // mpv may report a URI reference without its scheme or host. Bound ASCII
  // address tokens so adjacent CJK explanations do not become part of a URL.
  static const _referenceCharacters =
      r'''[A-Za-z0-9\-._~%:/?#\[\]@&=+;,!'()*$]''';
  static final RegExp _relativeOpenFailure = RegExp(
    r'failed to open\s+(?:/{1,2}[A-Za-z0-9%._~-]|[A-Za-z0-9%._~-]+/)'
    '$_referenceCharacters*'
    r'(?:\r?\n[ \t]*(?:[?&]|[A-Za-z0-9_+=%\-]{32,})'
    '$_referenceCharacters*)*',
    caseSensitive: false,
  );
  static final RegExp _rootRelativeReference = RegExp(
    r'''(^|[^A-Za-z0-9\-._~%:/?#\[\]@&=+])'''
    r'''((?://[A-Za-z0-9%._~:\[\]\-]+[/=?#]|/[A-Za-z0-9%._~\-]+[/=?#])'''
    '$_referenceCharacters*)',
  );
  static final RegExp _credentialHeaders = RegExp(
    r'^(\s*(?:authorization|proxy-authorization|cookie|set-cookie)\s*:)[^\r\n]*',
    caseSensitive: false,
    multiLine: true,
  );
  static final RegExp _credentialAssignments = RegExp(
    r'''(\b(?:access[_-]?token|refresh[_-]?token|token|api[_-]?key|apikey|secret|password|passwd|pwd|authorization|auth|signature|sign|cookie|set-cookie)\b["']?\s*[:=]\s*)(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s&,;\r\n]+)''',
    caseSensitive: false,
  );
  static final RegExp _authorizationValue = RegExp(
    r'\b(Bearer|Basic)\s+[A-Za-z0-9\-._~+/=]{6,}',
    caseSensitive: false,
  );

  static String _hiddenReference(String hit, String replacement) {
    var end = hit.length;
    while (end > 0 && '.,;:!?)]}>\'"`'.contains(hit[end - 1])) {
      end--;
    }
    return '$replacement${hit.substring(end)}';
  }

  /// User-visible text and log exports; classification reads the raw error.
  static String forDisplay(String raw, {bool assumeLoopbackProxy = true}) {
    var text = stripHostErrorNoise(raw);
    text = _sanitizeUpstreamSourceLinkError(text);
    if (assumeLoopbackProxy) text = hideInternalUrls(text);
    text = text.replaceAll(_remoteOpenFailure, '无法打开播放地址');
    text = text.replaceAllMapped(
      _relativeOpenFailure,
      (match) => _hiddenReference(match[0]!, '无法打开播放地址'),
    );
    text = text.replaceAllMapped(_playbackUrls, (match) {
      final hit = match[0]!;
      var end = hit.length;
      while (end > 0 && '.,;:!?'.contains(hit[end - 1])) {
        end--;
      }
      return '（播放地址已隐藏）${hit.substring(end)}';
    });
    text = text.replaceAllMapped(
      _rootRelativeReference,
      (match) => '${match[1]}${_hiddenReference(match[2]!, '（播放地址已隐藏）')}',
    );
    text = text.replaceAllMapped(
      _credentialHeaders,
      (match) => '${match[1]} （凭据已隐藏）',
    );
    text = text.replaceAllMapped(
      _authorizationValue,
      (match) => '${match[1]} （凭据已隐藏）',
    );
    return text.replaceAllMapped(
      _credentialAssignments,
      (match) => '${match[1]}（凭据已隐藏）',
    );
  }

  /// 归因：把一条失败**归到几类之一**（第 6 条）
  ///
  /// # 判据全部来自**实测读数**（不是猜）
  ///
  /// ```text
  /// 代理（B 类）—— 证据最硬，排最前
  ///   · 「取流失败: error sending request for url (…)」
  ///     实测：rust/sourin_core/src/streamproxy.rs 的 BAD_GATEWAY 正文
  ///   · 「内置代理地址」（hideInternalUrls 的产物）
  ///   · Connection refused / 连接被拒绝
  ///
  /// 源站权限（E 类，不绕过）
  ///   · 原文含「大会员 / 会员 / VIP / 付费 / 地区 / 版权 / 无权」
  ///   · 结构化 kind = unauthorized
  ///
  /// 源站限流（F 类）
  ///   · 5xx / 429 / 明确的「限流」；普通超时不能证明失败在哪一侧。
  ///
  /// 媒体输入未识别
  ///   · Failed to recognize file format / Invalid data found
  ///   · 尚未收到媒体字节时也可能出现，不据此归责播放器或网络。
  ///
  /// 解码（A 类）
  ///   · mpv 的编解码错误原句（Could not open codec / Unsupported / codec）
  ///
  /// 源解析（D 类）
  ///   · 「没有可播放的地址」「无法路由」/ 候选列表为空
  /// ```
  ///
  /// ⚠️ 判据顺序：**代理 → 权限 → 限流 → 解码 → 源**。
  ///    代理排最前是因为那条 502 正文只有代理会产出；
  ///    解码排在源前面，是因为「取到流但解不了」比「源没给地址」更具体。
  /// 从一段错误文本里抠出**明确的** HTTP 状态码（没有就返回 null）
  ///
  /// # 为什么要这么小心（不能简单 `contains('403')`）
  /// ```text
  /// 反例（都会造成误判）：
  ///   「第 403 集不存在」      ← 集数
  ///   「视频时长 403 秒」      ← 时长
  ///   「403号房间」            ← 房间号
  ///   「/videos/202503/20/...」← 路径里的数字
  /// ```
  /// ⇒ 只认**带协议上下文**的形态：
  /// ```text
  /// http 403 / http/1.1 403 / 403 forbidden / status=403 / status: 403
  /// 以及**整段文本恰好就是**一个三位状态码（如 "403"）
  /// ```
  /// ⚠️ 只认 100..599 区间 —— 避免把年份、id 之类当成状态码。
  static int? _extractHttpStatus(String lower) {
    /*
     * ★ 先做**排除**：文本里含 URL 时不认「裸三位数」与 `http<数字>` 形态
     *
     * # 实测踩到的误判（本文件的门禁抓到的，不是猜的）
     * ```text
     * 输入: https://cdn.example.com/videos/202503/20/x.m3u8
     * 改前: 正则 `http[/\s]*[0-9.]*\s*(\d{3})` 从 "…/202503/…" 里
     *       抠出 "503" ⇒ 归成 network（源站限流）—— 完全错误的归因
     * ```
     * URL 里的数字是**路径/时间戳**，与状态码无关。
     * ⇒ 含 `://` 的文本一律不认裸数字，只认显式的 `status=NNN` 或 `NNN Forbidden`。
     */
    final looksLikeUrl = lower.contains('://');

    // ① 带协议/状态上下文
    for (final re in <RegExp>[
      // `http 403` / `http/1.1 403` / `http status 403` / `HTTP error 429`
      //
      // ⚠️ 必须要求 http 后面**紧跟**可选版本号再是状态码，
      //    且**不许**跨越 `/` 之外的路径字符 —— 否则会从 URL 里抠数字。
      RegExp(r'\bhttp(?:/[0-9.]*)?\s+(?:(?:status|error)\s*[:=]?\s*)?(\d{3})\b'),
      RegExp(r'\bstatus\s*[:=]\s*(\d{3})\b'),
      RegExp(
        r'\b(\d{3})\s+(?:forbidden|unauthorized|too\s+many|'
        r'internal\s+server|bad\s+gateway|service\s+unavailable|'
        r'gateway\s+time-?out|not\s+found)\b',
      ),
    ]) {
      final m = re.firstMatch(lower);
      if (m != null) {
        final n = int.tryParse(m.group(1) ?? '');
        if (n != null && n >= 100 && n <= 599) return n;
      }
    }
    // ② 整段文本恰好就是一个状态码（插件/代理有时只回这三个字符）
    //
    // ⚠️ 含 URL 时**不认**这一条：URL 里恰好只有三位数字的情形不该被当状态码。
    if (!looksLikeUrl) {
      final whole = lower.trim();
      if (RegExp(r'^\d{3}$').hasMatch(whole)) {
        final n = int.tryParse(whole);
        if (n != null && n >= 100 && n <= 599) return n;
      }
    }
    return null;
  }

  static final RegExp _htmlTagNoise = RegExp(r'<[^>]+>');
  static final RegExp _ipv4Like = RegExp(
    r'\b(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?\b',
  );
  static final RegExp _ipv6Like = RegExp(
    r'\[?[0-9a-fA-F]{0,4}:[0-9a-fA-F:]{2,}\]?(?::\d{1,5})?',
  );
  static final RegExp _internalClassNoise = RegExp(
    r'\b(?:SourinCoreException|SocketException|HandshakeException|HttpException|ClientException|FormatException|StateError|PlatformException)\b(?:\s*\([^)]*\))?\s*[:：]?\s*',
  );

  /// 面向具体原因/反馈摘要的二次脱敏与清洗：
  /// 去除 HTML 标签、宿主内部类名、完整 URL/回环地址/内网 IP/凭据并压缩空白。
  static String sanitizeReasonText(String? raw, {int maxChars = 120}) {
    if (raw == null) return '';
    var text = raw.replaceAll(_htmlTagNoise, ' ');
    text = forDisplay(text);
    text = text.replaceAll(_internalClassNoise, '');
    text = text.replaceAll(_ipv4Like, '（网络地址已隐藏）');
    text = text.replaceAllMapped(_ipv6Like, (match) {
      final hit = match[0] ?? '';
      if (hit.contains('::') || ':'.allMatches(hit).length >= 3) {
        return '（网络地址已隐藏）';
      }
      return hit;
    });
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return '';
    if (maxChars > 0 && text.runes.length > maxChars) {
      final cut = String.fromCharCodes(text.runes.take(maxChars - 1)).trimRight();
      return '$cut…';
    }
    return text;
  }

  static String _stageLabelOf(String stage) => switch (stage) {
    'manifest' => '播放列表',
    'segment' => '视频分片',
    _ => '媒体流',
  };

  static String? _reasonCodeToChinese(String? reasonCode, {String? transport}) {
    switch (reasonCode) {
      case 'geo_blocked':
        return '上游返回地区或版权访问限制';
      case 'auth_required':
        return '上游要求登录或鉴权';
      case 'link_expired':
        return '播放链接签名已过期';
      case 'hotlink_blocked':
        return '上游触发防盗链拦截';
      case 'forbidden':
        return '上游拒绝访问该资源';
      case 'not_found':
        return '上游资源不存在或已下线';
      case 'rate_limited':
        return '上游触发访问频率限制';
      case 'upstream_server_error':
        return '上游媒体服务器返回异常';
      case 'upstream_timeout':
        return '请求上游媒体响应超时';
      case 'dns_failed':
        return '上游域名解析失败';
      case 'tls_failed':
        return '上游证书校验或安全连接失败';
      case 'connect_failed':
        return '无法建立到上游服务器的连接';
      case 'read_failed':
        return '读取上游媒体流中断';
      case 'policy_blocked':
        return '上游媒体来源未通过安全策略校验';
    }
    switch (transport) {
      case 'tls_expired':
        return '上游媒体服务器证书已过期';
      case 'tls':
        return '上游证书校验或安全连接失败';
      case 'timeout':
        return '请求上游媒体响应超时';
      case 'read':
        return '读取上游媒体流中断';
      case 'policy':
        return '上游媒体来源未通过安全策略校验';
    }
    return null;
  }

  static bool _shouldSuggestProxyBypass({
    required PlaybackFailureKind kind,
    required String? upstreamHost,
    String? reasonCode,
    int? httpStatus,
  }) {
    if (kind == PlaybackFailureKind.timeout) return false;
    if (upstreamHost == null || upstreamHost.isEmpty) return false;
    if (reasonCode == 'geo_blocked' ||
        reasonCode == 'forbidden' ||
        reasonCode == 'connect_failed' ||
        reasonCode == 'hotlink_blocked' ||
        reasonCode == 'dns_failed' ||
        reasonCode == 'tls_failed') {
      return true;
    }
    return httpStatus == 403 || httpStatus == 451;
  }

  static String? _stripProxyKeywordForTimeout(String? text) {
    if (text == null || text.isEmpty) return text;
    if (!text.contains('代理')) return text;
    final cleaned = text
        .replaceAll('内置代理', '媒体服务')
        .replaceAll('代理', '网络通道')
        .trim();
    return cleaned.isEmpty ? '等待媒体响应超时' : cleaned;
  }

  /// 将本地流代理上报的结构化失败快照映射为 [PlaybackFailure]。
  ///
  /// 兼容性约束：当 [StreamProxyFailure.reasonCode]、[StreamProxyFailure.upstreamHint]、
  /// [StreamProxyFailure.upstreamHost] 均缺失时，返回的 `kind` / `detail` / `canRetry` /
  /// `canSwitchSource` 与历史实现逐字一致，且不附加新增诊断字段。
  static PlaybackFailure? fromStreamProxyFailure(StreamProxyFailure failure) {
    final base = _classifyProxyFailureCore(failure);
    if (base == null) return null;

    final hasExtended =
        failure.reasonCode != null ||
        failure.upstreamHint != null ||
        failure.upstreamHost != null;
    if (!hasExtended) return base;

    final safeHost = StreamProxyFailure.sanitizePublicHost(failure.upstreamHost);
    final sanitizedHint = sanitizeReasonText(failure.upstreamHint);
    var specific = sanitizedHint.isNotEmpty
        ? sanitizedHint
        : (_reasonCodeToChinese(
            failure.reasonCode,
            transport: failure.transport,
          ) ??
          (failure.status == 451 ? '上游返回地区或版权访问限制' : null));

    final proxyBypassSuggested = _shouldSuggestProxyBypass(
      kind: base.kind,
      upstreamHost: safeHost,
      reasonCode: failure.reasonCode,
      httpStatus: failure.status,
    );
    final retryableAfterBypassOrRefresh =
        proxyBypassSuggested ||
        failure.status == 403 ||
        failure.status == 451 ||
        failure.reasonCode == 'geo_blocked' ||
        failure.reasonCode == 'forbidden' ||
        failure.reasonCode == 'hotlink_blocked' ||
        failure.reasonCode == 'link_expired';
    final canRetry = retryableAfterBypassOrRefresh ? true : base.canRetry;
    if (base.kind == PlaybackFailureKind.timeout) {
      specific = _stripProxyKeywordForTimeout(specific) ?? '请求上游媒体响应超时';
    }

    return PlaybackFailure(
      kind: base.kind,
      detail: base.detail,
      canRetry: canRetry,
      canSwitchSource: base.canSwitchSource,
      specificReason: specific,
      upstreamHost: safeHost,
      httpStatus: failure.status,
      stageLabel: _stageLabelOf(failure.stage),
      reasonCode: failure.reasonCode,
      proxyBypassSuggested: proxyBypassSuggested,
    );
  }

  /// 归因：把一条失败**归到几类之一**（第 6 条）
  ///
  /// 判据顺序见本方法内注释
  ///（HTTP 状态码 → 超时窗 → 代理 → 权限 → 限流 → 解码 → 源）。
  ///
  /// [elapsed] = 从**发起起播**到这条错误到达的耗时（`null` = 调用方没计时）。
  /// 只有 mpv 那条「Failed to open」链路会传它 —— 原文里**没有耗时**，
  /// 想区分"等不及"与"真打不开"只能靠播放器自己计时（见 `PlaybackFailureKind.timeout`）。
  static PlaybackFailure? _classifyProxyFailureCore(StreamProxyFailure failure) {
    final status = failure.status;
    final isSegment = failure.stage == 'segment';
    final isManifest = failure.stage == 'manifest';
    if (failure.origin == 'parser') {
      if (status == 404 || status == 410) {
        final detail = isSegment
            ? (failure.redirectedCrossHost
                ? '解析器返回的跳转分片不存在（HTTP $status）'
                : '解析器返回的视频分片不存在（HTTP $status）')
            : (isManifest
                ? '解析器返回的播放列表不存在（HTTP $status）'
                : '解析器返回的播放地址不存在（HTTP $status）');
        return PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: detail,
        );
      }
      if (status == 401 || status == 403) {
        final detail = isSegment
            ? '解析器返回的视频分片拒绝访问（HTTP $status）'
            : '解析器返回的播放地址拒绝访问（HTTP $status）';
        return PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: detail,
        );
      }
      if (status != null && (status == 429 || (status >= 500 && status <= 599))) {
        final detail = isSegment
            ? '解析器返回的分片服务异常（HTTP $status）'
            : '解析器服务异常（HTTP $status）';
        return PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: detail,
        );
      }
      if (status != null) {
        return PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: '解析器返回的播放流异常（HTTP $status）',
        );
      }
      if (failure.transport == 'timeout') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: '请求解析器返回的播放流超时',
        );
      }
      if (failure.transport == 'read') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: '读取解析器返回的播放列表失败',
        );
      }
      if (failure.transport == 'tls_expired') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: '解析器返回的播放地址证书已过期',
          canRetry: false,
        );
      }
      if (failure.transport == 'tls') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: '解析器返回的播放地址证书校验失败',
          canRetry: false,
        );
      }
      if (failure.transport != null) {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: '无法连接解析器返回的播放地址',
        );
      }
      if (failure.reasonCode != null) {
        final code = failure.reasonCode!;
        if (code == 'upstream_timeout') {
          return const PlaybackFailure(
            kind: PlaybackFailureKind.parserFailure,
            detail: '请求解析器返回的播放流超时',
          );
        }
        if (code == 'tls_failed') {
          return const PlaybackFailure(
            kind: PlaybackFailureKind.parserFailure,
            detail: '解析器返回的播放地址证书校验失败',
            canRetry: false,
          );
        }
        return PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: _reasonCodeToChinese(code) ?? '解析器返回的播放流不可用',
          canRetry: code != 'auth_required' && code != 'policy_blocked',
        );
      }
      return null;
    }

    if (failure.origin == 'plugin') {
      if (status != null) {
        final detail = isSegment
            ? '插件返回的播放分片不可用（HTTP $status）'
            : (isManifest
                ? '插件返回的播放列表不可用（HTTP $status）'
                : '插件返回的播放地址不可用（HTTP $status）');
        return PlaybackFailure(
          kind: PlaybackFailureKind.source,
          detail: detail,
        );
      }
      if (failure.transport == 'timeout') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.source,
          detail: '请求插件返回的播放流超时',
        );
      }
      if (failure.transport == 'read') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.source,
          detail: '读取插件返回的播放列表失败',
        );
      }
      if (failure.transport == 'tls_expired') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.source,
          detail: '插件返回的播放地址证书已过期',
          canRetry: false,
        );
      }
      if (failure.transport == 'tls') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.source,
          detail: '插件返回的播放地址证书校验失败',
          canRetry: false,
        );
      }
      if (failure.transport != null) {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.source,
          detail: '无法连接插件返回的播放地址',
        );
      }
      if (failure.reasonCode != null) {
        final code = failure.reasonCode!;
        if (code == 'upstream_timeout') {
          return const PlaybackFailure(
            kind: PlaybackFailureKind.source,
            detail: '请求插件返回的播放流超时',
          );
        }
        if (code == 'tls_failed') {
          return const PlaybackFailure(
            kind: PlaybackFailureKind.source,
            detail: '插件返回的播放地址证书校验失败',
            canRetry: false,
          );
        }
        return PlaybackFailure(
          kind: PlaybackFailureKind.source,
          detail: _reasonCodeToChinese(code) ?? '插件返回的播放地址不可用',
          canRetry: code != 'auth_required' && code != 'policy_blocked',
        );
      }
      return null;
    }

    if (status == 404 || status == 410) {
      final detail = isSegment
          ? (failure.redirectedCrossHost
              ? '源站跳转后的视频分片不存在（HTTP $status）'
              : '源站视频分片不存在（HTTP $status）')
          : (isManifest
              ? '源站播放列表不存在（HTTP $status）'
              : '源站媒体地址不存在（HTTP $status）');
      return PlaybackFailure(
        kind: PlaybackFailureKind.remoteMediaFailure,
        detail: detail,
      );
    }
    if (status == 401 || status == 403) {
      final detail = isSegment
          ? '源站拒绝访问视频分片（HTTP $status）'
          : '源站拒绝访问播放地址（HTTP $status）';
      return PlaybackFailure(
        kind: PlaybackFailureKind.remoteMediaFailure,
        detail: detail,
        // HTTP 403 常见于代理/VPN 出口拦截、地域限制或防盗链签名过期，调整网络或刷新地址后重试可恢复。
        canRetry: status == 403,
      );
    }
    if (status != null && (status == 429 || (status >= 500 && status <= 599))) {
      final detail = status == 429
          ? '源站限制了请求频率（HTTP 429）'
          : (isSegment
              ? '源站视频分片服务异常（HTTP $status）'
              : '源站服务器异常（HTTP $status）');
      return PlaybackFailure(
        kind: PlaybackFailureKind.network,
        detail: detail,
      );
    }
    if (status != null) {
      return PlaybackFailure(
        kind: PlaybackFailureKind.remoteMediaFailure,
        detail: '源站媒体返回异常（HTTP $status）',
      );
    }
    if (failure.transport == 'timeout') {
      return const PlaybackFailure(
        kind: PlaybackFailureKind.timeout,
        detail: '等待源站媒体响应超时',
      );
    }
    if (failure.transport == 'read') {
      return const PlaybackFailure(
        kind: PlaybackFailureKind.remoteMediaFailure,
        detail: '读取源站播放列表失败',
      );
    }
    if (failure.transport == 'tls_expired') {
      return const PlaybackFailure(
        kind: PlaybackFailureKind.remoteMediaFailure,
        detail: '源站媒体地址证书已过期',
        canRetry: false,
      );
    }
    if (failure.transport == 'tls') {
      return const PlaybackFailure(
        kind: PlaybackFailureKind.remoteMediaFailure,
        detail: '源站媒体地址证书校验失败',
        canRetry: false,
      );
    }
    if (failure.transport != null) {
      return const PlaybackFailure(
        kind: PlaybackFailureKind.unknown,
        detail: '无法连接源站媒体地址',
      );
    }
    if (failure.reasonCode != null) {
      final code = failure.reasonCode!;
      if (code == 'upstream_timeout') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.timeout,
          detail: '等待源站媒体响应超时',
        );
      }
      if (code == 'dns_failed') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.mediaDns,
          detail: mediaDnsMessage,
        );
      }
      if (code == 'rate_limited' || code == 'upstream_server_error') {
        return PlaybackFailure(
          kind: PlaybackFailureKind.network,
          detail: _reasonCodeToChinese(code) ?? '源站服务器异常',
        );
      }
      if (code == 'geo_blocked' ||
          code == 'forbidden' ||
          code == 'hotlink_blocked' ||
          code == 'link_expired') {
        return PlaybackFailure(
          kind: PlaybackFailureKind.remoteMediaFailure,
          detail: _reasonCodeToChinese(code) ?? '源站拒绝访问播放地址',
          canRetry: true,
        );
      }
      if (code == 'auth_required' ||
          code == 'policy_blocked' ||
          code == 'tls_failed') {
        return PlaybackFailure(
          kind: PlaybackFailureKind.remoteMediaFailure,
          detail: _reasonCodeToChinese(code) ?? '源站拒绝访问播放地址',
          canRetry: false,
        );
      }
      if (code == 'not_found' || code == 'read_failed') {
        return PlaybackFailure(
          kind: PlaybackFailureKind.remoteMediaFailure,
          detail: _reasonCodeToChinese(code) ?? '源站媒体地址不可用',
        );
      }
      if (code == 'connect_failed') {
        return const PlaybackFailure(
          kind: PlaybackFailureKind.unknown,
          detail: '无法连接源站媒体地址',
        );
      }
      return const PlaybackFailure(
        kind: PlaybackFailureKind.unknown,
        detail: '源站媒体暂时不可用',
      );
    }
    return null;
  }

  static bool _isNonMediaPrecheckError(String text) {
    return text.contains('返回的是播放网页') ||
        text.contains('返回的是纯文本内容') ||
        text.contains('解析接口返回了错误响应') ||
        text.contains('未返回可播放的媒体流') ||
        text.contains('未解析出可播放的媒体流');
  }

  static String _stripRedactedPlaceholders(String text) {
    var cleaned = text.replaceAll(
      RegExp(
        r'\b(?:for|from|to|on|at)\s*（(?:内置代理地址|播放地址已隐藏|网络地址已隐藏)）',
        caseSensitive: false,
      ),
      '',
    );
    cleaned = cleaned.replaceAll(
      RegExp(r'（(?:内置代理地址|播放地址已隐藏|网络地址已隐藏)）'),
      '',
    );
    cleaned = cleaned.replaceAll(RegExp(r'\s+'), ' ').trim();
    cleaned = cleaned.replaceFirst(RegExp(r'[:：,，;；\-\s]+$'), '').trim();
    return cleaned;
  }

  static bool _isParserStageError(String lower, String text) {
    return text.contains('解析器') ||
        text.contains('解析接口') ||
        text.contains('播放地址解析') ||
        text.contains('播放解析');
  }

  static bool _isPlayerKernelError(String lower, PlaybackFailureKind kind) {
    if (kind == PlaybackFailureKind.decode ||
        kind == PlaybackFailureKind.unreadableMedia ||
        kind == PlaybackFailureKind.timeout) {
      return true;
    }
    const kernelMarkers = <String>[
      'failed to recognize file format',
      'invalid data found',
      'could not open codec',
      'unsupported',
      'demux',
      'codec',
      'end of file',
      'eof',
      'broken pipe',
      'connection reset',
      'io error',
      'ffmpeg',
      'mpv',
      '解码',
      '封装',
      '未出画面',
    ];
    return kernelMarkers.any(lower.contains);
  }

  static String? _extractPlayerKernelReason(
    String lower,
    String display,
    PlaybackFailureKind kind,
  ) {
    if (kind == PlaybackFailureKind.timeout) {
      return '播放器在超时时间内未收到可用媒体首字节';
    }
    if (lower.contains('failed to recognize file format') ||
        lower.contains('invalid data found')) {
      return '播放器未能识别返回的数据格式（可能为空流、加密流或非视频数据）';
    }
    if (lower.contains('could not open codec') ||
        lower.contains('unsupported') ||
        lower.contains('不支持的格式') ||
        lower.contains('codec')) {
      final cleaned = _stripRedactedPlaceholders(sanitizeReasonText(display));
      return cleaned.isNotEmpty ? '音视频解码失败：$cleaned' : '音视频编解码器不支持或打开失败';
    }
    if (lower.contains('demux')) {
      final cleaned = _stripRedactedPlaceholders(sanitizeReasonText(display));
      return cleaned.isNotEmpty ? '解封装失败：$cleaned' : '媒体容器解封装失败';
    }
    if (lower.contains('end of file') || RegExp(r'\beof\b').hasMatch(lower)) {
      return '媒体流提前结束（EOF），上游连接可能被中断';
    }
    if (lower.contains('connection reset') || lower.contains('broken pipe')) {
      return '媒体流读取过程中连接被远端重置';
    }
    final cleaned = _stripRedactedPlaceholders(sanitizeReasonText(display));
    return cleaned.isNotEmpty ? cleaned : null;
  }

  static PlaybackFailure _attachClassifiedDetails(
    PlaybackFailure base, {
    required String rawLower,
    required String rawText,
    required String display,
    required bool fromCoreException,
    required bool hadCandidates,
    int? httpCode,
    String? precheckReason,
    int? precheckHttpStatus,
    String? precheckHost,
  }) {
    final cleanPrecheck = sanitizeReasonText(precheckReason);
    final safePrecheckHost = StreamProxyFailure.sanitizePublicHost(precheckHost);
    if (cleanPrecheck.isNotEmpty) {
      final effectiveStatus = precheckHttpStatus ?? httpCode;
      return PlaybackFailure(
        kind: base.kind,
        detail: base.detail,
        canRetry: base.canRetry,
        canSwitchSource: base.canSwitchSource,
        specificReason: base.kind == PlaybackFailureKind.timeout
            ? _stripProxyKeywordForTimeout(cleanPrecheck)
            : cleanPrecheck,
        upstreamHost: safePrecheckHost,
        httpStatus: effectiveStatus,
        stageLabel: '地址预检',
        proxyBypassSuggested: _shouldSuggestProxyBypass(
          kind: base.kind,
          upstreamHost: safePrecheckHost,
          httpStatus: effectiveStatus,
        ),
      );
    }

    String? stageLabel;
    String? specificReason;
    final cleanDisplay = sanitizeReasonText(display);

    if (_isNonMediaPrecheckError(rawText)) {
      stageLabel = '地址预检';
      specificReason = cleanDisplay.isNotEmpty ? cleanDisplay : null;
    } else if (_isPlayerKernelError(rawLower, base.kind)) {
      stageLabel = '播放器内核';
      specificReason = _extractPlayerKernelReason(rawLower, display, base.kind);
    } else if (base.kind == PlaybackFailureKind.parserFailure ||
        _isParserStageError(rawLower, rawText)) {
      stageLabel = '解析器';
      specificReason = cleanDisplay.isNotEmpty ? cleanDisplay : null;
    } else if (base.kind == PlaybackFailureKind.source &&
        (fromCoreException ||
            !hadCandidates ||
            rawLower.contains('没有可播放的地址') ||
            rawLower.contains('无法路由') ||
            rawLower.contains('解析') ||
            rawLower.contains('脚本') ||
            rawLower.contains('插件'))) {
      stageLabel = '插件取址';
      specificReason = cleanDisplay.isNotEmpty ? cleanDisplay : null;
    }

    if (stageLabel == null && specificReason == null && httpCode == null) {
      return base;
    }

    if (base.kind == PlaybackFailureKind.timeout) {
      specificReason = _stripProxyKeywordForTimeout(specificReason);
    }

    return PlaybackFailure(
      kind: base.kind,
      detail: base.detail,
      canRetry: base.canRetry,
      canSwitchSource: base.canSwitchSource,
      specificReason: specificReason,
      upstreamHost: safePrecheckHost,
      httpStatus: precheckHttpStatus ?? httpCode,
      stageLabel: stageLabel,
      proxyBypassSuggested: _shouldSuggestProxyBypass(
        kind: base.kind,
        upstreamHost: safePrecheckHost,
        httpStatus: precheckHttpStatus ?? httpCode,
      ),
    );
  }

  static bool _isUpstreamSourceLinkFailure(String lower, String text) {
    if (text.contains('未提供可点链接') ||
        text.contains('未解出可点链接') ||
        text.contains('没解出可点链接') ||
        text.contains('源站链接已失效') ||
        text.contains('分享链接已失效')) {
      return true;
    }
    if (lower.contains('check-links')) {
      return true;
    }
    return false;
  }

  static String _sanitizeUpstreamSourceLinkError(String text) {
    final lower = text.toLowerCase();
    if (!_isUpstreamSourceLinkFailure(lower, text)) return text;

    if (text.contains('未提供可点链接')) {
      return '源站未提供可用的播放链接，请换源或重新搜索该片';
    }
    if (lower.contains('check-links') || text.contains('{')) {
      return '源站链接已失效或无法解析';
    }
    return text;
  }

  static PlaybackFailure classify(
    Object? error, {
    String? kindHint,
    String? loginKind,
    bool hadCandidates = false,
    Duration? elapsed,
    int networkTimeoutSeconds = kPlaybackNetworkTimeoutSeconds,
    StreamProxyFailure? proxyFailure,
    String? streamOrigin,
    String? precheckReason,
    int? precheckHttpStatus,
    String? precheckHost,
  }) {
    final raw = error == null ? '' : error.toString();
    final fromCoreException = error is SourinCoreException;
    final text = stripHostErrorNoise(raw);
    final coreKind = kindHint ?? (error is SourinCoreException ? error.kind : null);
    const networkPrefix = 'network: ';
    final display = forDisplay(
      coreKind == 'network' && text.startsWith(networkPrefix)
          ? text.substring(networkPrefix.length)
          : text,
    );
    final lower = text.toLowerCase();

    PlaybackFailure finish(PlaybackFailure base, {int? httpCode}) =>
        _attachClassifiedDetails(
          base,
          rawLower: lower,
          rawText: text,
          display: display,
          fromCoreException: fromCoreException,
          hadCandidates: hadCandidates,
          httpCode: httpCode,
          precheckReason: precheckReason,
          precheckHttpStatus: precheckHttpStatus,
          precheckHost: precheckHost,
        );

    if (kindHint == null && error == mediaDnsMessage) {
      return finish(
        const PlaybackFailure(
          kind: PlaybackFailureKind.mediaDns,
          detail: mediaDnsMessage,
        ),
      );
    }

    // Only the structured ownership decision establishes this condition.
    // Upstream prose or a late HTTP error must not override that decision.
    if (kindHint == 'source_changed' ||
        (kindHint == null && error is SourinCoreException &&
            error.kind == 'source_changed')) {
      return const PlaybackFailure(
        kind: PlaybackFailureKind.configurationChanged,
        detail: '内容源配置已更新，请重试',
      );
    }

    // Only an explicit catalogue decision establishes this failure. Upstream
    // prose alone cannot prove which episode is missing from a selected line.
    if (kindHint == 'missing_episode') {
      return PlaybackFailure(
        kind: PlaybackFailureKind.missingEpisode,
        detail: display,
        canRetry: false,
      );
    }

    // 仅明确的登录要求展示登录操作，不从 HTTP 状态码推断。
    final requiredLogin =
        loginKind ?? (error is SourinCoreException ? error.loginKind : null);
    if (requiredLogin != null && requiredLogin.trim().isNotEmpty) {
      return PlaybackFailure(
        kind: PlaybackFailureKind.accountSignIn,
        detail: display,
        canRetry: false,
      );
    }

    if (coreKind == 'unauthorized' &&
        (text.startsWith('AList 拒绝访问（') ||
            text.startsWith('AList 已关闭访客访问（'))) {
      return PlaybackFailure(
        kind: PlaybackFailureKind.alistAccessDenied,
        detail: display,
        canRetry: false,
      );
    }

    final loopbackFailed =
        lower.contains('127.0.0.1') ||
        lower.contains('localhost') ||
        lower.contains('[::1]');

    final connectionRefused =
        lower.contains('connection refused') || lower.contains('连接被拒绝');
    final timeoutWindow = Duration(seconds: networkTimeoutSeconds);
    final withinTimeoutWindow =
        elapsed != null &&
        elapsed >= timeoutWindow - kPlaybackTimeoutWindowSlack &&
        elapsed <= timeoutWindow + kPlaybackTimeoutWindowSlack;

    if (proxyFailure != null && !connectionRefused) {
      final diagnosed = fromStreamProxyFailure(proxyFailure);
      if (diagnosed != null) return diagnosed;
    }

    if (_isParserStageError(lower, text) &&
        !lower.contains('会员') &&
        !lower.contains('vip') &&
        !lower.contains('权限') &&
        !lower.contains('需要登录')) {
      return finish(
        PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: display,
        ),
      );
    }

    if (_isUpstreamSourceLinkFailure(lower, text) &&
        !lower.contains('会员') &&
        !lower.contains('vip') &&
        !lower.contains('权限') &&
        !lower.contains('需要登录')) {
      return finish(
        PlaybackFailure(
          kind: PlaybackFailureKind.remoteMediaFailure,
          detail: display,
          canRetry: false,
          canSwitchSource: true,
        ),
      );
    }

    if (streamOrigin == 'parser' &&
        lower.contains('failed to open') &&
        !connectionRefused) {
      final parserDetail = !loopbackFailed
          ? display
          : (withinTimeoutWindow
                ? '请求解析器返回的播放流超时'
                : '解析器返回的播放地址无法打开');
      return finish(
        PlaybackFailure(
          kind: PlaybackFailureKind.parserFailure,
          detail: parserDetail,
        ),
      );
    }

    final httpCode = _extractHttpStatus(lower);
    if (httpCode != null) {
      // 401 / 403 ⇒ 源站权限/访问受限（403 常见于代理/VPN 拦截或防盗链过期，保留重试入口）
      if (httpCode == 401 || httpCode == 403) {
        return finish(
          PlaybackFailure(
            kind: PlaybackFailureKind.permission,
            detail: display,
            canRetry: httpCode == 403,
          ),
          httpCode: httpCode,
        );
      }
      if (httpCode == 504) {
        return finish(
          PlaybackFailure(kind: PlaybackFailureKind.timeout, detail: display),
          httpCode: httpCode,
        );
      }
      // 429 / 5xx ⇒ 源站限流或临时故障（F 类）
      if (httpCode == 429 || (httpCode >= 500 && httpCode <= 599)) {
        return finish(
          PlaybackFailure(
            kind: PlaybackFailureKind.network,
            detail: display,
          ),
          httpCode: httpCode,
        );
      }
      // 404 / 410 ⇒ 地址没了，归源解析失败
      if (httpCode == 404 || httpCode == 410) {
        return finish(
          PlaybackFailure(
            kind: PlaybackFailureKind.source,
            detail: display,
          ),
          httpCode: httpCode,
        );
      }
    }

    if (withinTimeoutWindow &&
        loopbackFailed &&
        lower.contains('failed to open')) {
      return finish(
        PlaybackFailure(
          kind: PlaybackFailureKind.timeout,
          detail: display,
          // 「等太久」是**可重试**的（mpv / 代理可能只是这一次慢）
          canRetry: true,
          // 换源也能绕开这一条慢流 —— 两种出路都成立
          canSwitchSource: true,
        ),
      );
    }
    final proxyDown =
        lower.contains('connection refused') ||
        lower.contains('连接被拒绝') ||
        // mpv 明确说「打不开」+ 目标是环回地址 ⇒ 是代理这一层
        (lower.contains('failed to open') && loopbackFailed);
    if (proxyDown) {
      return PlaybackFailure(
        kind: PlaybackFailureKind.proxy,
        detail: display,
        // 代理重启后重试通常就好；换源治不了代理
        canSwitchSource: false,
      );
    }

    if (lower.contains('取流失败')) {
      return finish(
        PlaybackFailure(kind: PlaybackFailureKind.source, detail: display),
      );
    }

    // ── ② 源站权限（E 类：只优化提示，不绕过）─────────────────────
    const permWords = <String>[
      '大会员',
      '会员',
      'vip',
      '付费',
      '购买',
      '订阅',
      '地区',
      '版权',
      '仅限',
      '无权',
      '没有权限',
      '权限不足',
      '需要登录',
      '登录后',
      'unauthorized',
    ];
    if (permWords.any(lower.contains) || kindHint == 'unauthorized') {
      return finish(
        PlaybackFailure(
          kind: PlaybackFailureKind.permission,
          detail: display,
          // ★ 权限问题重试一万次都一样 —— 不给重试按钮是**诚实**
          canRetry: false,
        ),
      );
    }

    const remoteWords = <String>['too many requests', '限流'];
    if (remoteWords.any(lower.contains)) {
      return finish(
        PlaybackFailure(
          kind: PlaybackFailureKind.network,
          detail: display,
        ),
      );
    }

    // A transport failure alone does not identify the remote site, proxy, or
    // local network. Keep the observation without assigning a failing owner.
    const requestFailureWords = <String>[
      'timeout',
      '超时',
      'timed out',
      '稍后',
      'temporarily',
    ];
    if (coreKind == 'network' || requestFailureWords.any(lower.contains)) {
      return finish(
        PlaybackFailure(
          kind: PlaybackFailureKind.unknown,
          detail: display,
        ),
      );
    }

    // Native format probing can fail before any media bytes arrive. Preserve
    // the observation without claiming an unsupported codec or a network cause.
    if (lower.contains('failed to recognize file format') ||
        lower.contains('invalid data found')) {
      return finish(
        PlaybackFailure(
          kind: PlaybackFailureKind.unreadableMedia,
          detail: display,
        ),
      );
    }

    // ── ④ 解码（A 类）────────────────────────────────────────────
    // 这几条是 libmpv 的原句，实测形态见本方法的文档
    const decodeWords = <String>[
      'could not open codec',
      'unsupported',
      'no video',
      '解码',
      'codec',
      '不支持的格式',
    ];
    if (decodeWords.any(lower.contains)) {
      return finish(
        PlaybackFailure(kind: PlaybackFailureKind.decode, detail: display),
      );
    }

    // ── ⑤ 源解析（D 类）──────────────────────────────────────────
    const srcWords = <String>[
      '没有可播放的地址',
      '不可播',
      '无法路由',
      'not found',
      'no playable',
      '找不到',
      '解析',
    ];
    if (srcWords.any(lower.contains) || !hadCandidates) {
      return finish(
        PlaybackFailure(kind: PlaybackFailureKind.source, detail: display),
      );
    }

    return finish(
      PlaybackFailure(kind: PlaybackFailureKind.unknown, detail: display),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════
//  N12 · 登录轮询失败**按真因分类**（Owner：「提示网络异常 这也是bug」）
// ═══════════════════════════════════════════════════════════════════════
//
// # 缺陷（改前）
//
// `lib/ui/widgets/provider_login_panel.dart` 的二维码轮询里是：
// ```dart
// } catch (_) {
//   _qrPolling = false;
//   if (mounted) setState(() => _qrMsg = '网络异常，重试中…');
//   return;
// }
// ```
// **catch-all 吞掉一切**，然后一律告诉用户「网络异常」。
//
// # 为什么这是缺陷（不是措辞问题）
//
// ```text
// 实测（轨道 H · 第 4 步）：
//   核心层 qr_login_start  ✓ 440ms 真申请成功
//   qr_login_poll 假 key   ✓ 42ms  status=Expired（正常返回，不抛）
//   qr_login_poll 真 key   ✓ 41ms  status=Pending（正常返回，不抛）
//   连打 3 次              ✓ 59/86/85ms 全 Pending，一次没抛
// ⇒ 网络其实一直是好的。那句「网络异常」是**猜的**。
// ```
// 用户看到「网络异常」会去查网线、换 Wi-Fi、重启路由 —— 全是白费。
// 这正是 Owner 第 6 条抱怨的同一个毛病：
// **「不知道是源的问题还是软件本身的问题」**。
//
// # 改法：**先分类，再说人话**
//
// ```text
// network   SocketException / TimeoutException / 'network:' 前缀 / 超时
//           ⇒ 「网络异常，重试中…」  ← 这时原文案是**对的**，保留
// notReady  核心未就绪 / dll 没绑上 / UnsupportedError
//           ⇒ 「核心未就绪，正在重试…」 ← 与网络无关，别让用户查网线
// other     其余
//           ⇒ 「轮询失败：<原文>」     ← 透传，但保留真因
// ```
//
// ⚠️ 分类是**纯函数**，不碰 UI、不碰网络 ⇒ 可以脱离界面直接单测。
class QrPollErrorText {
  const QrPollErrorText._();

  /// 网络类错误的关键词（命中即认为是真的网络问题）
  ///
  /// ⚠️ 用 `kind` 而不是只靠字符串：`SourinCoreException.kind` 是**结构化**的
  ///    （`network` 由核心侧判定），比从文案里猜可靠。
  static bool _isNetwork(Object? e) {
    final s = (e ?? '').toString().toLowerCase();
    // 结构化 kind 优先
    if (e is SourinCoreException && e.kind == 'network') return true;
    const words = <String>[
      'socketexception',
      'timeoutexception',
      'handshakeexception',
      'network:',
      'network is unreachable',
      'connection refused',
      'connection reset',
      'connection closed',
      'connection terminated',
      'failed host lookup',
      '超时',
      '网络',
      '连不上',
      '连接被',
    ];
    return words.any(s.contains);
  }

  /// 「核心还没准备好」类错误
  ///
  /// ```text
  /// 实测形态（lib/core/ffi.dart）：
  ///   UnsupportedError('不支持的平台: …')
  ///   DynamicLibrary.open 失败（dll 不在）
  ///   核心尚未启动 / 核心不可用
  /// ```
  /// 这些**与网络毫无关系**，告诉用户「网络异常」是纯粹的误导。
  static bool _isNotReady(Object? e) {
    final s = (e ?? '').toString().toLowerCase();
    if (e is UnsupportedError) return true;
    const words = <String>[
      '核心尚未启动',
      '核心不可用',
      '核心未就绪',
      'core not',
      'dynamiclibrary',
      'failed to load dynamic library',
      'sourin_core.dll',
      'libsourin_core',
      'not bound',
      '未绑定',
    ];
    return words.any(s.contains);
  }

  /// 给用户看的文案（**必须与真因一致**）
  ///
  /// 返回值刻意保持「可读的一句话」：UI 直接 `setState(() => _qrMsg = ...)`。
  static String of(Object? e) {
    if (_isNetwork(e)) {
      // ★ 原文案在这里是**正确的** —— 网络真的坏了，就该这么说
      return '网络异常，重试中…';
    }
    if (_isNotReady(e)) {
      // ★ 与网络无关：别让用户去查网线
      return '核心未就绪，正在重试…';
    }
    // 其余：透传真因（先剥掉宿主包装前缀，与第 7 条同一纪律）
    final raw = PlaybackErrorText.stripHostErrorNoise(
      PlaybackErrorText.hideInternalUrls((e ?? '').toString()),
    );
    return raw.isEmpty ? '轮询失败，重试中…' : '轮询失败：$raw';
  }
}

// ═══════════════════════════════════════════════════════════════════════
//  TVBox 聚合（A′）：一个聚合源 + 子站启用集合
// ═══════════════════════════════════════════════════════════════════════
//
// 契约：`.probe/ffi-contract-tvbox-aggregate.md`（命令 `tvbox_aggregate_get` /
// `tvbox_aggregate_set`，落盘 `<数据目录>/tvbox-aggregate.json`）。
//
// ★ `site.id` **就是** provider id（= `third-party-providers.json` 的
//   `PersistedProvider::Tvbox.id` = `tvbox-sources.json` 的 key =
//   `MediaId.provider`）⇒ 聚合不引入新 id，收藏/进度/弹幕绑定零迁移。

/// 聚合里的一个子站
class TvboxAggregateSite {
  const TvboxAggregateSite({
    required this.id,
    required this.name,
    this.api = '',
    this.kindTag = '',
    this.implemented = false,
    this.enabled = false,
    this.reason,
  });

  final String id;
  final String name;
  final String api;

  /// `"csp"` / `"appleCms"` / `""`
  final String kindTag;

  /// 这一类**真的实现了**吗（`route(api).is_some()`）
  ///
  /// ⚠️ `false` ⇒ 界面必须**灰掉且不许勾选**（勾了也播不了，那是假入口），
  ///    并逐字显示 [reason]（如 `csp_X 尚未实现`）。
  final bool implemented;

  final bool enabled;

  /// 未实现/不可用的可读原因（`implemented == false` 时必有）
  final String? reason;

  factory TvboxAggregateSite.fromJson(Map<String, dynamic> j) =>
      TvboxAggregateSite(
        id: '${j['id'] ?? ''}',
        name: '${j['name'] ?? ''}',
        api: '${j['api'] ?? ''}',
        kindTag: '${j['kindTag'] ?? ''}',
        implemented: j['implemented'] == true,
        enabled: j['enabled'] == true,
        reason: j['reason'] as String?,
      );

  TvboxAggregateSite copyWith({bool? enabled}) => TvboxAggregateSite(
    id: id,
    name: name,
    api: api,
    kindTag: kindTag,
    implemented: implemented,
    enabled: enabled ?? this.enabled,
    reason: reason,
  );
}

/// `tvbox_aggregate_get` / `set` 的返回
class TvboxAggregate {
  const TvboxAggregate({
    this.version = 1,
    this.aggregateId = 'tvbox_agg',
    this.enabledSiteIds = const <String>[],
    this.sites = const <TvboxAggregateSite>[],
    this.note = '',
    this.solo = false,
  });

  final int version;
  final String aggregateId;
  final List<String> enabledSiteIds;
  final List<TvboxAggregateSite> sites;

  /// 用户给这个聚合源起的备注（用于区分多个聚合源）
  ///
  /// # 契约（Rust `tvbox_aggregate_get` 的 `note` 字段）
  /// ```text
  /// · 空串 / 缺字段 ⇒ 界面**不显示**备注行（绝不画一个空标签）
  /// · 服务端最多存 60 字（<60 才可能溢出；界面按原样显示，不重复裁剪）
  /// · ★ 缺字段按空串兼容旧核心：旧 DLL 这条路上没有 `note`，
  ///   而"读不到就崩"会让整个聚合页打不开（这类兼容口径与 `persisted` 同一套）
  /// ```
  final String note;

  /// 「只显示聚合源（测试用）」开关
  ///
  /// # 语义（Rust 侧已实装，**别看错**）
  /// ```text
  /// true  ⇒ 源列表里**只显示聚合源**；子站的搜索/扇出**照旧**参与
  ///         （真把子站停用会让聚合源变空 —— 正好相反）
  /// false ⇒ 恢复显示全部源
  /// ```
  /// ★ 缺字段按 `false` 兼容旧核心（旧 DLL 没这个键，不能因此把开关画成"开"）。
  final bool solo;

  factory TvboxAggregate.fromJson(Map<String, dynamic> j) {
    final rawSites = j['sites'];
    final sites = <TvboxAggregateSite>[];
    if (rawSites is List) {
      for (final s in rawSites) {
        if (s is Map) {
          sites.add(TvboxAggregateSite.fromJson(s.cast<String, dynamic>()));
        }
      }
    }
    final rawIds = j['enabledSiteIds'];
    final ids = <String>[];
    if (rawIds is List) {
      for (final id in rawIds) {
        if (id is String && id.trim().isNotEmpty) ids.add(id);
      }
    }
    return TvboxAggregate(
      version: (j['version'] as num?)?.toInt() ?? 1,
      aggregateId: '${j['aggregateId'] ?? 'tvbox_agg'}',
      enabledSiteIds: ids,
      sites: sites,
      note: '${j['note'] ?? ''}'.trim(),
      solo: j['solo'] == true,
    );
  }
}

/// [SourinApi.tvboxAggregateDedupeSites] 的返回
///
/// ```text
/// { "duplicates": N, "disabled": [ids], "kept": M }
///   · duplicates = 本次**停用**的重复条数（幂等：没有重复 ⇒ 0）
///   · disabled   = 被停用的子站 id（停用 ≠ 删除：用户还能手工勾回来）
///   · kept       = 当前仍启用的子站数
/// ```
/// ★ 界面文案只依赖 [duplicates]（0 ⇒ "没有重复子源"），
///   但 [disabled] 必须原样保留 —— 将来要"一键恢复本次被停用的"只能靠它。
class TvboxDedupeResult {
  const TvboxDedupeResult({
    this.duplicates = 0,
    this.disabled = const <String>[],
    this.kept = 0,
  });

  final int duplicates;
  final List<String> disabled;
  final int kept;

  factory TvboxDedupeResult.fromJson(Map<String, dynamic> j) {
    final raw = j['disabled'];
    final ids = <String>[];
    if (raw is List) {
      for (final id in raw) {
        if (id is String && id.trim().isNotEmpty) ids.add(id);
      }
    }
    return TvboxDedupeResult(
      duplicates: (j['duplicates'] as num?)?.toInt() ?? 0,
      disabled: ids,
      kept: (j['kept'] as num?)?.toInt() ?? 0,
    );
  }
}

/// A real TVBox subscription, JS installation origin, or live playlist.
class SourceUpdateSummary {
  const SourceUpdateSummary({this.failed = 0, this.unsupported = 0, this.pending = 0});
  final int failed;
  final int unsupported;
  final int pending;
  bool get needsAttention => failed > 0 || unsupported > 0 || pending > 0;
  factory SourceUpdateSummary.fromJson(Map<String, dynamic> json) {
    int count(String key) => ((json[key] as num?)?.toInt() ?? 0).clamp(0, 1000000);
    return SourceUpdateSummary(
      failed: count('failed'), unsupported: count('unsupported'), pending: count('pending'),
    );
  }
}

class SourceOrigin {
  const SourceOrigin({
    required this.id,
    this.name = '',
    this.kind = '',
    this.primaryUrl = '',
    this.backupUrls = const [],
    this.lastSuccessfulUrl,
    this.lastUpdateAt = 0,
    this.lastUpdateOk = false,
    this.lastUpdateError,
    this.lastUpdateSummary,
    this.providerIds = const [],
    this.relatedProviderIds = const [],
  });
  final String id;
  final String name;
  final String kind;
  final String primaryUrl;
  final List<String> backupUrls;
  final String? lastSuccessfulUrl;

  /// 父订阅更新尝试的 Unix 秒；0 表示从未更新，不是端点可用时间。
  final int lastUpdateAt;
  final bool lastUpdateOk;

  /// 持久化的原始失败原因；展示层不能直接输出。
  final String? lastUpdateError;
  final SourceUpdateSummary? lastUpdateSummary;
  final List<String> providerIds;

  /// TVBox live descendants; these ids keep their own playlist address owner.
  final List<String> relatedProviderIds;
  factory SourceOrigin.fromJson(Map<String, dynamic> j) => SourceOrigin(
    id: '${j['id'] ?? ''}',
    name: '${j['name'] ?? ''}',
    kind: '${j['kind'] ?? ''}',
    primaryUrl: '${j['primaryUrl'] ?? ''}',
    backupUrls: (j['backupUrls'] as List? ?? const [])
        .whereType<String>()
        .toList(),
    lastSuccessfulUrl: j['lastSuccessfulUrl'] as String?,
    lastUpdateAt: (j['lastUpdateAt'] as num?)?.toInt() ?? 0,
    lastUpdateOk: j['lastUpdateOk'] == true,
    lastUpdateError: (j['lastUpdateError'] as String?)?.trim().isEmpty ?? true
        ? null
        : (j['lastUpdateError'] as String).trim(),
    lastUpdateSummary: j['lastUpdateSummary'] is Map<String, dynamic>
        ? SourceUpdateSummary.fromJson(j['lastUpdateSummary'] as Map<String, dynamic>)
        : null,
    providerIds: (j['providerIds'] as List? ?? const [])
        .whereType<String>()
        .toList(),
    relatedProviderIds: (j['relatedProviderIds'] as List? ?? const [])
        .whereType<String>()
        .toList(),
  );
}

class SourceOriginGroup {
  const SourceOriginGroup({
    required this.id,
    this.name = '',
    this.providerIds = const [],
    this.selectedProviderIds = const [],
  });
  final String id;
  final String name;
  final List<String> providerIds;
  final List<String> selectedProviderIds;
  factory SourceOriginGroup.fromJson(Map<String, dynamic> j) =>
      SourceOriginGroup(
        id: '${j['id'] ?? ''}',
        name: '${j['name'] ?? ''}',
        providerIds: (j['providerIds'] as List? ?? const [])
            .whereType<String>()
            .toList(),
        selectedProviderIds: (j['selectedProviderIds'] as List? ?? const [])
            .whereType<String>()
            .toList(),
      );
}

class SourceCatalog {
  const SourceCatalog({
    this.version = 1,
    this.origins = const [],
    this.groups = const [],
  });
  final int version;
  final List<SourceOrigin> origins;
  final List<SourceOriginGroup> groups;
  factory SourceCatalog.fromJson(Map<String, dynamic> j) => SourceCatalog(
    version: (j['version'] as num?)?.toInt() ?? 1,
    origins: jlist(j['origins'], SourceOrigin.fromJson),
    groups: jlist(j['groups'], SourceOriginGroup.fromJson),
  );
}

enum SourceAvailabilityStatus {
  available('可用'),
  unavailable('不可用'),
  loginRequired('需登录'),
  catalogOnly('仅信息源'),
  demoReadonly('示例只读');

  const SourceAvailabilityStatus(this.label);

  final String label;
}

SourceAvailabilityStatus sourceAvailabilityStatusOf(String raw) {
  switch (raw.trim().toLowerCase().replaceAll('-', '_')) {
    case 'available':
      return SourceAvailabilityStatus.available;
    case 'login_required':
    case 'loginrequired':
      return SourceAvailabilityStatus.loginRequired;
    case 'catalog_only':
    case 'catalogonly':
      return SourceAvailabilityStatus.catalogOnly;
    case 'demo_readonly':
    case 'demoreadonly':
      return SourceAvailabilityStatus.demoReadonly;
    case 'unavailable':
    default:
      return SourceAvailabilityStatus.unavailable;
  }
}

class SourceAvailabilityResult {
  const SourceAvailabilityResult({
    required this.id,
    this.name = '',
    required this.status,
    this.reachable = false,
    this.latencyMs,
    this.reason,
    this.enabled = true,
    this.catalogOnly = false,
  });

  final String id;
  final String name;
  final SourceAvailabilityStatus status;
  final bool reachable;
  final int? latencyMs;
  final String? reason;
  final bool enabled;
  final bool catalogOnly;

  factory SourceAvailabilityResult.fromJson(Map<String, dynamic> j) {
    final rawStatus = j['status'] is String ? j['status'] as String : '';
    final status = rawStatus.trim().isNotEmpty
        ? sourceAvailabilityStatusOf(rawStatus)
        : (j['reachable'] == true
              ? SourceAvailabilityStatus.available
              : SourceAvailabilityStatus.unavailable);
    final latencyRaw = j['latencyMs'] ?? j['latency_ms'];
    final rawReason = (j['reason'] as String?)?.trim();
    final hasCatalogOnly =
        j.containsKey('catalogOnly') || j.containsKey('catalog_only');
    final catalogOnly = hasCatalogOnly
        ? (j['catalogOnly'] == true || j['catalog_only'] == true)
        : status == SourceAvailabilityStatus.catalogOnly;
    return SourceAvailabilityResult(
      id: '${j['id'] ?? ''}',
      name: '${j['name'] ?? ''}',
      status: status,
      reachable: j['reachable'] is bool
          ? j['reachable'] as bool
          : status == SourceAvailabilityStatus.available,
      latencyMs: latencyRaw is num ? latencyRaw.toInt() : null,
      reason: (rawReason == null || rawReason.isEmpty) ? null : rawReason,
      enabled: j['enabled'] as bool? ?? true,
      catalogOnly: catalogOnly,
    );
  }
}

typedef _CoverKey = (String, String);

class _WorkCoverEntry {
  const _WorkCoverEntry(
    this.key,
    this.title,
    this.year,
    this.urls,
    this.updatedAt,
  );

  final _CoverKey key;
  final String title;
  final String year;
  final List<String> urls;
  final int updatedAt;

  _WorkCoverEntry withUrls(List<String> values) =>
      _WorkCoverEntry(key, title, year, values, updatedAt);
}

/// One bounded LRU for native IDs and title-only entries. Title aliases do not
/// consume a second slot or outlive the record that supplied them.
class WorkCoverCache {
  const WorkCoverCache._();

  static const fileName = 'work-cover-cache-v1';
  static const maxEntries = 512;
  static const maxCandidatesPerKey = 4;
  static const ttl = Duration(days: 30);
  static final _entries = <_CoverKey, _WorkCoverEntry>{};
  static final _byTitle = <String, Set<_CoverKey>>{};
  static int _generation = -1;
  static int _epoch = 0;
  static Future<void>? _hydration;
  static Future<void> _writes = Future<void>.value();
  static Timer? _timer;
  static bool _dirty = false;

  @visibleForTesting
  static DateTime Function()? debugNow;

  static int get _now =>
      (debugNow?.call() ?? DateTime.now()).millisecondsSinceEpoch;

  static String? firstNonEmpty(Iterable<String?> candidates) {
    for (final raw in candidates) {
      final trimmed = raw?.trim() ?? '';
      if (trimmed.isNotEmpty) return trimmed;
    }
    return null;
  }

  // Search aggregation also uses this public key. Only cover lookup strips
  // packaging tags, never season numbers or edition names.
  static String normalizeTitle(String raw) => raw
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[\s《》「」『』【】\[\]()（）:：·\-_—]+'), '');

  static final _year = RegExp(r'^(?:19|20)\d{2}$');
  static final _suffix = RegExp(
    r'(?:((?<!\d)(?:19|20)\d{2})年?|(?:8|4|2)k|(?:2160|1080|720|480)p'
    r'|(?<![a-z])(?:blu-?ray|remux|uhd|hdr10?\+?|hdr|web-?dl|hd|bd|[hx]\.?26[45])'
    r'|(?:蓝光|超清|高清|国语|粤语|日语|英语|原声|国粤双语|国粤双音轨|双语|国粤)版?'
    r'|(?:简繁|简体|繁体|中英|中文|中)?(?:双字|字幕)|中字|双音轨|多音轨'
    r'|全集|合集|打包|完结|全\d{1,4}[集话期]|\d{1,4}[集话期]全)'
    r'[\s\]】)）._·+\-]*$',
    caseSensitive: false,
  );
  static final _separator = RegExp(r'[\s\[【(（._·+\-]+$');

  static (String, String)? _identity(String? title, String? year) {
    var name = title?.trim() ?? '';
    var date = year?.trim() ?? '';
    if (!_year.hasMatch(date)) date = '';
    if (name.length > 512 || name.contains('://')) return null;
    while (name.isNotEmpty) {
      final match = _suffix.firstMatch(name);
      if (match == null) break;
      final base = name.substring(0, match.start).replaceFirst(_separator, '');
      if (normalizeTitle(base).isEmpty) break;
      final parsed = match[1];
      if (parsed != null) {
        if (date.isNotEmpty && date != parsed) return null;
        date = parsed;
      }
      name = base;
    }
    return (normalizeTitle(name), date);
  }

  // Share links and credential-bearing native IDs must not become file keys.
  static final _opaqueId = RegExp(r'^[a-zA-Z0-9_.:\-]{1,256}$');
  static _CoverKey _key(
    String? provider,
    String? id,
    String title,
    String year,
  ) {
    final p = provider?.trim() ?? '';
    final i = id?.trim() ?? '';
    if (_opaqueId.hasMatch(p) && _opaqueId.hasMatch(i)) return (p, i);
    return ('', '$year:$title');
  }

  static final _internal = RegExp(
    r'^http://127\.0\.0\.1:\d+/s/[\w.\-]+(?:\?k=[\w.\-]+)?$',
  );
  static final _localPath = RegExp(r'^(?:/(?!/)|[a-zA-Z]:[\\/])');
  static final _privateHost = RegExp(
    r'^(?:localhost\.?$|.*\.(?:local|localhost)\.?$|0\.|127\.|10\.|169\.254\.|'
    r'192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.|[\d.]+$)',
  );
  static final _unsafe = RegExp(
    r'[\s@|\\#]|%(?:00|0a|0d|23|26|3d|3f|40|7c)',
    caseSensitive: false,
  );
  static final _imageQuery = RegExp(
    r'^(?:w|h|width|height|quality|q|size|format|fit|v)=[\w.\-]{1,32}$',
    caseSensitive: false,
  );

  static bool _publicUrl(String url) {
    if (url.length > 2048 || _unsafe.hasMatch(url)) return false;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.host.contains(':') ||
        uri.userInfo.isNotEmpty ||
        uri.path.contains('=') ||
        uri.path.contains(';') ||
        _privateHost.hasMatch(uri.host) ||
        uri.port <= 0 ||
        uri.port > 65535) {
      return false;
    }
    return !uri.hasQuery || uri.query.split('&').every(_imageQuery.hasMatch);
  }

  static bool _current(int epoch) =>
      epoch == _epoch && _generation == DiskCache.dataDirGeneration;

  static void _reset() {
    _generation = DiskCache.dataDirGeneration;
    _epoch++;
    _timer?.cancel();
    _timer = null;
    _hydration = null;
    _dirty = false;
    _entries.clear();
    _byTitle.clear();
  }

  static void _syncDirectory() {
    if (_generation != DiskCache.dataDirGeneration) _reset();
  }

  static void _remove(_CoverKey key) {
    final old = _entries.remove(key);
    if (old == null || old.title.isEmpty) return;
    final aliases = _byTitle[old.title]!..remove(key);
    if (aliases.isEmpty) _byTitle.remove(old.title);
  }

  static void _put(_WorkCoverEntry entry) {
    _remove(entry.key);
    _entries[entry.key] = entry;
    if (entry.title.isNotEmpty) {
      (_byTitle[entry.title] ??= <_CoverKey>{}).add(entry.key);
    }
    if (_entries.length > maxEntries) _remove(_entries.keys.first);
  }

  static bool _expired(int updatedAt, int now) =>
      updatedAt > now || now - updatedAt >= ttl.inMilliseconds;

  static void _prune() {
    final now = _now;
    for (final entry in _entries.values.toList()) {
      if (_expired(entry.updatedAt, now)) {
        _remove(entry.key);
        _dirty = true;
      }
    }
  }

  static ({int entryCount, int urlCount, DateTime? updatedAt}) get stats {
    _syncDirectory();
    _prune();
    var urls = 0;
    var latest = 0;
    for (final entry in _entries.values) {
      urls += entry.urls.length;
      if (entry.updatedAt > latest) latest = entry.updatedAt;
    }
    return (
      entryCount: _entries.length,
      urlCount: urls,
      updatedAt: latest == 0
          ? null
          : DateTime.fromMillisecondsSinceEpoch(latest),
    );
  }

  static void remember({
    String? provider,
    String? id,
    String? title,
    String? year,
    String? cover,
  }) {
    _syncDirectory();
    final clean = cover?.trim() ?? '';
    if (clean.isEmpty ||
        clean.length > 2048 ||
        !(_internal.hasMatch(clean) ||
            _localPath.hasMatch(clean) ||
            _publicUrl(clean))) {
      return;
    }
    final identity = _identity(title, year);
    if (identity == null) return;
    var (name, date) = identity;
    final key = _key(provider, id, name, date);
    if (key.$1.isEmpty && name.isEmpty) return;
    final now = _now;
    final old = _entries[key];
    final urls = <String>[clean];
    if (old != null &&
        !_expired(old.updatedAt, now) &&
        (name.isEmpty || old.title.isEmpty || name == old.title) &&
        (date.isEmpty || old.year.isEmpty || date == old.year)) {
      if (date.isEmpty) date = old.year;
      if (name.isEmpty) name = old.title;
      if (old.urls.first == clean && name == old.title && date == old.year) {
        return;
      }
      urls.addAll(
        old.urls.where((url) => url != clean).take(maxCandidatesPerKey - 1),
      );
    }
    _put(_WorkCoverEntry(key, name, date, urls, now));
    _dirty = true;
    if (!DiskCache.ready) return;
    final epoch = _epoch;
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 2), () {
      if (_current(epoch)) unawaited(flush());
    });
  }

  static String? lookup({
    String? provider,
    String? id,
    String? title,
    String? year,
  }) => lookupAll(
    provider: provider,
    id: id,
    title: title,
    year: year,
  ).firstOrNull;

  static List<String> lookupAll({
    String? provider,
    String? id,
    String? title,
    String? year,
  }) {
    _syncDirectory();
    if (_hydration == null && DiskCache.ready) unawaited(hydrate());
    final identity = _identity(title, year);
    if (identity == null) return const [];
    final (name, date) = identity;
    final key = _key(provider, id, name, date);
    final now = _now;
    final matches = <_WorkCoverEntry>[];
    final years = <String>{};
    final keys = <_CoverKey>{
      if (key.$1.isNotEmpty) key,
      ...?_byTitle[name]?.toList().reversed,
    };
    for (final candidate in keys) {
      final entry = _entries[candidate];
      if (entry == null) continue;
      if (_expired(entry.updatedAt, now)) {
        _remove(candidate);
        _dirty = true;
        continue;
      }
      if (name.isNotEmpty && entry.title.isNotEmpty && entry.title != name) {
        continue;
      }
      if (entry.year.isNotEmpty) years.add(entry.year);
      matches.add(entry);
    }
    final exact = key.$1.isNotEmpty && matches.firstOrNull?.key == key
        ? matches.first
        : null;
    final target = date.isNotEmpty ? date : (exact?.year ?? '');
    if (target.isNotEmpty) years.add(target);
    // Unknown years are safe only if the known records agree. A native match
    // identifies the work even when its caller supplied no year.
    final result = <String>{};
    final ordered = [
      if (exact != null) exact,
      ...matches.where((entry) => entry != exact && entry.year.isNotEmpty),
      if (years.length <= 1)
        ...matches.where((entry) => entry != exact && entry.year.isEmpty),
    ];
    for (final entry in ordered) {
      if (target.isNotEmpty && entry.year.isNotEmpty && entry.year != target) {
        continue;
      }
      if (entry != exact && target.isEmpty && years.length > 1) continue;
      if (result.isEmpty) {
        // Only the selected cover was accessed; peeking at fallbacks should
        // neither promote them nor reverse their order after the next restart.
        _entries.remove(entry.key);
        _entries[entry.key] = entry;
        _dirty = true;
      }
      for (final url in entry.urls) {
        result.add(url);
        if (result.length == maxCandidatesPerKey) return result.toList();
      }
    }
    return result.toList();
  }

  /// A session wrapper is never durable. Restore its public origin through the
  /// core so provider headers and the current proxy policy are applied again.
  static Future<List<_WorkCoverEntry>> _project(
    List<_WorkCoverEntry> entries, {
    required bool durable,
  }) async {
    final items = <SnapshotCoverItem>[
      for (final entry in entries)
        for (final url in entry.urls)
          if (!durable || _internal.hasMatch(url))
            SnapshotCoverItem(
              provider: entry.key.$1,
              id: entry.key.$2,
              cover: url,
            ),
    ];
    if (items.isEmpty) return entries;
    List<SnapshotCoverItem> converted;
    try {
      converted = await (durable
          ? SourinApi.coversToDurable(items)
          : SourinApi.coversToDisplay(items));
    } catch (error) {
      // A standalone cache can run without a native library. Once loaded,
      // the core owns display registration; never bypass its proxy policy.
      if (!SourinCore.isLoaded && error is ArgumentError) return entries;
      return durable ? entries : const [];
    }
    var index = 0;
    final result = <_WorkCoverEntry>[];
    for (final entry in entries) {
      final urls = <String>{};
      for (final url in entry.urls) {
        if (durable && !_internal.hasMatch(url)) {
          urls.add(url);
          continue;
        }
        final value = converted[index++].cover;
        if (value != null &&
            (durable ? _publicUrl(value) : _internal.hasMatch(value))) {
          urls.add(value);
        }
      }
      if (urls.isNotEmpty) result.add(entry.withUrls(urls.toList()));
    }
    return result;
  }

  static Future<void> hydrate() {
    _syncDirectory();
    if (!DiskCache.ready) return Future<void>.value();
    return _hydration ??= _restore(_epoch);
  }

  static Future<void> _restore(int epoch) async {
    await _writes;
    if (!_current(epoch)) return;
    final data = (await DiskCache.read(fileName))?.data;
    if (!_current(epoch) || data is! Map || data['entries'] is! List) return;
    final rows = data['entries'] as List;
    final now = _now;
    final disk = <_WorkCoverEntry>[];
    for (final row in rows.skip(
      rows.length > maxEntries ? rows.length - maxEntries : 0,
    )) {
      if (row is! Map) continue;
      final title = row['title'];
      final year = row['year'];
      final at = row['updatedAt'];
      final list = row['urls'];
      if (title is! String ||
          title.length > 512 ||
          title.contains('://') ||
          year is! String ||
          (year.isNotEmpty && !_year.hasMatch(year)) ||
          at is! int ||
          _expired(at, now) ||
          list is! List ||
          row['provider'] is! String ||
          row['id'] is! String) {
        continue;
      }
      final key = _key(row['provider'], row['id'], title, year);
      if (key.$1.isEmpty && title.isEmpty) continue;
      final urls = list
          .whereType<String>()
          .where(_publicUrl)
          .take(maxCandidatesPerKey)
          .toSet()
          .toList();
      if (urls.isNotEmpty) {
        disk.add(_WorkCoverEntry(key, title, year, urls, at));
      }
    }
    final restored = await _project(disk, durable: false);
    if (!_current(epoch)) return;
    final live = _entries.values.toList();
    _entries.clear();
    _byTitle.clear();
    for (final entry in restored) {
      _put(entry);
    }
    // A search can produce fresh candidates while the file is still loading.
    for (final entry in live) {
      final previous = _entries[entry.key];
      if (previous != null &&
          previous.title == entry.title &&
          previous.year == entry.year) {
        _put(
          entry.withUrls(
            {
              ...entry.urls,
              ...previous.urls,
            }.take(maxCandidatesPerKey).toList(),
          ),
        );
      } else {
        _put(entry);
      }
    }
    if (disk.length != rows.length) _dirty = true;
  }

  static Future<void> flush() {
    _syncDirectory();
    _timer?.cancel();
    _timer = null;
    if (!DiskCache.ready) return _writes;
    final epoch = _epoch;
    final loaded = hydrate();
    return _writes = _writes.then((_) async {
      await loaded;
      if (!_current(epoch)) return;
      _prune();
      if (!_dirty) return;
      _dirty = false;
      final snapshot = await _project(_entries.values.toList(), durable: true);
      if (!_current(epoch)) return;
      final rows = <Map<String, Object>>[];
      for (final entry in snapshot) {
        final urls = entry.urls.where(_publicUrl).toList();
        if (urls.isEmpty) continue;
        rows.add({
          'provider': entry.key.$1,
          'id': entry.key.$1.isEmpty ? '' : entry.key.$2,
          'title': entry.title,
          'year': entry.year,
          'urls': urls,
          'updatedAt': entry.updatedAt,
        });
      }
      if (rows.isEmpty) {
        await DiskCache.remove(fileName);
      } else {
        final ok = await DiskCache.write(fileName, {
          'entryCount': rows.length,
          'updatedAt': _now,
          'entries': rows,
        });
        if (!ok && _current(epoch)) _dirty = true;
      }
    });
  }

  static Future<void> clear({bool removeDisk = true}) {
    _reset();
    if (!removeDisk || !DiskCache.ready) return _writes;
    final generation = _generation;
    return _writes = _writes.then((_) async {
      if (generation == DiskCache.dataDirGeneration) {
        await DiskCache.remove(fileName);
      }
    });
  }

  @visibleForTesting
  static void debugClear() {
    _reset();
    debugNow = null;
  }
}

typedef PluginRegistry = ({
  String id,
  String name,
  String input,
  bool enabled,
  bool private,
  String authKind,
});

PluginRegistry _pluginRegistry(Map<String, dynamic> j) => (
  id: jstr(j, 'id'),
  name: jstr(j, 'name'),
  input: jstr(j, 'input'),
  enabled: j['enabled'] == true,
  private: j['private'] == true,
  authKind: j['auth_kind'] is String ? (j['auth_kind'] as String).trim() : '',
);

typedef PluginRepository = ({
  String fullName,
  String description,
  int stars,
  String defaultBranch,
  String updatedAt,
});

typedef PluginRepositorySearch = ({List<PluginRepository> items, int totalCount});

typedef MarketplaceSourceEntry = ({
  String id,
  String name,
  String kind,
  String path,
  String url,
  String description,
  String sha256,
  List<String> requiresPlugins,
  List<String> requiresCsp,
  bool? loginRequired,
  String verifiedAt,
  String status,
  String registryId,
  String registryName,
  bool community,
  bool private,
});

typedef MarketplaceLiveEntry = ({
  String id,
  String name,
  String kind,
  String path,
  String url,
  String description,
  String sha256,
  String verifiedAt,
  String status,
  String registryId,
  String registryName,
  bool community,
  bool private,
});

typedef MarketplaceLinkedRegistry = ({
  String name,
  String input,
  String description,
  String fromRegistryId,
  String fromRegistryName,
});

typedef PluginMarketplaceIndex = ({
  List<GithubPluginEntry> plugins,
  List<MarketplaceSourceEntry> sources,
  List<MarketplaceLiveEntry> lives,
  List<MarketplaceLinkedRegistry> registries,
  List<String> warnings,
  List<({String id, String name, String message})> failures,
});

typedef GithubPluginEntry = ({
  String name,
  String url,
  String path,
  String? id,
  String version,
  String description,
  String type,
  List<String> csp,
  String sha256,
  String verifiedAt,
  String status,
  String registryId,
  String registryName,
  bool? loginRequired,
  bool community,
  bool private,
});

bool _isAllowedEntryUri(Uri? uri, {required bool isPrivate}) {
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.pathSegments.isEmpty) {
    return false;
  }
  if (uri.scheme == 'https') return true;
  if (isPrivate && uri.scheme == 'http') return true;
  return false;
}

List<GithubPluginEntry> _pluginEntries(dynamic rows) {
  if (rows is! List) throw const FormatException('插件清单不可用');
  final entries = <String, GithubPluginEntry>{};
  for (final row in rows.whereType<Map>()) {
    String field(String key) => row[key] is String ? (row[key] as String).trim() : '';
    final isPrivate = row['private'] == true;
    final url = field('url');
    final uri = Uri.tryParse(url);
    if (!_isAllowedEntryUri(uri, isPrivate: isPrivate)) {
      continue;
    }
    final id = field('id');
    final registryId = field('registry_id');
    final classes = jstrList(row['csp'])
        .map((name) => name.trim().replaceFirst(RegExp(r'^csp_'), ''))
        .where(RegExp(r'^[A-Za-z0-9_]+$').hasMatch)
        .toSet();
    entries.putIfAbsent(url, () => (
      id: id.isEmpty ? null : id,
      name: field('name').isNotEmpty ? field('name') : uri!.pathSegments.last,
      path: field('path').isNotEmpty ? field('path') : uri!.path,
      url: url,
      version: field('version'),
      description: field('description'),
      type: field('type'),
      csp: classes.toList(growable: false),
      sha256: field('sha256'),
      verifiedAt: field('verified_at'),
      status: field('status'),
      registryId: registryId,
      registryName: field('registry_name'),
      loginRequired: row['login_required'] is bool ? row['login_required'] as bool : null,
      community: row['community'] == true || registryId.startsWith('community:'),
      private: isPrivate,
    ));
  }
  return entries.values.toList(growable: false);
}

List<MarketplaceSourceEntry> _sourceEntries(dynamic rows) {
  if (rows is! List) return const [];
  final entries = <String, MarketplaceSourceEntry>{};
  for (final row in rows.whereType<Map>()) {
    String field(String key) => row[key] is String ? (row[key] as String).trim() : '';
    final isPrivate = row['private'] == true;
    final url = field('url');
    final uri = Uri.tryParse(url);
    if (!_isAllowedEntryUri(uri, isPrivate: isPrivate)) continue;
    final id = field('id');
    if (id.isEmpty) continue;
    final registryId = field('registry_id');
    final csp = jstrList(row['requires_csp'])
        .map((n) => n.trim().replaceFirst(RegExp(r'^csp_'), ''))
        .where((n) => n.isNotEmpty)
        .toList(growable: false);
    entries.putIfAbsent(url, () => (
      id: id,
      name: field('name').isNotEmpty ? field('name') : id,
      kind: field('kind').isNotEmpty ? field('kind') : 'tvbox',
      path: field('path'),
      url: url,
      description: field('description'),
      sha256: field('sha256'),
      requiresPlugins: jstrList(row['requires_plugins']),
      requiresCsp: csp,
      loginRequired: row['login_required'] is bool ? row['login_required'] as bool : null,
      verifiedAt: field('verified_at'),
      status: field('status'),
      registryId: registryId,
      registryName: field('registry_name'),
      community: row['community'] == true || registryId.startsWith('community:'),
      private: isPrivate,
    ));
  }
  return entries.values.toList(growable: false);
}

List<MarketplaceLiveEntry> _liveEntries(dynamic rows) {
  if (rows is! List) return const [];
  final entries = <String, MarketplaceLiveEntry>{};
  for (final row in rows.whereType<Map>()) {
    String field(String key) => row[key] is String ? (row[key] as String).trim() : '';
    final isPrivate = row['private'] == true;
    final url = field('url');
    final uri = Uri.tryParse(url);
    if (!_isAllowedEntryUri(uri, isPrivate: isPrivate)) continue;
    final id = field('id');
    if (id.isEmpty) continue;
    final registryId = field('registry_id');
    entries.putIfAbsent(url, () => (
      id: id,
      name: field('name').isNotEmpty ? field('name') : id,
      kind: field('kind').isNotEmpty ? field('kind') : 'm3u',
      path: field('path'),
      url: url,
      description: field('description'),
      sha256: field('sha256'),
      verifiedAt: field('verified_at'),
      status: field('status'),
      registryId: registryId,
      registryName: field('registry_name'),
      community: row['community'] == true || registryId.startsWith('community:'),
      private: isPrivate,
    ));
  }
  return entries.values.toList(growable: false);
}

List<MarketplaceLinkedRegistry> _linkedRegistryEntries(dynamic rows) {
  if (rows is! List) return const [];
  final out = <MarketplaceLinkedRegistry>[];
  final seen = <String>{};
  for (final row in rows.whereType<Map>()) {
    String field(String key) => row[key] is String ? (row[key] as String).trim() : '';
    final input = field('input');
    if (input.isEmpty) continue;
    if (!seen.add(input.toLowerCase())) continue;
    out.add((
      name: field('name').isNotEmpty ? field('name') : input,
      input: input,
      description: field('description'),
      fromRegistryId: field('from_registry_id'),
      fromRegistryName: field('from_registry_name'),
    ));
  }
  return out;
}

/// Formats the error overlay context label when a cross-source switch fails
/// without leaving the previous source, so the user sees which target source
/// actually failed even while the top bar still shows the retained source.
String formatSwitchFailureContext({
  required String targetProviderName,
  required String workTitle,
  String? currentProviderName,
  String? episodeTitle,
  String? lineFlag,
}) {
  final target = targetProviderName.trim();
  final current = currentProviderName?.trim() ?? '';
  final title = workTitle.trim();
  final ep = episodeTitle?.trim() ?? '';
  final flag = lineFlag?.trim() ?? '';

  final sourceNote = target.isEmpty
      ? ''
      : (current.isNotEmpty && current != target
            ? '切换至「$target」失败（当前仍为「$current」）'
            : '切换至「$target」失败');

  return [
    if (sourceNote.isNotEmpty) sourceNote,
    if (title.isNotEmpty) title,
    if (ep.isNotEmpty) ep,
    if (flag.isNotEmpty) flag,
  ].join(' · ');
}

/// 同局域网在线的 Sourin 设备信息（只读，不含配对码）
class RemoteLanPeer {
  const RemoteLanPeer({
    required this.deviceId,
    required this.deviceName,
    required this.deviceType,
    required this.ip,
    required this.port,
    required this.url,
    this.isSelf = false,
  });

  final String deviceId;
  final String deviceName;
  final String deviceType;
  final String ip;
  final int port;
  final String url;
  final bool isSelf;

  factory RemoteLanPeer.fromJson(Map<String, dynamic> j) => RemoteLanPeer(
    deviceId: (j['device_id'] ?? j['deviceId']) as String? ?? '',
    deviceName: (j['device_name'] ?? j['deviceName']) as String? ?? '',
    deviceType: (j['device_type'] ?? j['deviceType']) as String? ?? '',
    ip: j['ip'] as String? ?? '',
    port: (j['port'] as num?)?.toInt() ?? 8642,
    url: j['url'] as String? ?? '',
    isSelf: (j['is_self'] ?? j['isSelf']) == true,
  );
}
