import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/source_discovery.dart';

void main() {
  test('candidate counts distinguish unsupported types from failed network checks', () {
    final snapshot = DiscoverySnapshot({
      'candidates': [
        {'id': 'a', 'status': 'ready'},
        {'id': 'b', 'status': 'unsupported'},
        {'id': 'c', 'status': 'failed'},
        {'id': 'd', 'status': 'manualAuthorization'},
        {'id': 'e', 'status': 'needsConfiguration'},
      ],
    });
    expect(snapshot.readyCount, 1);
    expect(snapshot.unsupportedCount, 1);
    expect(snapshot.failedCount, 1);
    expect(snapshot.authorizationCount, 1);
    expect(snapshot.configurationCount, 1);
    expect(snapshot.candidates.map((c) => c.statusLabel), ['启用', '类型不支持', '校验失败', '校验并启用', '待配置']);
    expect(snapshot.candidates.where((c) => c.canEnable).length, 2);
  });
}
