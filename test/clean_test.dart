import 'dart:io';

import 'package:io/io.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('[engine] clean', () {
    test('runs in all projects', () async {
      final result = await testCommand(['clean']);
      final stdout = result.stdout;

      expect(result.exitCode, ExitCode.success.code);

      // dart
      expectLine(stdout, ['dart_puby_test', 'flutter clean']);
      expectLine(
          stdout, [p.join('dart_puby_test', 'example'), 'flutter clean']);

      // flutter
      expectLine(stdout, ['flutter_puby_test', 'flutter clean']);
      expectLine(
        stdout,
        [p.join('flutter_puby_test', 'example'), 'flutter clean'],
      );

      // fvm
      expectLine(stdout, ['fvm_puby_test', 'fvm flutter clean']);
      expectLine(
        stdout,
        [p.join('fvm_puby_test', 'example'), 'fvm flutter clean'],
      );
    });

    test('deletes build and ephemeral artifacts natively', () async {
      final result = await testCommand(
        ['clean'],
        entities: {
          'app': {
            'pubspec.yaml': pubspec('app', flutter: true),
            'lib/main.dart': 'void main() {}',
            'build/app/output.bin': 'x',
            '.dart_tool/package_config.json': '{}',
            '.flutter-plugins-dependencies': '{}',
            '.flutter-plugins': '',
            'ios/Flutter/ephemeral/file': 'x',
            'ios/Flutter/Generated.xcconfig': 'x',
            'macos/Flutter/ephemeral/file': 'x',
            'linux/flutter/ephemeral/file': 'x',
            'windows/flutter/ephemeral/file': 'x',
          },
        },
      );

      expect(result.exitCode, ExitCode.success.code);
      final appDir = p.join(result.testDirectory, 'app');

      // Deleted targets
      for (final deleted in [
        'build',
        '.dart_tool',
        '.flutter-plugins-dependencies',
        '.flutter-plugins',
        'ios/Flutter/ephemeral',
        'ios/Flutter/Generated.xcconfig',
        'macos/Flutter/ephemeral',
        'linux/flutter/ephemeral',
        'windows/flutter/ephemeral',
      ]) {
        expect(
          FileSystemEntity.typeSync(p.join(appDir, deleted)),
          FileSystemEntityType.notFound,
          reason: 'Expected $deleted to be deleted',
        );
      }

      // Source files preserved and flutter stub was not spawned
      expect(File(p.join(appDir, 'pubspec.yaml')).existsSync(), isTrue);
      expect(File(p.join(appDir, 'lib', 'main.dart')).existsSync(), isTrue);
      expect(
        File(p.join(appDir, '.flutter_clean_invoked')).existsSync(),
        isFalse,
      );
    });

    test('falls back to flutter clean when extra flags are passed', () async {
      final result = await testCommand(
        ['clean', '--include-xcode-workspace'],
        entities: flutterProject(includeExample: false),
      );

      expect(result.exitCode, ExitCode.success.code);
      final marker = File(
        p.join(
          result.testDirectory,
          'flutter_puby_test',
          '.flutter_clean_invoked',
        ),
      );
      expect(marker.existsSync(), isTrue);
      expect(marker.readAsStringSync(), 'clean --include-xcode-workspace');
    });
  });
}
