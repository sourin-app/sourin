import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Opt-in evidence for an isolated Windows process. This accepts only empty
/// screenshot requests; it cannot navigate, execute code or change app data.
class WindowsAcceptanceCapture {
  WindowsAcceptanceCapture._(this.directory, this.boundaryKey, this.namespace);

  final Directory directory;
  final GlobalKey boundaryKey;
  final String namespace;
  Timer? _timer;
  bool _busy = false;
  int _requests = 0;

  static final _requestName = RegExp(r'^([A-Za-z0-9_-]{1,64})\.request$');

  static Future<WindowsAcceptanceCapture?> open({
    required Map<String, String> environment,
    required bool windows,
    required GlobalKey boundaryKey,
  }) async {
    final path = environment['SOURIN_ACCEPTANCE_CAPTURE_DIR'];
    if (path == null || path.isEmpty) return null;
    final namespace = environment['SOURIN_KEYRING_SERVICE'] ?? '';
    if (!windows ||
        environment['SOURIN_TASK_NO_ACTIVATE'] != '1' ||
        !RegExp(r'^sourin-feedback17-smoke-[A-Za-z0-9_-]+$')
            .hasMatch(namespace)) {
      throw StateError('ISOLATED_WINDOWS_CAPTURE_REQUIRED');
    }
    final directory = Directory(path);
    if (directory.absolute.path != directory.path ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.directory ||
        await directory.resolveSymbolicLinks() != directory.path ||
        !await directory.list().isEmpty) {
      throw StateError('FRESH_ABSOLUTE_CAPTURE_DIRECTORY_REQUIRED');
    }
    final capture = WindowsAcceptanceCapture._(
      directory,
      boundaryKey,
      namespace,
    );
    await capture._publishJson('ready.json', {
      'version': 1,
      'pid': pid,
      'namespace': namespace,
      'origin': 'Flutter-root-RepaintBoundary',
      'scope': 'Flutter UI pixels; excludes window chrome and video textures',
      'readyUtc': DateTime.now().toUtc().toIso8601String(),
    });
    return capture;
  }

