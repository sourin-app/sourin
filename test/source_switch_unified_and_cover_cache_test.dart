import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/core/work_search_cache.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/home_page.dart' show kTvboxAggregateId;
import 'package:sourin_spike/ui/spatial_nav.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';
import 'package:sourin_spike/ui/widgets/source_switch_dialog.dart';

class _LocalImageHttp extends HttpOverrides {}

const _posterPng =
    'iVBORw0KGgoAAAANSUhEUgAAACAAAAAwCAIAAAD/zu84AAAAYklEQVR4nGNUDp3LQEvARFPTGUYtIAKMxgFBMBpEAx9ELLgkdgbOItUs9/VpmIKjkUwQjAYRQTAaRATBaBARBKNBRBCMBhFBMBpEBMFoEI2AIGIc7cYO/0hmGrWAEKB5EAEASO0FiyW/0WUAAAAASUVORK5CYII=';

const _work = '凡人修仙传';
const _agg = kTvboxAggregateId;

SearchStreamEvent _hit(String provider, List<MediaItem> items) =>
    SearchStreamEvent(
      kind: SearchEventKind.hit,
      provider: provider,
      providerName: provider,
      items: items,
    );

void _stream(List<SearchStreamEvent> hits) {
  debugSetSwitchSearchRunner((_, onEvent) async {
    for (final event in hits) {
      if (!onEvent(event)) return;
    }
    onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
  });
}

Future<void> _open(
  WidgetTester tester, {
  String title = _work,
  String? currentYear,
  String provider = 'current',
  String? nativeId,
  int episode = 0,
  int seconds = 0,
  Size size = const Size(960, 720),
  void Function(SwitchPick?)? onResult,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final theme = AppTheme.themeFor(Brightness.dark);
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: const Scaffold(body: Text('播放中')),
    ),
  );
  final picked = showSourceSwitchDialog(
    tester.element(find.text('播放中')),
    title: title,
    currentYear: currentYear,
    currentProvider: provider,
    currentMediaId: nativeId,
    episodeIndex: episode,
    position: seconds,
  );
  if (onResult != null) unawaited(picked.then(onResult));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
  expect(find.text('切换播放源'), findsOneWidget);
  expect(tester.takeException(), isNull);
}

Finder _card(String id) => find.byKey(ValueKey(id));
Finder _inside(String id, Finder matcher) =>
    find.descendant(of: _card(id), matching: matcher);

void _reset() {
  Device.overrideKind(null);
  debugSetSwitchSearchRunner(null);
  LineQualityBuilder.debugProbeRunner = null;
  LineQualityBuilder.debugClearCache();
  DoubanAutoPlayResolver.debugResetRunners();
  SourceAvailabilityStore.clear();
  CatalogOnlyProviderStore.clear();
  SourceOriginRegistry.debugReset();
  EntryQualityCache.debugReset();
  SourceQualityCache.debugReset();
  UiPrefs.debugResetForTest();
  WorkCoverCache.debugClear();
}

