import 'dart:io';

import 'package:io/io.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('CLI basics', () {
    test('prints help with no arguments, -h, and --help', () async {
      for (final args in const [
        <String>[],
        ['-h'],
        ['--help']
      ]) {
        final result = await testCommand(args, entities: const {});
        expect(result.exitCode, ExitCode.success.code);
        expectLine(result.stdout, ['Commands:']);
        expectLine(result.stdout, ['puby link']);
      }
    });

    test('exits with usage error when no projects exist', () async {
      final result = await testCommand(['get'], entities: const {});
      expect(result.exitCode, ExitCode.usage.code);
      expectLine(result.stdout, ['No projects found in the current directory']);
    });

    test('puby reset cleans artifacts and runs pub get', () async {
      final result = await testCommand(
        ['reset'],
        entities: {
          'app': {
            'pubspec.yaml': pubspec('app'),
            'build/stale.txt': 'stale',
            '.dart_tool/stale.txt': 'stale',
          },
        },
      );

      expect(result.exitCode, ExitCode.success.code);
      expectLine(result.stdout, ['app', 'flutter clean']);
      expectLine(result.stdout, ['app', 'dart pub get']);
      expect(
        Directory(path.join(result.testDirectory, 'app', 'build')).existsSync(),
        isFalse,
      );
      expect(
        File(
          path.join(result.testDirectory, 'app', '.dart_tool', 'stale.txt'),
        ).existsSync(),
        isFalse,
      );
    });
  });

  group('[engine] pub get', () {
    test('runs in all projects', () async {
      final result = await testCommand(['get']);
      final stdout = result.stdout;

      expect(result.exitCode, ExitCode.success.code);

      expectLine(stdout, ['dart_puby_test', 'dart pub get']);
      expectLine(stdout, ['flutter_puby_test', 'flutter pub get']);
      expectLine(stdout, ['fvm_puby_test', 'fvm flutter pub get']);
      expectLine(
        stdout,
        [path.join('fvm_puby_test', 'nested'), 'fvm flutter pub get'],
      );
    });

    test('handles invalid pubspec', () async {
      final result = await testCommand(
        ['get'],
        entities: {
          'invalid_pubspec_test': {
            'pubspec.yaml': 'invalid',
          },
        },
      );
      final stdout = result.stdout;

      expect(result.exitCode, ExitCode.usage.code);

      expectLine(stdout, ['invalid_pubspec_test', 'Error parsing pubspec']);
    });

    group('excludes', () {
      group('project in build folder', () {
        final entities = {
          'build_folder_test': {
            'build/web/pubspec.yaml': pubspec('web'),
          },
        };
        final skippedPath = path.join('build_folder_test', 'build', 'web');

        test('without --puby-verbose', () async {
          final result = await testCommand(['get'], entities: entities);
          final stdout = result.stdout;

          expect(result.exitCode, ExitCode.success.code);

          // Still excluded, but skip message is hidden by default
          expectLine(stdout, [skippedPath, 'Skip'], matches: false);
          expectLine(stdout, [skippedPath, 'pub get'], matches: false);
        });

        test('with --puby-verbose', () async {
          final result = await testCommand(
            ['get', '--puby-verbose'],
            entities: entities,
          );
          final stdout = result.stdout;

          expect(result.exitCode, ExitCode.success.code);

          expectLine(stdout, [skippedPath, 'Skip']);
        });
      });

      group('example projects', () {
        Future<void> skipsExample(
          Map<String, Object> entities, {
          String? skippedPath,
        }) async {
          skippedPath ??= path.join(entities.keys.first, 'example');

          final result =
              await testCommand(['get', '--puby-verbose'], entities: entities);
          final stdout = result.stdout;

          expect(result.exitCode, ExitCode.success.code);

          expectLine(
            stdout,
            [path.join(skippedPath), 'Skip'],
          );
          expectLine(stdout, ['Resolving dependencies in `./example`...']);
        }

        group('skip example', () {
          test('dart', () async {
            await skipsExample(dartProject());
          });

          test('flutter', () async {
            await skipsExample(flutterProject());
          });

          test('fvm', () async {
            await skipsExample(fvmProject());
          });

          test('workspace', () async {
            await skipsExample(
              {
                'pubspec.yaml': workspacePubspec,
                'example': {
                  'pubspec.yaml': pubspec('example'),
                },
                ...dartProject(workspace: true, includeExample: false),
              },
              skippedPath: 'example',
            );
          });
        });

        test('workspace member example', () async {
          final result = await testCommand(
            ['get'],
            entities: {
              'pubspec.yaml': workspacePubspec,
              ...dartProject(workspace: true),
            },
          );
          final stdout = result.stdout;

          expect(result.exitCode, ExitCode.success.code);

          // pub get should run in workspace member example where the example
          // is not a workspace member
          expectLine(
            stdout,
            [path.join('dart_puby_test', 'example'), 'dart pub get'],
          );
        });

        test('standalone example', () async {
          final result = await testCommand(
            ['get'],
            entities: {
              'example': {
                'pubspec.yaml': pubspec('example'),
              },
            },
          );
          final stdout = result.stdout;

          expect(result.exitCode, ExitCode.success.code);

          // pub get should run in standalone example
          expectLine(stdout, ['Running "dart pub get" in example...']);
        });
      });

      group('workspace members', () {
        test('if workspace in scope', () async {
          final result = await testCommand(
            ['get', '--puby-verbose'],
            entities: {
              'pubspec.yaml': workspacePubspec,
              ...dartProject(workspace: true),
            },
            // Must link for workspace ref to exist
            link: true,
          );
          final stdout = result.stdout;

          expect(result.exitCode, ExitCode.success.code);

          // Pub get should run in the workspace
          expectLine(
            stdout,
            ['Running "dart pub get" in current directory...'],
          );

          // Pub get should NOT run in workspace members
          expectLine(stdout, ['dart_puby_test', 'Skip']);
        });

        test('NOT if workspace out of scope', () async {
          final result = await testCommand(
            ['get'],
            entities: {
              'pubspec.yaml': workspacePubspec,
              ...dartProject(workspace: true),
            },
            workingPath: 'dart_puby_test',
            // Must link for workspace ref to exist
            link: true,
          );
          final stdout = result.stdout;

          expect(result.exitCode, ExitCode.success.code);

          // Pub get should run in the workspace member
          expectLine(
            stdout,
            ['Running "dart pub get" in current directory...'],
          );
        });
      });
    });
  });
}
