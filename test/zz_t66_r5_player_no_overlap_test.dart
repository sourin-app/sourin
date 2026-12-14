// ═══════════════════════════════════════════════════════════════════════
//  R5 — 直播页播放窗口「没契合」：内容溢出被裁
// ═══════════════════════════════════════════════════════════════════════
//
// # ★★★ 本文件推翻了上一轮的假设（先读这段，否则会重走弯路）
//
// 上一轮（`live-ux` / Lead）认定：`▶`/`🔇` 与 `lineSwitcher` 的 chip 重叠。
// **这个假设是错的。** 本轮用像素反解证明：
//
// ```text
// ① 那张"证据"截图里 chip 的文案是「次元城动画 / 哔哩哔哩 / 影视建安 /
//    360资源-采集 / 百度 / 光速资源(切) / 新浪资源(切) / 25 个源」
//    ⇒ 这是**首页的源切换条** `SourceBar`（`lib/ui/widgets/source_bar.dart`）。
//    ★ `lib/ui/live_page.dart` 里 `SourceBar` 出现 **0 次**（`grep -c` = 0）
//      ⇒ 直播页**不可能**画出那排 chip。
//
// ② 那张图的**播放窗口整体是半透明的**：纯黑卡片的实测像素是 (120,121,124)，
//    而页面底色是 (238,240,246)
//        ⇒ 黑色层的等效不透明度 = 1 − 120/238 = **0.4958 ≈ 50%**
//    ⇒ 它不是"稳态下控件被 chip 盖住"，而是**切页过渡途中**的一帧
//      （保活 Stack 交叉淡入：新页 enter + 旧页 leave，见 `shell.dart`
//       `_KeepAliveTransition` / `_leavingFade`）。
//
// ③ 定量验证（`.probe/r5_xfade_compare.png` 上下一半肉眼可对）：
//    用**同一台机器**自己拍的稳态两帧（home / live，900×600）按
//    `0.5·live + 0.5·(0.5·home + 0.5·bg)` 合成，与 Owner 那张裁片的
//    平均绝对误差 MAE = **12.9/255**；而「单页稳态」模型 MAE = **93~102**
//    ⇒ 只有"过渡叠加"能解释那张图。
// ```
//
// # ⇒ 所以真正的缺陷是：**播放窗口在 900×600 下装不下自己的内容**
//
// ```text
// 真机读数（`.probe/r5_live900.png`，900×600，稳态）：
//   播放窗口（黑卡）  x 24..555  y 154..509   = 532 × 356
//   视频（16:9）      532 × 299.3              （532×9/16 = 299.25 ✅）
//   ⇒ 只剩 356 − 299.3 = 56.7px 给线路 chip
//   ⇒ 而 chip 一行高 28 + padding 8 = 36px ⇒ **两行就要 72px**
//   ⇒ 两行以上时 Column 溢出 ⇒ 底部被 `ClipRRect` 裁掉
// ```
//
// 本轮实测（一次性探针，已删除）：
// ```text
// clip 532×356   n=2  ⇒ chip 317.6..345.6  ✅
// clip 532×356   n=4  ⇒ chip 307.3..371.3  ✗ 溢出 15.3px
// clip 532×356   n=8  ⇒ chip 307.3..407.3  ✗ 溢出 51.3px
// clip 1074×600  n=8  ⇒ chip 678.6..742.6  ✅  ← 这就是「1444 不复现」
// ```
//
// # 修法：`Flexible` 包住 `AspectRatio`
// ```text
// 让**视频**让出 chip 需要的高度（按 16:9 等比缩，实测 r 恒 = 1.778）
// ⇒ chip 永远完整可见；视频只变矮、不变形。
// ```
//
// # ★ 本门禁为什么用「复刻 + 源码契约」两条腿
// ```text
// 实测（`.probe/probe_tests/zz_r5_mount_test.dart`）：在 flutter_test 里挂
//   `LivePage` ⇒ 停在 loading（`_groups` 只由 FFI 填，`AspectRatio` 数=0）
//   ⇒ wide body **根本不会被构建** ⇒ 直接挂整页是**假绿**。
// ⇒ 几何断言只能用复刻；另用 R5-S 把复刻与实现钉在一起。
// ```
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:sourin_spike/ui/tokens.dart';

