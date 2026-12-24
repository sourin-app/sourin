// task-74 ⑤ (3) —— 海报「按布局宽度解码」的测试
//
// 被测对象：`lib/ui/widgets/cover_image.dart`
//
// ★★ 为什么不去断言「源码里有 `cacheWidth` 这五个字」
//    那是 analyze 免费就能告诉我的事 —— 源码里出现某个字符串，与
//    「解码宽度真的变成了 162」是两件不同的事。真正要守的是
//    **返回值本身**：`coverImage()` 交出来的那个 `Image`，它的
//    `image` 是不是一个带 `width` 的 `ResizeImage`。前者改坏了照样绿。
//
// ★★ 每条「不存在 / 零命中」式断言都配了**阳性对照**
//    先证明这台仪器**看得见**目标，再报 0。否则 0 可能只是
//    「我搜错了地方」—— 本仓已经踩过这个坑。

import 'dart:convert';
import 'dart:io';

// ★ `ResizeImage` / `ResizeImagePolicy` 不需要单独 import painting：
//   analyze 实测 `unnecessary_import`（`material_ui` 已把它们带进来）。
//   ★ 这里如实记录我先前判断错了一次 —— 我按 `widgets.dart` 的 export 列表
//     推断「painting 不 re-export」，但编译器才是权威。删掉后测试仍全绿。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:sourin_spike/ui/widgets/cover_image.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/follow_page.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';

