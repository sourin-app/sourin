import 'package:media_kit/media_kit.dart';

const liveNetworkTimeoutSeconds = 3;
const liveFastStartProperties = <String, String>{
  'demuxer-lavf-probesize': '512000',
  'demuxer-lavf-analyzeduration': '0.5',
  'cache-on-disk': 'no',
  'network-timeout': '$liveNetworkTimeoutSeconds',
  'demuxer-lavf-o':
      'seg_max_retry=2,strict=experimental,'
      'allowed_extensions=ALL,protocol_whitelist=[file,http,https,tcp,tls,crypto]',
};

/// A native transport policy could not be confirmed before opening media.
class NativeMediaTransportException implements Exception {
  const NativeMediaTransportException();

  @override
  String toString() => '播放连接配置未能完成，请重试。';
}

final Expando<bool> _preparedNativeTransport = Expando<bool>(
  'preparedNativeTransport',
);

/// Keeps native media requests on the route selected by the application core.
///
/// An empty mpv http-proxy alone still permits FFmpeg environment fallback.
/// NativePlayer.setProperty discards mpv's return code, so the nonempty explicit
/// stream AVOption must be read back before any media is opened.
Future<void> prepareNativeMediaTransport(PlatformPlayer? platform) async {
  if (platform is! NativePlayer) return;
  if (_preparedNativeTransport[platform] == true) return;
  try {
    await platform.setProperty('http-proxy', '');
    await platform.setProperty('stream-lavf-o', 'http_proxy=');
    final configured = await platform.getProperty('stream-lavf-o');
    if (configured.trim() != 'http_proxy=') {
      throw const NativeMediaTransportException();
    }
    _preparedNativeTransport[platform] = true;
  } catch (_) {
    // Do not expose native option values or allow an unconfirmed route to open.
    throw const NativeMediaTransportException();
  }
}