/// 播放窗口（黑卡）的**真实**实测尺寸 —— 不是算出来的
///
/// ```text
/// 900×600  : x 24..555 = 532 , y 154..509 = 356    ← `.probe/r5_live900.png`
/// 1444×845 : x 25..1099 = 1074, y 154..754 = 600   ← 同一次真机连拍
/// ```
const _clips = <({String label, Size size, int rep})>[
  // ⚠️ `rep` 必须够多，让 chip **折成 2 行**（1 行时修复前也不溢出，测不出缺陷）
  //    实测：clip 宽 532 下 4 条起折 2 行；这里用 9 条稳超。
  (label: '900x600', size: Size(532, 356), rep: 9),
  (label: '1444x845', size: Size(1074, 600), rep: 9),
];

/// `_EmbedBar` 的高度（`live_embedded_player.dart`：`Positioned(bottom:0)` +
/// Row 内 `_RoundBtn` = padding 6×2 + icon 20 = 32，外层 Container 竖向 padding 8×2）
const double _barH = 48;

/// 复刻「播放器」：一个铺满的深色底 + 贴底的控件条
Widget _player() => Stack(
      fit: StackFit.expand,
      children: [
        const ColoredBox(color: Color(0xFF0A0A0A)),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Container(
            key: const ValueKey('r5-bar'),
            height: _barH,
            color: const Color(0x66000000),
          ),
        ),
      ],
    );

/// 复刻「线路切换器」：**与实现同构** —— `Padding(top:8) > Wrap(spacing/runSpacing:8)`
///
/// ⚠️ chip 宽度取实测值：`_LineChip` 是 `ChoiceChip` + `padding horizontal 12`，
///    文案「高清/标清/备用」在 12px 字号下实宽约 92px（`.probe` 里量到的
///    `W=114` 含左右各 12 padding + 24 的 chip 内边距）。
///    这里用固定 110 宽 + 28 高的 `SizedBox` 包 `Chip`，只为**让 Wrap 的换行
///    行为与真实一致**（换行位置决定 chip 占几行，那是本缺陷的自变量）。
Widget _lineSwitcher(int n) => n <= 1
    ? const SizedBox.shrink()
    : Padding(
        padding: const EdgeInsets.only(top: Sp.x2),
        child: Wrap(
          key: const ValueKey('r5-lines'),
          spacing: Sp.x2,
          runSpacing: Sp.x2,
          children: [
            for (var i = 0; i < n; i++)
              SizedBox(
                height: 28,
                child: Chip(
                  label: Text('线路$i', style: const TextStyle(fontSize: 12)),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
          ],
        ),
      );

/// 复刻 `_buildWideBody` 左侧播放容器：铺满可用宽高，不再外包 AspectRatio 与平铺胶囊。
Widget _wideBody({
  required int lines,
  required Size clip,
  required bool fullBleed,
}) {
  if (fullBleed) {
    return SizedBox(
      width: clip.width,
      height: clip.height,
      child: ClipRRect(
        key: const ValueKey('r5-clip'),
        borderRadius: Radii.rLg,
        child: SizedBox.expand(
          key: const ValueKey('r5-video'),
          child: _player(),
        ),
      ),
    );
  }

  final video = AspectRatio(
    key: const ValueKey('r5-video'),
    aspectRatio: 16 / 9,
    child: _player(),
  );

  return SizedBox(
    width: clip.width,
    height: clip.height,
    child: ClipRRect(
      key: const ValueKey('r5-clip'),
      borderRadius: Radii.rLg,
      child: ColoredBox(
        color: Colors.black,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              video,
              _lineSwitcher(lines),
            ],
          ),
        ),
      ),
    ),
  );
}

Widget _host(Widget body) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(brightness: Brightness.dark),
      home: Scaffold(body: Center(child: body)),
    );

/// 剥掉 `//` 与 `/* */` 注释（保留字符串字面量）
///
/// ★ 必须有：`_buildWideBody` 里有大段解释性注释，其中**故意**引用了
///   修复前的代码形状。不剥注释 ⇒ 结构断言会把注释里的反例当真代码。
String _stripComments(String s) {
  final out = StringBuffer();
  var i = 0;
  String? q;
  while (i < s.length) {
    final c = s[i];
    if (q != null) {
      out.write(c);
      if (c == r'\' && i + 1 < s.length) {
        out.write(s[i + 1]);
        i += 2;
        continue;
      }
      if (c == q) q = null;
      i++;
      continue;
    }
    if (c == "'" || c == '"') {
      q = c;
      out.write(c);
      i++;
      continue;
    }
    if (c == '/' && i + 1 < s.length && s[i + 1] == '/') {
      while (i < s.length && s[i] != '\n') {
        i++;
      }
      continue;
    }
    if (c == '/' && i + 1 < s.length && s[i + 1] == '*') {
      i += 2;
      while (i + 1 < s.length && !(s[i] == '*' && s[i + 1] == '/')) {
        i++;
      }
      i += 2;
      continue;
    }
    out.write(c);
    i++;
  }
  return out.toString();
}

