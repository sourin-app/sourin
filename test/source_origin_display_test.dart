import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/source_origin_badge.dart';

void main() {
  setUp(() {
    SourinApi.debugCheckSourcesAvailability = null;
    SourinCore.debugCallAsyncTransport = null;
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
  });

  tearDown(() {
    SourinApi.debugCheckSourcesAvailability = null;
    SourinCore.debugCallAsyncTransport = null;
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
  });

  group('Capabilities.catalogOnly and provider classification', () {
    test('defaults catalogOnly to false and parses snake_case and camelCase', () {
      expect(const Capabilities().catalogOnly, isFalse);
      expect(Capabilities.fromJson(const {}).catalogOnly, isFalse);
      expect(
        Capabilities.fromJson(const {'catalog_only': true}).catalogOnly,
        isTrue,
      );
      expect(
        Capabilities.fromJson(const {'catalogOnly': true}).catalogOnly,
        isTrue,
      );
      expect(
        Capabilities.fromJson(const {
          'catalog_only': false,
          'catalogOnly': false,
        }).catalogOnly,
        isFalse,
      );

      final manifest = ProviderManifest.fromJson(const {
        'id': 'custom-catalog',
        'name': '推荐榜单',
        'capabilities': {'vod': true, 'catalog_only': true},
      });
      expect(manifest.capabilities.vod, isTrue);
      expect(manifest.capabilities.catalogOnly, isTrue);
      expect(isCatalogOnlyProvider(manifest), isTrue);
    });

    test('identifies demo and douban catalog-only providers', () {
      expect(isDemoProvider('demo'), isTrue);
      expect(isDemoProvider('  demo  '), isTrue);
      expect(isDemoProvider('csp-juying'), isFalse);

      expect(isDoubanProviderId('csp-douban'), isTrue);
      expect(isDoubanProviderId('douban'), isTrue);
      expect(isDoubanProviderId('csp_douban'), isTrue);
      expect(isDoubanProviderId('csp-douban-1a2b3c'), isTrue);
      expect(isDoubanProviderId('CSP-DOUBAN-99'), isTrue);
      expect(isDoubanProviderId('site_douban_hot'), isTrue);
      expect(isDoubanProviderId(null), isFalse);
      expect(isDoubanProviderId('  '), isFalse);
      expect(isDoubanProviderId('csp-juying'), isFalse);

      const douban = ProviderManifest(id: 'csp-douban', name: '豆瓣推荐');
      const doubanVariant = ProviderManifest(
        id: 'csp-douban-8899',
        name: '榜单聚合',
      );
      const doubanByName = ProviderManifest(
        id: 'custom-rank',
        name: '豆瓣热榜',
      );
      const normal = ProviderManifest(id: 'csp-juying', name: '聚影资源');
      expect(isDoubanCatalogProvider(null), isFalse);
      expect(isDoubanCatalogProvider(douban), isTrue);
      expect(isDoubanCatalogProvider(doubanVariant), isTrue);
      expect(isDoubanCatalogProvider(doubanByName), isTrue);
      expect(isDoubanCatalogProvider(normal), isFalse);
      expect(isCatalogOnlyProvider(douban), isTrue);
      expect(isCatalogOnlyProvider(doubanVariant), isTrue);
      expect(isCatalogOnlyProvider(normal), isFalse);
    });
  });

  group('SourceAvailabilityResult and SourinApi.checkSourcesAvailability', () {
    test('parses all five availability statuses in camelCase and snake_case', () {
      final cases = <(Map<String, dynamic>, SourceAvailabilityStatus, bool, int?, String?, bool, bool)>[
        (
          {
            'id': 'src-ok',
            'name': '可用源',
            'status': 'available',
            'reachable': true,
            'latencyMs': 128,
            'reason': '  ',
            'enabled': true,
            'catalogOnly': false,
          },
          SourceAvailabilityStatus.available,
          true,
          128,
          null,
          true,
          false,
        ),
        (
          {
            'id': 'src-bad',
            'name': '不可用源',
            'status': 'unavailable',
            'reachable': false,
            'latencyMs': 5000,
            'reason': '连接超时',
            'enabled': false,
            'catalogOnly': false,
          },
          SourceAvailabilityStatus.unavailable,
          false,
          5000,
          '连接超时',
          false,
          false,
        ),
        (
          {
            'id': 'src-login-camel',
            'name': '需登录源',
            'status': 'loginRequired',
            'reachable': false,
            'latencyMs': null,
            'reason': '需要先登录账号',
            'enabled': true,
            'catalogOnly': false,
          },
          SourceAvailabilityStatus.loginRequired,
          false,
          null,
          '需要先登录账号',
          true,
          false,
        ),
        (
          {
            'id': 'src-login-snake',
            'name': '需登录源2',
            'status': 'login_required',
            'reachable': false,
          },
          SourceAvailabilityStatus.loginRequired,
          false,
          null,
          null,
          true,
          false,
        ),
        (
          {
            'id': 'csp-douban',
            'name': '豆瓣推荐',
            'status': 'catalogOnly',
            'reachable': true,
            'latencyMs': 95,
            'reason': '仅提供推荐目录',
            'enabled': true,
            'catalogOnly': true,
          },
          SourceAvailabilityStatus.catalogOnly,
          true,
          95,
          '仅提供推荐目录',
          true,
          true,
        ),
        (
          {
            'id': 'csp-douban-snake',
            'name': '豆瓣推荐2',
            'status': 'catalog_only',
          },
          SourceAvailabilityStatus.catalogOnly,
          false,
          null,
          null,
          true,
          true,
        ),
        (
          {
            'id': 'demo',
            'name': '示例源',
            'status': 'demoReadonly',
            'reachable': false,
            'reason': '示例源仅作展示',
            'enabled': false,
            'catalogOnly': false,
          },
          SourceAvailabilityStatus.demoReadonly,
          false,
          null,
          '示例源仅作展示',
          false,
          false,
        ),
        (
          {
            'id': 'demo-snake',
            'name': '示例源2',
            'status': 'demo_readonly',
          },
          SourceAvailabilityStatus.demoReadonly,
          false,
          null,
          null,
          true,
          false,
        ),
      ];

      for (final (json, status, reachable, latency, reason, enabled, catalogOnly)
          in cases) {
        final parsed = SourceAvailabilityResult.fromJson(json);
        expect(parsed.id, json['id']);
        expect(parsed.name, json['name']);
        expect(parsed.status, status);
        expect(parsed.reachable, reachable);
        expect(parsed.latencyMs, latency);
        expect(parsed.reason, reason);
        expect(parsed.enabled, enabled);
        expect(parsed.catalogOnly, catalogOnly);
      }
    });

    test('supports debugCheckSourcesAvailability hook and FFI transport', () async {
      List<String>? capturedIds;
      bool? capturedHidden;
      int? capturedTimeout;

      SourinApi.debugCheckSourcesAvailability =
          ({ids, includeHidden = false, timeoutMs}) async {
            capturedIds = ids;
            capturedHidden = includeHidden;
            capturedTimeout = timeoutMs;
            return const [
              SourceAvailabilityResult(
                id: 'csp-a',
                name: '源 A',
                status: SourceAvailabilityStatus.available,
                reachable: true,
                latencyMs: 64,
              ),
            ];
          };

      final hooked = await SourinApi.checkSourcesAvailability(
        ids: const ['csp-a'],
        includeHidden: true,
        timeoutMs: 3500,
      );
      expect(capturedIds, ['csp-a']);
      expect(capturedHidden, isTrue);
      expect(capturedTimeout, 3500);
      expect(hooked, hasLength(1));
      expect(hooked.single.status, SourceAvailabilityStatus.available);

      SourinApi.debugCheckSourcesAvailability = null;
      String? capturedCommand;
      Map<String, dynamic>? capturedArgs;
      SourinCore.debugCallAsyncTransport = (command, args) async {
        capturedCommand = command;
        capturedArgs = args;
        return [
          {
            'id': 'csp-b',
            'name': '源 B',
            'status': 'unavailable',
            'reachable': false,
            'reason': 'HTTP 502',
            'enabled': true,
            'catalogOnly': false,
          },
        ];
      };

      final viaFfi = await SourinApi.checkSourcesAvailability(
        ids: const ['csp-b'],
        timeoutMs: 4000,
      );
      expect(capturedCommand, 'check_sources_availability');
      expect(capturedArgs, {
        'ids': ['csp-b'],
        'includeHidden': false,
        'timeoutMs': 4000,
      });
      expect(viaFfi, hasLength(1));
      expect(viaFfi.single.status, SourceAvailabilityStatus.unavailable);
      expect(viaFfi.single.reason, 'HTTP 502');
    });
  });

  group('formatOriginShortName', () {
    test('keeps custom names and derives distinct short names for generic/empty ones', () {
      expect(
        formatOriginShortName(
          const SourceOrigin(
            id: 'o1',
            name: '饭太硬主线',
            kind: 'tvbox',
            primaryUrl: 'https://example.com/config.json',
          ),
        ),
        '饭太硬主线',
      );

      final fty = formatOriginShortName(
        const SourceOrigin(
          id: 'o2',
          name: 'TVBox 订阅',
          kind: 'tvbox',
          primaryUrl: 'https://cdn.example.com/subs/fantaiying.json',
        ),
      );
      final feimao = formatOriginShortName(
        const SourceOrigin(
          id: 'o3',
          name: '',
          kind: 'tvbox',
          primaryUrl: 'https://cdn.example.com/subs/feimao.txt',
        ),
      );
      expect(fty, 'fantaiying');
      expect(feimao, 'feimao');
      expect(fty, isNot(feimao));

      final alphaHost = formatOriginShortName(
        const SourceOrigin(
          id: 'o4',
          name: 'TVBox 订阅',
          kind: 'tvbox',
          primaryUrl: 'https://alpha.example.com/tvbox/config.json',
        ),
      );
      final betaHost = formatOriginShortName(
        const SourceOrigin(
          id: 'o5',
          name: 'TVBox 订阅',
          kind: 'tvbox',
          primaryUrl: 'https://beta.example.com/tvbox/config.json',
        ),
      );
      expect(alphaHost, 'alpha.example.com');
      expect(betaHost, 'beta.example.com');
      expect(alphaHost, isNot(betaHost));

      final parentA = formatOriginShortName(
        const SourceOrigin(
          id: 'o6',
          name: '',
          kind: 'tvbox',
          primaryUrl: 'https://raw.githubusercontent.com/alice/okcat/main/api.json',
        ),
      );
      final parentB = formatOriginShortName(
        const SourceOrigin(
          id: 'o7',
          name: '',
          kind: 'tvbox',
          primaryUrl: 'https://raw.githubusercontent.com/bob/pgbox/main/api.json',
        ),
      );
      expect(parentA, 'okcat/api');
      expect(parentB, 'pgbox/api');
      expect(parentA, isNot(parentB));

      final encodedZh = formatOriginShortName(
        const SourceOrigin(
          id: 'o8',
          name: 'TVBox 订阅',
          kind: 'tvbox',
          primaryUrl: 'https://cdn.example.com/%E9%A5%AD%E5%A4%AA%E7%A1%AC.json',
        ),
      );
      expect(encodedZh, '饭太硬');

      final portA = formatOriginShortName(
        const SourceOrigin(
          id: 'o9',
          name: '',
          kind: 'tvbox',
          primaryUrl: 'http://127.0.0.1:8080/api.json',
        ),
      );
      final portB = formatOriginShortName(
        const SourceOrigin(
          id: 'o10',
          name: '',
          kind: 'tvbox',
          primaryUrl: 'http://127.0.0.1:9090/api.json',
        ),
      );
      expect(portA, '127.0.0.1:8080');
      expect(portB, '127.0.0.1:9090');

      expect(
        formatOriginShortName(
          const SourceOrigin(id: 'o11', name: '', kind: 'tvbox', primaryUrl: ''),
        ),
        kDefaultTvboxOriginName,
      );
    });
  });

  group('aggregateOriginsForProvider and SourceOriginRegistry', () {
    const originA = SourceOrigin(
      id: 'tvbox-origin-alpha',
      name: '饭太硬',
      kind: 'tvbox',
      primaryUrl: 'https://alpha.example.com/fan.json',
      providerIds: ['csp-juying', 'csp-wogg'],
      relatedProviderIds: ['live-alpha'],
    );
    const originB = SourceOrigin(
      id: 'tvbox-origin-beta',
      name: 'TVBox 订阅',
      kind: 'tvbox',
      primaryUrl: 'https://beta.example.com/feimao.txt',
      providerIds: ['csp-juying'],
    );
    const localTvbox = SourceOrigin(
      id: 'tvbox-local',
      name: '本地配置',
      kind: 'tvbox',
      primaryUrl: '',
      providerIds: ['csp-juying'],
    );
    const jsOrigin = SourceOrigin(
      id: 'js-single',
      name: '单站 JS',
      kind: 'js',
      primaryUrl: 'https://js.example.com/site.js',
      providerIds: ['csp-juying'],
    );

    test('filters remote tvbox origins and keeps palette index deterministic', () {
      final forward = aggregateOriginsForProvider('csp-juying', const [
        originA,
        originB,
        localTvbox,
        jsOrigin,
      ]);
      final reversed = aggregateOriginsForProvider('csp-juying', const [
        jsOrigin,
        localTvbox,
        originB,
        originA,
      ]);

      expect(forward.map((e) => e.originId), [
        'tvbox-origin-alpha',
        'tvbox-origin-beta',
      ]);
      expect(forward.map((e) => e.label), ['饭太硬', 'feimao']);
      for (final info in forward) {
        expect(info.isAggregate, isTrue);
        expect(info.paletteIndex, inInclusiveRange(0, kSourceOriginPaletteSize - 1));
      }

      final alphaForward = forward.firstWhere((e) => e.originId == originA.id);
      final alphaReversed = reversed.firstWhere((e) => e.originId == originA.id);
      final betaForward = forward.firstWhere((e) => e.originId == originB.id);
      final betaReversed = reversed.firstWhere((e) => e.originId == originB.id);
      expect(alphaForward.paletteIndex, alphaReversed.paletteIndex);
      expect(betaForward.paletteIndex, betaReversed.paletteIndex);

      final liveRelated = aggregateOriginsForProvider('live-alpha', const [
        originA,
        originB,
      ]);
      expect(liveRelated.map((e) => e.originId), ['tvbox-origin-alpha']);
    });

    test('places primary origin before shared related origins and formats combined label', () {
      const sharedOriginFirst = SourceOrigin(
        id: 'origin-shared',
        name: '订阅乙',
        kind: 'tvbox',
        primaryUrl: 'https://beta.example.com/sub.json',
        providerIds: ['other-vod'],
        relatedProviderIds: ['shared-vod'],
      );
      const primaryOriginSecond = SourceOrigin(
        id: 'origin-primary',
        name: '订阅甲',
        kind: 'tvbox',
        primaryUrl: 'https://alpha.example.com/sub.json',
        providerIds: ['shared-vod'],
        relatedProviderIds: ['shared-vod'],
      );

      final origins = aggregateOriginsForProvider('shared-vod', const [
        sharedOriginFirst,
        primaryOriginSecond,
      ]);
      expect(origins.map((e) => e.originId), [
        'origin-primary',
        'origin-shared',
      ]);
      expect(formatProviderOriginsLabel(origins), '来自 订阅甲、订阅乙');
      expect(formatProviderOriginsLabel(const []), '');
      expect(formatProviderOriginsLabel([origins.first]), '来自 订阅甲');

      SourceOriginRegistry.debugSetCatalog(
        const SourceCatalog(origins: [sharedOriginFirst, primaryOriginSecond]),
      );
      expect(
        SourceOriginRegistry.originsOf('shared-vod').map((e) => e.originId),
        ['origin-primary', 'origin-shared'],
      );
      expect(
        SourceOriginRegistry.primaryOriginOf('shared-vod')?.originId,
        'origin-primary',
      );
    });

    test('refreshes, caches, notifies revision, and indexes related providers', () async {
      var fetchCount = 0;
      SourinCore.debugCallAsyncTransport = (command, _) async {
        expect(command, 'source_catalog_get');
        fetchCount++;
        return {
          'version': 1,
          'origins': [
            {
              'id': 'tvbox-origin-alpha',
              'name': '饭太硬',
              'kind': 'tvbox',
              'primaryUrl': 'https://alpha.example.com/fan.json',
              'providerIds': ['csp-juying'],
              'relatedProviderIds': ['live-alpha'],
            },
          ],
          'groups': <dynamic>[],
        };
      };

      var notified = 0;
      void listener() => notified++;
      SourceOriginRegistry.revision.addListener(listener);
      addTearDown(() => SourceOriginRegistry.revision.removeListener(listener));

      final first = await SourceOriginRegistry.refresh();
      expect(first, isNotNull);
      expect(fetchCount, 1);
      expect(notified, 1);
      expect(SourceOriginRegistry.primaryOriginOf('csp-juying')?.label, '饭太硬');
      expect(SourceOriginRegistry.primaryOriginOf('live-alpha')?.label, '饭太硬');
      expect(SourceOriginRegistry.primaryOriginOf('unknown-src'), isNull);

      await SourceOriginRegistry.refresh();
      expect(fetchCount, 1);

      await SourceOriginRegistry.refresh(force: true);
      expect(fetchCount, 2);
      expect(notified, 2);
    });
  });

  group('SourceAvailabilityStore priority ordering', () {
    test('orders available low-latency < available slow < unchecked < login < catalog/demo < unavailable', () {
      var notified = 0;
      void listener() => notified++;
      SourceAvailabilityStore.revision.addListener(listener);
      addTearDown(() => SourceAvailabilityStore.revision.removeListener(listener));

      SourceAvailabilityStore.recordAll(const [
        SourceAvailabilityResult(
          id: 'dead',
          name: '失效源',
          status: SourceAvailabilityStatus.unavailable,
          reachable: false,
          reason: '超时',
        ),
        SourceAvailabilityResult(
          id: 'slow-ok',
          name: '慢速可用',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 650,
        ),
        SourceAvailabilityResult(
          id: 'fast-ok',
          name: '高速可用',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 85,
        ),
        SourceAvailabilityResult(
          id: 'unknown-latency-ok',
          name: '无延迟可用',
          status: SourceAvailabilityStatus.available,
          reachable: true,
        ),
        SourceAvailabilityResult(
          id: 'login-needed',
          name: '需登录',
          status: SourceAvailabilityStatus.loginRequired,
        ),
        SourceAvailabilityResult(
          id: 'douban',
          name: '豆瓣推荐',
          status: SourceAvailabilityStatus.catalogOnly,
          catalogOnly: true,
        ),
        SourceAvailabilityResult(
          id: 'demo',
          name: '示例源',
          status: SourceAvailabilityStatus.demoReadonly,
        ),
      ]);

      expect(notified, 1);
      expect(SourceAvailabilityStore.of('fast-ok')?.latencyMs, 85);
      expect(SourceAvailabilityStore.of('unchecked'), isNull);

      final ids = [
        'dead',
        'demo',
        'unchecked',
        'login-needed',
        'slow-ok',
        'douban',
        'unknown-latency-ok',
        'fast-ok',
      ]..sort(SourceAvailabilityStore.comparePriority);

      expect(ids.sublist(0, 5), [
        'fast-ok',
        'slow-ok',
        'unknown-latency-ok',
        'unchecked',
        'login-needed',
      ]);
      expect(ids.sublist(5, 7).toSet(), {'douban', 'demo'});
      expect(ids.last, 'dead');

      expect(
        SourceAvailabilityStore.availabilityPriorityOf('fast-ok'),
        lessThan(SourceAvailabilityStore.availabilityPriorityOf('slow-ok')),
      );
      expect(
        SourceAvailabilityStore.availabilityPriorityOf('slow-ok'),
        lessThan(SourceAvailabilityStore.availabilityPriorityOf('unchecked')),
      );
      expect(
        SourceAvailabilityStore.availabilityPriorityOf('unchecked'),
        lessThan(SourceAvailabilityStore.availabilityPriorityOf('dead')),
      );

      SourceAvailabilityStore.clear();
      expect(notified, 2);
      expect(SourceAvailabilityStore.of('fast-ok'), isNull);
    });
  });

  group('SourceOriginBadge widget rendering', () {
    testWidgets('renders distinct light and dark theme styles without negative letter spacing', (tester) async {
      const info = SourceOriginBadgeInfo(
        originId: 'origin-teal',
        label: '饭太硬',
        paletteIndex: 0,
        primaryUrl: 'https://alpha.example.com/fan.json',
      );

      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final theme = AppTheme.themeFor(brightness);
        final expected = sourceOriginColorsFor(info.paletteIndex, brightness);

        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            builder: (_, child) => AppThemeHost(data: theme, child: child!),
            home: const Scaffold(
              body: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SourceOriginBadge(info: info),
                    SizedBox(width: 8),
                    SourceOriginBadge(info: info, compact: true),
                  ],
                ),
              ),
            ),
          ),
        );

        final texts = tester.widgetList<Text>(find.text('饭太硬')).toList();
        expect(texts, hasLength(2));
        for (final t in texts) {
          expect(t.style?.color, expected.foreground);
          expect(t.style?.letterSpacing ?? 0, greaterThanOrEqualTo(0));
          expect(t.overflow, TextOverflow.ellipsis);
          expect(t.maxLines, 1);
        }
        expect(tester.takeException(), isNull);
      }

      final lightColors = sourceOriginColorsFor(0, Brightness.light);
      final darkColors = sourceOriginColorsFor(0, Brightness.dark);
      expect(lightColors.background, isNot(darkColors.background));
      expect(lightColors.foreground, isNot(darkColors.foreground));
    });

    testWidgets('SourceOriginBadge.forProvider reacts to SourceOriginRegistry and stays overflow-safe', (tester) async {
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: const Scaffold(
            body: Center(
              child: SizedBox(
                width: 72,
                child: SourceOriginBadge.forProvider(
                  'csp-juying',
                  compact: true,
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.byType(DecoratedBox), findsNothing);

      SourceOriginRegistry.debugSetCatalog(
        const SourceCatalog(
          origins: [
            SourceOrigin(
              id: 'origin-1',
              name: '超长聚合订阅源名称验证截断显示',
              kind: 'tvbox',
              primaryUrl: 'https://one.example.com/a.json',
              providerIds: ['csp-juying'],
            ),
            SourceOrigin(
              id: 'origin-2',
              name: '备用聚合订阅',
              kind: 'tvbox',
              primaryUrl: 'https://two.example.com/b.json',
              providerIds: ['csp-juying'],
            ),
          ],
        ),
      );
      await tester.pump();

      expect(find.text('超长聚合订阅源名称验证截断显示'), findsOneWidget);
      expect(find.text('+1'), findsOneWidget);
      expect(tester.takeException(), isNull);

      SourceOriginRegistry.debugSetCatalog(null);
      await tester.pump();
      expect(find.text('超长聚合订阅源名称验证截断显示'), findsNothing);
      expect(find.text('+1'), findsNothing);
    });
  });
}
