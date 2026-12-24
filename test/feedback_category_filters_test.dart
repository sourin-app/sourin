import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart' as models;
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/browse_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

Map<String, dynamic> result(String title, {int page = 1, int pages = 1}) => {
  'items': [
    {'id': title, 'title': title},
  ],
  'page': page,
  'page_count': pages,
};

final directory = [
  {
    'id': 'a',
    'name': '接口分类甲',
    'filters': [
      {
        'key': 'custom/key',
        'name': '接口维度',
        'options': [
          {'label': '接口选项甲', 'value': 'a & 空格'},
          {'label': '接口选项乙', 'value': 'b'},
          {'label': '源定义不限', 'value': ''},
        ],
      },
    ],
  },
  {
    'id': 'b',
    'name': '接口分类乙',
    'filters': [
      {
        'key': 'other',
        'name': '另一维度',
        'default': 'native',
        'options': [
          {'label': '另一默认值', 'value': 'native'},
        ],
      },
    ],
  },
];

Future<void> mount(
  WidgetTester tester,
  Future<dynamic> Function(String, Map<String, dynamic>) handler, {
  Brightness brightness = Brightness.light,
}) async {
  tester.view.physicalSize = const Size(900, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  DiskCache.debugResetForTest();
  SourinCore.debugCallAsyncTransport = (cmd, args) => handler(cmd, args ?? {});
  final theme = AppTheme.themeFor(brightness);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: const Scaffold(
        body: BrowsePage(provider: 'filter-source', categoryId: 'a'),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  test('filter aliases preserve source order and ignore unusable dimensions', () {
    final category = models.Category.fromJson({
      'id':'arbitrary', 'name':'接口类', 'filters':[
        {'key':'empty','name':'无选项','options':[]},
        {'key':'dim','name':'源维度','default':'missing','value':[
          {'n':'第二','v':'two'}, {'n':'第一','v':'one'}, {'n':'重复','v':'two'}, {'n':'不限','v':''},
        ]},
        {'key':'dim','name':'重复组','options':[{'label':'不应重复','value':'x'}]},
      ],
    });
    expect(category.filterGroups.length,1);
    expect(category.filterGroups.single.options.map((o)=>o.value),['two','one','']);
    expect(category.filterGroups.single.defaultValue,isNull);
    expect(models.Category.fromJson({'id':'empty','name':'无筛选'}).filterGroups,isEmpty);
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    await SourceHealthStore.instance.flush();
    DiskCache.debugResetForTest();
  });
  for (final brightness in Brightness.values) {
    testWidgets('source filters render and send exact values in $brightness', (
      tester,
    ) async {
      final requests = <Map<String, dynamic>>[];
      await mount(tester, (cmd, args) async {
        if (cmd == 'get_categories') return directory;
        requests.add(args);
        return result('结果${requests.length}');
      }, brightness: brightness);
      expect(find.text('接口维度'), findsOneWidget);
      expect(find.widgetWithText(ui.FilterChip, '接口选项甲'), findsOneWidget);
      expect(find.text('年份'), findsNothing);
      expect(find.text('另一维度'), findsNothing);
      await tester.tap(find.widgetWithText(ui.FilterChip, '接口选项甲'));
      await tester.pumpAndSettle();
      expect(requests.last['filters'], {'custom/key': 'a & 空格'});
      expect(requests.last['page'], 1);
      final count = requests.length;
      await tester.tap(find.widgetWithText(ui.FilterChip, '接口选项甲'));
      await tester.pumpAndSettle();
      expect(requests.length,count);
      await tester.tap(find.widgetWithText(ui.FilterChip, '接口分类甲'));
      await tester.pumpAndSettle();
      expect(requests.last['filters'],{'custom/key':'a & 空格'});
      await tester.tap(find.widgetWithText(ui.FilterChip, '源定义不限'));
      await tester.pumpAndSettle();
      expect(requests.last['filters'], {'custom/key': ''});
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets(
    'switching filters clears old content and discards late response',
    (tester) async {
      final pending = Completer<dynamic>();
      final requests = <Map<String, dynamic>>[];
      await mount(tester, (cmd, args) async {
        if (cmd == 'get_categories') return directory;
        requests.add(args);
        if ((args['filters'] as Map?)?['custom/key'] == 'a & 空格') {
          return pending.future;
        }
        return result(args['category_id'] == 'b' ? '另一分类作品' : '初始作品');
      });
      await tester.tap(find.widgetWithText(ui.FilterChip, '接口选项甲'));
      await tester.pump();
      expect(find.text('初始作品'), findsNothing);
      await tester.tap(find.widgetWithText(ui.FilterChip, '接口分类乙'));
      await tester.pumpAndSettle();
      expect(requests.last['filters'], {'other': 'native'});
      pending.complete(result('旧筛选迟到作品'));
      await tester.pumpAndSettle();
      expect(find.text('另一分类作品'), findsOneWidget);
      expect(find.text('旧筛选迟到作品'), findsNothing);
      expect(find.text('接口维度'), findsNothing);
    },
  );
  testWidgets(
    'filtered pagination retries the same page with the same source values',
    (tester) async {
      var failing = true;
      final requests = <Map<String, dynamic>>[];
      await mount(tester, (cmd, args) async {
        if (cmd == 'get_categories') return directory;
        requests.add(args);
        final filtered = (args['filters'] as Map?)?.isNotEmpty ?? false;
        if (filtered && args['page'] == 2 && failing) {
          throw SourinCoreException('HTTP 503', 'network');
        }
        return result(
          '结果${args['page']}',
          page: args['page'] as int,
          pages: filtered ? 2 : 1,
        );
      });
      await tester.tap(find.widgetWithText(ui.FilterChip, '接口选项乙'));
      await tester.pumpAndSettle();
      expect(find.text('下一页加载失败'), findsOneWidget);
      failing = false;
      await tester.tap(find.widgetWithText(ui.TextButton, '重试'));
      await tester.pumpAndSettle();
      expect(requests.skip(1).map((e) => e['page']), [1, 2, 2]);
      for (final req in requests.skip(1)) {
        expect(req['filters'], {'custom/key': 'b'});
      }
      expect(find.text('结果1'), findsOneWidget);
      expect(find.text('结果2'), findsOneWidget);
    },
  );

  testWidgets('new directory defaults cannot label stale unfiltered content', (tester) async {
    var directoryCalls = 0;
    var listCalls = 0;
    await mount(tester, (cmd, args) async {
      if (cmd == 'get_categories') {
        if (++directoryCalls == 1) throw SourinCoreException('HTTP 503', 'network');
        return [{'id':'a','name':'接口分类甲','filters':[
          {'key':'fresh','name':'新维度','default':'native','options':[{'label':'源默认','value':'native'}]},
        ]}];
      }
      if (++listCalls == 1) return result('旧无筛选作品');
      expect(args['filters'], {'fresh':'native'});
      throw SourinCoreException('HTTP 503', 'network');
    });
    expect(find.text('旧无筛选作品'), findsOneWidget);
    await tester.tap(find.widgetWithText(ui.TextButton, '重试分类'));
    await tester.pumpAndSettle();
    expect(find.text('新维度'), findsOneWidget);
    expect(find.text('旧无筛选作品'), findsNothing);
    expect(find.text('分类内容加载失败'), findsOneWidget);
  });
}
