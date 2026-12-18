import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/settings/tvbox_aggregate_page.dart';
import 'package:sourin_spike/ui/widgets/detail_raw_meta.dart';
import 'package:sourin_spike/ui/widgets/source_bar.dart';
import 'package:sourin_spike/ui/widgets/source_pan_badge.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.dark}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: AppScaffold(
      child: Center(child: SizedBox(width: 320, child: child)),
    ),
  );
}

void main() {
  test('all nine drive adapters match their actual share hosts', () {
    for (final (name, path, label) in [
      ('PanQuark', 'pan.quark.cn/s/a', '夸克'),
      ('PanUC', 'drive.uc.cn/s/a', 'UC'),
      ('PanBaidu', 'pan.baidu.com/s/a', '百度'),
      ('PanAli', 'www.alipan.com/s/a', '阿里'),
      ('Pan123', 'www.123pan.cn/s/a', '123'),
      ('Pan115', '115.com/s/a', '115'),
      ('PanGuangya', 'app.guangyapan.com/pan/a', '光鸭'),
      ('PanTianyi', 'cloud.189.cn/t/a', '天翼'),
      ('PanXunlei', 'pan.xunlei.com/s/a', '迅雷'),
    ]) {
      expect(sourcePanLabel(api: ' csp_$name?foo=bar '), label);
      expect(
        sourcePanLabel(providerId: 'csp-${name.toLowerCase()}-a000ff32-2'),
        label,
      );
      expect(linePanLabel('csp-child::pan|https://$path'), label);
    }
    expect(sourcePanLabel(providerId: 'csp-pan-uc'), 'UC');
    expect(sourcePanLabel(providerId: 'csp-pan-share'), '网盘');
    expect(sourcePanLabel(providerId: 'csp-4k-zhinan'), '网盘');
    expect(sourcePanLabel(providerId: 'csp-ren-ren'), '网盘');
    expect(sourcePanLabel(providerId: 'csp-panwebshare-deadbeef'), '网盘');
    expect(sourcePanLabel(api: 'csp_Yidong4K'), '移动');
    expect(sourcePanLabel(api: 'csp_Bili', providerId: 'csp-pan-uc'), isNull);
    expect(sourcePanLabel(api: 'csp_PanQuarkFake'), isNull);
    expect(sourcePanLabel(providerId: 'csp-panuc-not-a-crc'), isNull);
    expect(sourcePanLabel(providerId: 'tvbox_agg'), isNull);
  });

  test('mixed adapters classify only the selected share, not direct media', () {
    String episode(String url) =>
        'app99:${base64.encode(utf8.encode(jsonEncode({'url': url, 'index': 1, 'title': '夸克网盘', 'code': 'route'})))}';
    expect(sourcePanLabel(api: 'csp_App99'), isNull);
    expect(linePanLabel(episode('https://example.org/film.mp4')), isNull);
    expect(linePanLabel('child::${episode('https://drive.uc.cn/s/a')}'), 'UC');
    expect(linePanLabel('app99:bad!'), isNull);
    expect(linePanLabel('https://yun.139.com/shareweb/#/w/i/a'), '移动');
    expect(linePanLabel('https://yun.139.com/shareweb/#/m/i/a?pwd=1234'), '移动');
    expect(linePanLabel('https://caiyun.139.com/w/i/a'), '移动');
    expect(linePanLabel('https://yun.139.com/shareweb/#/w/i/'), isNull);
    expect(
      linePanLabel('https://yun.139.com.evil.test/shareweb/#/w/i/a'),
      isNull,
    );
    expect(
      panShareHostKind(Uri.parse('https://yun.139.com/shareweb/#/w/i/a')),
      'caiyun',
    );
    expect(
      panShareHostKind(Uri.parse('https://caiyun.139.com/m/i/a')),
      'caiyun',
    );
  });

  test('native TVBox lines only unwrap numbered HTTP share URLs', () {
    const url = 'https://pan.quark.cn/s/x';
    expect(linePanLabel('tvbox-line:1:$url'), '夸克');
    expect(linePanLabel('child::tvbox-line:1:HTTPS://drive.uc.cn/s/a'), 'UC');
    expect(linePanLabel('child::tvbox-line:12:http://drive.uc.cn/s/a'), 'UC');
    for (final id in [
      'tvbox-line:1:https://example.test/video.mp4',
      'tvbox-line:0:$url',
      'tvbox-line:-1:$url',
      'tvbox-line::$url',
      'tvbox-line:x:$url',
      'tvbox-line:1:pan|$url',
      'tvbox-line:1:tvbox-line:2:$url',
      'tvbox-line:1:ftp://drive.uc.cn/s/a',
      'child::not-tvbox-line:1:$url',
    ]) {
      expect(linePanLabel(id), isNull, reason: id);
    }
  });

  test('panfile fields follow the native share file contract', () {
    const file = {'kind': 'uc', 'share_id': '分享', 'passcode': '', 'fid': '文件'};
    String? label(Map<String, Object?> data) {
      final encoded = base64Url.encode(utf8.encode(jsonEncode(data)));
      return linePanLabel('child::panfile:${encoded.replaceAll('=', '')}');
    }

    expect(label(file), 'UC');
    expect(label({...file, 'passcode': 'a+b'}), 'UC');
    for (final key in file.keys) {
      expect(label({...file}..remove(key)), isNull, reason: key);
      for (final invalid in [null, 1, 'a\u0000', 'b\n', 'c\x7f', 'd\x9f']) {
        expect(label({...file, key: invalid}), isNull, reason: key);
      }
      if (key != 'passcode') expect(label({...file, key: ''}), isNull);
    }
  });

  testWidgets(
    'GitHub source labels react to installed identity, never a name',
    (tester) async {
      final current = SourceDiscoveryService.current;
      final previous = current.value;
      addTearDown(() => current.value = previous);
      current.value = null;
      await tester.pumpWidget(
        _host(
          SourcePill(
            label: '同名',
            providerId: 'github-a',
            active: true,
            onTap: () {},
          ),
        ),
      );
      expect(find.byType(SourcePanBadge), findsNothing);
      const row = {
        'providerId': 'github-a',
        'installed': true,
        'api': 'csp_PanQuark',
      };
      current.value = DiscoverySnapshot({
        'candidates': [row],
      });
      await tester.pumpAndSettle();
      expect(find.text('夸克'), findsOneWidget);
      current.value = DiscoverySnapshot({
        'candidates': [
          row,
          {...row, 'api': 'csp_PanUC'},
        ],
      });
      await tester.pumpAndSettle();
      expect(find.byType(SourcePanBadge), findsNothing);
    },
  );

  test(
    'line evidence stays local, bounded and never uses title or query text',
    () {
      final file = base64Url
          .encode(
            utf8.encode(
              jsonEncode({
                'kind': 'quark',
                'fid': '1',
                'share_id': '2',
                'passcode': '',
              }),
            ),
          )
          .replaceAll('=', '');
      expect(linePanLabel('child::panfile:$file'), '夸克');
      expect(linePanLabel('42\u0001https://drive.uc.cn/s/example'), 'UC');
      expect(linePanLabel('opaque', checkedKind: 'baidu'), '百度');
      for (final id in [
        'https://pan.quark.cn.example/s/x',
        'https://example.org/?url=https://pan.quark.cn/s/x',
        'https://pan.quark.cn/s/',
        'https://pan.quark.cn/movie.mp4',
        'https://cdn.example/%fe',
        'not-an-id',
        'panfile:!!',
        'panfile:${'a' * 9000}',
        'pan|https://wrongdrive.uc.cn/s/a',
        'file:///s/a',
      ]) {
        expect(linePanLabel(id), isNull);
      }
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('home badges keep tap identity in $brightness', (tester) async {
      String? picked;
      await tester.pumpWidget(
        _host(
          SourceBar(
            sources: const [
              ProviderManifest(id: 'csp-pan-quark', name: '个人收藏'),
              ProviderManifest(id: 'ordinary', name: '夸克网盘'),
            ],
            current: 'ordinary',
            onSelect: (id) => picked = id,
          ),
          brightness: brightness,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PanDriveIcon), findsOneWidget);
      expect(
        tester.widget<PanDriveIcon>(find.byType(PanDriveIcon)).canonicalKind,
        'quark',
      );
      expect(find.byIcon(AppIcons.cloud_outlined), findsNothing);
      expect(find.text('夸克'), findsOneWidget);
      await tester.tap(find.text('夸克'));
      expect(picked, 'csp-pan-quark');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('same title in aggregate uses API, not name or previous row', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        TvboxAggregateSitesList(
          sites: const [
            TvboxAggregateSite(id: 'a', name: '夸克网盘', api: 'csp_PanBaidu'),
            TvboxAggregateSite(id: 'b', name: '夸克网盘', api: 'csp_AppGet'),
          ],
          selected: const {},
          onToggle: (_, _) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('百度'), findsOneWidget);
    expect(find.byType(SourcePanBadge), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  Widget detailHeader(String media, String episode) => _host(
    debugBuildDetailControlsForTest(
      detail: MediaDetail(
        id: media,
        title: '作品',
        episodes: [Episode(id: episode, title: '第一集')],
      ),
      providerName: '来源',
      onToggleFav: () {},
      onToggleFollow: () {},
      onSwitchSource: () {},
      onDownloadCurrent: () {},
    ),
  );

  testWidgets('detail uses the selected line, not a mixed source badge', (
    tester,
  ) async {
    expect(sourcePanLabel(api: 'csp_Juying'), '网盘');
    for (final (media, episode, label) in [
      ('tvbox_agg:child::work', 'child::pan|https://pan.quark.cn/s/x', '夸克'),
      ('tvbox_agg:child::work', 'child::https://pan.baidu.com/s/x', '百度'),
      ('tvbox_agg:child::work', 'child::https://example.test/movie.mp4', null),
      ('csp-juying:work', 'res|https://pan.quark.cn/s/x', '夸克'),
      ('csp-juying:work', 'res|https://example.test/x.m3u8', null),
      ('csp-seed-hub:work', 'magnet:?xt=urn:btih:abc', null),
      ('csp-seed-hub:work', 'https://example.test/link_start/?seed_id=1', null),
      ('csp-pan-share:work', 'opaque', null),
      ('ordinary:work', 'bd-file:123', null),
      ('csp-pan-quark:work', 'https://example.test/x.mp4', null),
      ('csp-pan-quark:work', 'magnet:?xt=urn:btih:abc', null),
      ('csp-pan-quark:work', 'bd-file:123', null),
      ('csp-pan-quark:work', 'share:abc:fid:', '夸克'),
      ('tvbox_agg:csp-pan-baidu::work', 'csp-pan-baidu::bd-file:123', '百度'),
      ('tvbox_agg:csp-pan-baidu::', 'csp-pan-baidu::bd-file:123', null),
      ('tvbox_agg:csp-pan-baidu::work', 'csp-pan-uc::opaque', null),
      ('tvbox_agg:child::work', 'other::https://pan.baidu.com/s/x', null),
      ('tvbox_agg:invalid', 'csp-pan-baidu::bd-file:123', null),
    ]) {
      await tester.pumpWidget(detailHeader(media, episode));
      expect(
        tester.widgetList<SourcePanBadge>(find.byType(SourcePanBadge)).map(
          (e) => e.label,
        ),
        [if (label != null) label],
        reason: '$media / $episode',
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('detail reacts to late and ambiguous installed GitHub identity', (
    tester,
  ) async {
    final current = SourceDiscoveryService.current;
    final previous = current.value;
    addTearDown(() => current.value = previous);
    const row = {'providerId': 'github-a', 'installed': true, 'api': 'csp_PanUC'};
    for (final (media, episode) in [
      ('github-a:work', 'opaque'),
      ('tvbox_agg:github-a::work', 'github-a::opaque'),
    ]) {
      current.value = null;
      await tester.pumpWidget(detailHeader(media, episode));
      expect(find.byType(SourcePanBadge), findsNothing);
      current.value = DiscoverySnapshot({'candidates': [row]});
      await tester.pumpAndSettle();
      expect(find.text('UC'), findsOneWidget);
      current.value = DiscoverySnapshot({'candidates': [row, row]});
      await tester.pumpAndSettle();
      expect(find.byType(SourcePanBadge), findsNothing);
    }
  });

  test('panLabelFromText and episodePanLabel classify drives accurately', () {
    for (final (input, expected) in [
      ('夸克1', '夸克'),
      ('quark_4k', '夸克'),
      ('#1 阿里云盘', '阿里'),
      ('alipan', '阿里'),
      ('百度网盘', '百度'),
      ('baidu-1', '百度'),
      ('UC网盘', 'UC'),
      ('UC1', 'UC'),
      ('迅雷云盘', '迅雷'),
      ('115网盘', '115'),
      ('115-1', '115'),
      ('123云盘', '123'),
      ('123', '123'),
      ('天翼云盘', '天翼'),
      ('移动云盘', '移动'),
      ('移动1', '移动'),
      ('和彩云', '移动'),
      ('光鸭', '光鸭'),
    ]) {
      expect(panLabelFromText(input), expected, reason: input);
    }

    for (final nonPan in [
      null,
      '',
      '蓝光线路',
      '高清4k',
      '哈尔的移动城堡',
      '第115集',
      '第123集',
      'focus',
      'duck',
      'success',
      '网盘',
    ]) {
      expect(panLabelFromText(nonPan), isNull, reason: '$nonPan');
    }

    // Precedence: linePanLabel -> opaqueFilePanLabel -> flag -> title.
    expect(
      episodePanLabel(
        providerId: 'csp-pan-baidu',
        episode: const Episode(
          id: 'pan|https://pan.quark.cn/s/abc',
          title: '百度网盘 第1集',
          flag: 'UC1',
        ),
      ),
      '夸克',
    );
    expect(
      episodePanLabel(
        providerId: 'csp-pan-quark',
        episode: const Episode(id: 'opaque-fid', title: '百度网盘 第1集', flag: 'UC1'),
      ),
      '夸克',
    );
    expect(
      episodePanLabel(
        providerId: 'tvbox_agg',
        episode: const Episode(
          id: 'csp-pan-baidu::bd-file:123',
          title: '第1集',
        ),
      ),
      '百度',
    );
    expect(
      episodePanLabel(
        providerId: 'csp-pan-share',
        episode: const Episode(
          id: 'opaque',
          title: '百度第1集',
          flag: '#1 阿里云盘',
        ),
      ),
      '阿里',
    );
    expect(
      episodePanLabel(
        providerId: 'csp-pan-share',
        episode: const Episode(id: 'opaque', title: '迅雷云盘 4K'),
      ),
      '迅雷',
    );
    expect(
      episodePanLabel(
        providerId: 'csp-ordinary',
        episode: const Episode(id: 'ep-1', title: '第1集'),
      ),
      isNull,
    );
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'PanDriveIcon renders distinct brand colors and icons in $brightness',
      (tester) async {
        const drives = <(String, String)>[
          ('quark', '夸克'),
          ('baidu', '百度'),
          ('aliyun', '阿里'),
          ('uc', 'UC'),
          ('xunlei', '迅雷'),
          ('115', '115'),
          ('123', '123'),
          ('tianyi', '天翼'),
          ('yidong', '移动'),
          ('guangya', '光鸭'),
        ];

        final seenColors = <Color>{};
        for (final (kind, label) in drives) {
          await tester.pumpWidget(
            _host(
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PanDriveIcon(
                    key: ValueKey('kind-$kind'),
                    labelOrKind: kind,
                    size: 18,
                  ),
                  PanDriveIcon(
                    key: ValueKey('label-$kind'),
                    labelOrKind: label,
                    size: 18,
                  ),
                ],
              ),
              brightness: brightness,
            ),
          );
          await tester.pumpAndSettle();

          final kindFinder = find.byKey(ValueKey('kind-$kind'));
          final labelFinder = find.byKey(ValueKey('label-$kind'));
          final kindIcon = tester.widget<PanDriveIcon>(kindFinder);
          final labelIcon = tester.widget<PanDriveIcon>(labelFinder);
          expect(kindIcon.canonicalKind, kind);
          expect(labelIcon.canonicalKind, kind);

          final kindBox = tester.widget<Container>(
            find.descendant(of: kindFinder, matching: find.byType(Container)),
          );
          final labelBox = tester.widget<Container>(
            find.descendant(of: labelFinder, matching: find.byType(Container)),
          );
          final color = (kindBox.decoration! as BoxDecoration).color!;
          expect((labelBox.decoration! as BoxDecoration).color, color);
          expect(
            seenColors.add(color),
            isTrue,
            reason: '$kind should have a unique brand color in $brightness',
          );
          if (kind == 'xunlei') {
            expect(
              find.descendant(
                of: kindFinder,
                matching: find.byIcon(AppIcons.bolt),
              ),
              findsOneWidget,
            );
          } else {
            expect(
              find.descendant(
                of: kindFinder,
                matching: find.byType(CustomPaint),
              ),
              findsAtLeastNWidgets(1),
            );
          }
          expect(tester.takeException(), isNull);
        }
        expect(seenColors.length, drives.length);

        await tester.pumpWidget(
          _host(
            const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                PanDriveIcon(labelOrKind: '网盘', size: 16),
                SourcePanBadge(label: '夸克', iconOnly: true),
              ],
            ),
            brightness: brightness,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byIcon(AppIcons.cloud_outlined), findsOneWidget);
        expect(find.text('夸克'), findsNothing);
        expect(find.bySemanticsLabel('夸克网盘'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('DetailSourcePicker displays PanDriveIcon for pan routes', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        DetailSourcePicker(
          sources: const [
            PlaySource(code: 'q1', title: '夸克1', count: 12),
            PlaySource(code: 'b1', title: '百度网盘', count: 8),
            PlaySource(code: 'cdn', title: '极速直链', count: 8),
          ],
          active: 'q1',
          onPick: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    final icons = tester
        .widgetList<PanDriveIcon>(find.byType(PanDriveIcon))
        .map((icon) => icon.canonicalKind)
        .toList();
    expect(icons, ['quark', 'baidu']);
    expect(tester.takeException(), isNull);
  });
}
