import 'package:io/io.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('config', () {
    test('excludes exact and prefix-matched commands only', () async {
      final entities = {
        'puby_yaml_test': {
          'pubspec.yaml': pubspec(
            'puby_yaml_test',
            devDependencies: {'build_runner: any'},
          ),
          'puby.yaml': '''
exclude:
  - run build_runner
  - test
''',
        },
      };

      final genResult = await testCommand(
        ['gen', '--puby-verbose'],
        entities: entities,
      );
      expect(genResult.exitCode, ExitCode.success.code);
      expectLine(genResult.stdout, [path.join('puby_yaml_test'), 'Skip']);
      expectLine(
        genResult.stdout,
        ['dart run build_runner'],
        matches: false,
      );

      // Prefix match: `test` excludes `test --coverage`
      final testResult = await testCommand(
        ['test', '--coverage', '--puby-verbose'],
        entities: entities,
      );
      expect(testResult.exitCode, ExitCode.success.code);
      expectLine(testResult.stdout, [path.join('puby_yaml_test'), 'Skip']);

      // Non-excluded command still runs
      final getResult = await testCommand(['get'], entities: entities);
      expect(getResult.exitCode, ExitCode.success.code);
      expectLine(getResult.stdout, ['puby_yaml_test', 'dart pub get']);
    });
  });
}
