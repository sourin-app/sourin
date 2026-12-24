// t1041：检查导入、订阅更新和重启恢复使用的持久化契约。
// 不调用写入应用数据目录的 FFI；实际导入和重启由隔离目录下的 Rust 测试覆盖。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 去掉整行注释（判据对象是**代码**时必做）
String codeOnly(String path) {
  final buf = StringBuffer();
  for (final line in File(path).readAsStringSync().split('\n')) {
    final t = line.trimLeft();
    if (t.startsWith('//') || t.startsWith('/*') || t.startsWith('*')) continue;
    buf.writeln(line);
  }
  return buf.toString();
}

/// 按声明缩进截取函数，避免同文件的其他构造器和单测满足或干扰断言。
String rustFunction(String path, String name) {
  final code = codeOnly(path);
  final header = RegExp(
    r'^( *)[^\n]*\bfn ' + name + r'\(',
    multiLine: true,
  ).firstMatch(code);
  expect(header, isNotNull, reason: '$path 缺少函数 $name');
  final indent = header!.group(1);
  final end = code.indexOf('\n$indent}', header.end);
  expect(end, greaterThan(header.start), reason: '$name 缺少函数结束标记');
  return code.substring(header.start, end).replaceAll(RegExp(r'\s+'), ' ');
}

const modelRs = 'rust/sourin_core/src/model.rs';
const stateRs = 'rust/sourin_core/src/state.rs';
const tvboxRs = 'rust/sourin_core/src/tvbox.rs';
const persistRs = 'rust/sourin_core/src/persist.rs';

