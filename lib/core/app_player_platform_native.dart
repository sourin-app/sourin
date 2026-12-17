import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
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
  final _readers = <_PropertyReader>{};
  Future<void>? _closing;

  @visibleForTesting
  (Isolate, SendPort) get debugPropertyWorker =>
      (_reader!._worker!, _reader!._commands!);

  _PropertyReader _startReader() {
    // A blocked native call may outlive a kill request. Permit one replacement.
    if (_readers.length >= 2) {
      throw TimeoutException('mpv property workers still stopping');
    }
    final reader = _PropertyReader(ctx.address, NativeLibrary.path);
    _readers.add(reader);
    reader.exited.then((_) => _readers.remove(reader));
    return _reader = reader;
  }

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
    final reader = _reader;
    return (reader == null || reader.closed ? _startReader() : reader).read(
      property,
    );
  }

  @override
  Future<void> dispose({bool synchronized = true}) {
    final closing = _closing;
    if (closing != null) return closing;
    for (final reader in _readers) {
      reader.close();
    }
    final forceStop = Timer(const Duration(milliseconds: 500), () {
      for (final reader in _readers) {
        reader.abort();
      }
    });
    // A kill request is not proof that FFI has stopped using ctx.
    final release = Future.wait(_readers.map((reader) => reader.exited))
        .then((_) {
          forceStop.cancel();
          return super.dispose(synchronized: synchronized);
        });
    return _closing = release.timeout(
      const Duration(seconds: 1),
      onTimeout: () {
        if (_readers.isEmpty) return release;
        throw TimeoutException('mpv property worker did not exit');
      },
    );
  }
}

class _PropertyReader {
  final _events = ReceivePort();
  final _exit = Completer<void>();
  final _pending = <int, (String, Completer<String>)>{};
  Isolate? _worker;
  int? _active;
  SendPort? _commands;
  int _next = 0;
  bool _closed = false;

  bool get closed => _closed;
  Future<void> get exited => _exit.future;

  _PropertyReader(int address, String library) {
    _events.listen(_receive);
    _start(address, library);
  }

  Future<void> _start(int address, String library) async {
    try {
      _worker = await Isolate.spawn(
        _serve,
        (_events.sendPort, address, library),
        debugName: 'Sourin mpv properties',
        onExit: _events.sendPort,
        onError: _events.sendPort,
      );
      if (_closed && !_exit.isCompleted) abort();
    } catch (error) {
      _cancel(error);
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
      if (_closed || id != _active) return;
      _active = null;
      final result = _pending.remove(id)?.$2;
      if (value == null) {
        result?.completeError(StateError('mpv property read failed'));
      } else {
        result?.complete(value);
      }
      _dispatch();
    } else if (event is List) {
      abort(RemoteError(event.first.toString(), event.last.toString()));
    } else if (event == null && !_exit.isCompleted) {
      _events.close();
      _closed = true;
      _cancel(StateError('Property worker exited'));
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
        final error = TimeoutException('mpv property read');
        if (_active == id || _commands == null) abort(error);
        throw error;
      },
    );
  }

  void _cancel(Object error) {
    _active = null;
    for (final (_, result) in _pending.values) {
      result.completeError(error);
    }
    _pending.clear();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _cancel(StateError('Property reader closed'));
    _commands?.send(null);
  }

  void abort([Object? error]) {
    if (_exit.isCompleted) return;
    _closed = true;
    _cancel(error ?? StateError('Property reader closed'));
    _worker?.kill(priority: Isolate.immediate);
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
