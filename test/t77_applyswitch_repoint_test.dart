// Legacy wiring checks for cross-provider record migration.
// Behavioral coverage (resolve failure, original retry, migration before open,
// migration failure and resume threshold) lives in
// windows_player_source_sidebar_test.dart and uses the production API transport.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 剥掉行注释与块注释（判据对象是**代码**时必做）
///
/// ★ 与 `test/t67_repoint_test.dart:37`、`test/t67_stage1_symptom_test.dart:56`
///   同一实现。
///   ⚠️ **只剥行注释是不够的** —— 本仓大量长块注释里会**引用**被删掉的旧代码
///      （本文件自己就在注释里写着 `SourinApi.repointItem(...)`！）
///      ⇒ 只剥行注释会让下面那条 `isFalse` 的**反面**断言假绿。
String stripComments(String src) {
  final noBlock = src.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), ' ');
  return noBlock
      .split('\n')
      .map((l) {
        final i = l.indexOf('//');
        return i >= 0 ? l.substring(0, i) : l;
      })
      .join('\n');
}

String readCode(String path) => stripComments(File(path).readAsStringSync());

/// 切某个 Dart 方法的函数体（按**大括号配平**，不靠魔数）
///
/// ══════════════════════════════════════════════════════════════════
/// ★★★ 为什么不能 `substring(i, i + N)`
/// ══════════════════════════════════════════════════════════════════
/// `t67_repoint_test.dart:175-199` 记着同族的血账 —— 那里 ①③④ 三条断言
/// 原来用 `i + 1600` / `i + 2500` / `i + 17000` 三个魔数，**各错各的**：
/// ```text
/// · i + 1600  越过函数结束大括号 ⇒ 把下一个方法的 key 也收进来（**假红**）
/// · i + 2500  超出文件末尾       ⇒ substring 抛异常（不是断言失败）
/// · i + 17000 恰好盖住目标       ⇒ 纯属侥幸（往函数里加 10 行注释就失效）
/// ```
/// ⇒ 判据的边界要**算出来**，不许**估一个够大的数**。
///
/// ★ 本例的 `_applySwitch` 尤其危险：它内部嵌套 try / if / setState 三层，
///   任何魔数窗口都可能只切到一半 —— 而"只切到一半"的症状恰好是
///   **找不到 repointItem** ⇒ 会得到一个**看起来合理的假红**。
String dartFnBody(String path, String signature) {
  final code = readCode(path);
  final at = code.indexOf(signature);
  expect(at, greaterThan(-1), reason: '★ 找不到 `$signature`（$path）');

  final open = code.indexOf('{', at);
  expect(open, greaterThan(-1), reason: '`$signature` 后面必须有 `{`');

  var depth = 0;
  for (var i = open; i < code.length; i++) {
    if (code[i] == '{') depth++;
    if (code[i] == '}') {
      depth--;
      if (depth == 0) return code.substring(at, i + 1);
    }
  }
  fail('`$signature` 的大括号不配平');
}

