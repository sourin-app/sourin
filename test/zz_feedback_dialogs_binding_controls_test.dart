import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/batch_bind.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/danmaku_binding_controls.dart';
import 'package:sourin_spike/core/ui_prefs.dart';

DanmakuBindingIdentity identity({
  String provider = 'local-test',
  String content = 'work',
  int episode = 0,
  DanmakuBindChannel channel = DanmakuBindChannel.danApi,
  int bindId = 7,
}) => DanmakuBindingIdentity(
  provider: provider,
  contentId: content,
  episodeIndex: episode,
  channel: channel,
  bindId: bindId,
);
void main() {
  setUp(() => UiPrefs.debugResetForTest());
  tearDown(() => UiPrefs.debugResetForTest());
  test('all identity coordinates isolate controls and removal', () {
    saveDanmakuBindingControl(
      identity(),
      const DanmakuBindingControl(enabled: false, offsetSeconds: -2.5),
    );
    expect(loadDanmakuBindingControl(identity()).enabled, isFalse);
    expect(loadDanmakuBindingControl(identity()).offsetSeconds, -2.5);
    for (final other in [
      identity(provider: 'other'),
      identity(content: 'other'),
      identity(episode: 1),
      identity(channel: DanmakuBindChannel.plugin),
      identity(bindId: 8),
    ]) {
      expect(loadDanmakuBindingControl(other).enabled, isTrue);
      expect(loadDanmakuBindingControl(other).offsetSeconds, 0);
    }
    expect(
      identity(provider: 'a:b', content: 'c').preferenceKey,
      isNot(identity(provider: 'a', content: 'b:c').preferenceKey),
    );
    clearDanmakuBindingControl(identity());
    expect(UiPrefs.get(identity().preferenceKey), isNull);
  });
  test('actual isolated preference file survives fresh reload', () async {
    final dir = await Directory.systemTemp.createTemp('feedback-dialog-bind-');
    try {
      await UiPrefs.load(dir.path);
      saveDanmakuBindingControl(
        identity(),
        const DanmakuBindingControl(enabled: false, offsetSeconds: 4.25),
      );
      await UiPrefs.flush();
      expect(await File(dir.path + '/ui-prefs.json').exists(), isTrue);
      UiPrefs.debugResetForTest();
      await UiPrefs.load(dir.path);
      expect(loadDanmakuBindingControl(identity()).offsetSeconds, 4.25);
      expect(loadDanmakuBindingControl(identity()).enabled, isFalse);
      clearDanmakuBindingControl(identity());
      await UiPrefs.flush();
      UiPrefs.debugResetForTest();
      await UiPrefs.load(dir.path);
      expect(loadDanmakuBindingControl(identity()).enabled, isTrue);
    } finally {
      UiPrefs.debugResetForTest();
      await dir.delete(recursive: true);
    }
  });
  test('bad prefs default, invalid updates do not save', () {
    for (final raw in [
      'broken',
      'null',
      '[]',
      '{"v":1,"enabled":"false","offset":0}',
      '{"v":2,"enabled":false,"offset":5}',
    ]) {
      UiPrefs.debugResetForTest({identity().preferenceKey: raw});
      expect(loadDanmakuBindingControl(identity()).enabled, isTrue);
      expect(loadDanmakuBindingControl(identity()).offsetSeconds, 0);
    }
    expect(
      () => saveDanmakuBindingControl(
        identity(),
        const DanmakuBindingControl(offsetSeconds: double.nan),
      ),
      throwsArgumentError,
    );
    expect(
      () => saveDanmakuBindingControl(
        identity(bindId: 0),
        const DanmakuBindingControl(),
      ),
      throwsArgumentError,
    );
  });
  test('disabled route does not mutate source or another binding', () {
    const raw = [DanmakuComment(cid: 1, time: 100, text: 'first')];
    saveDanmakuBindingControl(
      identity(),
      const DanmakuBindingControl(enabled: false),
    );
    expect(
      applyDanmakuBindingControl(raw, loadDanmakuBindingControl(identity())),
      isEmpty,
    );
    expect(
      applyDanmakuBindingControl(
        raw,
        loadDanmakuBindingControl(identity(channel: DanmakuBindChannel.plugin)),
      ).single.time,
      100,
    );
    expect(raw.single.time, 100);
  });
  test('user delta applies once against service-shifted original', () {
    const original = [
      DanmakuComment(
        cid: 9,
        time: 100,
        text: 'text',
        mode: DanmakuMode.top,
        color: 0x123456,
        userId: 'test-user',
      ),
    ];
    final first = applyDanmakuBindingControl(
      original,
      const DanmakuBindingControl(offsetSeconds: 2),
    );
    final second = applyDanmakuBindingControl(
      original,
      const DanmakuBindingControl(offsetSeconds: 3),
    );
    expect(first.single.time, 102);
    expect(second.single.time, 103);
    expect(original.single.time, 100);
    expect(second.single.cid, 9);
    expect(second.single.text, 'text');
    expect(second.single.mode, DanmakuMode.top);
    expect(second.single.color, 0x123456);
    expect(second.single.userId, 'test-user');
    expect(
      applyDanmakuBindingControl(
        original,
        const DanmakuBindingControl(offsetSeconds: -101),
      ),
      isEmpty,
    );
  });
  test('global feed switch ANDs binding controls without waking a disabled feed', () {
    UiPrefs.debugResetForTest({'danmaku.feeds.enabled': 'biliSource'});
    const raw = [DanmakuComment(cid: 1, time: 100, text: 'first')];
    const on = DanmakuBindingControl(enabled: true, offsetSeconds: 3);
    expect(loadDanmakuGlobalFeedAllowed('danApi'), isFalse);
    expect(loadDanmakuGlobalFeedAllowed('biliExternal'), isFalse);
    expect(loadDanmakuGlobalFeedAllowed('plugin'), isTrue);
    expect(loadDanmakuGlobalFeedAllowed('biliSource'), isTrue);
    expect(applyDanmakuBindingControl(raw, on,
      globalEnabled: loadDanmakuGlobalFeedAllowed('danApi')), isEmpty);
    UiPrefs.set('danmaku.feeds.enabled', 'biliSource,danApi');
    expect(applyDanmakuBindingControl(raw, on,
      globalEnabled: loadDanmakuGlobalFeedAllowed('danApi')).single.time, 103);
    expect(applyDanmakuBindingControl(raw, const DanmakuBindingControl(enabled: false),
      globalEnabled: true), isEmpty);
    expect(raw.single.time, 100);
  });

  test('native always retained and controls do not delete binding store', () {
    final native = identity(channel: DanmakuBindChannel.sourceNative);
    saveDanmakuBindingControl(
      native,
      const DanmakuBindingControl(enabled: false, offsetSeconds: 4),
    );
    expect(UiPrefs.get(native.preferenceKey), isNull);
    const raw = [DanmakuComment(cid: 1, time: 5, text: 'native')];
    expect(
      applyDanmakuBindingControl(
        raw,
        const DanmakuBindingControl(enabled: false, offsetSeconds: 4),
        sourceNative: true,
      ).single.time,
      5,
    );
    saveDanmakuBind(
      'local-test',
      'work',
      const DanmakuBindStore(workTitle: 'work', episodes: {0: 7}),
    );
    saveDanmakuBindingControl(
      identity(),
      const DanmakuBindingControl(enabled: false),
    );
    clearDanmakuBindingControl(identity());
    expect(loadDanmakuBind('local-test', 'work')!.episodes[0], 7);
  });
}
