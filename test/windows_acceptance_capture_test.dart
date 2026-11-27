import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/windows_acceptance_capture.dart';

void main() {
  late Directory directory;
  late GlobalKey key;
  Map<String, String> environment() => {
    'SOURIN_ACCEPTANCE_CAPTURE_DIR': directory.path,
    'SOURIN_TASK_NO_ACTIVATE': '1',
    'SOURIN_KEYRING_SERVICE': 'sourin-feedback17-smoke-capture-test',
  };

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('sourin-capture-');
    key = GlobalKey();
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });

  test(
    'normal launch stays disabled; incomplete isolation is rejected',
    () async {
      expect(
        await WindowsAcceptanceCapture.open(
          environment: const {},
          windows: true,
          boundaryKey: key,
        ),
        isNull,
      );
      for (final env in [
        {...environment()}..remove('SOURIN_KEYRING_SERVICE'),
        {...environment(), 'SOURIN_TASK_NO_ACTIVATE': '0'},
      ]) {
        await expectLater(
          WindowsAcceptanceCapture.open(
            environment: env,
            windows: true,
            boundaryKey: key,
          ),
          throwsStateError,
        );
      }
      await expectLater(
        WindowsAcceptanceCapture.open(
          environment: environment(),
          windows: false,
          boundaryKey: key,
        ),
        throwsStateError,
      );
      expect(await directory.list().isEmpty, isTrue);
    },
  );

  testWidgets('an empty request captures the currently painted UI as PNG', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final controller = TextEditingController(text: 'private-editor-content');
    final focus = FocusNode();
    late WindowsAcceptanceCapture capture;
    await tester.runAsync(() async {
      capture = (await WindowsAcceptanceCapture.open(
        environment: environment(),
        windows: true,
        boundaryKey: key,
      ))!;
    });
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: ColoredBox(
            color: const Color(0xff172133),
            child: Column(
              children: [
                const Text(
                  'Windows 当前页面',
                  style: TextStyle(color: Color(0xffffffff)),
                ),
                EditableText(
                  controller: controller,
                  focusNode: focus,
                  style: const TextStyle(color: Color(0xffffffff)),
                  cursorColor: const Color(0xffffffff),
                  backgroundCursorColor: const Color(0xff000000),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.showKeyboard(find.byType(EditableText));
    await tester.pump();
    late Future<void> pending;
    await tester.runAsync(() async {
      await File('${directory.path}/page.request').writeAsBytes([]);
      pending = capture.pollOnce();
      // Let asynchronous directory IO reach the frame boundary before pumping.
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump();
    await tester.runAsync(() async {
      await pending;
      final receipt = jsonDecode(
        await File('${directory.path}/page.done.json').readAsString(),
      );
      expect(receipt['passed'], isTrue);
      expect(receipt['pid'], pid);
      expect(receipt['origin'], 'Flutter-root-RepaintBoundary');
      final diagnostics = receipt['captureDiagnostics'];
      expect(diagnostics['stage'], 'complete');
      expect(
        (diagnostics['completedStages'] as List).map((s) => s['stage']),
        containsAllInOrder([
          'waitForFrame',
          'rasterize',
          'encodePng',
          'readSemantics',
          'writePng',
        ]),
      );
      expect(diagnostics.toString(), isNot(contains('private-editor-content')));
      expect(receipt['editableSemantics']['available'], isTrue);
      expect(receipt['editableSemantics']['truncated'], isFalse);
      final editors = receipt['editableSemantics']['editors'] as List;
      expect(editors, hasLength(1));
      expect(editors.single['focused'], isTrue);
      expect(editors.single['readOnly'], isFalse);
      expect(editors.single['setText'], isTrue);
      expect(
        receipt['editableSemantics'].toString(),
        isNot(contains('private-editor-content')),
      );
      expect(
        receipt['editableSemantics'].toString(),
        isNot(contains('Windows 当前页面')),
      );
      final bytes = await File('${directory.path}/page.png').readAsBytes();
      expect(receipt['bytes'], bytes.length);
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      try {
        expect(frame.image.width, receipt['width']);
        expect(frame.image.height, receipt['height']);
        final rgba = (await frame.image.toByteData())!;
        final colors = <int>{};
        for (var i = 0; i < rgba.lengthInBytes; i += 4) {
          colors.add(rgba.getUint32(i));
        }
        expect(
          colors.length,
          greaterThan(1),
          reason: 'A blank image is not UI evidence',
        );
      } finally {
        frame.image.dispose();
        codec.dispose();
      }
      expect(
        await File('${directory.path}/page.request.processing').length(),
        0,
      );
    });
    capture.stop();
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    focus.dispose();
    semantics.dispose();
  });

  testWidgets('a stalled frame reports its phase and cannot rasterize later', (
    tester,
  ) async {
    late WindowsAcceptanceCapture capture;
    await tester.runAsync(() async {
      capture = (await WindowsAcceptanceCapture.open(
        environment: environment(),
        windows: true,
        boundaryKey: key,
      ))!;
    });
    await tester.pumpWidget(_ObservedBoundary(key: key));
    final boundary = key.currentContext!.findRenderObject()! as _ObservedRender;
    late String receiptText;
    await tester.runAsync(() async {
      await File('${directory.path}/stalled.request').writeAsBytes([]);
      // No pump: a real pending frame must hit the production five-second cap.
      await capture.pollOnce();
      receiptText = await File('${directory.path}/stalled.done.json')
          .readAsString();
      final receipt = jsonDecode(receiptText);
      expect(receipt['passed'], isFalse);
      expect(receipt['error'], 'CAPTURE_FRAME_TIMEOUT');
      expect(receipt['captureDiagnostics']['stage'], 'waitForFrame');
      expect(
        receipt['captureDiagnostics']['stageElapsedMs'],
        greaterThan(4900),
      );
      expect(await File('${directory.path}/stalled.png').exists(), isFalse);
    });
    await tester.pump();
    await tester.runAsync(() async {
      expect(boundary.rasterCalls, 0);
      expect(
        await File('${directory.path}/stalled.done.json').readAsString(),
        receiptText,
      );
      expect(await File('${directory.path}/stalled.png').exists(), isFalse);
    });
    capture.stop();
  });

  test(
    'commands cannot navigate, overwrite output or escape the directory',
    () async {
      final capture = (await WindowsAcceptanceCapture.open(
        environment: environment(),
        windows: true,
        boundaryKey: key,
      ))!;
      await File('${directory.path}/command.request')
          .writeAsString('{"navigate":"settings"}');
      await capture.pollOnce();
      final rejected = jsonDecode(
        await File('${directory.path}/command.done.json').readAsString(),
      );
      expect(rejected['error'], 'EMPTY_CAPTURE_REQUEST_REQUIRED');
      expect(await File('${directory.path}/command.png').exists(), isFalse);
      await File('${directory.path}/existing.png').writeAsString('preserve');
      await File('${directory.path}/existing.request').writeAsBytes([]);
      await capture.pollOnce();
      expect(
        await File('${directory.path}/existing.png').readAsString(),
        'preserve',
      );
      final existing = jsonDecode(
        await File('${directory.path}/existing.done.json').readAsString(),
      );
      expect(existing['error'], 'CAPTURE_OUTPUT_ALREADY_EXISTS');
      await File('${directory.path}/..invalid.request').writeAsBytes([]);
      await capture.pollOnce();
      expect(
        await File('${directory.path}/..invalid.request').exists(),
        isTrue,
      );
      expect(
        await File('${directory.path}/..invalid.done.json').exists(),
        isFalse,
      );
      capture.stop();
    },
  );
}

class _ObservedBoundary extends SingleChildRenderObjectWidget {
  const _ObservedBoundary({super.key})
    : super(child: const ColoredBox(color: Color(0xff172133)));

  @override
  _ObservedRender createRenderObject(BuildContext context) => _ObservedRender();
}

class _ObservedRender extends RenderRepaintBoundary {
  int rasterCalls = 0;

  @override
  Future<ui.Image> toImage({double pixelRatio = 1.0}) {
    rasterCalls++;
    return super.toImage(pixelRatio: pixelRatio);
  }
}
