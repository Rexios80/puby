import 'package:io/io.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('puby exec', () {
    test('runs in each project directory and prints output', () async {
      final result = await testCommand(
        ['exec', 'cat', 'marker.txt'],
        entities: {
          'pkg_a': {
            'pubspec.yaml': pubspec('pkg_a'),
            'marker.txt': 'marker_from_a\n',
          },
          'pkg_b': {
            'pubspec.yaml': pubspec('pkg_b'),
            'marker.txt': 'marker_from_b\n',
          },
        },
      );
      final stdout = result.stdout;

      expect(result.exitCode, ExitCode.success.code);
      expectLine(stdout, ['pkg_a', '"cat marker.txt"']);
      expectLine(stdout, ['pkg_b', '"cat marker.txt"']);
      expectLine(stdout, ['marker_from_a']);
      expectLine(stdout, ['marker_from_b']);
    });

    test('reports combined failure and lists only failing projects', () async {
      final result = await testCommand(
        ['exec', 'test', '-f', 'ok.txt'],
        entities: {
          'passing_pkg': {
            'pubspec.yaml': pubspec('passing_pkg'),
            'ok.txt': '',
          },
          'failing_pkg': {
            'pubspec.yaml': pubspec('failing_pkg'),
          },
        },
      );
      final cleaned = stripAnsi(result.stdout);

      expect(result.exitCode, isNot(ExitCode.success.code));
      expectLine(cleaned, ['One or more commands failed']);
      final failuresSection = cleaned.split('Failures:').last;
      expect(failuresSection, contains('  failing_pkg'));
      expect(failuresSection, isNot(contains('  passing_pkg')));
    });

    test('runs in all default projects including examples', () async {
      final result = await testCommand(['exec', 'echo', 'foo']);
      final stdout = result.stdout;

      expect(result.exitCode, ExitCode.success.code);
      expectLine(stdout, ['dart_puby_test', '"echo foo"']);
      expectLine(stdout, [p.join('dart_puby_test', 'example'), '"echo foo"']);
      expectLine(stdout, ['flutter_puby_test', '"echo foo"']);
      expectLine(
        stdout,
        [p.join('flutter_puby_test', 'example'), '"echo foo"'],
      );
      expectLine(stdout, ['fvm_puby_test', '"echo foo"']);
      expectLine(stdout, [p.join('fvm_puby_test', 'example'), '"echo foo"']);
    });
  });
}
