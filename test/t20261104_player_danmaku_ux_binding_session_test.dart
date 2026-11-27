@Tags(['native-media'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/batch_bind.dart';
import 'package:sourin_spike/core/bili/bili_api.dart';
import 'package:sourin_spike/core/bili/bili_auto_update.dart';
import 'package:sourin_spike/core/bili/bili_bind.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/danmaku_search_page.dart';
import 'package:sourin_spike/ui/media_session.dart';
import 'package:sourin_spike/ui/player/player_bottom_bar.dart';
import 'package:sourin_spike/ui/player/player_popover.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/danmaku_info_panel.dart';
import 'package:sourin_spike/ui/widgets/bili_import_dialog.dart';

class _NoExternalHttp implements HttpClient {
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected external HTTP: ${invocation.memberName}');
}

class _BindingApi extends BiliApi {
  _BindingApi() : super(client: _NoExternalHttp());
  final pendingInfo = <String, Completer<BiliVideoInfo>>{};
  final infoCalls = <String>[];
  final fetched = <int>[];
  Completer<List<DanmakuComment>>? pendingComments;

  static BiliVideoInfo info(String bvid) => BiliVideoInfo(
    bvid: bvid, aid: bvid.endsWith('2') ? 2 : 1, title: bvid,
    pages: [BiliPage(cid: bvid.endsWith('2') ? 202 : 101, page: 1, part: 'Episode One')],
  );

  @override
  Future<BiliVideoInfo> videoInfo(BiliRef ref) async {
    infoCalls.add(ref.bvid);
    return pendingInfo.remove(ref.bvid)?.future ?? info(ref.bvid);
  }

  @override
  Future<List<DanmakuComment>> danmaku(int cid) async {
    fetched.add(cid);
    return pendingComments?.future ?? [DanmakuComment(cid: cid, time: 1, text: 'External $cid')];
  }
}

const _episodes = [
  Episode(id: 'e1', title: 'Episode One'),
  Episode(id: 'e2', title: 'Episode Two'),
];

class _CommentTransport implements DanmakuTransport {
  _CommentTransport({this.pending});
  Completer<DanmakuHttpResponse>? pending;
  final fetched = <int>[];
  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    if (uri.path.contains('/comment/')) {
      fetched.add(int.parse(uri.pathSegments.last));
      if (pending != null) return pending!.future;
      return const DanmakuHttpResponse(
        statusCode: 200,
        body:
            '{"count":1,"comments":[{"cid":1,'
            '"p":"1,1,25,16777215,1700000000,0,fixture,1","m":"Bound"}]}',
      );
    }
    return const DanmakuHttpResponse(statusCode: 404, body: '{}');
  }

  @override
  void close() {}
}

class _RaceTransport implements DanmakuTransport {
  _RaceTransport({this.holdSearch = false});
  final bool holdSearch;
  final probes = <Completer<DanmakuHttpResponse>>[];
  final searches = <String>[];
  final searchResponses = <Completer<DanmakuHttpResponse>>[];
  final comments = _CommentTransport();
  static const probeResponse = DanmakuHttpResponse(
    statusCode: 200,
    body: '{"version":"fixture"}',
  );
  static const searchResponse = DanmakuHttpResponse(
    statusCode: 200,
    body:
        '{"animes":[{"animeTitle":"Old","episodes":['
        '{"episodeId":88,"episodeTitle":"Episode One"}]}]}',
  );

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    if (uri.path.endsWith('/version')) {
      final pending = Completer<DanmakuHttpResponse>();
      probes.add(pending);
      return pending.future;
    }
    if (uri.path.contains('/search/episodes')) {
      searches.add(uri.queryParameters['anime'] ?? '');
      if (holdSearch) {
        final pending = Completer<DanmakuHttpResponse>();
        searchResponses.add(pending);
        return pending.future;
      }
      return searchResponse;
    }
    if (uri.path.endsWith('/match')) {
      return const DanmakuHttpResponse(
        statusCode: 200,
        body:
            '{"isMatched":true,"matches":['
            '{"episodeId":88,"animeTitle":"Old","episodeTitle":"Episode One"}]}',
      );
    }
    return comments.send(
      method: method,
      uri: uri,
      headers: headers,
      body: body,
    );
  }

  @override
  void close() {}
}

Future<void> _switchContent(WidgetTester tester) async {
  final widget = tester.widget<PlayerPage>(find.byType(PlayerPage));
  final session = tester.state(find.byType(PlayerPage)) as MediaSession;
  await session.applySession(
    const PlayRequestData(
      provider: 'next',
      id: 'next-work',
      title: 'Next Work',
      episodeId: 'e1',
      episodeTitle: 'Episode One',
      episodes: _episodes,
    ),
  );
  await tester.pump();
  expect(
    identical(widget, tester.widget<PlayerPage>(find.byType(PlayerPage))),
    isTrue,
    reason: 'Exercise in-place applySession, not a replacement widget',
  );
  expect(
    tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage)).workTitle,
    'Next Work',
  );
}

