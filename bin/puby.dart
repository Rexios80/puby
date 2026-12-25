import 'dart:async';
import 'dart:io';

import 'package:flutter_tools_task_queue/flutter_tools_task_queue.dart';
import 'package:io/io.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:pub_update_checker/pub_update_checker.dart';
import 'package:puby/command.dart';
import 'package:io/ansi.dart';
import 'package:puby/project.dart';
import 'package:puby/text.dart';
import 'package:puby/time.dart';

import 'commands.dart';
import 'projects.dart';
import 'fvm.dart';

const help = '''
Commands:
  puby [args]            [engine] pub [args]
  puby link              Warm the pub cache and run [engine] pub get --offline
  puby gen               dart run build_runner build --delete-conflicting-outputs
  puby run               dart run
  puby test              [engine] test
  puby clean             flutter clean
  puby mup               [engine] pub upgrade --major-versions
  puby reset             puby clean && puby get
  puby relink            puby clean && puby link
  puby exec [command]    command

Options:
  --no-fvm                Disable FVM support
  --puby-verbose          Show verbose output''';

void main(List<String> arguments) async {
  final showHelp = arguments.isEmpty ||
      arguments.first == '-h' ||
      arguments.first == '--help';

  if (showHelp) {
    print(magenta.wrap(help));
    exit(ExitCode.success.code);
  }

  Version? newVersion;
  unawaited(
    () async {
      try {
        newVersion = await PubUpdateChecker.check();
      } catch (_) {}
    }(),
  );

  print('Finding projects...');
  final projects = findProjects();
  if (projects.isEmpty) {
    print(red.wrap('No projects found in the current directory'));
    exit(ExitCode.usage.code);
  }

  final numProjects = projects.length;
  print(
    green.wrap('Found $numProjects ${pluralize('project', numProjects)}\n'),
  );

  final firstArg = arguments.first;
  final convenienceCommand = Commands.convenience[firstArg];

  final commands = <Command>[];
  if (firstArg == 'exec') {
    commands.add(ProjectCommand(arguments.sublist(1), raw: true));
  } else if (convenienceCommand != null) {
    for (final command in convenienceCommand) {
      command.addArgs(arguments.sublist(1));
      commands.add(command);
    }
  } else {
    commands.add(ProjectCommand(['pub', ...arguments]));
  }

  final needsFvm = projects.any((e) => e.fvm) &&
      commands.any(
        (c) =>
            !c.noFvm &&
            !(c is ProjectCommand && c.raw) &&
            !Commands.isFastClean(c),
      );
  final fvmCheckFuture = needsFvm ? fvmCheck() : null;

  var exitCode = 0;
  for (final command in commands) {
    if (command is ProjectCommand) {
      exitCode |= await runInAllProjects(projects, command);
    } else if (command is GlobalCommand) {
      exitCode |= await command.run(projects: projects);
    }
  }

  if (fvmCheckFuture != null) {
    await fvmCheckFuture;
  }

  if (newVersion != null) {
    print(
      yellow.wrap(
        'There is an update available: $newVersion. Run `dart pub global activate puby` to update.',
      ),
    );
  }

  exit(exitCode);
}

Future<int> runInAllProjects(
  List<Project> projects,
  ProjectCommand command,
) async {
  final stopwatch = Stopwatch()..start();

  final activeProjects = <Project>[];
  for (final project in projects) {
    final resolved = project.resolveWithCommand(command);
    if (!resolved.exclude) {
      activeProjects.add(resolved);
    }
  }

  var exitCode = 0;
  final failures = <String>[];
  final runParallel = command.parallel && activeProjects.length > 1;

  Future<void> run(Project project) async {
    final processExitCode = await command.runInProject(
      project,
      buffered: runParallel && !command.silent,
    );

    if (processExitCode != 0) {
      failures.add(project.path);
    }

    // Combine exit codes
    exitCode |= processExitCode;
  }

  if (runParallel) {
    if (command.silent) {
      print('Running "${command.args.join(' ')}" in parallel...');
    }

    final queue = TaskQueue();
    for (final project in activeProjects) {
      unawaited(queue.add(() => run(project)));
    }
    await queue.tasksComplete;
    if (command.silent) {
      print('');
    }
  } else {
    for (final project in activeProjects) {
      await run(project);
      print('');
    }
  }

  stopwatch.stop();
  final time = stopwatch.prettyPrint();

  if (exitCode != 0) {
    print(red.wrap('One or more commands failed ($time)'));
    print(red.wrap('Failures:'));
    for (final failure in failures) {
      print(red.wrap('  $failure'));
    }
  } else {
    print(green.wrap('All commands succeeded ($time)'));
  }

  print('');

  return exitCode;
}
