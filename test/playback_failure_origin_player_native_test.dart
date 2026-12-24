@Tags(['native-media'])
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

const _loopbackOpenError =
    'Failed to open http://127.0.0.1:58123/s/abcdef123456/.';

void main() {
  setUpAll(() {
    final override = Platform.environment['SOURIN_TEST_LIBMPV']?.trim();
    final native = File(
      (override != null && override.isNotEmpty)
          ? override
          : 'build/windows/x64/libmpv/libmpv-2.dll',
    );
    if (native.existsSync()) {
      MediaKit.ensureInitialized(libmpv: native.absolute.path);
    }
  });

  tearDown(() {
    SourinApi.debugStreamProxyFailureFetcher = null;
    RemoteBridge.instance.stop();
  });

  testWidgets('PlayerPage enriches loopback failure asynchronously via streamProxyLastFailure', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final queriedUrls = <String>[];
    SourinApi.debugStreamProxyFailureFetcher = (url) async {
      queriedUrls.add(url);
      return const StreamProxyFailure(
        status: 404,
        stage: 'segment',
        redirectedCrossHost: true,
        origin: 'parser',
      );
    };

    await tester.pumpWidget(
      const MaterialApp(
        home: PlayerPage(
          provider: 'csp-yun-duo',
          id: '86421',
          title: '疯狂动物城2',
          episodes: [
            Episode(
              id: 'NBY|正片|enc',
              title: '正片',
              url: 'NBY|正片|enc',
              flag: 'NBY',
            ),
          ],
          episodeIndex: 0,
          episodeId: 'NBY|正片|enc',
          episodeTitle: '正片',
          isTv: false,
          isTouchOnly: false,
        ),
      ),
    );

    expect(debugPlayerInjectStreamErrorForProbe(_loopbackOpenError), isFalse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    expect(queriedUrls, ['http://127.0.0.1:58123/s/abcdef123456/']);
    expect(debugPlayerFailureAttributionForProbe(), contains('kind=parserFailure'));
    expect(find.text('解析器问题'), findsOneWidget);
    expect(find.text('解析器未能返回有效播放流'), findsOneWidget);
    expect(find.textContaining('解析器返回的跳转分片不存在（HTTP 404）'), findsOneWidget);
    expect(find.textContaining('内置代理取不到这条流'), findsNothing);
    expect(find.textContaining('NBY · NBY'), findsNothing);

    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
  });
}
