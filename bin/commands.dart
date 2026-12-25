import 'dart:convert';
import 'dart:io';

import 'package:io/io.dart';
import 'package:path/path.dart' as p;
import 'package:puby/command.dart';
import 'package:io/ansi.dart';
import 'package:puby/engine.dart';
import 'package:puby/project.dart';
import 'package:puby/time.dart';

import 'link.dart';
import 'projects.dart';

abstract class Commands {
  static final _fvmVersionNotInstalledRegex =
      RegExp(r'Flutter SDK: (.+?) is not installed\.');

  static final clean = ProjectCommand(
    ['clean'],
    parallel: true,
    silent: true,
    engine: Engine.flutter,
  );
  static final link = GlobalCommand(
    ['link'],
    (command, projects) =>
        linkDependencies(command: command, projects: projects),
  );
  static final pubGetOffline = ProjectCommand(
    ['pub', 'get', '--offline'],
    parallel: true,
    silent: true,
  );

  static final convenience = <String, List<Command>>{
    'gen': [
      ProjectCommand(
        [
          'run',
          'build_runner',
          'build',
          '--delete-conflicting-outputs',
        ],
        engine: Engine.dart,
      ),
    ],
    'run': [
      ProjectCommand(['run'], engine: Engine.dart),
    ],
    'test': [
      ProjectCommand(['test']),
    ],
    'clean': [
      clean,
    ],
    'mup': [
      ProjectCommand(['pub', 'upgrade', '--major-versions']),
    ],
    'reset': [
      clean,
      ProjectCommand(['pub', 'get']),
    ],
    'link': [
      link,
    ],
    'relink': [
      clean,
      link,
    ],
  };

  /// Check if we should continue after this line is received
  static bool shouldKill(
    Project project,
    Command command,
    String line, {
    void Function(String)? log,
  }) {
    if (project.fvm) {
      final flutterVersionNotInstalledMatch =
          _fvmVersionNotInstalledRegex.firstMatch(line);
      if (flutterVersionNotInstalledMatch != null) {
        // FVM will ask for input from the user, kill the process to avoid
        // hanging
        if (!command.silent) {
          final version =
              flutterVersionNotInstalledMatch[1]?.split(' ').last.toLowerCase();
          final message = red.wrap('Run `fvm install $version` first');
          if (message != null) {
            if (log != null) {
              log('$message\n');
            } else {
              print(message);
            }
          }
        }
        return true;
      }
    }
    return false;
  }
}

const _cleanDirectories = [
  'build',
  '.dart_tool',
  '.android',
  '.ios',
  'ios/Flutter/ephemeral',
  'ios/Flutter/App.framework',
  'ios/Flutter/Flutter.framework',
  'linux/flutter/ephemeral',
  'macos/Flutter/ephemeral',
  'windows/flutter/ephemeral',
];

const _cleanFiles = [
  'ios/Flutter/Generated.xcconfig',
  'ios/Flutter/flutter_export_environment.sh',
  'ios/Flutter/Flutter.podspec',
  '.flutter-plugins-dependencies',
  '.flutter-plugins',
];

Future<void> _cleanProjectFast(String projectPath) async {
  final deletions = <Future<void>>[];

  for (final rel in _cleanDirectories) {
    final dir = Directory(p.join(projectPath, rel));
    if (dir.existsSync()) {
      deletions.add(
        dir.delete(recursive: true).then((_) {}, onError: (_) {}),
      );
    }
  }

  for (final rel in _cleanFiles) {
    final file = File(p.join(projectPath, rel));
    if (file.existsSync()) {
      deletions.add(
        file.delete().then((_) {}, onError: (_) {}),
      );
    }
  }

  if (deletions.isNotEmpty) {
    await Future.wait(deletions);
  }
}

extension ProjectCommandExtension on ProjectCommand {
  Future<int> runInProject(
    Project project, {
    bool preResolved = false,
    bool buffered = false,
  }) async {
    final stopwatch = Stopwatch()..start();

    final resolved = preResolved ? project : project.resolveWithCommand(this);
    if (resolved.exclude) return 0;

    final finalArgs = [
      if (!raw) ...resolved.prefixArgs,
      ...args,
    ];

    final argString = finalArgs.join(' ');
    final pathString =
        resolved.path == '.' ? 'current directory' : resolved.path;

    // Fast native path for default `puby clean` (no extra flutter clean flags).
    if (!raw &&
        identical(this, Commands.clean) &&
        args.length == 1 &&
        args.first == 'clean') {
      await _cleanProjectFast(resolved.path);
      stopwatch.stop();
      print(
        green.wrap(
          'Ran "$argString" in $pathString (${stopwatch.prettyPrint()})',
        ),
      );
      return ExitCode.success.code;
    }

    final stdoutBuffer = buffered ? StringBuffer() : null;
    final stderrBuffer = buffered ? StringBuffer() : null;

    if (!silent) {
      final header = green.wrap('Running "$argString" in $pathString...');
      if (header != null) {
        if (stdoutBuffer != null) {
          stdoutBuffer.writeln(header);
        } else {
          print(header);
        }
      }
    }

    final directFvmExecutable = !raw ? resolved.resolveFvmExecutable() : null;
    final executable = directFvmExecutable ?? finalArgs.first;
    final processArgs =
        directFvmExecutable != null ? args : finalArgs.sublist(1);

    final process = await Process.start(
      executable,
      processArgs,
      workingDirectory: resolved.path,
      runInShell: raw || Platform.isWindows,
    );

    // Piping directly to stdout and stderr can cause unexpected behavior
    var killed = false;
    final stdoutFuture = process.stdout
        .takeWhile((_) => !killed)
        .transform(utf8.decoder)
        .listen((line) {
      if (!silent) {
        if (stdoutBuffer != null) {
          stdoutBuffer.write(line);
        } else {
          stdout.write(line);
        }
      }
      if (!raw &&
          Commands.shouldKill(
            resolved,
            this,
            line,
            log: stdoutBuffer?.write,
          )) {
        killed = process.kill();
      }
    }).asFuture();
    final stderrFuture = process.stderr
        .takeWhile((_) => !killed)
        .transform(utf8.decoder)
        .listen((line) {
      if (!silent) {
        final wrapped = red.wrap(line) ?? line;
        if (stderrBuffer != null) {
          stderrBuffer.write(wrapped);
        } else {
          stderr.write(wrapped);
        }
      }
    }).asFuture();

    final exitCode = await process.exitCode;

    if (!killed) {
      // If we do not wait for these streams to finish, output could end up
      // out of order
      // Do not wait if the process was killed since the streams won't output,
      // and these futures do not complete in some cases
      await Future.wait([stdoutFuture, stderrFuture]);
    }

    stopwatch.stop();

    if (buffered) {
      if (stdoutBuffer != null && stdoutBuffer.isNotEmpty) {
        stdout.write(stdoutBuffer.toString());
      }
      if (stderrBuffer != null && stderrBuffer.isNotEmpty) {
        stderr.write(stderrBuffer.toString());
      }
    }

    // Skip error handling if the command was successful or this is a raw command
    if (raw || exitCode == ExitCode.success.code) {
      print(
        green.wrap(
          'Ran "$argString" in $pathString (${stopwatch.prettyPrint()})',
        ),
      );
    } else if (exitCode == ExitCode.usage.code) {
      // Do not attempt to run in other projects if the command is unknown
      print(red.wrap('Unknown command. Exiting...'));
      exit(exitCode);
    }

    if (buffered) {
      print('');
    }

    return exitCode;
  }
}