Future<DanmakuSearchPage> _mountSearch(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
  });
  await tester.pumpWidget(
    const MaterialApp(
      home: PlayerPage(
        provider: 'fixture',
        id: 'work',
        title: 'Work',
        episodes: _episodes,
        episodeId: 'e1',
        episodeTitle: 'Episode One',
      ),
    ),
  );
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(find.byType(PlayerPage), findsOneWidget);
  // This native-media fixture deliberately has no playable stream. Expose its
  // controls for setup, then use the currently mounted production callbacks:
  // bottom-bar gear -> quick panel -> details/batch binding search page.
  expect(debugPlayerForceBarsForShot(), isTrue);
  await tester.pump();
  final gear = find.descendant(
    of: find.byKey(PlayerBottomBar.danmakuSettingsKey),
    matching: find.byType(ui.TextButton),
  );
  expect(gear, findsOneWidget);
  tester.widget<ui.TextButton>(gear).onPressed!();
  await tester.pump();
  await tester.pump(Motion.fast);
  final quickPanel = find.byKey(PlayerBottomBar.danmakuQuickPanelKey);
  expect(quickPanel, findsOneWidget);
  final details = find.descendant(
    of: find.byKey(PlayerBottomBar.danmakuQuickSearchKey),
    matching: find.byType(ui.TextButton),
  );
  expect(details, findsOneWidget);
  tester.widget<ui.TextButton>(details).onPressed!();
  await tester.pump();
  expect(quickPanel, findsOneWidget);
  final closingMotion = find.ancestor(
    of: quickPanel,
    matching: find.byType(PopoverMotion),
  );
  expect(closingMotion, findsOneWidget);
  expect(tester.widget<PopoverMotion>(closingMotion).visible, isFalse);
  expect(
    tester.widget<IgnorePointer>(find.descendant(
      of: closingMotion,
      matching: find.byType(IgnorePointer),
    ).first).ignoring,
    isTrue,
  );
  expect(
    tester.widget<ExcludeFocus>(find.descendant(
      of: closingMotion,
      matching: find.byType(ExcludeFocus),
    ).first).excluding,
    isTrue,
  );
  expect(
    tester.widget<ExcludeSemantics>(find.descendant(
      of: closingMotion,
      matching: find.byType(ExcludeSemantics),
    ).first).excluding,
    isTrue,
  );
  await tester.pump(Motion.fast);
  // Observe the completion frame after the exact animation-duration edge.
  await tester.pump(const Duration(milliseconds: 16));
  expect(quickPanel, findsNothing);
  expect(find.byType(DanmakuSearchPage), findsOneWidget);
  return tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
}

