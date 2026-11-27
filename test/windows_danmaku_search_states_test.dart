import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/danmaku_search_page.dart';
import 'package:sourin_spike/ui/widgets/bili_import_dialog.dart';
import 'package:sourin_spike/ui/widgets/danmaku_settings_dialog.dart';

import 'support/miuix_dialog_host.dart';
import 'support/miuix_finders.dart';

const _empty = DanmakuSettingsState(
  enabled: true,
  appId: '',
  appSecret: '',
  fontScale: 1,
  opacity: 1,
  speed: 1,
  area: 1,
  searchKeyword: 'Windows弹幕回归',
  searchSearched: true,
);

Widget _page(DanmakuSettingsState state, {ValueChanged<String>? onSearch}) =>
    DanmakuSearchPage(
      state: state,
      biliState: const BiliImportState(),
      localTitles: const ['第1集', '第2集'],
      onSearch: onSearch ?? (_) {},
      onBiliSearch: (_) {},
      onPickMatch: (_) {},
      onBatchBind: (_) {},
      onBiliImport: (_) {},
      onBiliSelectPage: (_) {},
      onClose: () {},
    );

Future<void> _details(WidgetTester t) async {
  final details = find.text('请求与服务端详情');
  await t.ensureVisible(details);
  await t.tap(details);
  await t.pumpAndSettle();
}

void main() {
  setUp(() => UiPrefs.debugResetForTest());
  tearDown(() => UiPrefs.debugResetForTest());

  testWidgets('Windows unsearched danmaku offers an initial state', (t) async {
    await pumpMiuixDialog(t, _page(_empty.copyWith(searchSearched: false)));
    expect(find.text('尚未搜索'), findsOneWidget);
    expect(find.text('dan-api 未找到匹配剧集'), findsNothing);
  });

  testWidgets('Windows comment failure is distinct from a completed search', (
    t,
  ) async {
    await pumpMiuixDialog(
      t,
      _page(
        _empty.copyWith(
          error: DanmakuException('弹幕服务返回 HTTP 503', statusCode: 503),
        ),
      ),
    );
    await _details(t);
    expect(find.text('请求状态：获取失败'), findsOneWidget);
    expect(find.text('搜索状态：搜索完成'), findsOneWidget);
    expect(find.text('请求状态：尚无请求状态'), findsNothing);
  });

  testWidgets(
    'Windows successful empty danmaku search is a real empty result',
    (t) async {
      await pumpMiuixDialog(t, _page(_empty));
      expect(find.text('dan-api 未找到匹配剧集'), findsOneWidget);
      expect(find.text('尚未搜索'), findsNothing);
      await _details(t);
      expect(find.text('搜索状态：搜索完成'), findsOneWidget);
    },
  );

  testWidgets('Windows failed danmaku search does not claim zero matches', (
    t,
  ) async {
    await pumpMiuixDialog(
      t,
      _page(
        _empty.copyWith(
          searchError: DanmakuException('弹幕服务返回 HTTP 503', statusCode: 503),
        ),
      ),
    );
    expect(find.text('服务返回错误'), findsOneWidget);
    expect(find.text('dan-api 未找到匹配剧集'), findsNothing);
    expect(find.text('尚未搜索'), findsNothing);
    await _details(t);
    expect(find.text('搜索状态：搜索失败'), findsOneWidget);
    expect(find.text('搜索状态：搜索完成'), findsNothing);
  });

  testWidgets(
    'Windows stale empty danmaku search cannot describe the new episode',
    (t) async {
      await pumpMiuixDialog(t, _page(_empty.copyWith(searchStale: true)));
      expect(find.text('结果已过期：播放内容或服务配置已变化，请重新搜索。'), findsOneWidget);
      expect(find.text('dan-api 未找到匹配剧集'), findsNothing);
      await _details(t);
      expect(find.text('搜索状态：结果已过期'), findsOneWidget);
    },
  );

  testWidgets(
    'Windows original search action retries without losing its keyword',
    (t) async {
      final state = ValueNotifier(
        _empty.copyWith(
          searchError: DanmakuException('弹幕服务返回 HTTP 503', statusCode: 503),
        ),
      );
      addTearDown(state.dispose);
      final keywords = <String>[];
      await pumpMiuixDialog(
        t,
        ValueListenableBuilder<DanmakuSettingsState>(
          valueListenable: state,
          builder: (_, value, __) => _page(
            value,
            onSearch: (keyword) {
              keywords.add(keyword);
              state.value = state.value.copyWith(
                searchLoading: true,
                clearSearchError: true,
              );
            },
          ),
        ),
      );
      await t.tap(miuixTooltip('搜索 dan-api 与视频站'));
      await t.pump();
      expect(keywords, ['Windows弹幕回归']);
      expect(find.text('服务返回错误'), findsNothing);
      expect(find.text('dan-api 未找到匹配剧集'), findsNothing);
      state.value = state.value.copyWith(
        searchLoading: false,
        searchResults: const [
          DanmakuMatch(
            episodeId: 8801,
            animeTitle: '恢复作品',
            episodeTitle: '第1集',
          ),
        ],
      );
      await t.pumpAndSettle();
      expect(find.text('恢复作品 · 第1集'), findsOneWidget);
      expect(find.text('dan-api 未找到匹配剧集'), findsNothing);
      expect(find.text('服务返回错误'), findsNothing);
      expect(
        t.widget<EditableText>(find.byType(EditableText)).controller.text,
        'Windows弹幕回归',
      );
      expect(t.takeException(), isNull);
    },
  );
}
