import 'dart:convert';
import 'dart:io';

import 'package:pub_semver/pub_semver.dart';
import 'package:puby/command.dart';
import 'package:puby/config.dart';
import 'package:puby/engine.dart';
import 'package:io/ansi.dart';
import 'package:puby/project.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'commands.dart';

const _prunedDirNames = {
  'node_modules',
  'Pods',
  'DerivedData',
  'xcuserdata',
  'ephemeral',
};

class _DiscoveredProject {
  final String absolutePath;
  final String path;
  final Engine engine;
  final Set<String> pubspecDependencies;
  final ProjectType type;
  final String? fvmRoot;
  final bool hasPubyYaml;
  final bool hasLockFile;

  const _DiscoveredProject({
    required this.absolutePath,
    required this.path,
    required this.engine,
    required this.pubspecDependencies,
    required this.type,
    required this.fvmRoot,
    required this.hasPubyYaml,
    required this.hasLockFile,
  });
}

bool _shouldSkipDirectory(String name, {required bool parentHasPubspec}) {
  if (name.startsWith('.')) return true;
  if (parentHasPubspec && (name == 'build' || name == 'lib')) return true;
  if (_prunedDirNames.contains(name)) return true;
  if (name.endsWith('.xcodeproj') ||
      name.endsWith('.xcworkspace') ||
      name.endsWith('.framework') ||
      name.endsWith('.xcframework') ||
      name.endsWith('.app')) {
    return true;
  }
  return false;
}

Set<String>? _parseLockFilePackagesFast(String content) {
  final packages = <String>{};
  var inPackages = false;
  var foundPackages = false;

  for (final rawLine in LineSplitter.split(content)) {
    if (!inPackages) {
      if (rawLine.startsWith('packages:')) {
        if (rawLine.substring('packages:'.length).trim().isNotEmpty) {
          return null;
        }
        inPackages = true;
        foundPackages = true;
      }
      continue;
    }

    if (rawLine.isEmpty) continue;
    final first = rawLine.codeUnitAt(0);
    if (first == 0x23 /* # */) continue;

    // A new top-level key ends the `packages:` section.
    if (first != 0x20 /* space */) {
      break;
    }

    if (rawLine.length > 2 &&
        rawLine.codeUnitAt(1) == 0x20 &&
        rawLine.codeUnitAt(2) != 0x20) {
      if (rawLine.codeUnitAt(2) == 0x23 /* # */) continue;
      final colonIndex = rawLine.indexOf(':', 2);
      if (colonIndex == -1) return null;
      var name = rawLine.substring(2, colonIndex).trim();
      if (name.length >= 2 &&
          ((name.startsWith('"') && name.endsWith('"')) ||
              (name.startsWith("'") && name.endsWith("'")))) {
        name = name.substring(1, name.length - 1);
      }
      packages.add(name);
    } else if (rawLine.length <= 2 || rawLine.codeUnitAt(1) != 0x20) {
      // Unexpected 1-space indentation; fall back to full YAML parsing.
      return null;
    }
  }

  return foundPackages ? packages : null;
}