void main() {
  setUp(_reset);
  tearDown(_reset);

  testWidgets('同聚合仅排当前子站，缓存回放重新排除，原生 ID 与续播断点原样返回', (tester) async {
    CatalogOnlyProviderStore.sync(const [
      ProviderManifest(
        id: 'csp-douban',
        name: '豆瓣推荐',
        capabilities: Capabilities(vod: false, catalogOnly: true),
      ),
    ]);
    const id = '乙站::video:42';
    const items = [
      MediaItem(id: '$_agg:甲站::1', title: _work),
      MediaItem(id: '$_agg:甲站::2', title: '$_work 第二季'),
      MediaItem(id: '$_agg:$id', title: _work, year: '2020'),
      MediaItem(id: '$_agg:丙站::3', title: '$_work 年番'),
      MediaItem(id: '$_agg:demo::4', title: _work),
      MediaItem(id: '$_agg:csp-douban::5', title: _work),
    ];
    var calls = 0;
    debugSetSwitchSearchRunner((_, push) async {
      calls++;
      push(_hit(_agg, items));
      push(_hit('甲站', const [MediaItem(id: '甲站:other', title: _work)]));
    });
    SwitchPick? pick;
    await _open(
      tester,
      provider: _agg,
      nativeId: '甲站::first',
      episode: 205,
      seconds: 754,
      onResult: (value) => pick = value,
    );
    expect(find.text('自动续播 第 205 集 · 12:34'), findsOneWidget);
    expect(find.text('甲站'), findsNothing);
    expect(find.text('乙站 (2020)'), findsOneWidget);
    expect(find.text('丙站'), findsOneWidget);
    expect(_card('$_agg:demo::4'), findsNothing);
    expect(_card('$_agg:csp-douban::5'), findsNothing);
    expect(_inside('$_agg:$id', find.text(_work)), findsNothing);
    await tester.tap(find.text('乙站 (2020)'));
    await tester.pumpAndSettle();
    expect(
      (
        pick!.provider,
        pick!.id,
        pick!.title,
        pick!.episodeIndex,
        pick!.position,
      ),
      (_agg, id, _work, 205, 754),
    );
    expect(pick?.year, '2020');
    await _open(tester, provider: _agg, nativeId: id);
    expect(calls, 1);
    expect(
      find.byKey(const ValueKey('source-switch-cache-age')),
      findsOneWidget,
    );
    expect(find.text('乙站 (2020)'), findsNothing);
    expect(_card('$_agg:甲站::1'), findsOneWidget);
    expect(_card('$_agg:甲站::2'), findsNothing);
    expect(_card('甲站:other'), findsNothing);
  });

  testWidgets('没有当前子站 ID 时排整个当前聚合；无匹配不回退到别名或非正片', (tester) async {
    _stream([
      _hit(_agg, const [MediaItem(id: '$_agg:甲站::1', title: _work)]),
      _hit('备用', const [MediaItem(id: '备用:2', title: '别名作品')]),
      _hit('剪辑', const [MediaItem(id: '剪辑:3', title: '$_work 预告')]),
    ]);
    await _open(tester, provider: _agg);
    expect(find.text('没有找到其他源'), findsOneWidget);
    expect(_card('备用:2'), findsNothing);
    expect(_card('$_agg:甲站::1'), findsNothing);
    expect(_card('剪辑:3'), findsNothing);
  });

  testWidgets('中文长词只命中无关前缀时保持空态，缓存回放也不得放回旧命中', (tester) async {
    _stream([
      _hit('无关源', const [MediaItem(id: '无关源:1', title: '凡人歌')]),
    ]);
    await _open(tester);
    expect(
      WorkSearchCache.getMemory(_work)!.events.single.items.single.title,
      '凡人歌',
    );
    expect(find.text('没有找到其他源'), findsOneWidget);
    expect(_card('无关源:1'), findsNothing);
    await _open(tester);
    expect(
      find.byKey(const ValueKey('source-switch-cache-age')),
      findsOneWidget,
    );
    expect(find.text('没有找到其他源'), findsOneWidget);
    expect(_card('无关源:1'), findsNothing);
  });

  testWidgets('换源不展示拼音兜底的其他作品，流式同名命中才显示', (tester) async {
    late bool Function(SearchStreamEvent) push;
    final done = Completer<void>();
    debugSetSwitchSearchRunner((_, emit) {
      push = emit;
      emit(_hit('旧源', const [MediaItem(id: '旧源:1', title: _work)]));
      return done.future;
    });
    await _open(tester, title: 'frxxz');
    expect(_card('旧源:1'), findsNothing);
    push(_hit('新源', const [MediaItem(id: '新源:2', title: 'FRXXZ 年番')]));
    done.complete();
    await tester.pumpAndSettle();
    expect(_card('新源:2'), findsOneWidget);
    expect(_card('旧源:1'), findsNothing);
  });

  testWidgets('英文作品无同名命中时保持空态，不预检其他剧或续集', (tester) async {
    _stream([
      _hit('其他', const [
        MediaItem(id: '其他:1', title: 'Other', note: '全200集 4K'),
        MediaItem(id: '其他:2', title: 'Dune Part Two'),
        MediaItem(id: '其他:3', title: 'Dune 第二季'),
      ]),
    ]);
    final probed = <String>[];
    DoubanAutoPlayResolver.debugDetailRunner = (provider, id) async {
      probed.add(id);
      return MediaDetail(id: id, title: 'Other');
    };
    await _open(tester, title: 'Dune');
    await tester.pumpAndSettle();
    expect(find.text('没有找到其他源'), findsOneWidget);
    expect(probed, isEmpty);
  });

  testWidgets('同名重制版按条目年份过滤，缓存原始结果按当前年份重新筛选', (tester) async {
    _stream([
      _hit('同名', const [
        MediaItem(id: '同名:1', title: 'Dune', year: '1984'),
        MediaItem(id: '同名:2', title: 'Dune', year: '2021年'),
        MediaItem(id: '同名:3', title: 'Dune（1984）4K'),
        MediaItem(id: '同名:4', title: 'Dune (2021)', year: '1984'),
        MediaItem(id: '同名:5', title: 'Dune 国语版'),
      ]),
    ]);
    await _open(tester, title: 'Dune', currentYear: '2021');
    expect(_card('同名:1'), findsNothing);
    expect(_card('同名:2'), findsOneWidget);
    expect(_card('同名:3'), findsNothing);
    expect(_card('同名:4'), findsNothing);
    expect(_card('同名:5'), findsOneWidget);
    await _open(tester, title: 'Dune', currentYear: '1984');
    expect(_card('source-switch-cache-age'), findsOneWidget);
    expect(_card('同名:1'), findsOneWidget);
    expect(_card('同名:2'), findsNothing);
    expect(_card('同名:3'), findsOneWidget);
    expect(_card('同名:4'), findsNothing);
  });

  testWidgets('搜索未给年份，预检详情确认跨年或跨季时移除候选且不测速', (tester) async {
    const title = '$_work 第二季';
    _stream([
      for (final provider in ['旧版', '前季', '正片'])
        _hit(provider, [MediaItem(id: '$provider:1', title: title)]),
    ]);
    DoubanAutoPlayResolver.debugDetailRunner = (provider, id) async => MediaDetail(
      id: '$provider:$id',
      title: provider == '前季' ? '$_work S01' : title,
      meta: {'year': provider == '旧版' ? 2020 : 2025},
      episodes: const [Episode(id: '1', title: '第1集')],
    );
    final probes = <String>[];
    LineQualityBuilder.debugProbeRunner = (provider, id, lines) async {
      probes.add(provider);
      return const {};
    };
    await _open(tester, title: title, currentYear: '2025');
    await tester.pumpAndSettle();
    expect(_card('旧版:1'), findsNothing);
    expect(_card('前季:1'), findsNothing);
    expect(_card('正片:1'), findsOneWidget);
    expect(probes, ['正片']);
  });

  testWidgets('中文查询流式去噪，整批双交叉评分、版本去重及去除报错墙', (tester) async {
    late bool Function(SearchStreamEvent) push;
    final done = Completer<void>();
    debugSetSwitchSearchRunner((_, emit) {
      push = emit;
      emit(
        _hit('无关源', const [
          MediaItem(id: '无关源:1', title: '凡人歌', note: '全999集'),
        ]),
      );
      return done.future;
    });
    await _open(tester);
    expect(find.text('凡人歌'), findsNothing);
    expect(find.textContaining('搜索中…'), findsOneWidget);
    push(
      _hit('短源', const [
        MediaItem(id: '短源:1', title: _work, note: '全12集', badges: ['4K']),
      ]),
    );
    push(
      _hit('长源', const [
        MediaItem(id: '长源:1', title: '$_work 年番', note: '更新至10集'),
        MediaItem(id: '长源:2', title: '$_work 年番', note: '更新至205集'),
        MediaItem(id: '长源:3', title: _work, year: '2024', note: '国语'),
        MediaItem(id: '长源:4', title: _work, year: '2024', note: '粤语'),
      ]),
    );
    push(
      _hit('音乐', const [MediaItem(id: '音乐:1', title: _work, note: '全205集')]),
    );
    push(
      const SearchStreamEvent(
        kind: SearchEventKind.miss,
        provider: '失败来源',
        reason: 'HTTP 403',
      ),
    );
    done.complete();
    await tester.pumpAndSettle();
    expect(find.text('凡人歌'), findsNothing);
    expect(find.text('无关源'), findsNothing);
    expect(find.text('$_work 年番'), findsOneWidget);
    expect(_card('长源:1'), findsNothing);
    expect(_inside('长源:2', find.text('更新至205集')), findsOneWidget);
    expect(find.text('长源 (2024 · 国语)'), findsOneWidget);
    expect(find.text('长源 (2024 · 粤语)'), findsOneWidget);
    expect(_inside('短源:1', find.text('4K')), findsOneWidget);
    double y(String id) => tester.getTopLeft(_card(id)).dy;
    expect(y('短源:1'), lessThan(y('长源:2')));
    expect(y('长源:2'), lessThan(y('音乐:1')));
    for (final text in ['%', '很可能是同一部', '未能返回结果', 'HTTP 403', '失败来源']) {
      expect(find.textContaining(text), findsNothing);
    }
  });

  testWidgets('实际正片数按单线路去重覆盖虚高备注，画质探测只取续播集且只记录成功', (tester) async {
    final pending = Completer<MediaDetail>();
    _stream([
      _hit('虚高', const [MediaItem(id: '虚高:1', title: _work, note: '全205集')]),
      _hit(_agg, const [
        MediaItem(id: '$_agg:正片::2', title: _work, note: '全3集'),
      ]),
    ]);
    DoubanAutoPlayResolver.debugDetailRunner = (provider, id) async {
      if (provider == '虚高') return pending.future;
      return MediaDetail(
        id: '$provider:$id',
        title: _work,
        sources: const [PlaySource(code: 'A', title: '线路')],
      );
    };
    DoubanAutoPlayResolver.debugEpisodesRunner = (provider, id, code) async => [
      for (var i = 1; i <= 3; i++)
        Episode(id: '$id:$i', flag: code, title: '第$i集'),
    ];
    final probed = <String, Map<String, String>>{};
    LineQualityBuilder.debugProbeRunner = (provider, id, lines) async {
      probed[provider] = lines;
      final failed = provider == '虚高';
      return {
        lines.keys.single: (
          height: failed ? 0 : 2160,
          declared: false,
          latencyMs: 37,
          failed: failed,
        ),
      };
    };
    await _open(tester, episode: 2);
    await tester.pumpAndSettle();
    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(top('正片'), lessThan(top('虚高')));
    expect(probed[_agg], {'A': '正片::2:2'});
    pending.complete(
      const MediaDetail(
        id: '虚高:1',
        title: _work,
        episodes: [
          Episode(id: 'p', title: '预告', flag: 'L'),
          Episode(id: '1', title: '第1集', flag: 'L'),
          Episode(id: '2', title: '第2集', flag: 'L'),
          Episode(id: '2', title: '第2集', flag: 'L'),
          Episode(id: '3', title: '花絮', flag: 'L'),
          Episode(id: '1b', title: '第1集', flag: 'R'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(probed['虚高'], {'L': '2'});
    expect(top('正片'), lessThan(top('虚高')));
    expect(_inside('虚高:1', find.text('2 集')), findsOneWidget);
    expect(_inside('$_agg:正片::2', find.text('3 集')), findsOneWidget);
    expect(find.text('4K'), findsOneWidget);
    expect(find.text('无效'), findsNothing);
    expect(EntryQualityCache.recordOf('虚高', '1'), isNull);
    expect(EntryQualityCache.recordOf(_agg, '正片::2')?.maxHeight, 2160);
    expect(SourceQualityCache.of('正片')?.maxHeight, 2160);
    expect(SourceQualityCache.of(_agg), isNull);
    expect(
      WorkSearchCache.getMemory(_work)!.events.first.items.single.note,
      '全205集',
    );
  });

  testWidgets('实测后清晰度严格优先于集数，同清晰度内按集数排序', (tester) async {
    const counts = {'完整': 20, '高清': 19, '残缺': 2};
    for (final name in counts.keys) {
      EntryQualityCache.recordMeasured(name, '1', height: name == '完整' ? 720 : 2160);
    }
    _stream([
      for (final name in counts.keys)
        _hit(name, [MediaItem(id: '$name:1', title: _work, note: '全999集')]),
    ]);
    DoubanAutoPlayResolver.debugDetailRunner = (provider, id) async => MediaDetail(
      id: '$provider:$id',
      title: _work,
      episodes: [
        for (var n = 1; n <= counts[provider]!; n++)
          Episode(id: '$n', title: '第$n集'),
      ],
    );
    await _open(tester);
    await tester.pumpAndSettle();
    double top(String name) => tester.getTopLeft(_card('$name:1')).dy;
    expect(top('高清'), lessThan(top('残缺')));
    expect(top('残缺'), lessThan(top('完整')));
    expect(_inside('高清:1', find.text('19 集')), findsOneWidget);
  });

  testWidgets('只预检前八项，跳过需登录源；窄屏徽章与长名称不溢出', (tester) async {
    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'src-login',
        name: '登录源',
        status: SourceAvailabilityStatus.loginRequired,
        reachable: true,
      ),
    ]);
    final active = <String>[];
    final pending = Completer<void>();
    DoubanAutoPlayResolver.debugDetailRunner = (provider, id) async {
      active.add(provider);
      await pending.future;
      throw TimeoutException('探测超时');
    };
    SourceQualityCache.recordMeasuredHeight('src-login', height: 1080);
    _stream([
      _hit('src-login', const [
        MediaItem(id: 'src-login:1', title: _work, note: '全205集'),
      ]),
      for (var i = 0; i < 10; i++)
        _hit('很长的备用来源名称$i', [MediaItem(id: '很长的备用来源名称$i:1', title: _work)]),
    ]);
    await _open(tester, size: const Size(320, 640), seconds: 3723);
    expect(active.length, inInclusiveRange(1, 3));
    expect(find.text('自动续播 01:02:03'), findsOneWidget);
    pending.complete();
    await tester.pumpAndSettle();
    expect(active, [for (var i = 0; i < 8; i++) '很长的备用来源名称$i']);
    expect(find.text('无效'), findsNothing);
    // 需登录源排在直连可播源之后，滚动到底部可见且窄屏徽章与长名称不溢出
    await tester.scrollUntilVisible(
      find.text('需登录'),
      240,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('需登录'), findsOneWidget);
    expect(find.text('1080P'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('同名封面后到更新早先的无封面卡片；坏图后备不混用另一年份', (tester) async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = _LocalImageHttp();
    addTearDown(() => HttpOverrides.global = previous);
    final requests = <String>[];
    late HttpServer server;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.persistentConnection = false;
        requests.add(request.uri.path);
        if (request.uri.path == '/s/broken') {
          request.response.statusCode = HttpStatus.notFound;
        } else {
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(base64Decode(_posterPng));
        }
        await request.response.close();
      });
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}/s';
    final cover = '$base/original';
    final broken = '$base/broken';
    const earlyId = 'src-custom:42';
    const earlyTitle = '$_work 4K 蓝光全集';
    late bool Function(SearchStreamEvent) push;
    final done = Completer<void>();
    debugSetSwitchSearchRunner((_, emit) {
      push = emit;
      emit(
        _hit('src-custom', const [
          MediaItem(id: earlyId, title: earlyTitle, year: '2024'),
        ]),
      );
      emit(
        _hit('旧版', [
          MediaItem(id: '旧版:1', title: _work, year: '2020', cover: '$base/old'),
        ]),
      );
      return done.future;
    });
    await _open(tester);
    final images = _inside(earlyId, find.byType(Image));
    expect(_card(earlyId), findsOneWidget);
    expect(images, findsNothing);
    push(
      _hit('新版', [
        MediaItem(id: '新版:1', title: _work, year: '2024', cover: cover),
      ]),
    );
    await tester.pump();
    String url(Image image) =>
        ((image.image as ResizeImage).imageProvider as NetworkImage).url;
    expect(url(tester.widget<Image>(images.first)), cover);
    push(
      _hit('src-custom', [
        MediaItem(id: earlyId, title: earlyTitle, year: '2024', cover: broken),
      ]),
    );
    done.complete();
    await tester.pump();
    final decoded = _inside(
      earlyId,
      find.byWidgetPredicate((w) => w is RawImage && w.image != null),
    );
    await tester.runAsync(() async {
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await tester.pump();
        if (images.evaluate().length == 2 && decoded.evaluate().isNotEmpty) {
          break;
        }
      }
    });
    expect(requests, containsAll(['/s/broken', '/s/original']));
    expect(tester.widgetList<Image>(images).map(url), [broken, cover]);
    expect(decoded, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手动精简检索词不能改变原作品的季号与发行年', (tester) async {
    debugSetSwitchSearchRunner((keyword, emit) async {
      if (keyword != _work) return;
      emit(_hit('备用', const [
        MediaItem(id: '备用:1', title: _work),
        MediaItem(id: '备用:2', title: '$_work S01'),
        MediaItem(id: '备用:3', title: '$_work S02', year: '2020'),
        MediaItem(id: '备用:4', title: '$_work S02', year: '2025'),
      ]));
    });
    await _open(tester, title: '$_work 第二季（2025）');
    await tester.enterText(find.byType(EditableText), _work);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    for (final id in ['备用:1', '备用:2', '备用:3']) {
      expect(_card(id), findsNothing);
    }
    expect(_card('备用:4'), findsOneWidget);
  });

  testWidgets('重搜后旧详情与关闭后旧画质均不得写回弹窗或源质量缓存', (tester) async {
    const newQuery = '$_work 4K';
    final oldDetail = Completer<MediaDetail>();
    final quality = Completer<Map<String, LineQualityReading>>();
    final details = <String>[];
    final probes = <String>[];
    debugSetSwitchSearchRunner((keyword, push) async {
      push(_hit('备用', [MediaItem(id: '备用:$keyword', title: keyword)]));
    });
    DoubanAutoPlayResolver.debugDetailRunner = (provider, id) async {
      details.add(id);
      if (id == _work) return oldDetail.future;
      return const MediaDetail(
        id: '备用:$newQuery',
        title: newQuery,
        episodes: [Episode(id: '1', title: '正片')],
      );
    };
    LineQualityBuilder.debugProbeRunner = (provider, id, lines) {
      probes.add(id);
      return quality.future;
    };
    await _open(tester);
    expect(details, [_work]);
    await tester.enterText(find.byType(EditableText), newQuery);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(details, [_work, newQuery]);
    oldDetail.complete(
      const MediaDetail(
        id: '备用:$_work',
        title: _work,
        cover: 'https://poster.example.org/old.jpg',
        episodes: [Episode(id: 'stale', title: '正片')],
      ),
    );
    await tester.pumpAndSettle();
    expect(WorkCoverCache.lookup(title: _work), isNull);
    expect(probes, [newQuery]);
    expect(_card('备用:$_work'), findsNothing);
    await tester.tap(_card('备用:$newQuery'));
    quality.complete({
      '': (height: 2160, declared: false, latencyMs: 44, failed: false),
    });
    await tester.pumpAndSettle();
    expect(find.text('切换播放源'), findsNothing);
    expect(SourceQualityCache.of('备用'), isNull);
    expect(EntryQualityCache.recordOf('备用', newQuery), isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('TV 方向键可到达源卡片并用确定键切源', (tester) async {
    Device.overrideKind(DeviceKind.tv);
    _stream([
      _hit('备用', const [MediaItem(id: '备用:42', title: _work)]),
    ]);
    SwitchPick? picked;
    await _open(tester, onResult: (value) => picked = value);
    await tester.pumpAndSettle();
    for (var step = 0; step < 4; step++) {
      if (moveFocusWithResult(NavDir.down) != SpatialNavMoveResult.moved) break;
      await tester.pumpAndSettle();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect((picked?.provider, picked?.id), ('备用', '42'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('多线路候选源在换源弹窗中探测全线路画质并回传最高画质（2K）线路代码', (tester) async {
    _stream([
      _hit('多线源', const [MediaItem(id: '多线源:88', title: _work)]),
    ]);
    DoubanAutoPlayResolver.debugDetailRunner = (provider, id) async =>
        const MediaDetail(
          id: '多线源:88',
          title: _work,
          sources: [
            PlaySource(code: 'line-720', title: '线路一', count: 2),
            PlaySource(code: 'line-2k', title: '线路二', count: 2),
          ],
          episodes: [
            Episode(id: 'ep-720-1', title: '第1集', flag: 'line-720'),
            Episode(id: 'ep-720-2', title: '第2集', flag: 'line-720'),
            Episode(id: 'ep-2k-1', title: '第1集', flag: 'line-2k'),
            Episode(id: 'ep-2k-2', title: '第2集', flag: 'line-2k'),
          ],
        );
    final probedLines = <String>{};
    LineQualityBuilder.debugProbeRunner = (provider, id, lines) async {
      probedLines.addAll(lines.keys);
      return const {
        'line-720': (height: 720, declared: false, latencyMs: 35, failed: false),
        'line-2k': (height: 1440, declared: false, latencyMs: 65, failed: false),
      };
    };

    SwitchPick? picked;
    await _open(tester, onResult: (value) => picked = value);
    await tester.pumpAndSettle();

    expect(probedLines, containsAll(['line-720', 'line-2k']));
    expect(EntryQualityCache.recordOf('多线源', '88')?.bestLineCode, 'line-2k');
    expect(_inside('多线源:88', find.text('2K')), findsOneWidget);

    await tester.tap(_card('多线源:88'));
    await tester.pumpAndSettle();
    expect(picked?.provider, '多线源');
    expect(picked?.id, '88');
    expect(picked?.preferredSourceCode, 'line-2k');
    expect(tester.takeException(), isNull);
  });
}
