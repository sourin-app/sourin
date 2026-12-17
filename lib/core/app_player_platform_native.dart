import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as generated;
import 'package:media_kit/src/player/native/core/native_library.dart';

PlatformPlayer? createAppPlayerPlatform(PlayerConfiguration configuration) =>
    Platform.isWindows || Platform.isAndroid
    ? BackgroundPropertyNativePlayer(configuration: configuration)
    : null;

class BackgroundPropertyNativePlayer extends NativePlayer {
  BackgroundPropertyNativePlayer({required super.configuration});

  _PropertyReader? _reader;
  Future<void>? _closing;

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    if (_closing != null || disposed) throw StateError('Player closed');
    if (waitForInitialization) {
      // Video setup may itself need the native player lock.
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;
    }
    if (_closing != null || disposed) throw StateError('Player closed');
    if (ctx == nullptr) throw StateError('Player not initialized');
    final reader = _reader ??= _PropertyReader(ctx.address, NativeLibrary.path);
    return reader.read(property);
  }

  @override
  Future<void> dispose({bool synchronized = true}) {
    // A caller timeout cannot release ctx while native code still uses it.
    return _closing ??= (_reader?.close() ?? Future<void>.value()).then(
      (_) => super.dispose(synchronized: synchronized),
    );
  }
}

class _PropertyReader {
  final _events = ReceivePort();
  final _exit = Completer<void>();
  final _pending = <int, (String, Completer<String>)>{};
  int? _active;
  SendPort? _commands;
  int _next = 0;
  bool _closed = false;

  _PropertyReader(int address, String library) {
    _events.listen(_receive);
    _start(address, library);
  }

  Future<void> _start(int address, String library) async {
    try {
      await Isolate.spawn(
        _serve,
        (_events.sendPort, address, library),
        debugName: 'Sourin mpv properties',
        onExit: _events.sendPort,
        onError: _events.sendPort,
      );
    } catch (_) {
      _receive(null);
    }
  }

  void _dispatch() {
    if (_closed || _commands == null || _active != null || _pending.isEmpty) {
      return;
    }
    final next = _pending.entries.first;
    _active = next.key;
    _commands!.send((next.key, next.value.$1));
  }

  void _receive(dynamic event) {
    if (event is SendPort) {
      _commands = event;
      if (_closed) event.send(null);
      _dispatch();
    } else if (event case (int id, String? value)) {
      _active = null;
      final result = _pending.remove(id)?.$2;
      if (value == null) {
        result?.completeError(StateError('mpv property read failed'));
      } else {
        result?.complete(value);
      }
      _dispatch();
    } else if (event == null) {
      _events.close();
      _closed = true;
      _cancel();
      _exit.complete();
    }
  }

  Future<String> read(String property) {
    if (_closed) throw StateError('Property reader closed');
    final id = _next++;
    final result = Completer<String>();
    _pending[id] = (property, result);
    _dispatch();
    return result.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        _pending.remove(id);
        throw TimeoutException('mpv property read');
      },
    );
  }

  void _cancel() {
    for (final (_, result) in _pending.values) {
      result.completeError(StateError('Property reader closed'));
    }
    _pending.clear();
  }

  Future<void> close() {
    _closed = true;
    _cancel();
    _commands?.send(null);
    return _exit.future;
  }

  static void _serve((SendPort, int, String) args) {
    final (events, address, library) = args;
    final mpv = generated.MPV(DynamicLibrary.open(library));
    final handle = Pointer<generated.mpv_handle>.fromAddress(address);
    final port = ReceivePort();
    events.send(port.sendPort);
    port.listen((message) {
      if (message == null) {
        port.close();
        return;
      }
      final (id, property) = message as (int, String);
      try {
        events.send((id, _readProperty(mpv, handle, property)));
      } catch (_) {
        events.send((id, null));
      }
    });
  }
}

String _readProperty(
  generated.MPV mpv,
  Pointer<generated.mpv_handle> handle,
  String property,
) {
  final name = property.toNativeUtf8(allocator: calloc);
  Pointer<Int8> value = nullptr;
  try {
    value = mpv.mpv_get_property_string(handle, name.cast());
    return value == nullptr ? '' : value.cast<Utf8>().toDartString();
  } finally {
    if (value != nullptr) mpv.mpv_free(value.cast());
    calloc.free(name);
  }
}
