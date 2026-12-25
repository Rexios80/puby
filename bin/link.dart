import 'dart:async';
import 'dart:io';

import 'package:flutter_tools_task_queue/flutter_tools_task_queue.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:puby/command.dart';
import 'package:io/ansi.dart';
import 'package:puby/engine.dart';
import 'package:puby/project.dart';
import 'package:puby/pub.dart';
import 'package:puby/time.dart';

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

bool _pubspecNeedsFlutterTooling(Map<dynamic, dynamic> fields) {
  final flutter = fields['flutter'];
  if (flutter is! Map) return false;
  return flutter['generate'] == true || flutter.containsKey('plugin');
}

bool _hasPlatformDirs(String dir) {
  for (final platform in _flutterPlatformDirs) {
    if (Directory(p.join(dir, platform)).existsSync()) return true;
  }
  return false;
}

bool _hasPluginDependency(SolveResult result) {
  for (final pubspec in result.pubspecs.values) {
    final flutter = pubspec.fields['flutter'];
    if (flutter is Map && flutter.containsKey('plugin')) {
      return true;
    }
  }
  return false;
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

  final resolutionQueue = TaskQueue<void>();
  final downloadQueue = TaskQueue<DownloadPackageResult?>();
  final downloadFutures = <PackageId, Future<DownloadPackageResult?>>{};
  final cachedDirExists = <String, bool>{};
  final linkedInProcessPaths = <String>{};
  final postDownloadTasks = <Future<void>>[];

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

        final isPureDart = !resolved.fvm && resolved.engine == Engine.dart;
        if (canLinkInProcess &&
            isPureDart &&
            resolved.type != ProjectType.workspace &&
            isUpToDateInCache(resolved.path, isFlutter: false)) {
          linkedInProcessPaths.add(resolved.path);
          print('Resolved dependencies for ${resolved.path}');
          return;
        }

        final flutterVersionOverride =
            await resolved.getFlutterVersionOverride(command);

        final entry = Entrypoint(resolved.path, _pubCache);
        final workspacePackages = entry.workspaceRoot.transitiveWorkspace;
        final workspaceUsesFlutter = workspacePackages
            .any((pkg) => pkg.dependencies.containsKey('flutter'));
        final canLinkFlutterInProcess = !resolved.fvm &&
            flutterSdk.isAvailable &&
            !workspacePackages.any(
              (pkg) =>
                  _hasPlatformDirs(pkg.dir) ||
                  _pubspecNeedsFlutterTooling(pkg.pubspec.fields),
            );
        final linkInProcess = canLinkInProcess &&
            !resolved.fvm &&
            (!workspaceUsesFlutter || canLinkFlutterInProcess);

        if (linkInProcess &&
            isUpToDateInCache(
              resolved.path,
              isFlutter: workspaceUsesFlutter,
            )) {
          linkedInProcessPaths.add(resolved.path);
          print('Resolved dependencies for ${resolved.path}');
          return;
        }

        LockFile existingLockFile;
        try {
          existingLockFile = entry.lockFile;
        } catch (_) {
          existingLockFile = LockFile.empty();
        }

        try {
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
                ensureDownloaded(package).then((r) => r?.packageId)
              else
                Future.value(package),
          ];

          final canWriteInProcess = linkInProcess &&
              (!workspaceUsesFlutter || !_hasPluginDependency(result));

          if (canWriteInProcess) {
            postDownloadTasks.add(
              Future.wait(packageFutures).then((ids) async {
                if (ids.any((id) => id == null)) return;
                try {
                  await _writeInProcessResolution(
                    entry: entry,
                    result: result,
                    resolvedPackageIds: ids.cast<PackageId>(),
                    flutterVersion: workspaceUsesFlutter
                        ? flutterSdk.version?.toString()
                        : null,
                  );
                  linkedInProcessPaths.add(resolved.path);
                } catch (_) {
                  // Fall back to `pub get --offline` for this project.
                }
              }),
            );
          }
        } catch (e) {
          print(
            red.wrap('Failed to resolve dependencies for ${resolved.path}'),
          );
          print(red.wrap(e.toString()));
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

  final remainingProjects = projects
      .where((project) => !linkedInProcessPaths.contains(project.path))
      .toList();

  final hasRemainingNonWorkspaceMembers = remainingProjects.any(
    (project) => !(project.type == ProjectType.workspaceMember &&
        project.workspaceInScope),
  );

  if (remainingProjects.isEmpty ||
      (linkedInProcessPaths.isNotEmpty && !hasRemainingNonWorkspaceMembers)) {
    return 0;
  }

  final offlineCommand = ProjectCommand(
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
  return runInAllProjects(remainingProjects, offlineCommand);
}

Future<void> _writeInProcessResolution({
  required Entrypoint entry,
  required SolveResult result,
  required List<PackageId> resolvedPackageIds,
  required String? flutterVersion,
}) async {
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

  for (final package in root.transitiveWorkspace) {
    if (package == root) continue;
    final strayLock = File(p.join(package.dir, 'pubspec.lock'));
    if (strayLock.existsSync()) strayLock.deleteSync();
    final strayConfig =
        File(p.join(package.dir, '.dart_tool', 'package_config.json'));
    if (strayConfig.existsSync()) strayConfig.deleteSync();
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