void main() {
  const playerPage = 'lib/ui/player_page.dart';
  const applySwitchSig = 'Future<void> _applySwitch(SwitchPick p) async {';

  group('⑦ ★★★ task-77：播放器内跨源换源要 repoint（此前**没有**这一步）', () {
    test('★★★ _applySwitch 里必须真的调 repointItem', () {
      final body = dartFnBody(playerPage, applySwitchSig);

      // ★ 仪器自检 —— 先证明"切出来的真是那个函数体"。
      //   否则下面的断言可能是在一个空串/错片段上通过或失败。
      expect(
        body.contains('_resolveAndPlay'),
        isTrue,
        reason:
            '★ 仪器自检：`_applySwitch` 结尾确实调 `_resolveAndPlay`'
            '（`player_page.dart:3405` 附近）—— 切错片段就没有它',
      );
      expect(
        body.contains('_flash'),
        isTrue,
        reason: '★ 仪器自检：`_applySwitch` 里有 `_flash`（进度提示）',
      );

      expect(
        body.contains('repointItem'),
        isTrue,
        reason:
            '★★★ task-77 缺口：`_applySwitch` **必须**调 '
            '`SourinApi.repointItem` —— 否则跨源换源后同一部剧在'
            '历史/追更/收藏里是**两条**（旧源一条、新源一条），'
            '且旧源进度不被带走。'
            '★ 合并页 `lib/ui/media_page.dart:476` 早就调了，'
            '播放器内漏了 —— 这就是"两条路不一致"。',
      );
    });

    test('★★★ from 用**旧值**、to 用**新值**（写反了就是把新源搬回旧源）', () {
      final body = dartFnBody(playerPage, applySwitchSig);

      final m = RegExp(
        r'await\s+SourinApi\.repointItem\(\s*'
        r'fromProvider:\s*_provider\s*,\s*'
        r'fromId:\s*_contentId\s*,\s*'
        r'toProvider:\s*p\.provider\s*,\s*'
        r'toId:\s*p\.id\s*,?\s*\)',
      ).firstMatch(body);

      expect(
        m,
        isNotNull,
        reason:
            '★★★ 参数必须是 '
            '`fromProvider: _provider, fromId: _contentId, '
            'toProvider: p.provider, toId: p.id`。\n'
            '★ 为什么 from 只能是 `_provider`/`_contentId`：'
            '它们是**当前正在播的**（= 旧源），'
            '而 `SwitchPick`（`source_switch_dialog.dart:93-107`）'
            '里只有**新源**的 provider/id ⇒ 换源前的旧源**只能**从'
            '这两个字段取。\n'
            '★ 写反的后果：把**新源**的记录搬到**旧源**上 —— '
            '用户换到新源，记录却留在旧源，比不迁移更糟。',
      );
    });

    test('★★★ 必须 `await`（不是 unawaited —— 否则新进度先落库会被覆盖）', () {
      final body = dartFnBody(playerPage, applySwitchSig);

      expect(
        RegExp(r'await\s+SourinApi\.repointItem\(').hasMatch(body),
        isTrue,
        reason:
            '★★★ 必须 `await`。\n'
            '★ 理由（`media_page.dart` 裁决逐字）：迁移是一个事务、很快'
            '（纯本地 SQLite，无网络）；而紧接着的换源会**立刻起播**并'
            '**写新进度** —— 若迁移还没做完，新源的 save_progress 可能'
            '先落库，之后迁移再"把旧行合并进新行"就会把刚写的进度覆盖掉。',
      );

      expect(
        RegExp(r'unawaited\s*\(\s*SourinApi\.repointItem\(').hasMatch(body),
        isFalse,
        reason: '★★★ 不许用 `unawaited` 包 —— 那就是上面那个覆盖竞态',
      );
    });

    test('★★★ 同 provider 的情形**不在 Dart 侧判**（判据只有一份）', () {
      final body = dartFnBody(playerPage, applySwitchSig);

      expect(
        body.contains('commands_write.rs'),
        isFalse,
        reason:
            '★ 仪器自检：判据对象是**代码**，注释已被剥掉 —— '
            '若这里还能看到 `.rs` 文件名，说明 stripComments 没生效',
      );

      // ★ 关键：Dart 侧**不许**自己加一道 `p.provider == _provider` 守卫。
      //   理由：Rust `commands_write.rs:527` 已有
      //   `if from_provider == to_provider { … return Ok(()); }`
      //   ⇒ 两道守卫 = 两份判据 = 迟早漂移
      //   （本仓铁律：判据只有一份）。
      expect(
        RegExp(r'if\s*\(\s*p\.provider\s*==\s*_provider\s*\)').hasMatch(body),
        isFalse,
        reason:
            '★★ 不许在 Dart 侧另写一道"同 provider 就不迁移"的守卫 —— '
            'Rust `commands_write.rs:527` 已有那道守卫（同 provider 直接 '
            'Ok(())）。两道守卫 = 两份判据 ⇒ 迟早漂移。',
      );
    });

    test('★★ 反面：_remoteSwitchSource（换线路）**仍然**不该 repoint', () {
      /*
       * `player_page.dart:4165 _remoteSwitchSource(code)` 是
       * **按 code 换线路**（同一个 provider 内）——
       * provider/id 原样传，只有 code 变 ⇒ **不该**迁移。
       *
       * ★ 这条与 `t67_repoint_test.dart` / `t67_stage1_symptom_test.dart`
       *   里那两条是**同一族**：task-77 把那两条的口径从「**整文件**不含
       *   repointItem」收窄成「**这个函数体**不含」，本文件独立再守一道
       *   （防止别人把口径又改回"整文件"从而把 task-77 的修复判成回归）。
       */
      final body = dartFnBody(
        playerPage,
        'Future<void> _remoteSwitchSource(String code) async {',
      );
      expect(
        body.contains('_resolveAndPlay'),
        isTrue,
        reason: '★ 仪器自检：切出来的必须真是那个函数体',
      );
      expect(
        body.contains('repointItem'),
        isFalse,
        reason:
            '★★★ `_remoteSwitchSource` 不该调 repointItem —— '
            '它是"同 provider 换线路"，provider 没变 ⇒ 不该迁移',
      );
    });

    // Migration ordering, failure recovery and the three-second resume boundary
    // are exercised through the actual PlayerPage and native-open transport in
    // windows_player_source_sidebar_test.dart. Source-text positions cannot
    // prove execution order when migration is an awaited callback.
  });
}
