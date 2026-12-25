import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:puby/config.dart';
import 'package:puby/engine.dart';
import 'package:meta/meta.dart';

/// Intermediate data used during project resolution
@immutable
class ProjectIntermediate {
  /// The absolute path to the project
  final String absolutePath;

  /// The relative path to the project
  final String path;

  /// The parsed pubspec
  final Pubspec pubspec;

  /// The type of project this is
  final ProjectType type;

  /// Constructor
  const ProjectIntermediate({
    required this.absolutePath,
    required this.path,
    required this.pubspec,
    required this.type,
  });
}

/// A dart project
@immutable
class Project {
  /// The engine this project uses
  final Engine engine;

  /// The relative path to the project
  final String path;

  /// The puby config for this project
  final PubyConfig config;

  /// If this project is an example project
  final bool example;

  /// If this project is in a hidden folder
  final bool hidden;

  /// If this project should be excluded from command execution
  final bool exclude;

  /// All of dependencies for this project including transitive
  final Set<String> dependencies;

  /// If this project is configured with FVM
  final bool fvm;

  /// The directory containing the `.fvmrc` file for this project, if any
  final String? fvmRoot;

  /// The type of project this is
  final ProjectType type;

  /// The parent project's type
  final ProjectType? parentType;

  /// If this project's workspace is in scope
  final bool workspaceInScope;

  /// The arguments to prefix to any commands run in this project
  List<String> get prefixArgs => [
        if (fvm) 'fvm',
        engine.name,
      ];

  /// Create a [Project]
  const Project({
    required this.engine,
    required this.path,
    required this.config,
    required this.example,
    required this.hidden,
    this.exclude = false,
    required this.dependencies,
    required this.fvm,
    this.fvmRoot,
    required this.type,
    this.parentType,
    required this.workspaceInScope,
  });

  /// Create a copy of this [Project] with the specified changes
  Project copyWith({Engine? engine, bool? exclude, bool? fvm}) {
    return Project(
      engine: engine ?? this.engine,
      path: path,
      config: config,
      example: example,
      hidden: hidden,
      exclude: exclude ?? this.exclude,
      dependencies: dependencies,
      fvm: fvm ?? this.fvm,
      fvmRoot: fvmRoot,
      type: type,
      parentType: parentType,
      workspaceInScope: workspaceInScope,
    );
  }
}

/// Types of projects
enum ProjectType {
  /// This is a standalone project
  standalone,

  /// This is a workspace
  workspace,

  /// This is a workspace member
  workspaceMember;
}