  void start() {
    _timer ??= Timer.periodic(const Duration(milliseconds: 100), (_) {
      unawaited(
        pollOnce().catchError((Object _) {
          stop();
          debugPrint('[ACCEPTANCE_CAPTURE] transport stopped');
        }),
      );
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// One serial request. Public so a Windows widget test can verify actual PNG
  /// output and rejection behavior without starting the polling timer.
  Future<void> pollOnce() async {
    if (_busy || _requests >= 500) return;
    _busy = true;
    try {
      var inspected = 0;
      await for (final entity in directory.list(followLinks: false)) {
        if (++inspected > 100) break;
        final leaf = entity.uri.pathSegments.last;
        final match = _requestName.firstMatch(leaf);
        if (match == null ||
            await FileSystemEntity.type(entity.path, followLinks: false) !=
                FileSystemEntityType.file) {
          continue;
        }
        final id = match[1]!;
        final receipt = File(
          '${directory.path}${Platform.pathSeparator}$id.done.json',
        );
        final output = File(
          '${directory.path}${Platform.pathSeparator}$id.png',
        );
        final claimed = File('${entity.path}.processing');
        if (await receipt.exists() || await claimed.exists()) continue;
        await (entity as File).rename(claimed.path);
        _requests++;
        final started = DateTime.now().toUtc().toIso8601String();
        final watch = Stopwatch()..start();
        final progress = _CaptureProgress(watch);
        String? failure;
        _CapturePixels? pixels;
        try {
          if (await claimed.length() != 0) {
            throw StateError('EMPTY_CAPTURE_REQUEST_REQUIRED');
          }
          if (await output.exists() ||
              await File('${output.path}.tmp').exists()) {
            throw StateError('CAPTURE_OUTPUT_ALREADY_EXISTS');
          }
          pixels = await _pixels(progress).timeout(const Duration(seconds: 5));
          progress.enter('writePng');
          final temporary = File('${output.path}.tmp');
          await temporary.writeAsBytes(pixels.png, flush: true);
          // Recheck before publishing; this private directory has one producer.
          if (await output.exists()) {
            throw StateError('CAPTURE_OUTPUT_ALREADY_EXISTS');
          }
          await temporary.rename(output.path);
          progress.enter('complete');
        } on TimeoutException {
          progress.expired = true;
          failure = 'CAPTURE_FRAME_TIMEOUT';
        } on StateError catch (error) {
          failure = error.message.toString();
        } catch (_) {
          failure = 'CAPTURE_RENDER_OR_IO_FAILED';
        }
        await _publishJson('$id.done.json', {
          'version': 1,
          'id': id,
          'pid': pid,
          'namespace': namespace,
          'origin': 'Flutter-root-RepaintBoundary',
          'scope':
              'Flutter UI pixels; excludes window chrome and video textures',
          'startedUtc': started,
          'completedUtc': DateTime.now().toUtc().toIso8601String(),
          'elapsedMs': watch.elapsedMilliseconds,
          'passed': failure == null,
          'error': failure,
          'captureDiagnostics': progress.snapshot(),
          if (failure == null) ...{
            'file': '$id.png',
            'bytes': pixels!.png.length,
            'width': pixels.width,
            'height': pixels.height,
            'pixelRatio': 1.0,
            'editableSemantics': pixels.editableSemantics,
          },
        });
        // Keep the original request as evidence; never overwrite or erase it.
        break;
      }
    } finally {
      _busy = false;
    }
  }

  Future<_CapturePixels> _pixels(_CaptureProgress progress) async {
    progress.enter('validateBoundary');
    final boundary = boundaryKey.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary) {
      throw StateError('CAPTURE_BOUNDARY_NOT_READY');
    }
    if (boundary.size.isEmpty ||
        boundary.size.width * boundary.size.height > 16000000) {
      throw StateError('CAPTURE_SIZE_OUT_OF_RANGE');
    }
    boundary.markNeedsPaint();
    progress.enter('waitForFrame');
    WidgetsBinding.instance.scheduleFrame();
    await WidgetsBinding.instance.endOfFrame;
    progress.requireActive();
    progress.enter('rasterize');
    final image = await boundary.toImage(pixelRatio: 1.0);
    try {
      progress.requireActive();
      progress.enter('encodePng');
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      progress.requireActive();
      if (data == null || data.lengthInBytes == 0) {
        throw StateError('CAPTURE_PNG_EMPTY');
      }
      progress.enter('readSemantics');
      return _CapturePixels(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        image.width,
        image.height,
        _editableSemantics(),
      );
    } finally {
      image.dispose();
    }
  }

  // Read the existing tree only. Never enable semantics, focus an editor, or
  // export its label/value. This distinguishes Dart action loss from a native
  // bridge rejection in the explicitly isolated screenshot receipt.
  Map<String, Object?> _editableSemantics() {
    final views = WidgetsBinding.instance.renderViews;
    if (views.length != 1) return {'available': false, 'reason': 'VIEW_COUNT'};
    final root = views.single.owner?.semanticsOwner?.rootSemanticsNode;
    if (root == null) return {'available': false, 'reason': 'NO_EXISTING_TREE'};
    var visited = 0;
    var truncated = false;
    final editors = <Map<String, Object?>>[];
    bool visit(SemanticsNode node) {
      if (++visited > 2048) {
        truncated = true;
        return false;
      }
      final data = node.getSemanticsData();
      if (!node.isMergedIntoParent && data.flagsCollection.isTextField) {
        editors.add({
          'id': node.id,
          'focused': data.flagsCollection.isFocused == ui.Tristate.isTrue,
          'readOnly': data.flagsCollection.isReadOnly,
          'setText': data.hasAction(ui.SemanticsAction.setText),
          'tap': data.hasAction(ui.SemanticsAction.tap),
        });
      }
      node.visitChildren(visit);
      return !truncated;
    }

    visit(root);
    return {'available': true, 'truncated': truncated, 'editors': editors};
  }

  Future<void> _publishJson(String leaf, Map<String, Object?> value) async {
    final file = File('${directory.path}${Platform.pathSeparator}$leaf');
    final temporary = File('${file.path}.tmp');
    if (await file.exists() || await temporary.exists()) {
      throw StateError('CAPTURE_RECEIPT_ALREADY_EXISTS');
    }
    await temporary.writeAsString('${jsonEncode(value)}\n', flush: true);
    if (await file.exists()) throw StateError('CAPTURE_RECEIPT_ALREADY_EXISTS');
    await temporary.rename(file.path);
  }
}

// Diagnostic timings only: no page labels, editor values or app settings.
// Expired frame waits must not start a late raster operation after failure.
class _CaptureProgress {
  _CaptureProgress(this.watch);

  final Stopwatch watch;
  final List<Map<String, Object>> _completed = [];
  String _stage = 'validateRequest';
  int _startedMs = 0;
  bool expired = false;

  void enter(String stage) {
    final now = watch.elapsedMilliseconds;
    _completed.add({'stage': _stage, 'elapsedMs': now - _startedMs});
    _stage = stage;
    _startedMs = now;
  }

  void requireActive() {
    if (expired) throw StateError('CAPTURE_EXPIRED');
  }

  Map<String, Object?> snapshot() {
    final binding = WidgetsBinding.instance;
    return {
      'stage': _stage,
      'stageElapsedMs': watch.elapsedMilliseconds - _startedMs,
      'completedStages': List.of(_completed),
      'framesEnabled': binding.framesEnabled,
      'hasScheduledFrame': binding.hasScheduledFrame,
      'schedulerPhase': binding.schedulerPhase.name,
      'lifecycleState': binding.lifecycleState?.name,
    };
  }
}

class _CapturePixels {
  const _CapturePixels(
    this.png,
    this.width,
    this.height,
    this.editableSemantics,
  );
  final List<int> png;
  final int width;
  final int height;
  final Map<String, Object?> editableSemantics;
}