/// 取一个带指定 DPR 的 `BuildContext`。
///
/// ★ 必须自己塞 `MediaQuery`：`testWidgets` 里 `tester.view.devicePixelRatio`
///   默认是 **3.0**，不塞就测不到我要的那个读数。
Future<BuildContext> _ctxWithDpr(WidgetTester tester, double dpr) async {
  late BuildContext captured;
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(devicePixelRatio: dpr),
      child: Builder(
        builder: (BuildContext c) {
          captured = c;
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  return captured;
}

/// 读生产源码（`flutter test` 的 cwd = 包根，与既有测试同款）。
String _src(String rel) => File(rel).readAsStringSync();

/// 读 **git blob**（仓库里真正存的内容），而不是工作区文件。
///
/// # 为什么存在（2026-10-18，第 66 轮 EOL 调查）
/// ```text
/// `_src()` 读的是工作区，而本机 `core.autocrlf = true`
/// ⇒ git 在**检出时**会把 blob 里的裸 LF 转成 CRLF
/// ⇒ 任何「工作区里有没有裸 LF」的断言都会恒绿
/// ⇒ 测量对象被 git 的自动转换**替换**了，测不到仓库的真实状态。
///
/// 实测：blob 里 `lib/ui/live_page.dart` 有 103 行裸 LF，
///       而工作区是 0 行 —— 旧 E1 全绿，没发现。
/// ```
///
/// # 返回
/// ```text
/// 成功 ⇒ blob 的 UTF-8 文本
/// 失败 ⇒ null（调用方必须断言非 null，并说明这是**环境问题**）
/// ```
///
/// ⚠️ 需要 `git` 可执行且 cwd 在仓库内。没有 git 时**返回 null 而不是退回读工作区**
/// —— 退回读工作区就等于恢复那个假绿。
String? _gitBlob(String rel) {
  try {
    final r = Process.runSync(
      'git',
      <String>['show', 'HEAD:$rel'],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (r.exitCode != 0) return null;
    return r.stdout as String;
  } on ProcessException {
    // git 不存在 / 不可执行
    return null;
  }
}

/// 剥掉注释（本仓惯例：每个测试文件各自实现一份，无共享 helper）。
///
/// ★ 为什么 D4 必须剥：注释里**提到** `LayoutBuilder(` 也会被
///   `String.contains` 数进去。第一版就是被自己写的注释坑了 ——
///   数出 2 个，实际代码里只有 1 个。断言的对象必须是**代码**。
String _stripComments(String src) {
  final out = StringBuffer();
  var i = 0;
  while (i < src.length) {
    final c = src[i];
    // 行注释
    if (c == '/' && i + 1 < src.length && src[i + 1] == '/') {
      while (i < src.length && src[i] != '\n') {
        i++;
      }
      continue;
    }
    // 块注释
    if (c == '/' && i + 1 < src.length && src[i + 1] == '*') {
      i += 2;
      while (i + 1 < src.length && !(src[i] == '*' && src[i + 1] == '/')) {
        i++;
      }
      i += 2;
      continue;
    }
    // 字符串：原样保留内容（`'http://x'` 里的 `//` 不是注释）
    if (c == "'" || c == '"') {
      final quote = c;
      final triple = i + 2 < src.length &&
          src[i + 1] == quote &&
          src[i + 2] == quote;
      final delim = triple ? quote * 3 : quote;
      out.write(delim);
      i += delim.length;
      while (i < src.length) {
        if (src[i] == r'\' && i + 1 < src.length) {
          out.write(src.substring(i, i + 2));
          i += 2;
          continue;
        }
        if (src.startsWith(delim, i)) {
          out.write(delim);
          i += delim.length;
          break;
        }
        out.write(src[i]);
        i++;
      }
      continue;
    }
    out.write(c);
    i++;
  }
  return out.toString();
}

void main() {
  // ═══════════════════════════════════════════════════════════════════
  // A. coverDecodeWidth —— 纯函数的边界
  // ═══════════════════════════════════════════════════════════════════
  group('A. coverDecodeWidth', () {
    testWidgets('A1 常规：布局宽 × DPR，四舍五入', (WidgetTester t) async {
      final ctx = await _ctxWithDpr(t, 1.0);
      expect(coverDecodeWidth(ctx, 148.0), 148); // poster_card 的 w
      expect(coverDecodeWidth(ctx, 162.3), 162); // 追更页实测 cell 宽
      expect(coverDecodeWidth(ctx, 34.0), 34); // 直播页台标 34x34
      expect(coverDecodeWidth(ctx, 212.0), 212); // detail_page 大封面
      expect(coverDecodeWidth(ctx, 112.0), 112); // detail_page 紧凑封面

      final ctx2 = await _ctxWithDpr(t, 2.0);
      expect(coverDecodeWidth(ctx2, 162.3), 325); // 324.6 → 325
      expect(coverDecodeWidth(ctx2, 148.0), 296);
    });

    testWidgets('A2 ★ 下界 1：算得 0 时必须给 1', (WidgetTester t) async {
      // 理由：`Image.network` 里有 `assert(cacheWidth == null || cacheWidth > 0)`
      // （flutter/lib/src/widgets/image.dart:481）⇒ 去掉 clamp 就是 debug 崩。
      final ctx = await _ctxWithDpr(t, 1.0);
      expect(coverDecodeWidth(ctx, 0.0), 1);
      expect(coverDecodeWidth(ctx, 0.2), 1);
      expect(coverDecodeWidth(ctx, -5.0), 1);

      final ctx0 = await _ctxWithDpr(t, 0.0); // 退化 DPR
      expect(coverDecodeWidth(ctx0, 162.3), 1);
    });

    testWidgets('A3 ★ 非有限值退到上界（不是把异常留给 round()）',
        (WidgetTester t) async {
      // `(double.infinity).round()` 会抛 UnsupportedError: Infinity or NaN toInt
      // ⇒ 那是整页崩，不是「图小一点」。
      final ctx = await _ctxWithDpr(t, 1.0);
      expect(coverDecodeWidth(ctx, double.infinity), kCoverDecodeMaxPx);
      expect(coverDecodeWidth(ctx, double.negativeInfinity), kCoverDecodeMaxPx);
      expect(coverDecodeWidth(ctx, double.nan), kCoverDecodeMaxPx);
    });

    testWidgets('A4 ★ 上界 4096：再大也不超（缓存 key 一致性）',
        (WidgetTester t) async {
      final ctx = await _ctxWithDpr(t, 1.0);
      expect(coverDecodeWidth(ctx, 4096.0), 4096); // 边界值本身不削
      expect(coverDecodeWidth(ctx, 4097.0), 4096);
      expect(coverDecodeWidth(ctx, 1e9), 4096);

      final ctx2 = await _ctxWithDpr(t, 2.0);
      expect(coverDecodeWidth(ctx2, 3000.0), 4096); // 6000 → 夹回
    });

    testWidgets('A5 任何输入下返回值都落在 (0, kCoverDecodeMaxPx] 内',
        (WidgetTester t) async {
      final ctx = await _ctxWithDpr(t, 1.0);
      for (final w in <double>[
        0.0,
        0.2,
        34,
        112,
        148,
        162.3,
        212,
        4096,
        1e9,
        double.infinity,
        double.negativeInfinity,
        double.nan,
        -5,
      ]) {
        final v = coverDecodeWidth(ctx, w);
        expect(v, greaterThan(0), reason: 'layoutWidth=$w');
        expect(v, lessThanOrEqualTo(kCoverDecodeMaxPx), reason: 'layoutWidth=$w');
      }
    });
  });

  // ═══════════════════════════════════════════════════════════════════
  // B. coverImage 的返回值 —— 被测对象本身
  // ═══════════════════════════════════════════════════════════════════
  group('B. coverImage 的返回值', () {
    testWidgets('B1 返回的就是 Image 本身，没有新包一层 widget class',
        (WidgetTester t) async {
      final ctx = await _ctxWithDpr(t, 1.0);
      final img = coverImage(
        ctx,
        url: 'https://example.invalid/a.jpg',
        layoutWidth: 162.3,
      );
      expect(img, isA<Image>());
      // ★ 用 runtimeType 而不是 isA：子类也能过 isA，但元素树里的类型就变了，
      //   `find.byType(Image)` 的语义会**静默**改变。
      expect(img.runtimeType, Image);
    });

    testWidgets('B2 ★ image 是 ResizeImage：width = 布局宽×DPR，height 为 null',
        (WidgetTester t) async {
      final ctx = await _ctxWithDpr(t, 1.0);
      final img = coverImage(
        ctx,
        url: 'https://example.invalid/a.jpg',
        layoutWidth: 162.3,
      );
      final p = img.image;
      expect(p, isA<ResizeImage>());
      final r = p as ResizeImage;
      expect(r.width, 162);
      // ★ 只给宽：源图未必是 2:3（实测 1920x1080 / 1077x608 都是 16:9），
      //   同时给宽高会把源图**拉伸**（ResizeImage 不保比例）。
      expect(r.height, isNull);
      expect(r.policy, ResizeImagePolicy.exact);
      expect(r.allowUpscaling, isFalse); // 值超过原图也不会放大
    });

    testWidgets('B3 ★ 阳性对照：不传 cacheWidth 时 image 退化成裸 NetworkImage',
        (WidgetTester t) async {
      // 这条证明 B2 的 `isA<ResizeImage>` 不是恒真：少了 cacheWidth，
      // 同一个构造路径就会给出 NetworkImage。仪器看得见目标。
      final plain = Image.network('https://example.invalid/a.jpg');
      expect(plain.image, isA<NetworkImage>());
      expect(plain.image, isNot(isA<ResizeImage>()));
    });

    testWidgets('B4 ★ 四个 builder 与 fit 逐字透传（identity，不是 ==）',
        (WidgetTester t) async {
      final ctx = await _ctxWithDpr(t, 1.0);
      Widget fb(BuildContext c, Widget child, int? frame, bool wasSync) => child;
      Widget lb(BuildContext c, Widget child, ImageChunkEvent? progress) => child;
      Widget eb(BuildContext c, Object error, StackTrace? stack) =>
          const SizedBox.shrink();

      final img = coverImage(
        ctx,
        url: 'https://example.invalid/a.jpg',
        layoutWidth: 100,
        fit: BoxFit.contain,
        frameBuilder: fb,
        loadingBuilder: lb,
        errorBuilder: eb,
      );
      expect(img.fit, BoxFit.contain);
      // ★ 用 identical 而不是 ==：闭包没有值相等语义，`==` 会退化成
      //   「两个都是函数对象」的恒真式。
      expect(identical(img.frameBuilder, fb), isTrue);
      expect(identical(img.loadingBuilder, lb), isTrue);
      expect(identical(img.errorBuilder, eb), isTrue);
    });

    testWidgets('B5 不传就是 null —— 本函数只决定解码尺寸', (WidgetTester t) async {
      final ctx = await _ctxWithDpr(t, 1.0);
      final img = coverImage(
        ctx,
        url: 'https://example.invalid/a.jpg',
        layoutWidth: 100,
      );
      expect(img.fit, isNull);
      expect(img.frameBuilder, isNull);
      expect(img.loadingBuilder, isNull);
      expect(img.errorBuilder, isNull);

      // 对照：`Image.network` 不传这些参数时默认值也是全 null（逐字相同）
      // ⇒ 本函数确实没有偷偷改变占位 / 加载中 / 失败时的表现。
      final plain = Image.network('https://example.invalid/a.jpg');
      expect(plain.fit, isNull);
      expect(plain.frameBuilder, isNull);
      expect(plain.loadingBuilder, isNull);
      expect(plain.errorBuilder, isNull);
    });

    testWidgets('B6 ★ 真能挂进树：MediaQuery 查得到、布局得出来、不抛异常',
        (WidgetTester t) async {
      await t.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(devicePixelRatio: 1.0),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Builder(
              builder: (BuildContext c) => Center(
                child: SizedBox(
                  width: 162,
                  height: 243,
                  child: coverImage(
                    c,
                    url: 'https://example.invalid/a.jpg',
                    layoutWidth: 162,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await t.pump();
      expect(find.byType(Image), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  });

  // ═══════════════════════════════════════════════════════════════════
  // C. 缓存 key —— 主判据（imageCache 驻留）背后的机制
  // ═══════════════════════════════════════════════════════════════════
  group('C. 缓存 key', () {
    testWidgets('C1 同 url 同宽度 ⇒ 同一个 key（不会解码两份）',
        (WidgetTester t) async {
      final ctx = await _ctxWithDpr(t, 1.0);
      final a = coverImage(
        ctx,
        url: 'https://example.invalid/a.jpg',
        layoutWidth: 162.3,
      );
      final b = coverImage(
        ctx,
        url: 'https://example.invalid/a.jpg',
        layoutWidth: 162.3,
      );
      final ka = await (a.image as ResizeImage).obtainKey(ImageConfiguration.empty);
      final kb = await (b.image as ResizeImage).obtainKey(ImageConfiguration.empty);
      expect(ka, equals(kb));
    });

    testWidgets('C2 ★ 宽度不同 ⇒ key 不同（文档里那条「值不同就解码两份」是真的）',
        (WidgetTester t) async {
      final ctx = await _ctxWithDpr(t, 1.0);
      final a = coverImage(
        ctx,
        url: 'https://example.invalid/a.jpg',
        layoutWidth: 162.3,
      );
      final b = coverImage(
        ctx,
        url: 'https://example.invalid/a.jpg',
        layoutWidth: 200.0,
      );
      final ka = await (a.image as ResizeImage).obtainKey(ImageConfiguration.empty);
      final kb = await (b.image as ResizeImage).obtainKey(ImageConfiguration.empty);
      expect(ka == kb, isFalse);

      // 同一张图在 DPR=2 的屏上也是另一个 key ⇒ 换显示器会重新解码一次
      // （这是 `cacheWidth` 进 key 的必然代价，与 C1 一起构成受控对照：
      //  同宽 ⇒ 相等，异宽 ⇒ 不等，差异只能来自宽度这一维）。
      final ctx2 = await _ctxWithDpr(t, 2.0);
      final c = coverImage(
        ctx2,
        url: 'https://example.invalid/a.jpg',
        layoutWidth: 162.3,
      );
      final kc = await (c.image as ResizeImage).obtainKey(ImageConfiguration.empty);
      expect(ka == kc, isFalse);
    });
  });

  // ═══════════════════════════════════════════════════════════════════
  // D. 生产调用点（源码扫描 + 阳性对照）
  // ═══════════════════════════════════════════════════════════════════
  group('D. 生产调用点', () {
    const sites = <String>[
      'lib/ui/widgets/poster_card.dart',
      'lib/ui/detail_page.dart',
      'lib/ui/live_page.dart',
    ];

    test('D1 三个直接调用点都走 coverImage，追更页由 D4 验证', () {
      for (final p in sites) {
        // ★ 同 D3：剥掉注释再看。判据问的是「这些页面**代码里**还有没有
        //   直接 Image.network」，而 detail_page.dart 的注释里恰好写了那个
        //   字面量（用来解释为什么本地封面不能用它）。
        final s = _stripComments(_src(p));
        expect(s.contains('coverImage('), isTrue, reason: '$p 没有用 coverImage');
        expect(s.contains('Image.network('), isFalse,
            reason: '$p 还在直接 Image.network ⇒ cacheWidth 又丢了');
      }
    });

    test('D2 ★ 阳性对照：扫描器看得见 Image.network', () {
      // helper 自己就是靠 `Image.network` 实现的。它都搜不到 ⇒ D1 的
      // 「不存在」只是瞎报 0。
      final helper = _src('lib/ui/widgets/cover_image.dart');
      expect(helper.contains('Image.network('), isTrue,
          reason: 'helper 里都搜不到 Image.network ⇒ 扫描器坏了，D1 的 0 命中无意义');
    });

    test('D3 全 lib\\ 只有 helper 一处 Image.network', () {
      final hits = <String>[];
      for (final e in Directory('lib').listSync(recursive: true)) {
        if (e is! File || !e.path.endsWith('.dart')) continue;
        // ★ 必须剥注释再找：2026-10-10 media agent 在 detail_page.dart 里
        //   写了一段注释**解释为什么本地封面不能用** `Image.network(...)`，
        //   而那个字面量就在注释里 ⇒ 判据把注释当成了调用点。
        //   D4 早就用了 _stripComments，这里是同一类误判，只是漏了。
        //   判据的本意是「**代码里**只有 helper 一处」，不是「文本里只有一处」。
        if (_stripComments(e.readAsStringSync()).contains('Image.network(')) {
          hits.add(e.uri.pathSegments.last);
        }
      }
      /*
       * ★ 2026-10-25：本判据的**本意**是「封面图必须走统一 helper」
       *   （缓存、占位、错误处理三件套），不是"全仓禁止 `Image.network`"。
       *
       * `provider_login_panel.dart:991` 那处是**扫码登录的二维码**：
       *   · 它不是封面图，没有"占位图 / 撕裂 / 缓存策略"这些诉求
       *   · 外层已经锁死 200×200 白底 + `BoxFit.contain` + 自带 `errorBuilder`
       *     （失败时显示「二维码图片加载失败」，比封面 helper 的兜底更贴切）
       * ⇒ 它**本来就该豁免**。加进白名单，而不是把 helper 硬套到二维码上。
       *
       * ⚠️ 判别力没丢：白名单是**精确文件名**，任何人再新增第三处
       *   `Image.network` 仍会让 `hits` 多出一项而红。
       */
      const allowed = <String>[
        'cover_image.dart',
        'provider_login_panel.dart', // 扫码登录二维码，非封面图
      ];
      expect(hits.toSet(), allowed.toSet(),
          reason: '★★ 只允许封面 helper 与「扫码二维码」两处；'
              '新增第三处必须显式讨论后加白名单');
    });

    testWidgets('D4 history cover decode size follows real responsive layout', (tester) async {
      final previousTransport = SourinCore.debugCallAsyncTransport;
      final previousCache = DiskCache.dataDir;
      UiPrefs.debugResetForTest();
      DiskCache.debugResetForTest(null);
      const history = Progress(
        key: 'fixture:series:e1', provider: 'fixture', nativeId: 'series',
        title: 'History fixture', episodeId: 'e1', episodeTitle: 'Episode 1',
        position: 40, duration: 100, cover: 'https://cover.invalid/history.png',
      );
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'list_history': case 'list_all_progress': return [history.toJson()];
          case 'list_favorites': case 'list_following_for_ui':
          case 'list_providers': case 'check_updates': return <dynamic>[];
          case 'total_unread': case 'repair_library_covers': return 0;
          default: throw StateError('Unexpected command: $command');
        }
      };
      addTearDown(() {
        SourinCore.debugCallAsyncTransport = previousTransport;
        DiskCache.debugResetForTest(previousCache);
        UiPrefs.debugResetForTest();
        tester.view.reset();
      });
      tester.view.devicePixelRatio = 2;
      final theme = AppTheme.themeFor(Brightness.light);
      final heights = <int>[];
      for (final width in [360.0, 1100.0]) {
        tester.view.physicalSize = Size(width * 2, 1800);
        await tester.pumpWidget(MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: const Scaffold(body: FollowPage(initialTab: 'continue')),
        ));
        await tester.pump();
        await tester.pump();
        final finder = find.descendant(
          of: find.descendant(
            of: find.byType(FollowPage),
            matching: find.byType(PosterCard),
          ),
          matching: find.byType(Image),
        );
        expect(finder, findsOneWidget);
        final actual = tester.widget<Image>(finder).image;
        expect(actual, isA<ResizeImage>());
        final resized = actual as ResizeImage;
        final bounds = tester.getSize(finder);
        expect(bounds.height, greaterThan(0));
        expect(resized.height, (bounds.height * 2).round());
        expect(resized.width, isNull);
        expect((resized.imageProvider as NetworkImage).url, history.cover);
        heights.add(resized.height!);
      }
      expect(heights.toSet(), hasLength(2), reason: 'resizing the real grid must change decode dimensions');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
      expect(tester.takeException(), isNull);
    });

    test('D5 ★ 剥注释器自检（否则 D4 的计数可能是瞎数）', () {
      expect(_stripComments('a; // toggleFavorite\nb;').contains('toggleFavorite'),
          isFalse);
      expect(_stripComments('a; // toggleFavorite\nb;').contains('a;'), isTrue);
      expect(_stripComments('a; // toggleFavorite\nb;').contains('b;'), isTrue);
      // 字符串里的 `//` 不是注释
      expect(_stripComments("final u = 'http://x';").contains('http://x'), isTrue);
      // 块注释（含多行）
      expect(_stripComments('a; /* LayoutBuilder( */ b;').contains('LayoutBuilder('),
          isFalse);
      expect(
          _stripComments('a;\n/*\n * LayoutBuilder(\n */\nb;')
              .contains('LayoutBuilder('),
          isFalse);
      // ★ 阳性对照：剥完还剩的 `LayoutBuilder(` 必须被数出来
      expect(
          _stripComments('// LayoutBuilder(\nreal LayoutBuilder( here;')
              .contains('LayoutBuilder('),
          isTrue);
    });
  });

  // ═══════════════════════════════════════════════════════════════════
  // E. 行尾与体量
  // ═══════════════════════════════════════════════════════════════════
  group('E. 行尾与体量', () {
    /*
     * ★★ E1 为什么改成读 **blob**（2026-10-18，第 66 轮 EOL 调查结论）
     *
     * # 旧实现是假绿
     * ```text
     * 旧 E1 用 `_src()` = `File(rel).readAsStringSync()` 读**工作区**。
     * 而本机 `core.autocrlf = true` ⇒ 检出时把 blob 里的裸 LF **转成 CRLF**
     * ⇒ 「工作区里有没有裸 LF」永远回答 false
     * ⇒ 这条断言在任何 blob 状态下都**恒绿**，测不到仓库里真正存了什么。
     *
     * 实测（第 66 轮）：blob 里 live_page.dart 有 103 行裸 LF，
     * 而工作区是 0 行、E1 全绿 —— 它就是没发现。
     * ```
     *
     * # 为什么不能只断言「工作区是 CRLF」
     * ```text
     * 工作区是 git **转换后**的产物，不是事实来源。
     * 唯一可靠的事实是 **blob**（`git show HEAD:<path>`）。
     * ⇒ 测量对象必须换成 blob，否则测的是 git 的转换行为，不是我们的数据。
     * ```
     *
     * # 双向检查
     * ```text
     * ① 被 `.gitattributes` 钉了 `eol=lf` 的文件 ⇒ blob 里**不许**有 \r
     * ② 豁免文件（`-text -eol`，如 live_page.dart）⇒ blob 里**不许**混裸 LF
     * 两个方向都要查，才叫「规范被遵守」—— 只查一半会漏掉另一类的污染。
     * ```
     *
     * # ⚠️ 本测试需要 git 可执行
     * ```text
     * 它运行 `git show` ⇒ 在**非 git 环境**（源码包解压后跑）会失败。
     * 这是有意的：宁可明确失败，也不要退回读工作区（那就是旧的假绿）。
     * 失败时的报错文案会说明原因，不会让人误以为是行尾真的错了。
     * ```
     */
    test('E1 blob 行尾符合 .gitattributes（豁免文件纯 CRLF，其余无 CR）', () {
      // ── 豁免文件：blob 必须纯 CRLF，不许混裸 LF ──────────────────────
      const exempt = 'lib/ui/live_page.dart';
      final liveBlob = _gitBlob(exempt);
      expect(liveBlob, isNotNull,
          reason: '★ 读不到 $exempt 的 blob。'
              '本测试用 `git show HEAD:$exempt` 读取，需要 git 且当前目录是仓库根。'
              '若是源码包/CI 无 git 环境 ⇒ 这是环境问题，不是行尾问题。');
      expect(liveBlob!.contains('\r\n'), isTrue,
          reason: '$exempt 的 blob 被改成 LF 了（它在 .gitattributes 里是 `-text -eol`，'
              '要求保持 CRLF，理由见该文件 :56-72：不许整文件重写，否则 blame 全失效）');

      /*
       * ★ 判据：把 CRLF 全去掉后，不应再有裸 \n。
       * 这与旧断言同形，但**测量对象从工作区换成了 blob** —— 这是关键区别。
       */
      expect(liveBlob.replaceAll('\r\n', '').contains('\n'), isFalse,
          reason: '$exempt 的 **blob** 里混进了裸 LF。'
              '★ 注意：这条在旧实现里查的是工作区，而 core.autocrlf=true 会把'
              '裸 LF 转成 CRLF ⇒ 旧断言恒绿、测不出来（第 66 轮实测漏掉 103 行）。');

      // ── 被钉 eol=lf 的文件：blob 里不许有 \r ─────────────────────────
      for (final p in <String>[
        'lib/ui/widgets/cover_image.dart',
        'lib/ui/widgets/poster_card.dart',
        'lib/ui/follow_page.dart',
        'lib/ui/detail_page.dart',
      ]) {
        final blob = _gitBlob(p);
        expect(blob, isNotNull, reason: '★ 读不到 $p 的 blob（需要 git 环境）');
        expect(blob!.contains('\r'), isFalse,
            reason: '$p 的 **blob** 里混进了 CR。'
                '它在 .gitattributes 里命中 `*.dart text eol=lf` ⇒ 入库时应归一成 LF。'
                '★ 同样地，旧实现查工作区，受 autocrlf 影响，可能测不到。');
      }
    });

    /*
     * ★★ E1b：自检 —— 证明 `_gitBlob` 这台仪器**看得见**行尾差异
     *
     * 没有这一条，E1 的「blob 里没有裸 LF」可能是
     * 「`_gitBlob` 返回了错的东西 / 恒返回空」⇒ 又是假绿。
     * 本仓惯例：每条「零命中」式断言都配阳性对照。
     */
    test('E1b 自检：_gitBlob 真的能区分 CRLF 与 LF', () {
      // 阳性对照 1：豁免文件应当**含** CRLF
      final live = _gitBlob('lib/ui/live_page.dart');
      expect(live, isNotNull, reason: '前置：blob 必须可读');
      expect(live!.contains('\r\n'), isTrue,
          reason: '★★ 自检失败：$live 里连一个 CRLF 都没有 ⇒ '
              '要么 _gitBlob 读错了对象，要么这个文件真的变成 LF 了。'
              '无论哪种，E1 的"没有裸 LF"都不可信。');

      // 阳性对照 2：一个 eol=lf 文件应当**不含** CR
      final ci = _gitBlob('lib/ui/widgets/cover_image.dart');
      expect(ci, isNotNull, reason: '前置：blob 必须可读');
      expect(ci!.contains('\r'), isFalse,
          reason: '★ 这个文件按规范应是纯 LF；若有 CR 则 E1 的第二半会红');

      // 阳性对照 3：字符串层面证明判据本身有效（不依赖仓库状态）
      expect('a\r\nb'.replaceAll('\r\n', '').contains('\n'), isFalse,
          reason: '纯 CRLF 字符串剥完不应剩裸 LF');
      expect('a\nb'.replaceAll('\r\n', '').contains('\n'), isTrue,
          reason: '★★ 判据自检：含裸 LF 的字符串剥完**必须**剩裸 LF，'
              '否则 E1 的主断言恒假 (=永远报存在) 或恒真 (=永远不报)。');
    });

    test('E2 live_page.dart 仍 > 50000 字符', () {
      // merge_live_into_plugins_test.dart:415-467 钉着 greaterThan(50000)
      expect(_src('lib/ui/live_page.dart').length, greaterThan(50000));
    });
  });
}