void main() {
  group('① model.rs：Tvbox 记录带 ext，且旧清单仍可读', () {
    test('★★★ ext 字段存在且是 Option（serde 缺省 None）', () {
      final code = codeOnly(modelRs);
      expect(
        code.contains('ext: Option<String>'),
        isTrue,
        reason:
            '★ 没有 ext，恢复出来的 csp 源就不是用户配的那个'
            '（站点列表/口令/分类名全丢）—— 能播但播的是别的东西',
      );
      // 同一段里必须有 serde default（否则旧 providers.json 会整份读不出来）
      final i = code.indexOf('ext: Option<String>');
      final seg = code.substring(i > 400 ? i - 400 : 0, i);
      expect(
        seg.contains('#[serde(default'),
        isTrue,
        reason:
            '★★ 缺 serde(default) ⇒ 旧清单（没有 ext）解析失败 ⇒ 全部源丢失。'
            '阴性对照在 persist.rs::old_tvbox_json_without_ext_still_loads',
      );
    });
  });

  group('② tvbox.rs：导入与订阅更新两条路径都落盘（含 ext）', () {
    const writers = ['import_tvbox_inner', 'update_tvbox_source_inner'];

    test('导入和更新都保存共享构造器生成的配置及非空 ext', () {
      final config = rustFunction(tvboxRs, 'persisted_site_config');
      expect(config, contains('let ext = job.ext.trim();'));
      expect(config, contains('PersistedProvider::Tvbox {'));
      expect(
        config,
        contains('ext: (!ext.is_empty()).then(|| ext.to_owned())'),
      );

      for (final name in writers) {
        final code = rustFunction(tvboxRs, name);
        for (final step in const [
          'persisted_site_config(',
          'build_persisted_site_provider(&config,',
          'to_persist.push(config);',
          'persist_from_registry(state)?;',
        ]) {
          expect(code, contains(step), reason: '$name 缺少 $step');
        }
      }
    });

    test('导入和更新的成功记录均报告 persisted: true', () {
      for (final name in writers) {
        final code = rustFunction(tvboxRs, name);
        final flags = RegExp(r'"persisted"\s*:\s*([^,}]+)')
            .allMatches(code)
            .map((m) => m[1]!.trim());
        expect(flags, isNotEmpty, reason: '$name 缺少持久化结果');
        expect(flags, everyElement('true'), reason: '$name 不应将 CSP 标记为未保存');
      }
    });

    test('★★ 不再有"不会保存/尚未落盘"的分支与告警', () {
      final code = codeOnly(tvboxRs);
      for (final bad in const ['不会保存', '尚未落盘', 'csp_unpersisted']) {
        expect(
          code.contains(bad),
          isFalse,
          reason: '★ 落盘已经实现，再说"$bad"就是过时的假话（用户会以为源留不住）',
        );
      }
    });

    test('★ notPersisted 仍输出（Dart 侧已接线，不许突然消失）', () {
      final code = rustFunction(tvboxRs, 'import_tvbox_inner');
      expect(
        code.contains('"notPersisted": Vec::<String>::new()'),
        isTrue,
        reason: 'Dart 的 SourinApi 解析这个键；删掉它会让界面读不到字段（现在恒为空列表）',
      );
    });
  });

  group('③ state.rs：重启恢复按持久化配置分流', () {
    test('恢复调用共享构造器，CSP 使用显式 ext，CMS 只在另一分支构造', () {
      final bootstrap = rustFunction(stateRs, 'bootstrap');
      expect(bootstrap, contains('config @ PersistedProvider::Tvbox {'));
      expect(
        bootstrap,
        contains(
          'match crate::tvbox::build_persisted_site_provider(config, proxy.clone()) {',
        ),
      );
      final builder = rustFunction(tvboxRs, 'build_persisted_site_provider');
      expect(builder, contains('let api = normalize_api_url(api);'));
      final branches = builder.split('} else {');
      expect(branches, hasLength(2));
      expect(branches.first, contains('= if crate::csp::is_csp(&api) {'));
      expect(
        branches.first,
        contains('let ext = ext.as_deref().unwrap_or_default();'),
      );
      expect(
        branches.first,
        contains('crate::csp::provider::CspProvider::new('),
      );
      expect(branches.first, contains('&api, ext, categories.clone()'));
      expect(branches.last, contains('TvboxAppleCmsProvider::new('));
    });

    test('★★ 未实现的类：只跳过自己 + 有可查询的原因', () {
      final code = rustFunction(stateRs, 'bootstrap');
      expect(
        code,
        contains('let normalized_api = crate::tvbox::normalize_api_url(api);'),
      );
      expect(
        code,
        contains('let is_csp = crate::csp::is_csp(&normalized_api);'),
      );
      expect(code, contains('Err(e) if is_csp => {'));
      expect(
        code,
        contains('restore_failures.push(crate::persist::RestoreFailure {'),
      );
      expect(
        code,
        contains('write_restore_failures(&data_dir, &restore_failures)'),
      );
      // 不许 panic/整体失败
      expect(
        code.contains('panic!') || code.contains('unreachable!'),
        isFalse,
        reason: '★★ 一条坏源不许带走全部源（本文件反复强调的纪律）',
      );
    });
  });

  group('④ persist.rs：失败报告的结构与"空即删"', () {
    test('★★ RestoreFailure 三字段 + 文件名固定', () {
      final code = codeOnly(persistRs);
      expect(code.contains('pub struct RestoreFailure'), isTrue);
      for (final f in const [
        'pub id: String',
        'pub api: String',
        'pub reason: String',
      ]) {
        expect(code.contains(f), isTrue, reason: '★ 缺字段 $f');
      }
      expect(
        code.contains('restore-failures.json'),
        isTrue,
        reason: '★ 文件名要稳定（排查脚本/后续命令会读它）',
      );
      expect(
        code.contains('std::fs::remove_file'),
        isTrue,
        reason: '★★ 空报告要**删文件**：陈旧告警比没有告警更误导',
      );
    });
  });

  group('⑤ Dart 侧未被改（本批只动 Rust）', () {
    test('★★ SourinApi 仍按 persisted 解析，默认 true', () {
      final api = File('lib/core/sourin_api.dart').readAsStringSync();
      expect(
        api.contains(
          "persisted: j['persisted'] is bool ? j['persisted'] as bool : true",
        ),
        isTrue,
        reason: '★ Rust 现在一律吐 true；Dart 侧保持原样（缺字段时按 true，与后端契约一致）',
      );
    });
  });
}