List<Project> findProjects({Directory? directory}) {
  directory ??= Directory.current;
  final currentDir = p.current;

  // Absolute project path to discovered metadata
  final discovered = <String, _DiscoveredProject>{};

  void walk(Directory dir, {required String? fvmRoot}) {
    final List<FileSystemEntity> entities;
    try {
      entities = dir.listSync(followLinks: false);
    } on FileSystemException {
      return;
    }

    File? pubspecFile;
    var currentFvmRoot = fvmRoot;
    var hasPubyYaml = false;
    var hasLockFile = false;
    final subdirs = <Directory>[];

    for (final entity in entities) {
      if (entity is File) {
        final name = p.basename(entity.path);
        if (name == 'pubspec.yaml') {
          pubspecFile = entity;
        } else if (name == '.fvmrc') {
          currentFvmRoot = dir.path;
        } else if (name == 'puby.yaml') {
          hasPubyYaml = true;
        } else if (name == 'pubspec.lock') {
          hasLockFile = true;
        }
      } else if (entity is Directory) {
        subdirs.add(entity);
      }
    }

    final hasPubspec = pubspecFile != null;
    if (hasPubspec) {
      final absolutePath = dir.path;
      final path = p.relative(absolutePath, from: currentDir);

      try {
        final pubspecContent = pubspecFile.readAsStringSync();
        final pubspecYaml = loadYaml(pubspecContent);
        if (pubspecYaml is! YamlMap || pubspecYaml['name'] is! String) {
          throw const FormatException('Invalid pubspec');
        }

        final dependenciesMap = pubspecYaml['dependencies'] as YamlMap?;
        final devDependenciesMap = pubspecYaml['dev_dependencies'] as YamlMap?;
        final engine = (dependenciesMap?.containsKey('flutter') ?? false)
            ? Engine.flutter
            : Engine.dart;
        final pubspecDependencies = <String>{
          if (dependenciesMap != null) ...dependenciesMap.keys.cast<String>(),
          if (devDependenciesMap != null)
            ...devDependenciesMap.keys.cast<String>(),
        };

        final ProjectType type;
        if (pubspecYaml.containsKey('workspace')) {
          type = ProjectType.workspace;
        } else if (pubspecYaml['resolution'] == 'workspace') {
          type = ProjectType.workspaceMember;
        } else {
          type = ProjectType.standalone;
        }

        discovered[absolutePath] = _DiscoveredProject(
          absolutePath: absolutePath,
          path: path,
          engine: engine,
          pubspecDependencies: pubspecDependencies,
          type: type,
          fvmRoot: currentFvmRoot,
          hasPubyYaml: hasPubyYaml,
          hasLockFile: hasLockFile,
        );
      } catch (e) {
        print(red.wrap('Error parsing pubspec: $path'));
      }
    }

    for (final subdir in subdirs) {
      final name = p.basename(subdir.path);
      if (_shouldSkipDirectory(name, parentHasPubspec: hasPubspec)) continue;
      walk(subdir, fvmRoot: currentFvmRoot);
    }
  }

  walk(directory, fvmRoot: null);

  final lockFileCache = <String, Set<String>>{};
  Set<String> dependenciesFromLockFile(File file) {
    final key = p.normalize(file.path);
    return lockFileCache.putIfAbsent(key, () {
      final lockFileContent = file.readAsStringSync();
      final fast = _parseLockFilePackagesFast(lockFileContent);
      if (fast != null) return fast;
      final packagesMap = loadYaml(lockFileContent)['packages'] as YamlMap?;
      return packagesMap?.keys.cast<String>().toSet() ?? {};
    });
  }

  final projects = <Project>[];
  for (final item in discovered.values) {
    final absolutePath = item.absolutePath;
    final path = item.path;
    final type = item.type;

    final config = item.hasPubyYaml
        ? PubyConfig.fromProjectPath(absolutePath)
        : PubyConfig.empty();

    final splitPath = path.split(Platform.pathSeparator);
    final example = splitPath.last == 'example';
    final hidden = splitPath.any((e) => e.length > 1 && e.startsWith('.'));

    final Set<String> dependencies;
    final bool workspaceInScope;
    if (item.hasLockFile) {
      dependencies =
          dependenciesFromLockFile(File(p.join(absolutePath, 'pubspec.lock')));
      workspaceInScope = false;
    } else if (type == ProjectType.workspaceMember) {
      final workspaceRefParent = p.join(absolutePath, '.dart_tool', 'pub');
      final workspaceRefFile =
          File(p.join(workspaceRefParent, 'workspace_ref.json'));
      if (workspaceRefFile.existsSync()) {
        final workspaceRefContent = workspaceRefFile.readAsStringSync();
        final json = jsonDecode(workspaceRefContent) as Map<String, dynamic>;
        final workspaceRoot = json['workspaceRoot'] as String;
        final absoluteWorkspaceRoot =
            p.normalize(p.join(workspaceRefParent, workspaceRoot));
        final workspaceLockFile =
            File(p.join(absoluteWorkspaceRoot, 'pubspec.lock'));
        if (workspaceLockFile.existsSync()) {
          dependencies = dependenciesFromLockFile(workspaceLockFile);
        } else {
          dependencies = item.pubspecDependencies;
        }
        workspaceInScope = discovered.containsKey(absoluteWorkspaceRoot);
      } else {
        dependencies = item.pubspecDependencies;
        workspaceInScope = false;
      }
    } else {
      dependencies = item.pubspecDependencies;
      workspaceInScope = false;
    }

    final absoluteParentPath = p.dirname(absolutePath);
    final parentType = discovered[absoluteParentPath]?.type;

    projects.add(
      Project(
        engine: item.engine,
        path: path,
        config: config,
        example: example,
        hidden: hidden,
        dependencies: dependencies,
        fvm: item.fvmRoot != null,
        fvmRoot: item.fvmRoot,
        type: type,
        parentType: parentType,
        workspaceInScope: workspaceInScope,
      ),
    );
  }

  return projects;
}

final _flutterVersionCache = <String, Future<Version?>>{};

Version? _readFvmFlutterVersionFromDisk(String fvmRoot) {
  final sdkDir = p.join(fvmRoot, '.fvm', 'flutter_sdk');

  final versionJsonFile = File(
    p.join(sdkDir, 'bin', 'cache', 'flutter.version.json'),
  );
  if (versionJsonFile.existsSync()) {
    try {
      final decoded = jsonDecode(versionJsonFile.readAsStringSync());
      if (decoded is Map) {
        final versionString =
            decoded['flutterVersion'] ?? decoded['frameworkVersion'];
        if (versionString is String) {
          return Version.parse(versionString);
        }
      }
    } catch (_) {}
  }

  final versionFile = File(p.join(sdkDir, 'version'));
  if (versionFile.existsSync()) {
    try {
      return Version.parse(versionFile.readAsStringSync().trim());
    } catch (_) {}
  }

  return null;
}

