// ═══════════════════════════════════════════════════════════════════════
//  T9-P1/P3 门禁：起播分段打点 + getProgress 并行化（源码接缝钉，离线断言）
// ═══════════════════════════════════════════════════════════════════════
//
// 五段 = ①②③ 在 rust/sourin_core/src/playback.rs
//       （由 rust 侧 play_segment_seam_tests 钉）
//      ④⑤ 在 lib/ui/player_page.dart（本文件钉）。
// P3 = detail_page.dart 的进度读取与 getDetail 并行（本文件钉）。
// 证红：注入故障（删/错位任一段）⇒ 对应用例必须红 —— 本批已实测（见汇报）。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/player_page.dart';

void main() {
  final playerSrc = File('lib/ui/player_page.dart').readAsStringSync();
  final detailSrc = File('lib/ui/detail_page.dart').readAsStringSync();

  test('T9-P1 分段④：open 之后落 [PLAY] 日志，且每轮起播重置时间锚点', () {
    final openAt = playerSrc.indexOf('_player.open(media, play: play)');
    expect(openAt, greaterThan(0), reason: 'open 调用点必须存在');
    final seg4 = playerSrc.indexOf('起播分段 ④ open 完成');
    expect(seg4, greaterThan(openAt), reason: '④ 必须落在 open 之后（先 open 后打点）');
    expect(
      playerSrc.contains('_openDoneAtMs = null;'),
      isTrue,
      reason: '每轮起播必须重置 ④ 锚点（否则换集后自open 耗时算到上一轮头上）',
    );
  });

  test('T9-P1 分段⑤：唯一首帧处理点里落日志（含自 open 耗时）', () {
    final handler = playerSrc.indexOf('void _handleFirstFrame');
    expect(handler, greaterThan(0), reason: '首帧唯一处理点必须存在');
    final seg5 = playerSrc.indexOf('起播分段 ⑤ 首帧已出');
    expect(seg5, greaterThan(handler), reason: '⑤ 必须落在 _handleFirstFrame 里');
    expect(playerSrc.contains('自open='), isTrue, reason: '⑤ 必须带自 open 的耗时');
  });

  test('T9-P3：getProgress 与 getDetail 并行起跑、尾部取结果、错误兜住', () {
    final progressStart =
        detailSrc.indexOf('final progressFuture = SourinApi.getProgress');
    final detailAwait = detailSrc.indexOf('await SourinApi.getDetail(');
    final tail = detailSrc.indexOf('final r = await progressFuture;');
    expect(progressStart, greaterThan(0), reason: '进度读取的并行起跑点必须存在');
    expect(
      detailAwait,
      greaterThan(progressStart),
      reason: '★ 进度读取必须先于 getDetail 起跑（这才是并行；放后面仍是串行）',
    );
    expect(tail, greaterThan(progressStart), reason: '尾部取结果（正常路径错误语义不变）');
    expect(
      detailSrc.contains('progressFuture.catchError'),
      isTrue,
      reason: '前序抛错走 catch 时，这条 future 不许变成未处理异常',
    );
  });

  // 通用站点登录。

  final ffiSrc = File('lib/core/ffi.dart').readAsStringSync();

  test('登录分流①：SourinCoreException 必须带出 loginKind（ffi.dart）', () {
    expect(ffiSrc.contains('final String? loginKind;'), isTrue,
        reason: '异常对象必须携带 login_kind（可选参，默认 null）');
    expect(ffiSrc.contains("value['login_kind']?.toString()"), isTrue,
        reason: 'completeWith 必须把 ProviderError.login_kind 透传进异常');
  });

  test('_loginAndRetry 打开当前内容源的登录面板', () {
    final retryEntry = playerSrc.indexOf('Future<void> _loginAndRetry()');
    expect(retryEntry, greaterThan(0), reason: '_loginAndRetry 必须存在');
    // 断言范围收进函数体（showProviderLoginDialog 在文件别处还有出现，不能全文件 indexOf）
    final fnEnd = playerSrc.indexOf('/// 退出播放器', retryEntry);
    final fn = playerSrc.substring(retryEntry, fnEnd > 0 ? fnEnd : playerSrc.length);
    // ⚠️ 只匹配**真实调用语句**——函数体顶部的缺口说明注释里也写着这个符号
    final fallback = fn.indexOf('final ok = await showProviderLoginDialog(');
    expect(fallback, greaterThan(0), reason: '必须能通过内容源面板登录');
  });

  test('跨插件分享鉴权失败：FFI 解码 login_provider + 播放页目标登录判定与归类', () async {
    addTearDown(() => SourinCore.debugCallAsyncTransport = null);
    SourinCore.debugCallAsyncTransport = (cmd, args) async => {
      '_sourin_health': 1,
      'health_lease': null,
      'error': '需要登录或登录已失效',
      'kind': 'unauthorized',
      'login_kind': 'site:share-helper',
      'login_provider': 'share-helper',
    };

    late SourinCoreException caught;
    try {
      await SourinCore.callAsync('resolve_stream', {
        'provider': 'agg-no-login',
        'id': '508136',
      });
      fail('expected SourinCoreException');
    } on SourinCoreException catch (e) {
      caught = e;
    }

    expect(caught.kind, 'unauthorized');
    expect(caught.loginKind, 'site:share-helper');
    expect(caught.loginProvider, 'share-helper');

    final failure = PlaybackErrorText.classify(
      caught,
      kindHint: caught.kind,
      loginKind: caught.loginKind,
    );
    expect(failure.kind, PlaybackFailureKind.accountSignIn);
    expect(failure.headline, '请先登录内容源');

    expect(
      resolveAuthLoginTargetProvider(
        currentProvider: 'agg-no-login',
        errorLoginProvider: caught.loginProvider,
      ),
      'share-helper',
    );
    expect(
      canShowPlayerLoginAction(
        currentProvider: 'agg-no-login',
        errorLoginProvider: caught.loginProvider,
        loginEnabledProvider: null,
        loginEnabledProviders: const {'share-helper'},
      ),
      isTrue,
    );
    expect(
      canShowPlayerLoginAction(
        currentProvider: 'agg-no-login',
        errorLoginProvider: null,
        loginEnabledProvider: null,
        loginEnabledProviders: const {'share-helper'},
      ),
      isFalse,
    );
  });
}
