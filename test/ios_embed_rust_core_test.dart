import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  if (!Platform.isMacOS) return;

  test('Xcode 只嵌入所需的模拟器切片，并拒绝误用真机架构', () {
    final root = Directory.systemTemp.createTempSync('ios-core-');
    addTearDown(() => root.deleteSync(recursive: true));
    final source = '${root.path}/libsourin_core.dylib';
    final embedded = '${root.path}/Runner.app/Frameworks/libsourin_core.dylib';
    String run(List<String> command, {Map<String, String>? environment}) {
      final result = Process.runSync(
        command.first,
        command.skip(1).toList(),
        environment: environment,
      );
      expect(result.exitCode, 0, reason: '$command: ${result.stderr}');
      return result.stdout.toString().trim();
    }

    run([
      'xcrun', '--sdk', 'iphonesimulator', 'clang', '-dynamiclib',
      '-arch', 'arm64', '-arch', 'x86_64', '-mios-simulator-version-min=15',
      '-Wl,-headerpad_max_install_names', '-x', 'c', '/dev/null', '-o', source,
    ]);
    final environment = {
      'SRCROOT': Directory('ios').absolute.path,
      'TARGET_BUILD_DIR': root.path,
      'TARGET_TEMP_DIR': root.path,
      'FRAMEWORKS_FOLDER_PATH': 'Runner.app/Frameworks',
      'SOURIN_IOS_CORE_DIR': root.path,
      'PLATFORM_NAME': 'iphonesimulator',
      'CODE_SIGNING_ALLOWED': 'NO',
    };
    const script = 'ios/Flutter/embed_rust_core.sh';
    for (final archs in ['arm64', 'x86_64', 'arm64 x86_64']) {
      environment['ARCHS'] = archs;
      run(['/bin/sh', script], environment: environment);
      final result = run(['lipo', '-archs', embedded]);
      expect(result.split(' '), unorderedEquals(archs.split(' ')));
      expect(run(['otool', '-D', embedded]), contains('@rpath/libsourin_core.dylib'));
    }
    environment['PLATFORM_NAME'] = 'iphoneos';
    environment['ARCHS'] = 'arm64';
    final mismatch = Process.runSync('/bin/sh', [script], environment: environment);
    expect(mismatch.exitCode, isNot(0));
    expect(mismatch.stderr, contains('expected IOS for iphoneos'));
  });
}