extension ProjectExtension on Project {
  Engine _resolveEngine(ProjectCommand command) {
    final commandEngine = command.engine;
    final isTestCoverageCommand = command.args.length >= 2 &&
        command.args[0] == 'test' &&
        command.args.contains('--coverage');

    final Engine newEngine;
    final String? message;
    if (commandEngine != null && engine != commandEngine) {
      newEngine = commandEngine;
      message =
          'Overriding engine to "${commandEngine.name}" for "${command.args.first}" command';
    } else if (isTestCoverageCommand && engine != Engine.flutter) {
      newEngine = Engine.flutter;
      message = 'Overriding engine to "flutter" for "test --coverage" command';
    } else {
      newEngine = engine;
      message = null;
    }

    if (message != null && command.verbose && !command.silent) {
      print(yellow.wrap(message));
    }
    return newEngine;
  }

  bool _defaultExclude(Command command) {
    final isPubGet = command.args.length >= 2 &&
        command.args[0] == 'pub' &&
        command.args[1] == 'get';

    final String? dartRunPackage;
    if (command.args.length >= 2 && command.args[0] == 'run') {
      dartRunPackage = command.args[1];
    } else {
      dartRunPackage = null;
    }

    final bool skip;
    final String? message;
    if (hidden) {
      // Skip hidden folders
      message = 'Skipping hidden project: $path';
      skip = true;
    } else if (path.startsWith('build/') || path.contains('/build/')) {
      message = 'Skipping project in build folder: $path';
      skip = true;
    } else if (isPubGet &&
        example &&
        {ProjectType.standalone, ProjectType.workspace}.contains(parentType)) {
      // Skip pub get in example projects since it happens anyways
      // Do not skip if parent is a workspace member
      message = 'Skipping example project: $path';
      skip = true;
    } else if (isPubGet &&
        type == ProjectType.workspaceMember &&
        workspaceInScope) {
      // Skip pub get in workspace members since they resolve with the workspace
      // Unless the workspace is out of scope
      message = 'Skipping workspace member: $path';
      skip = true;
    } else if (dartRunPackage != null &&
        !dependencies.contains(dartRunPackage)) {
      // Skip dart run commands if the project doesn't have the package
      message = 'Skipping project without $dartRunPackage dependency: $path';
      skip = true;
    } else {
      message = null;
      skip = false;
    }

    if (message != null && command.verbose && !command.silent) {
      print(yellow.wrap(message));
    }
    return skip;
  }

  bool _explicitExclude(Command command) {
    final argString = command.args.join(' ');

    final skip = config.excludes.any(argString.startsWith);
    if (skip && command.verbose && !command.silent) {
      print(yellow.wrap('Skipping project with exclusion: $path'));
    }

    return skip;
  }

  Project resolveWithCommand(Command command) {
    final Engine resolvedEngine;
    if (command is ProjectCommand) {
      resolvedEngine = _resolveEngine(command);
    } else {
      resolvedEngine = engine;
    }
    final exclude = _defaultExclude(command) || _explicitExclude(command);

    if (fvm && command.noFvm && !command.silent) {
      print(
        yellow.wrap('Project uses FVM, but FVM support is disabled: $path'),
      );
    }

    return copyWith(
      engine: resolvedEngine,
      exclude: exclude,
      fvm: fvm && !command.noFvm,
    );
  }

  static final _fvmExecutableCache = <String, String?>{};

  String? resolveFvmExecutable() {
    if (!fvm || fvmRoot == null) return null;
    final key = '$fvmRoot\x00${engine.name}';
    return _fvmExecutableCache.putIfAbsent(key, () {
      final binary = Platform.isWindows ? '${engine.name}.bat' : engine.name;
      final candidate = p.join(fvmRoot!, '.fvm', 'flutter_sdk', 'bin', binary);
      return File(candidate).existsSync() ? candidate : null;
    });
  }

  Future<Version?> getFlutterVersionOverride(Command command) {
    if (!fvm || command.noFvm) return Future.value(null);

    final cacheKey = fvmRoot ?? path;
    return _flutterVersionCache.putIfAbsent(cacheKey, () async {
      if (fvmRoot != null) {
        final diskVersion = _readFvmFlutterVersionFromDisk(fvmRoot!);
        if (diskVersion != null) return diskVersion;
      }

      try {
        // TODO: Do this a better way (https://github.com/leoafarias/fvm/issues/710)
        final process = await Process.start(
          'fvm',
          ['flutter', '--version', '--machine'],
          workingDirectory: path,
          runInShell: Platform.isWindows,
        );
        final stdout =
            await process.stdout.map(const Utf8Decoder().convert).map((line) {
          if (Commands.shouldKill(this, command, line)) process.kill();
          return line;
        }).join('\n');

        final versionString =
            RegExp(r'"frameworkVersion": "(.+?)"').firstMatch(stdout)?.group(1);
        if (versionString == null) {
          throw 'Version string is null';
        }
        return Version.parse(versionString);
      } catch (e) {
        print(red.wrap('Unable to determine FVM Flutter version: $path'));
        return null;
      }
    });
  }
}
