import 'dart:convert';

/// Native duration can be only the downloaded prefix of a sequential stream.
/// Limited seeking must use the requested position, before duration clamping.
class ResumeSeekSupport {
  const ResumeSeekSupport({this.seekable, this.partial, this.cacheState});

  final String? seekable;
  final String? partial;
  final String? cacheState;

  bool get limited => seekable == 'no' || partial == 'yes';

  bool allows(Duration target) {
    if (!limited) return true; // Unknown capability is not proof of rejection.
    if (seekable == 'no') return false;
    try {
      final data = jsonDecode(cacheState ?? '');
      if (data is! Map || data['seekable-ranges'] is! List) return false;
      final seconds = target.inMicroseconds / Duration.microsecondsPerSecond;
      return (data['seekable-ranges'] as List).any((range) {
        if (range is! Map) return false;
        final start = range['start'];
        final end = range['end'];
        return start is num &&
            end is num &&
            start.isFinite &&
            end.isFinite &&
            start <= seconds &&
            seconds <= end;
      });
    } on FormatException {
      return false;
    }
  }
}

class UnsupportedResumeSeek implements Exception {
  const UnsupportedResumeSeek();

  @override
  String toString() => '当前视频暂不支持恢复到上次位置，请重试或更换线路。';
}