/// 从产品源码读出 `_buildWideBody` 是否直接铺满播放器且无外层 AspectRatio 与平铺线路胶囊。
bool _implFillsWidePlayerWithoutChips() {
  final src = File('lib/ui/live_page.dart').readAsStringSync();
  final i = src.indexOf('Widget _buildWideBody(');
  expect(i, greaterThan(0), reason: '找不到 `_buildWideBody`');
  final rest = src.substring(i);
  final end = rest.indexOf('\n  Widget ', 1);
  final body = _stripComments(end > 0 ? rest.substring(0, end) : rest);
  return !body.contains('AspectRatio(') &&
      !body.contains('lineSwitcher') &&
      body.contains('CrossAxisAlignment.stretch');
}

void main() {
  group('R5-G 宽屏播放容器铺满且控件条不越界', () {
    for (final c in _clips) {
      testWidgets('${c.label}：播放器填满容器且控件条完整可见', (t) async {
        t.view.physicalSize = const Size(1700, 1200);
        t.view.devicePixelRatio = 1.0;
        addTearDown(t.view.reset);

        await t.pumpWidget(_host(_wideBody(
          lines: c.rep,
          clip: c.size,
          fullBleed: _implFillsWidePlayerWithoutChips(),
        )));
        await t.pump();
        await t.pump(const Duration(milliseconds: 60));

        final clip = t.getRect(find.byKey(const ValueKey('r5-clip')));
        final bar = t.getRect(find.byKey(const ValueKey('r5-bar')));
        final vid = t.getRect(find.byKey(const ValueKey('r5-video')));

        expect(
          bar.bottom,
          lessThanOrEqualTo(clip.bottom + 0.5),
          reason: '${c.label} 控件条超出播放窗口底部',
        );
        expect(
          vid,
          rectMoreOrLessEquals(clip, epsilon: 0.5),
          reason: '${c.label} 播放器应直接填满容器，不应保留外层黑边留白',
        );
        expect(find.byKey(const ValueKey('r5-lines')), findsNothing);
      });
    }
  });

  group('R5-S `_buildWideBody` 结构契约', () {
    String wideBody() {
      final src = File('lib/ui/live_page.dart').readAsStringSync();
      final i = src.indexOf('Widget _buildWideBody(');
      expect(i, greaterThan(0), reason: '找不到 `_buildWideBody`');
      final rest = src.substring(i);
      final end = rest.indexOf('\n  Widget ', 1);
      return end > 0 ? rest.substring(0, end) : rest;
    }

    test('S1 宽屏播放容器直接铺满且不含外层 AspectRatio 与平铺胶囊', () {
      final body = _stripComments(wideBody());
      expect(body.contains('CrossAxisAlignment.stretch'), isTrue);
      expect(body.contains('AspectRatio('), isFalse);
      expect(body.contains('lineSwitcher'), isFalse);
    });

    test('S2 直播页已移除平铺的 _LineChip', () {
      final src = _stripComments(File('lib/ui/live_page.dart').readAsStringSync());
      expect(src.contains('_LineChip'), isFalse);
    });

    test('S3 阴性自检：_stripComments 剥离注释里的旧写法', () {
      const withComment = '''
      Column(
        children: [
          // AspectRatio(aspectRatio: 16/9, child: player),
          lineSwitcher,
        ],
      )''';
      final stripped = _stripComments(withComment);
      expect(stripped.contains('AspectRatio('), isFalse);
      expect(stripped.contains('lineSwitcher'), isTrue);
    });
  });

  group('R5-N 阴性对照', () {
    testWidgets('旧结构（外层 AspectRatio + 平铺胶囊）在 900x600 下溢出被裁', (t) async {
      t.view.physicalSize = const Size(1700, 1200);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      await t.pumpWidget(_host(_wideBody(
        lines: 9,
        clip: const Size(532, 356),
        fullBleed: false,
      )));
      await t.pump();
      await t.pump(const Duration(milliseconds: 60));

      t.takeException();

      final clip = t.getRect(find.byKey(const ValueKey('r5-clip')));
      final lines = t.getRect(find.byKey(const ValueKey('r5-lines')));

      expect(
        lines.bottom,
        greaterThan(clip.bottom),
      );
    });
  });
}