Future<void> _drainRequest(WidgetTester tester) async {
  await tester.runAsync(() async {
    await Future<void>.delayed(const Duration(milliseconds: 150));
  });
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  setUpAll(() {
    final dll = File('build/windows/x64/libmpv/libmpv-2.dll');
    if (dll.existsSync()) MediaKit.ensureInitialized(libmpv: dll.absolute.path);
  });
  setUp(() {
    BiliDanmakuStore.debugResetForTest();
    UiPrefs.debugResetForTest(<String, String>{});
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) async =>
        [];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'pan_cleanup_temp' || command == 'save_progress')
        return {};
      throw SourinCoreException('No fixture data', 'other');
    };
  });
  tearDown(() {
    BiliDanmakuStore.debugResetForTest();
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    debugSetDanmakuTransportForTest(null);
    debugPlayerDanmakuLocalProbeTransportForTest = null;
    UiPrefs.debugResetForTest(<String, String>{});
  });

  testWidgets('Windows bili ownership uses the current work for import and page', (tester) async {
    await _mountSearch(tester);
    await _switchContent(tester);
    final api = _BindingApi();
    debugPlayerSetBiliApiForProbe(api);
    final search = tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
    search.onBiliSelectPage(1);
    expect(UiPrefs.get(BiliPrefs.pageKey('next', 'next-work')), '1');
    expect(UiPrefs.get(BiliPrefs.pageKey('fixture', 'work')), isNull);
    search.onBiliImport('BV1000000001');
    await _drainRequest(tester);
    expect(loadBinding('fixture', 'work'), isNull);
    expect(loadBinding('next', 'next-work')?.cidFor(0), 101);
    expect(api.fetched, [101]);
    await tester.pump(const Duration(seconds: 2));
  });

  for (final change in ['content', 'episode', 'remove', 'close']) {
    testWidgets('Windows bili ownership discards pending import after $change', (tester) async {
      final search = await _mountSearch(tester);
      final api = _BindingApi();
      if (change == 'remove') {
        saveBinding('fixture', 'work', const BiliBinding(
          bvid: 'BV1000000002', title: 'Existing', manual: true,
          episodes: [BiliEpisodeBinding(episodeIndex: 0, page: 1, cid: 202)],
        ));
      }
      final pending = Completer<BiliVideoInfo>();
      api.pendingInfo['BV1000000001'] = pending;
      debugPlayerSetBiliApiForProbe(api);
      search.onBiliImport('BV1000000001');
      await tester.pump();
      expect(api.infoCalls, ['BV1000000001']);
      switch (change) {
        case 'content': await _switchContent(tester);
        case 'episode': await debugPlayerGotoEpisodeForProbe(_episodes[1]);
        case 'remove': tester.widget<DanmakuBindingsEditor>(find.byType(DanmakuBindingsEditor)).onUnbindRoute!(DanmakuBindRoute.bili);
        case 'close': search.onClose();
      }
      await tester.pump();
      pending.complete(_BindingApi.info('BV1000000001'));
      await _drainRequest(tester);
      expect(loadBinding('fixture', 'work'), isNull);
      expect(loadBinding('next', 'next-work'), isNull);
      expect(api.fetched, isEmpty);
      if (change != 'close') {
        expect(tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage)).biliState.loading, isFalse);
      }
      await tester.pump(const Duration(seconds: 2));
    });
  }

  testWidgets('Windows bili ownership keeps the newer import when replies reverse', (tester) async {
    final search = await _mountSearch(tester);
    final api = _BindingApi();
    final pending = Completer<BiliVideoInfo>();
    api.pendingInfo['BV1000000001'] = pending;
    debugPlayerSetBiliApiForProbe(api);
    search.onBiliImport('BV1000000001');
    await tester.pump();
    search.onBiliImport('BV1000000002');
    await _drainRequest(tester);
    expect(loadBinding('fixture', 'work')?.bvid, 'BV1000000002');
    pending.complete(_BindingApi.info('BV1000000001'));
    await _drainRequest(tester);
    expect(loadBinding('fixture', 'work')?.bvid, 'BV1000000002');
    expect(api.fetched, [202]);
    expect(tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage)).biliState.info?.bvid, 'BV1000000002');
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('Windows bili ownership ignores detached search actions after switching work', (tester) async {
    final old = await _mountSearch(tester);
    final api = _BindingApi();
    debugPlayerSetBiliApiForProbe(api);
    await _switchContent(tester);
    old.onBiliSelectPage(1);
    old.onBiliImport('BV1000000001');
    await _drainRequest(tester);
    expect(api.infoCalls, isEmpty);
    expect(loadBinding('fixture', 'work'), isNull);
    expect(loadBinding('next', 'next-work'), isNull);
    expect(UiPrefs.get(BiliPrefs.pageKey('fixture', 'work')), isNull);
    expect(UiPrefs.get(BiliPrefs.pageKey('next', 'next-work')), isNull);
  });

  testWidgets('Windows bili ownership reload uses the active work binding', (tester) async {
    await _mountSearch(tester);
    await _switchContent(tester);
    final api = _BindingApi();
    debugPlayerSetBiliApiForProbe(api);
    for (final (provider, id, cid) in [('fixture', 'work', 101), ('next', 'next-work', 202)]) {
      saveBinding(provider, id, BiliBinding(bvid: 'BV1000000002', title: id, manual: true,
        episodes: [BiliEpisodeBinding(episodeIndex: 0, page: 1, cid: cid)]));
    }
    await tester.runAsync(() => debugPlayerLoadDanmakuForProbe('Next Work'));
    await _drainRequest(tester);
    expect(api.fetched, [202]);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('Windows bili ownership drops late metadata after switching work', (tester) async {
    final search = await _mountSearch(tester);
    final api = _BindingApi();
    final first = Completer<BiliVideoInfo>();
    final metadata = Completer<BiliVideoInfo>();
    api.pendingInfo['BV1000000001'] = first;
    debugPlayerSetBiliApiForProbe(api);
    search.onBiliImport('BV1000000001');
    await tester.pump();
    api.pendingInfo['BV1000000001'] = metadata;
    first.complete(_BindingApi.info('BV1000000001'));
    await tester.pump();
    expect(api.infoCalls, hasLength(2));
    expect(loadBinding('fixture', 'work')?.bvid, 'BV1000000001');
    await _switchContent(tester);
    metadata.complete(_BindingApi.info('BV1000000001'));
    await _drainRequest(tester);
    final current = tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
    expect(current.biliState.info, isNull);
    expect(current.biliState.pages, isEmpty);
    expect(current.biliState.loading, isFalse);
    expect(loadBinding('next', 'next-work'), isNull);
    expect(api.fetched, isEmpty);
  });

  testWidgets('Windows bili ownership allows retry after metadata failure', (tester) async {
    final search = await _mountSearch(tester);
    final api = _BindingApi();
    final pending = Completer<BiliVideoInfo>();
    api.pendingInfo['BV1000000001'] = pending;
    debugPlayerSetBiliApiForProbe(api);
    search.onBiliImport('BV1000000001');
    await tester.pump();
    pending.completeError(StateError('Fixture metadata unavailable'));
    await _drainRequest(tester);
    var current = tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
    expect(current.biliState.loading, isFalse);
    expect(current.biliState.error?.message, contains('Fixture metadata unavailable'));
    expect(loadBinding('fixture', 'work'), isNull);
    current.onBiliImport('BV1000000001');
    await _drainRequest(tester);
    current = tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
    expect(current.biliState.loading, isFalse);
    expect(current.biliState.error, isNull);
    expect(loadBinding('fixture', 'work')?.cidFor(0), 101);
    expect(debugPlayerDanmakuCount(), 1);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('Windows bili ownership close cancels an unfinished aggregate', (tester) async {
    final original = SourinCore.debugCallAsyncTransport!;
    final entered = Completer<void>();
    final pending = Completer<Map<String, dynamic>>();
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'provider_danmaku_list') {
        if (!entered.isCompleted) entered.complete();
        return pending.future;
      }
      return original(command, args);
    };
    final search = await _mountSearch(tester);
    final api = _BindingApi();
    debugPlayerSetBiliApiForProbe(api);
    search.onBiliImport('BV1000000001');
    await _drainRequest(tester);
    expect(entered.isCompleted, isTrue);
    expect(debugPlayerDanmakuCount(), 0);
    search.onClose();
    await tester.pump();
    pending.complete({'source': 'fixture-native', 'items': <dynamic>[]});
    await _drainRequest(tester);
    expect(debugPlayerDanmakuCount(), 0);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('Windows bili ownership panel unbind retains native feed and rejects late update', (tester) async {
    final original = SourinCore.debugCallAsyncTransport!;
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'provider_danmaku_list') {
        return {'source': 'fixture-native', 'items': [
          {'cid': 2, 'p': '2,1,25,16777215,1700000000,0,fixture,1', 'm': 'Native'},
        ]};
      }
      return original(command, args);
    };
    final search = await _mountSearch(tester);
    final api = _BindingApi();
    debugPlayerSetBiliApiForProbe(api);
    search.onBiliImport('BV1000000001');
    await _drainRequest(tester);
    expect(debugPlayerDanmakuCount(), 2);
    expect(debugPlayerOpenBiliSheetForProbe(), isTrue);
    await tester.pump();
    await tester.pump(Motion.medium);
    final panel = tester.widget<BiliImportDialog>(find.byType(BiliImportDialog));
    final pending = Completer<List<DanmakuComment>>();
    api.pendingComments = pending;
    final updating = panel.onUpdateNow();
    await tester.pump();
    expect(api.fetched, [101, 101]);
    panel.onUnbind();
    await tester.pump();
    expect(loadBinding('fixture', 'work'), isNull);
    expect(debugPlayerDanmakuCount(), 1);
    pending.complete(const [DanmakuComment(cid: 9, time: 1, text: 'Late')]);
    await updating;
    await _drainRequest(tester);
    expect(debugPlayerDanmakuCount(), 1);
    expect(tester.widget<BiliImportDialog>(find.byType(BiliImportDialog)).state.bound, isFalse);
    await tester.pump(const Duration(seconds: 2));
  });

  for (final nativeComments in [false, true]) {
    testWidgets('Windows active binding routes reflect actual feeds native=$nativeComments', (tester) async {
      final original = SourinCore.debugCallAsyncTransport!;
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'provider_danmaku_list') {
          return {
            'source': 'fixture-native',
            'items': [
              if (nativeComments)
                {'cid': 2, 'p': '2,1,25,16777215,1700000000,0,fixture,1', 'm': 'Native'},
            ],
          };
        }
        return original(command, args);
      };
      final transport = _CommentTransport();
      debugSetDanmakuTransportForTest(transport);
      final search = await _mountSearch(tester);
      search.onPickMatch(const DanmakuMatch(episodeId: 12, animeTitle: 'Work', episodeTitle: 'Episode One'));
      await _drainRequest(tester);
      DanmakuBindingsEditor editor() => tester.widget<DanmakuBindingsEditor>(find.byType(DanmakuBindingsEditor));
      Set<DanmakuBindRoute> active() => editor().bindings.where((row) => row.active).map((row) => row.route).toSet();
      expect(active(), {DanmakuBindRoute.danApi, if (nativeComments) DanmakuBindRoute.sourceNative});
      expect(find.textContaining('第0集'), findsNothing);
      editor().onSetRouteEnabled!(DanmakuBindRoute.danApi, false);
      await tester.pump();
      expect(active(), {if (nativeComments) DanmakuBindRoute.sourceNative});
      expect(debugPlayerDanmakuCount(), nativeComments ? 1 : 0);
      editor().onSetRouteEnabled!(DanmakuBindRoute.danApi, true);
      await tester.pump();
      expect(active(), {DanmakuBindRoute.danApi, if (nativeComments) DanmakuBindRoute.sourceNative});
      await _switchContent(tester);
      expect(active(), isEmpty, reason: 'The old session cannot advertise a current feed');
      await tester.pump(const Duration(seconds: 2));
    });
  }

  for (final nativeComments in [false, true]) {
  testWidgets('Windows removed binding drops cached controls and preserves other feeds native=$nativeComments', (tester) async {
    final original = SourinCore.debugCallAsyncTransport!;
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'provider_danmaku_list') {
        return {'source': 'fixture-native', 'items': [
          if (nativeComments)
            {'cid': 2, 'p': '2,1,25,16777215,1700000000,0,fixture,1', 'm': 'Native'},
        ]};
      }
      return original(command, args);
    };
    debugSetDanmakuTransportForTest(_CommentTransport());
    final search = await _mountSearch(tester);
    search.onBatchBindPlan!(const [
      BatchBindPlanItem(episodeIndex: 0, episodeId: 11, episodeTitle: 'Episode One', workTitle: 'Work'),
    ], 'Work');
    await _drainRequest(tester);
    DanmakuBindingsEditor editor() => tester.widget<DanmakuBindingsEditor>(find.byType(DanmakuBindingsEditor));
    final oldEditor = editor();
    expect(oldEditor.bindings.singleWhere((row) => row.route == DanmakuBindRoute.danApi).bound, isTrue);
    expect(debugPlayerDanmakuCount(), nativeComments ? 2 : 1);
    oldEditor.onUnbindRoute!(DanmakuBindRoute.danApi);
    await tester.pump();
    expect(loadDanmakuBind('fixture', 'work'), isNull);
    expect(editor().bindings.singleWhere((row) => row.route == DanmakuBindRoute.danApi).bound, isFalse);
    oldEditor.onSetRouteEnabled!(DanmakuBindRoute.danApi, true);
    await tester.pump();
    expect(debugPlayerDanmakuCount(), nativeComments ? 1 : 0, reason: 'A detached control must not reapply the removed feed');
    await _drainRequest(tester);
    expect(editor().bindings.singleWhere((row) => row.route == DanmakuBindRoute.danApi).bound, isFalse);
    tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage)).onClose();
    await tester.pump(Motion.fast);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byType(DanmakuSearchPage), findsNothing);
    tester.widget<PlayerBottomBar>(find.byType(PlayerBottomBar)).danmakuQuick!.onOpenSearch!();
    await tester.pump();
    await tester.pump(Motion.medium);
    await tester.pump(const Duration(milliseconds: 16));
    expect(editor().bindings.singleWhere((row) => row.route == DanmakuBindRoute.danApi).bound, isFalse);
    expect(debugPlayerDanmakuCount(), nativeComments ? 1 : 0);
    await tester.pump(const Duration(seconds: 2));
  });
  }

  testWidgets('Windows removed binding rejects an in-flight reload', (tester) async {
    final transport = _CommentTransport();
    debugSetDanmakuTransportForTest(transport);
    final search = await _mountSearch(tester);
    search.onBatchBindPlan!(const [
      BatchBindPlanItem(episodeIndex: 0, episodeId: 11, episodeTitle: 'Episode One', workTitle: 'Work'),
    ], 'Work');
    await _drainRequest(tester);
    expect(debugPlayerDanmakuCount(), 1);
    final pending = Completer<DanmakuHttpResponse>();
    transport.pending = pending;
    transport.fetched.clear();
    tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage)).onReload!();
    await _drainRequest(tester);
    expect(transport.fetched, [11]);
    tester.widget<DanmakuBindingsEditor>(find.byType(DanmakuBindingsEditor))
        .onUnbindRoute!(DanmakuBindRoute.danApi);
    await tester.pump();
    expect(loadDanmakuBind('fixture', 'work'), isNull);
    pending.complete(const DanmakuHttpResponse(
      statusCode: 200,
      body: '{"count":1,"comments":[{"cid":9,"p":"1,1,25,16777215,1700000000,0,fixture,1","m":"Late"}]}',
    ));
    await _drainRequest(tester);
    final row = tester.widget<DanmakuBindingsEditor>(find.byType(DanmakuBindingsEditor))
        .bindings.singleWhere((row) => row.route == DanmakuBindRoute.danApi);
    expect(row.bound, isFalse);
    expect(row.active, isFalse);
    expect(debugPlayerDanmakuCount(), 0);
    expect(loadDanmakuBind('fixture', 'work'), isNull);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('single match keeps search open and loads the selected episode', (
    tester,
  ) async {
    final transport = _CommentTransport();
    debugSetDanmakuTransportForTest(transport);
    final search = await _mountSearch(tester);
    search.onPickMatch(
      const DanmakuMatch(
        episodeId: 12,
        animeTitle: 'Work',
        episodeTitle: 'Episode Two',
      ),
    );
    await _drainRequest(tester);
    expect(find.byType(DanmakuSearchPage), findsOneWidget);
    expect(transport.fetched, [12]);
    expect(debugPlayerDanmakuCount(), 1);
    expect(debugPlayerDanmakuEnabled(), isTrue);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets(
    'confirmed batch saves mapping and loads only the current episode',
    (tester) async {
      final transport = _CommentTransport();
      debugSetDanmakuTransportForTest(transport);
      final search = await _mountSearch(tester);
      search.onBatchBindPlan!(const [
        BatchBindPlanItem(
          episodeIndex: 0,
          episodeId: 11,
          episodeTitle: 'Episode One',
          workTitle: 'Work',
        ),
        BatchBindPlanItem(
          episodeIndex: 1,
          episodeId: 12,
          episodeTitle: 'Episode Two',
          workTitle: 'Work',
        ),
      ], 'Work');
      await _drainRequest(tester);
      expect(loadDanmakuBind('fixture', 'work')!.episodes, {0: 11, 1: 12});
      expect(find.byType(DanmakuSearchPage), findsOneWidget);
      expect(transport.fetched, [11]);
      expect(debugPlayerDanmakuCount(), 1);
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets('Windows completed search prefills the quick-panel entry', (
    tester,
  ) async {
    await _mountSearch(tester);
    final editor = find.descendant(
      of: find.byType(DanmakuSearchPage),
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(editor).controller.text, 'Work');
  });

  for (final episodeOnly in [false, true]) {
    testWidgets(
      'Windows completed search becomes stale immediately after ${episodeOnly ? "episode" : "content"} switch',
      (tester) async {
        final search = await _mountSearch(tester);
        final transport = _RaceTransport();
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        debugSetDanmakuTransportForTest(transport);
        search.onSearch('Old');
        await tester.pump();
        transport.probes.single.complete(_RaceTransport.probeResponse);
        await _drainRequest(tester);
        expect(debugPlayerDanmakuSettingsState()!.searchResults.single.episodeId, 88);
        if (episodeOnly) {
          await debugPlayerGotoEpisodeForProbe(_episodes[1]);
          await tester.pump();
        } else {
          await _switchContent(tester);
        }
        final current = tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
        expect(current.state.searchStale, isTrue);
        final candidate = find.byKey(const ValueKey<int>(88));
        expect(tester.widget<ui.CheckboxListTile>(candidate).onChanged, isNull);
        expect(transport.searches, ['Old']);
      },
    );
  }

  testWidgets('Windows completed search stays usable after binding and reopen', (
    tester,
  ) async {
    final search = await _mountSearch(tester);
    final transport = _RaceTransport();
    debugPlayerDanmakuLocalProbeTransportForTest = transport;
    debugSetDanmakuTransportForTest(transport);
    search.onSearch('Old');
    await tester.pump();
    transport.probes.single.complete(_RaceTransport.probeResponse);
    await _drainRequest(tester);
    var page = tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
    page.onPickMatch(page.state.searchResults.single);
    await _drainRequest(tester);
    page = tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
    expect(page.state.searchStale, isFalse);
    expect(transport.comments.fetched, [88]);
    final query = find.descendant(
      of: find.byKey(const ValueKey('danmaku-search-group')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(query, '');
    page.onClose();
    await tester.pump();
    final bar = tester.widget<PlayerBottomBar>(find.byType(PlayerBottomBar));
    bar.danmakuQuick!.onOpenSearch!();
    await tester.pump();
    await tester.pump(Motion.medium);
    await tester.pump(const Duration(milliseconds: 16));
    page = tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
    expect(page.state.searchStale, isFalse);
    expect(page.state.searchResults.single.episodeId, 88);
    expect(tester.widget<EditableText>(query).controller.text, isEmpty);
    expect(transport.searches, ['Old']);
    await tester.pump(const Duration(seconds: 2));
  });

  for (final batch in [false, true]) {
    testWidgets(
      'Windows completed search rejects a retained ${batch ? "batch" : "single"} action after switching',
      (tester) async {
        final search = await _mountSearch(tester);
        final transport = _RaceTransport();
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        debugSetDanmakuTransportForTest(transport);
        search.onSearch('Old');
        await tester.pump();
        transport.probes.single.complete(_RaceTransport.probeResponse);
        await _drainRequest(tester);
        final old = tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
        final match = old.state.searchResults.single;
        await _switchContent(tester);
        if (batch) {
          old.onBatchBindPlan!([
            BatchBindPlanItem(
              episodeIndex: 0,
              episodeId: match.episodeId,
              episodeTitle: match.episodeTitle,
              workTitle: match.animeTitle,
            ),
          ], match.animeTitle);
        } else {
          old.onPickMatch(match);
        }
        await _drainRequest(tester);
        expect(loadDanmakuBind('next', 'next-work'), isNull);
        expect(transport.comments.fetched, isEmpty);
        expect(debugPlayerDanmakuCount(), 0);
        expect(debugPlayerDanmakuEnabled(), isFalse);
      },
    );
  }

  testWidgets('conflicting batch stays editable without overwriting a target', (
    tester,
  ) async {
    final search = await _mountSearch(tester);
    search.onBatchBindPlan!(const [
      BatchBindPlanItem(
        episodeIndex: 0,
        episodeId: 11,
        episodeTitle: 'Episode One',
        workTitle: 'Work',
      ),
      BatchBindPlanItem(
        episodeIndex: 0,
        episodeId: 12,
        episodeTitle: 'Episode Two',
        workTitle: 'Work',
      ),
    ], 'Work');
    await tester.pump(const Duration(milliseconds: 350));
    expect(loadDanmakuBind('fixture', 'work'), isNull);
    expect(find.byType(DanmakuSearchPage), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets(
    'selected comments arriving after a switch cannot replace the next',
    (tester) async {
      final pending = Completer<DanmakuHttpResponse>();
      final transport = _CommentTransport(pending: pending);
      debugSetDanmakuTransportForTest(transport);
      final search = await _mountSearch(tester);
      debugPlayerSetDanmakuEnabledForProbe(true);
      search.onPickMatch(
        const DanmakuMatch(
          episodeId: 12,
          animeTitle: 'Work',
          episodeTitle: 'Episode Two',
        ),
      );
      await _drainRequest(tester);
      expect(transport.fetched, [12]);
      await debugPlayerGotoEpisodeForProbe(_episodes[1]);
      await tester.pump();
      pending.complete(
        const DanmakuHttpResponse(
          statusCode: 200,
          body:
              '{"count":1,"comments":[{"cid":1,'
              '"p":"1,1,25,16777215,1700000000,0,fixture,1","m":"Old"}]}',
        ),
      );
      await tester.pump(const Duration(milliseconds: 350));
      expect(debugPlayerDanmakuCount(), 0);
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'search paused at local probe cannot dispatch into another session',
    (tester) async {
      final search = await _mountSearch(tester);
      final transport = _RaceTransport();
      debugPlayerDanmakuLocalProbeTransportForTest = transport;
      debugSetDanmakuTransportForTest(transport);
      search.onSearch('Old');
      await tester.pump();
      expect(transport.probes, hasLength(1));
      expect(
        debugPlayerDanmakuSettingsState()!.searchLoading,
        isTrue,
        reason: 'Local service preparation belongs to the pending search.',
      );
      await _switchContent(tester);
      transport.probes.single.complete(_RaceTransport.probeResponse);
      await _drainRequest(tester);
      expect(transport.searches, isEmpty);
      final state = tester
          .widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage))
          .state;
      expect(state.searchResults, isEmpty);
      expect(state.searchLoading, isFalse);
      expect(state.searchStale, isTrue);
      await tester.pump(const Duration(seconds: 2));
    },
  );

  for (final fail in [false, true]) {
    testWidgets(
      'older same-session search ${fail ? "error" : "result"} cannot replace the latest result',
      (tester) async {
        final search = await _mountSearch(tester);
        final transport = _RaceTransport(holdSearch: true);
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        debugSetDanmakuTransportForTest(transport);
        search.onSearch('Old');
        await tester.pump();
        expect(transport.probes, hasLength(1));
        expect(debugPlayerDanmakuSettingsState()!.searchLoading, isTrue);
        transport.probes.single.complete(_RaceTransport.probeResponse);
        await _drainRequest(tester);
        expect(transport.searchResponses, hasLength(1));

        search.onSearch('Latest');
        await _drainRequest(tester);
        expect(transport.searchResponses, hasLength(2));
        transport.searchResponses[1].complete(
          const DanmakuHttpResponse(
            statusCode: 200,
            body:
                '{"animes":[{"animeTitle":"Latest","episodes":['
                '{"episodeId":99,"episodeTitle":"Episode Two"}]}]}',
          ),
        );
        await _drainRequest(tester);
        expect(debugPlayerDanmakuSettingsState()!.searchKeyword, 'Latest');
        expect(
          debugPlayerDanmakuSettingsState()!.searchResults.single.episodeId,
          99,
        );
        if (fail) {
          transport.searchResponses[0].completeError(StateError('Old failure'));
        } else {
          transport.searchResponses[0].complete(_RaceTransport.searchResponse);
        }
        await _drainRequest(tester);
        final state = debugPlayerDanmakuSettingsState()!;
        expect(state.searchKeyword, 'Latest');
        expect(state.searchResults.single.episodeId, 99);
        expect(state.searchLoading, isFalse);
        expect(state.searchError, isNull);
        expect(state.searchStale, isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'late search ${fail ? "error" : "results"} cannot update a new session',
      (tester) async {
        final search = await _mountSearch(tester);
        final transport = _RaceTransport(holdSearch: true);
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        debugSetDanmakuTransportForTest(transport);
        search.onSearch('Old');
        await tester.pump();
        expect(transport.probes, hasLength(1));
        transport.probes.single.complete(_RaceTransport.probeResponse);
        await _drainRequest(tester);
        expect(transport.searchResponses, hasLength(1));
        await _switchContent(tester);
        if (fail) {
          transport.searchResponses.single.completeError(
            StateError('Old search failure'),
          );
        } else {
          transport.searchResponses.single.complete(
            _RaceTransport.searchResponse,
          );
        }
        await _drainRequest(tester);
        final state = tester
            .widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage))
            .state;
        expect(state.searchResults, isEmpty);
        expect(state.searchError, isNull);
        expect(state.searchLoading, isFalse);
        expect(state.searchStale, isTrue);
        await tester.pump(const Duration(seconds: 2));
      },
    );
  }

  for (final newestFirst in [false, true]) {
    testWidgets(
      'same-session search probe ${newestFirst ? "reverse" : "forward"} completion dispatches only the latest keyword',
      (tester) async {
        final search = await _mountSearch(tester);
        final transport = _RaceTransport();
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        debugSetDanmakuTransportForTest(transport);
        search.onSearch('Old');
        await tester.pump();
        search.onSearch('Latest');
        await tester.pump();
        expect(transport.probes, hasLength(2));
        expect(debugPlayerDanmakuSettingsState()!.searchLoading, isTrue);
        expect(debugPlayerDanmakuSettingsState()!.searchKeyword, 'Latest');
        transport.probes[newestFirst ? 1 : 0].complete(
          _RaceTransport.probeResponse,
        );
        await _drainRequest(tester);
        expect(transport.searches, newestFirst ? ['Latest'] : isEmpty);
        expect(debugPlayerDanmakuSettingsState()!.searchLoading, !newestFirst);
        transport.probes[newestFirst ? 0 : 1].complete(
          _RaceTransport.probeResponse,
        );
        await _drainRequest(tester);
        expect(transport.searches, ['Latest']);
        final state = debugPlayerDanmakuSettingsState()!;
        expect(state.searchKeyword, 'Latest');
        expect(state.searchLoading, isFalse);
        expect(state.searchError, isNull);
        expect(state.searchStale, isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'same-session load probe ${newestFirst ? "reverse" : "forward"} completion preserves latest pin',
      (tester) async {
        final search = await _mountSearch(tester);
        final transport = _RaceTransport();
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        debugSetDanmakuTransportForTest(transport);
        final oldLoad = debugPlayerLoadDanmakuForProbe('Old Automatic');
        await tester.pump();
        expect(transport.probes, hasLength(1));
        search.onPickMatch(
          const DanmakuMatch(
            episodeId: 12,
            animeTitle: 'Latest',
            episodeTitle: 'Episode Two',
          ),
        );
        await tester.pump();
        expect(transport.probes, hasLength(2));
        transport.probes[newestFirst ? 1 : 0].complete(
          _RaceTransport.probeResponse,
        );
        await _drainRequest(tester);
        expect(
          transport.comments.fetched,
          newestFirst ? [12] : isEmpty,
          reason: 'An older load must not consume a newer selected episode pin',
        );
        transport.probes[newestFirst ? 0 : 1].complete(
          _RaceTransport.probeResponse,
        );
        await tester.runAsync(() => oldLoad);
        await _drainRequest(tester);
        expect(transport.comments.fetched, [12]);
        expect(debugPlayerDanmakuStatus(), contains('Latest'));
        await tester.pump(const Duration(seconds: 2));
      },
    );
  }

  testWidgets(
    'in-place source change saves binding only under the active key',
    (tester) async {
      saveDanmakuBind(
        'fixture',
        'work',
        const DanmakuBindStore(
          workTitle: 'Original',
          episodes: {0: 99},
          updatedAt: 1,
        ),
      );
      debugSetDanmakuTransportForTest(_CommentTransport());
      await _mountSearch(tester);
      await _switchContent(tester);
      final search = tester.widget<DanmakuSearchPage>(
        find.byType(DanmakuSearchPage),
      );
      search.onBatchBindPlan!(const [
        BatchBindPlanItem(
          episodeIndex: 0,
          episodeId: 77,
          episodeTitle: 'Episode One',
          workTitle: 'Next Work',
        ),
      ], 'Next Work');
      await _drainRequest(tester);
      expect(loadDanmakuBind('fixture', 'work')!.episodes, {0: 99});
      expect(loadDanmakuBind('next', 'next-work')!.episodes, {0: 77});
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'in-place source change loads the active binding not the old widget key',
    (tester) async {
      saveDanmakuBind(
        'fixture',
        'work',
        const DanmakuBindStore(
          workTitle: 'Original',
          episodes: {0: 99},
          updatedAt: 1,
        ),
      );
      saveDanmakuBind(
        'next',
        'next-work',
        const DanmakuBindStore(
          workTitle: 'Next Work',
          episodes: {0: 77},
          updatedAt: 1,
        ),
      );
      final transport = _CommentTransport();
      debugSetDanmakuTransportForTest(transport);
      await _mountSearch(tester);
      await _switchContent(tester);
      await tester.runAsync(() => debugPlayerLoadDanmakuForProbe('Next Work'));
      await _drainRequest(tester);
      expect(transport.fetched, [77]);
      await tester.pump(const Duration(seconds: 2));
    },
  );
}
