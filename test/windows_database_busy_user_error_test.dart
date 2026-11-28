import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ffi.dart';

void main() {
  test('native database write contention gives a retry hint and logs diagnostics', () {
    final logs = <String>[];
    final originalPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logs.add(message);
    };
    try {
      for (final message in [
        '写入跳过点失败: database is locked',
        '写入进度失败: database is locked',
        '写入收藏失败: database is locked',
      ]) {
        final error = SourinCoreException(message, 'other');
        expect(userErrorText(error), '数据暂时忙，请稍后重试');
        expect(error.message, message);
        expect(logs.last, contains(message));
      }
    } finally {
      debugPrint = originalPrint;
    }
  });

  test('unrelated provider errors retain their original message', () {
    final error = SourinCoreException('插件报错: 该内容需要大会员', 'unauthorized');
    expect(userErrorText(error), '该内容需要大会员');
    final providerError = SourinCoreException(
      '插件报错: 上游返回 database is locked，请联系站长', 'other');
    expect(userErrorText(providerError), '上游返回 database is locked，请联系站长');
  });
}
