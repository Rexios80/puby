import 'dart:convert';
import 'dart:io';

import 'package:io/io.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('puby link', () {
    test('works', () async {
      final result = await testCommand(['link']);
      final stdout = result.stdout;

      expect(result.exitCode, ExitCode.success.code);

      // dart
      expectLine(stdout, ['dart_puby_test', 'Resolved dependencies for']);
      expectLine(stdout, ['dart_puby_test', 'dart pub get --offline']);
      // The pub get should NOT run in the example app
      expectLine(
        stdout,
        [path.join('dart_puby_test', 'example'), 'dart pub get --offline'],
        matches: false,
      );

      // flutter
      expectLine(stdout, ['flutter_puby_test', 'Resolved dependencies for']);
      expectLine(stdout, ['flutter_puby_test', 'flutter pub get --offline']);
      // The link should run in the example app
      expectLine(
        stdout,
        [
          path.join('flutter_puby_test', 'example'),
          'Resolved dependencies for',
        ],
      );
      // The pub get should NOT run in the example app
      expectLine(
        stdout,
        [
          path.join('flutter_puby_test', 'example'),
          'flutter pub get --offline',
        ],
        matches: false,
      );

      // fvm
      expectLine(stdout, ['fvm_puby_test', 'Resolved dependencies for']);
      expectLine(stdout, ['fvm_puby_test', 'fvm flutter pub get --offline']);
      // Ensure the correct flutter version was used
      expect(
        File(
          path.join(
            result.testDirectory,
            'fvm_puby_test',
            '.dart_tool',
            'version',
          ),
        ).readAsStringSync(),
        '3.24.0',
      );
    });

    test('skips workspace members', () async {
      final result = await testCommand(
        ['link', '--puby-verbose'],
        entities: {
          'pubspec.yaml': workspacePubspec,
          ...dartProject(workspace: true),
        },
        // Must link for workspace ref to exist
        link: true,
      );
      final stdout = result.stdout;

      expect(result.exitCode, ExitCode.success.code);

      expectLine(stdout, ['Resolved dependencies for .']);
      expectLine(stdout, ['dart_puby_test', 'Skip']);
      expect(
        stdout,
        isNot(contains('Resolved dependencies for dart_puby_test\n')),
      );
    });

    test('does not skip workspace members if workspace out of scope', () async {
      final result = await testCommand(
        ['link'],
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

      expectLine(stdout, ['Resolved dependencies for .']);
    });

    test(
      'links a hosted Dart package in-process, reuses cache when warm, and relinks',
      () async {
        final result = await testCommand(
          ['link'],
          entities: dartProject(
            includeExample: false,
            dependencies: {'meta: ^1.0.0'},
          ),
          fakeCommands: false,
        );

        expect(
          result.exitCode,
          ExitCode.success.code,
          reason: '${result.stdout}\n${result.stderr}',
        );
        expectLine(result.stdout, [
          'dart_puby_test',
          'Resolved dependencies for',
        ]);
        expect(
          result.stdout,
          isNot(contains('Failed to resolve dependencies')),
        );
        // Pure Dart packages link in-process without spawning `pub get --offline`
        expectLine(
          result.stdout,
          ['dart pub get --offline'],
          matches: false,
        );

        final projectDir = path.join(result.testDirectory, 'dart_puby_test');
        final lockFile = File(path.join(projectDir, 'pubspec.lock'));
        final packageConfigFile =
            File(path.join(projectDir, '.dart_tool', 'package_config.json'));
        final packageGraphFile =
            File(path.join(projectDir, '.dart_tool', 'package_graph.json'));

        expect(lockFile.readAsStringSync(), contains('meta:'));
        final packageConfig = jsonDecode(packageConfigFile.readAsStringSync())
            as Map<String, dynamic>;
        final packageNames = (packageConfig['packages'] as List<dynamic>)
            .cast<Map<String, dynamic>>()
            .map((e) => e['name'])
            .toSet();
        expect(packageNames, containsAll(['dart_puby_test', 'meta']));
        expect(packageGraphFile.existsSync(), isTrue);

        // Warm re-link takes the up-to-date fast path
        final warm = await testCommand(
          ['link'],
          existingDirectory: result.testDirectory,
          fakeCommands: false,
        );
        expect(warm.exitCode, ExitCode.success.code);
        expectLine(
            warm.stdout, ['dart_puby_test', 'Resolved dependencies for']);
        expectLine(warm.stdout, ['dart pub get --offline'], matches: false);

        // Relink cleans .dart_tool and regenerates package config
        final relink = await testCommand(
          ['relink'],
          existingDirectory: result.testDirectory,
          fakeCommands: false,
        );
        expect(relink.exitCode, ExitCode.success.code);
        expect(packageConfigFile.existsSync(), isTrue);
        expect(lockFile.readAsStringSync(), contains('meta:'));
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'links a Dart workspace in-process and cleans stray member files',
      () async {
        final result = await testCommand(
          ['link'],
          entities: {
            'pubspec.yaml': workspacePubspec,
            ...dartProject(
              includeExample: false,
              workspace: true,
              dependencies: {'meta: ^1.0.0'},
              extraFiles: {
                'pubspec.lock': lockFile(const {'stale_dep'}),
                '.dart_tool/package_config.json': '{}',
              },
            ),
          },
          fakeCommands: false,
        );

        expect(
          result.exitCode,
          ExitCode.success.code,
          reason: '${result.stdout}\n${result.stderr}',
        );
        expectLine(result.stdout, ['dart pub get --offline'], matches: false);

        final rootDir = result.testDirectory;
        final memberDir = path.join(rootDir, 'dart_puby_test');

        expect(
          File(path.join(rootDir, 'pubspec.lock')).readAsStringSync(),
          contains('meta:'),
        );
        expect(
          File(path.join(rootDir, '.dart_tool', 'package_config.json'))
              .existsSync(),
          isTrue,
        );
        expect(
          File(path.join(memberDir, '.dart_tool', 'pub', 'workspace_ref.json'))
              .existsSync(),
          isTrue,
        );
        expect(
            File(path.join(memberDir, 'pubspec.lock')).existsSync(), isFalse);
        expect(
          File(path.join(memberDir, '.dart_tool', 'package_config.json'))
              .existsSync(),
          isFalse,
        );
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );
  });
}
