import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as generated;
import 'package:media_kit/src/player/native/core/native_library.dart';

PlatformPlayer? createAppPlayerPlatform(PlayerConfiguration configuration) =>
    Platform.isWindows || Platform.isAndroid
    ? _BackgroundPropertyNativePlayer(configuration: configuration)
    : null;

class _BackgroundPropertyNativePlayer extends NativePlayer {
  _BackgroundPropertyNativePlayer({required super.configuration});

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    if (disposed) throw AssertionError('[Player] has been disposed');
    if (waitForInitialization) {
      // Video setup may itself need the native player lock.
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;
    }
    return NativePlayer.lock.synchronized(() async {
      // Disposal can finish while this request waits for initialization/lock.
      if (disposed) throw AssertionError('[Player] has been disposed');
      // mpv_get_property_string may wait for the core. Keep it off the UI
      // isolate, and retain the lifecycle lock until C returns and frees its
      // result. Timing out this lock would allow use of a destroyed handle.
      return compute(
        _readProperty,
        _PropertyRead(ctx.address, NativeLibrary.path, property),
        debugLabel: 'Sourin mpv property',
      );
    });
  }
}

class _PropertyRead {
  const _PropertyRead(this.handle, this.library, this.property);
  final int handle;
  final String library;
  final String property;
}

String _readProperty(_PropertyRead request) {
  final mpv = generated.MPV(DynamicLibrary.open(request.library));
  final handle = Pointer<generated.mpv_handle>.fromAddress(request.handle);
  final name = request.property.toNativeUtf8(allocator: calloc);
  Pointer<Int8> value = nullptr;
  try {
    value = mpv.mpv_get_property_string(handle, name.cast());
    return value == nullptr ? '' : value.cast<Utf8>().toDartString();
  } finally {
    if (value != nullptr) mpv.mpv_free(value.cast());
    calloc.free(name);
  }
}
