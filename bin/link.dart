import 'dart:async';
import 'dart:io';

import 'package:flutter_tools_task_queue/flutter_tools_task_queue.dart';
import 'package:io/ansi.dart';
import 'package:io/io.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:puby/command.dart';
import 'package:puby/engine.dart';
import 'package:puby/project.dart';
import 'package:puby/pub.dart';
import 'package:puby/time.dart';

import 'commands.dart';
import 'projects.dart';
import 'puby.dart';

final _pubCache = SystemCache();

const _flutterPlatformDirs = [
  'android',
  'ios',
  'macos',
  'linux',
  'windows',
  'web',
];

bool _hasPlatformDirs(String dir) {
  for (final platform in _flutterPlatformDirs) {
    if (Directory(p.join(dir, platform)).existsSync()) return true;
  }
  return false;
}

/// Returns true if `flutter pub get` must run for [pkg] to generate
/// platform-specific tooling (apps, modules, or `flutter.generate: true`).
///
/// Pure Dart packages, pure Flutter libraries (no platform dirs), and Flutter
/// plugins (`flutter: plugin:` without `generate: true`) are skipped by
/// `flutter_tools`'s `ensureReadyForPlatformSpecificTooling`, so they can be
/// linked completely in-process.
bool _packageNeedsFlutterTooling(Package pkg) {
  final flutter = pkg.pubspec.fields['flutter'];
  if (flutter is Map) {
    if (flutter['generate'] == true || flutter.containsKey('module')) {
      return true;
    }
    if (flutter.containsKey('plugin')) {
      return false;
    }
  }
  return _hasPlatformDirs(pkg.dir);
}

typedef _DirectFlutterTool = ({
  String dartBin,
  String pkgConfig,
  String snapshot,
  String flutterRoot,
});

_DirectFlutterTool? _resolveDirectFlutterTool(String? flutterRoot) {
  if (flutterRoot == null) return null;
  final dartBin = p.join(
    flutterRoot,
    'bin',
    'cache',
    'dart-sdk',
    'bin',
    Platform.isWindows ? 'dart.exe' : 'dart',
  );
  final snapshot = p.join(
    flutterRoot,
    'bin',
    'cache',
    'flutter_tools.snapshot',
  );
  final stamp = p.join(
    flutterRoot,
    'bin',
    'cache',
    'flutter_tools.stamp',
  );
  final pkgConfig = p.join(
    flutterRoot,
    'packages',
    'flutter_tools',
    '.dart_tool',
    'package_config.json',
  );
  if (File(dartBin).existsSync() &&
      File(snapshot).existsSync() &&
      File(stamp).existsSync() &&
      File(pkgConfig).existsSync()) {
    return (
      dartBin: dartBin,
      pkgConfig: pkgConfig,
      snapshot: snapshot,
      flutterRoot: flutterRoot,
    );
  }
  return null;
}

bool _flutterDartSdkMatchesCurrent(String? flutterRoot) {
  if (flutterRoot == null) return false;
  final versionFile = File(
    p.join(flutterRoot, 'bin', 'cache', 'dart-sdk', 'version'),
  );
  if (!versionFile.existsSync()) return false;
  final flutterDartVersion =
      versionFile.readAsStringSync().trim().split(' ').first;
  final currentDartVersion = Platform.version.split(' ').first;
  return flutterDartVersion == currentDartVersion;
}

Future<int> _runDirectFlutterPubGetOffline({
  required _DirectFlutterTool tool,
  required Project project,
  required List<String> extraArgs,
}) async {
  final stopwatch = Stopwatch()..start();
  final hasExampleFlag =
      extraArgs.contains('--example') || extraArgs.contains('--no-example');
  final processArgs = [
    '--packages=${tool.pkgConfig}',
    tool.snapshot,
    '--no-version-check',
    '--suppress-analytics',
    'pub',
    'get',
    '--offline',
    if (!hasExampleFlag) '--no-example',
    ...extraArgs,
  ];

  final result = await Process.run(
    tool.dartBin,
    processArgs,
    workingDirectory: project.path,
    environment: {
      'FLUTTER_ROOT': tool.flutterRoot,
      'FLUTTER_ALREADY_LOCKED': 'true',
    },
  );
  stopwatch.stop();

  final pathString = project.path == '.' ? 'current directory' : project.path;
  if (result.exitCode == ExitCode.success.code) {
    final argString =
        ['flutter', 'pub', 'get', '--offline', ...extraArgs].join(' ');
    print(
      green.wrap(
        'Ran "$argString" in $pathString (${stopwatch.prettyPrint()})',
      ),
    );
  }
  return result.exitCode;
}

