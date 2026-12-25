import 'dart:io';

import 'package:io/io.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('FVM', () {
    group('version not installed', () {
      test('SDK Version', () async {
        final result = await testCommand(
          ['get'],
          entities: {
            'fvm_version_not_installed_test': {
              'pubspec.yaml': pubspec('fvm_version_not_installed_test'),
              '.fvmrc': fvmrc('1.17.0'),
            },
          },
        );
        final stdout = result.stdout;

        expect(result.exitCode, isNot(ExitCode.success.code));
        expectLine(stdout, ['Run `fvm install 1.17.0` first']);
      });

      test('Channel', () async {
        final result = await testCommand(
          ['get'],
          entities: {
            'fvm_version_not_installed_test': {
              'pubspec.yaml': pubspec('fvm_version_not_installed_test'),
              '.fvmrc': fvmrc('dev'),
            },
          },
        );
        final stdout = result.stdout;

        expect(result.exitCode, isNot(ExitCode.success.code));
        expectLine(stdout, ['Run `fvm install dev` first']);
      });
    });

    test(
      'invokes installed .fvm/flutter_sdk binary directly',
      () async {
        final testDir = createTestResources({
          'direct_fvm_test': {
            'pubspec.yaml': pubspec('direct_fvm_test', flutter: true),
            '.fvmrc': fvmrc('1.17.0'),
            '.fvm/flutter_sdk/bin/flutter': '''
#!/bin/sh
printf '%s' "\$*" > .direct_sdk_invoked
exit 0
''',
          },
        });

        final flutterBin = p.join(
          testDir,
          'direct_fvm_test',
          '.fvm',
          'flutter_sdk',
          'bin',
          'flutter',
        );
        Process.runSync('chmod', ['+x', flutterBin]);

        final result = await testCommand(
          ['get'],
          existingDirectory: testDir,
        );

        expect(result.exitCode, ExitCode.success.code);
        expectLine(result.stdout, ['direct_fvm_test', 'fvm flutter pub get']);
        final marker =
            File(p.join(testDir, 'direct_fvm_test', '.direct_sdk_invoked'));
        expect(marker.existsSync(), isTrue);
        expect(marker.readAsStringSync(), 'pub get');
      },
      skip: Platform.isWindows ? 'POSIX shell script test' : false,
    );
  });
}
