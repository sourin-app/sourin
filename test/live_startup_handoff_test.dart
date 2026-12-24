import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/media_session.dart';

void main() {
  const first = StreamCandidate(url: 'one', label: '线路一');
  const second = StreamCandidate(url: 'two', label: '线路二');
  const third = StreamCandidate(url: 'three', label: '线路三');
  const audio = StreamCandidate(url: 'audio', label: '仅音频');
  const lines = [
    StreamCandidate(url: ''),
    StreamCandidate(url: 'drm', drmProtected: true),
    StreamCandidate(url: 'unresolved', needsHostResolve: true),
    audio,
    first,
    second,
    third,
  ];

  LivePlaybackSnapshot snapshot(StreamCandidate line, Set<String> failures) =>
      LivePlaybackSnapshot(
        playing: true,
        muted: true,
        volume: 20,
        streamUrl: line.url,
        streamLabel: line.label,
        failedUrls: failures,
      );

  test('直播逐条顺延，视频耗尽后才用音频，重试重置失败记录', () {
    final failed = <String>{};
    for (final line in [first, second, third, audio]) {
      expect(pickLiveStartupLine(lines, failedUrls: failed), same(line));
      failed.add(line.url);
    }
    expect(pickLiveStartupLine(lines, failedUrls: failed), isNull);
    failed.clear();
    expect(pickLiveStartupLine(lines, failedUrls: failed), same(first));
  });

  test('全屏双向交接采用成功线路且不共享失败记录', () {
    final failed = {first.url, second.url};
    final preview = snapshot(third, failed);
    failed.clear();
    expect(preview.failedUrls, {first.url, second.url});
    expect(() => preview.failedUrls.clear(), throwsUnsupportedError);
    expect(pickLiveStartupLine(lines,
        failedUrls: preview.failedUrls, preferred: preview), same(third));
    expect(pickLiveStartupLine(lines,
        failedUrls: failed, preferred: snapshot(second, failed)), same(second));
    expect(pickLiveStartupLine(lines,
        failedUrls: failed, preferred: snapshot(audio, failed)), same(audio));
  });

  test('链接更新仅使用唯一同名可播线路，旧地址出错后放弃交接偏好', () {
    final preview = snapshot(third, {});
    const refreshed = StreamCandidate(url: 'fresh', label: '线路三');
    const duplicate = StreamCandidate(url: 'another', label: '线路三');
    StreamCandidate? select(List<StreamCandidate> values, Set<String> failed) =>
        pickLiveStartupLine(values, failedUrls: failed, preferred: preview);
    expect(select([first, refreshed, third], {}), same(third));
    expect(select([first, refreshed], {}), same(refreshed));
    expect(select([first, refreshed, duplicate], {}), same(first));
    expect(select([first, third, refreshed], {third.url}), same(first));
    expect(select([first, refreshed], {refreshed.url}), same(first));
  });
}