Future<int> linkDependencies({
  required GlobalCommand command,
  required List<Project> projects,
}) async {
  final resolutionStopwatch = Stopwatch()..start();
  print('Resolving all dependencies...');

  final isTestMode = Platform.environment['PUBY_TEST_MODE'] == '1';
  final extraArgs =
      command.args.length > 1 ? command.args.sublist(1) : const <String>[];
  final canLinkInProcess = !isTestMode && extraArgs.isEmpty;
  final flutterSdk = FlutterSdk();
  final flutterRoot = flutterSdk.isAvailable ? flutterSdk.rootDirectory : null;
  final directFlutterTool =
      !isTestMode ? _resolveDirectFlutterTool(flutterRoot) : null;
  final flutterDartMatches =
      !isTestMode && _flutterDartSdkMatchesCurrent(flutterRoot);

  final offlineCommand = ProjectCommand(
    [
      'pub',
      'get',
      '--offline',
      if (!isTestMode &&
          !extraArgs.contains('--example') &&
          !extraArgs.contains('--no-example'))
        '--no-example',
      ...extraArgs,
      if (command.noFvm) '--no-fvm',
      if (command.verbose) '--puby-verbose',
    ],
    parallel: true,
    silent: true,
  );

  final resolutionQueue = TaskQueue<void>();
  final downloadQueue = TaskQueue<DownloadPackageResult?>();
  final offlineQueue = TaskQueue<void>();
  final downloadFutures = <PackageId, Future<DownloadPackageResult?>>{};
  final cachedDirExists = <String, bool>{};
  final postDownloadTasks = <Future<void>>[];
  final offlineTasks = <Future<void>>[];
  final failures = <String>[];
  var exitCode = 0;

  Future<DownloadPackageResult?> ensureDownloaded(PackageId package) {
    return downloadFutures.putIfAbsent(
      package,
      () => downloadQueue.add(() async {
        try {
          final result = await _pubCache.downloadPackage(package);
          if (result.didUpdate) {
            print('Downloaded ${package.name} ${package.version}');
          }
          return result;
        } catch (e) {
          print(
            red.wrap('Failed to download ${package.name} ${package.version}'),
          );
          print(red.wrap(e.toString()));
          return null;
        }
      }),
    );
  }

  bool isUpToDateInCache(String projectPath, {required bool isFlutter}) {
    try {
      final upToDate = Entrypoint.isResolutionUpToDate(
        projectPath,
        _pubCache,
        updateOutOfDateTimestamps: false,
      );
      if (upToDate == null) return false;
      final (packageConfig, rootDir) = upToDate;
      if (isFlutter) {
        if (!flutterSdk.isAvailable) return false;
        final versionFile = File(p.join(rootDir, '.dart_tool', 'version'));
        if (!versionFile.existsSync() ||
            versionFile.readAsStringSync().trim() !=
                flutterSdk.version.toString()) {
          return false;
        }
        if (File(p.join(rootDir, '.flutter-plugins-dependencies'))
            .existsSync()) {
          return false;
        }
      }
      for (final pkg in packageConfig.packages) {
        final pkgDir = p.normalize(
          p.join(rootDir, '.dart_tool', pkg.rootUri.toFilePath()),
        );
        final exists = cachedDirExists.putIfAbsent(
          pkgDir,
          () => Directory(pkgDir).existsSync(),
        );
        if (!exists) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void scheduleOfflinePubGet(Project resolved) {
    final offlineArgString = offlineCommand.args.join(' ');
    if (resolved.config.excludes.any(offlineArgString.startsWith)) return;

    offlineTasks.add(
      offlineQueue.add(() async {
        final int projectExitCode;
        if (!resolved.fvm &&
            resolved.engine == Engine.flutter &&
            directFlutterTool != null) {
          projectExitCode = await _runDirectFlutterPubGetOffline(
            tool: directFlutterTool,
            project: resolved,
            extraArgs: extraArgs,
          );
        } else {
          projectExitCode = await offlineCommand.runInProject(resolved);
        }

        if (projectExitCode != 0) {
          failures.add(resolved.path);
          exitCode |= projectExitCode;
        }
      }),
    );
  }

  for (final project in projects) {
    // Skip workspace members (the workspace will resolve them)
    if (project.type == ProjectType.workspaceMember &&
        project.workspaceInScope) {
      if (command.verbose) {
        print(yellow.wrap('Skipping workspace member: ${project.path}'));
      }
      continue;
    }

    unawaited(
      resolutionQueue.add(() async {
        final resolved = project.resolveWithCommand(command);
        if (resolved.exclude) return;

        // Tests set this to exercise project selection without the pub solver.
        // Resolution and downloads talk to pub.dev and dominate test time.
        if (isTestMode) {
          await resolved.getFlutterVersionOverride(command);
          print('Resolved dependencies for ${resolved.path}');
          return;
        }

        final flutterVersionOverride =
            await resolved.getFlutterVersionOverride(command);

        var workspaceUsesFlutter = resolved.engine == Engine.flutter;
        try {
          final entry = Entrypoint(resolved.path, _pubCache);
          final workspacePackages = entry.workspaceRoot.transitiveWorkspace;
          workspaceUsesFlutter = workspacePackages
              .any((pkg) => pkg.dependencies.containsKey('flutter'));
          final canLinkFlutterInProcess = !resolved.fvm &&
              flutterSdk.isAvailable &&
              !workspacePackages.any(_packageNeedsFlutterTooling);
          final linkInProcess = canLinkInProcess &&
              !resolved.fvm &&
              (!workspaceUsesFlutter || canLinkFlutterInProcess);

          if (linkInProcess &&
              isUpToDateInCache(
                resolved.path,
                isFlutter: workspaceUsesFlutter,
              )) {
            print('Resolved dependencies for ${resolved.path}');
            return;
          }

          LockFile existingLockFile;
          try {
            existingLockFile = entry.lockFile;
          } catch (_) {
            existingLockFile = LockFile.empty();
          }

          final result = await resolveVersions(
            SolveType.get,
            _pubCache,
            entry.workspaceRoot,
            lockFile: existingLockFile,
            sdkOverrides: {
              if (flutterVersionOverride != null)
                'flutter': flutterVersionOverride,
            },
          );
          print('Resolved dependencies for ${resolved.path}');

          // Start downloading immediately while other projects are still resolving
          final packageFutures = <Future<PackageId?>>[
            for (final package in result.packages)
              if (package.description.description.source is CachedSource)
                () async {
                  final download = await ensureDownloaded(package);
                  return download?.packageId;
                }()
              else
                Future.value(package),
          ];

          postDownloadTasks.add(
            () async {
              final ids = await Future.wait(packageFutures);
              final allDownloaded = !ids.any((id) => id == null);
              if (linkInProcess && allDownloaded) {
                try {
                  await _writeInProcessResolution(
                    entry: entry,
                    result: result,
                    resolvedPackageIds: ids.cast<PackageId>(),
                    flutterVersion: workspaceUsesFlutter
                        ? flutterSdk.version?.toString()
                        : null,
                  );
                  return;
                } catch (_) {
                  // Fall through to `pub get --offline` for this project.
                }
              } else if (!resolved.fvm && allDownloaded) {
                // Pre-write pubspec.lock so `flutter pub get --offline` skips solving.
                try {
                  _writeLockFile(
                    entry: entry,
                    result: result,
                    resolvedPackageIds: ids.cast<PackageId>(),
                  );
                } catch (_) {}
              }

              scheduleOfflinePubGet(resolved);
            }(),
          );
        } catch (e) {
          print(
            red.wrap('Failed to resolve dependencies for ${resolved.path}'),
          );
          print(red.wrap(e.toString()));

          final canSkipOfflineRetry = !resolved.fvm &&
              (e is SolveFailure || e is DataException) &&
              (!workspaceUsesFlutter || flutterDartMatches);
          if (canSkipOfflineRetry) {
            failures.add(resolved.path);
            exitCode |= ExitCode.unavailable.code;
          } else {
            scheduleOfflinePubGet(resolved);
          }
        }
      }),
    );
  }
  await resolutionQueue.tasksComplete;
  resolutionStopwatch.stop();
  print(
    green.wrap(
      'Resolved all dependencies in ${resolutionStopwatch.prettyPrint()}',
    ),
  );

  if (isTestMode) {
    final testOfflineCommand = ProjectCommand(
      [
        'pub',
        'get',
        '--offline',
        ...extraArgs,
        if (command.noFvm) '--no-fvm',
        if (command.verbose) '--puby-verbose',
      ],
      parallel: true,
      silent: true,
    );
    return runInAllProjects(projects, testOfflineCommand);
  }

  final downloadStopwatch = Stopwatch()..start();
  await downloadQueue.tasksComplete;
  if (postDownloadTasks.isNotEmpty) {
    await Future.wait(postDownloadTasks);
  }
  downloadStopwatch.stop();
  print(
    green.wrap(
      'Downloaded all packages in ${downloadStopwatch.prettyPrint()}\n',
    ),
  );

  if (offlineTasks.isNotEmpty) {
    final offlineStopwatch = Stopwatch()..start();
    await Future.wait(offlineTasks);
    offlineStopwatch.stop();
    final time = offlineStopwatch.prettyPrint();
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
  } else if (exitCode != 0) {
    print(red.wrap('One or more commands failed'));
    print(red.wrap('Failures:'));
    for (final failure in failures) {
      print(red.wrap('  $failure'));
    }
    print('');
  }

  return exitCode;
}

void _writeLockFile({
  required Entrypoint entry,
  required SolveResult result,
  required List<PackageId> resolvedPackageIds,
}) {
  final root = entry.workspaceRoot;
  final overridden = root.allOverridesInWorkspace.keys.toSet();
  final sdkConstraints = <String, VersionConstraint>{};
  for (final pubspec in result.pubspecs.values) {
    if (overridden.contains(pubspec.name)) continue;
    pubspec.sdkConstraints.forEach((identifier, constraint) {
      sdkConstraints[identifier] = constraint.effectiveConstraint.intersect(
        sdkConstraints[identifier] ?? VersionConstraint.any,
      );
    });
  }

  final newLockFile = LockFile(
    resolvedPackageIds,
    sdkConstraints: {
      for (final MapEntry(:key, :value) in sdkConstraints.entries)
        key: SdkConstraint(value),
    },
    mainDependencies: root.dependencies.keys.toSet(),
    devDependencies: root.devDependencies.keys.toSet(),
    overriddenDependencies: overridden,
  );

  final resolutionDeps = [
    for (final package in root.transitiveWorkspace) ...[
      package.pubspecPath,
      package.pubspecOverridesPath,
    ],
  ];
  newLockFile.writeToFile(
    entry.lockFilePath,
    _pubCache,
    dependencies: resolutionDeps,
  );
}

Future<void> _writeInProcessResolution({
  required Entrypoint entry,
  required SolveResult result,
  required List<PackageId> resolvedPackageIds,
  required String? flutterVersion,
}) async {
  _writeLockFile(
    entry: entry,
    result: result,
    resolvedPackageIds: resolvedPackageIds,
  );

  final root = entry.workspaceRoot;
  for (final package in root.transitiveWorkspace) {
    if (package == root) continue;
    final strayLock = File(p.join(package.dir, 'pubspec.lock'));
    if (strayLock.existsSync()) strayLock.deleteSync();
    final strayConfig =
        File(p.join(package.dir, '.dart_tool', 'package_config.json'));
    if (strayConfig.existsSync()) strayConfig.deleteSync();
  }

  for (final id in resolvedPackageIds) {
    final pubspec = result.pubspecs[id.name];
    if (pubspec != null) {
      _pubCache.cachedPubspecs.putIfAbsent(id, () => pubspec);
    }
  }

  await Entrypoint(root.dir, _pubCache).writePackageConfigFiles();

  if (flutterVersion != null) {
    final versionFile = File(p.join(root.dir, '.dart_tool', 'version'));
    if (!versionFile.existsSync() ||
        versionFile.readAsStringSync() != flutterVersion) {
      versionFile.writeAsStringSync(flutterVersion);
    }
  }
}
