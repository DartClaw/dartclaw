import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show WriteLine, configuredProjectDirectories;

import '../config_loader.dart';
import 'earlier_version_skills.dart';

typedef WorkflowCleanupExitFn = void Function(int code);

class WorkflowCleanupSkillsCommand extends Command<void> {
  final DartclawConfig? _config;
  final WriteLine _writeLine;
  final WorkflowCleanupExitFn _exitFn;
  final String _currentDirectory;

  new({DartclawConfig? config, WriteLine? writeLine, WorkflowCleanupExitFn? exitFn, String? currentDirectory})
    : _config = config,
      _writeLine = writeLine ?? stdout.writeln,
      _exitFn = exitFn ?? exit,
      _currentDirectory = currentDirectory ?? Directory.current.path {
    argParser
      ..addMultiOption(
        'workspace',
        valueHelp: 'path',
        help: 'Additional workspace or worktree path to clean. May be repeated.',
      )
      ..addFlag('include-cwd', negatable: false, help: 'Also clean the current working directory.');
  }

  @override
  String get name => 'cleanup-skills';

  @override
  String get description =>
      'Remove the skill copies and links DartClaw 0.31 and earlier left in the data directory and project workspaces';

  @override
  Future<void> run() async {
    final config = _config ?? loadCliConfig(configPath: globalResults?['config'] as String?);
    for (final warning in config.warnings) {
      _writeLine('WARNING: $warning');
    }

    final dataDir = _normalizePath(config.server.dataDir);
    final workspaces = _workspaces(config);

    var cleaned = 0;
    var unchanged = 0;
    var skipped = 0;
    for (final target in {dataDir, ...workspaces.toList()..sort()}) {
      final isWorkspace = workspaces.contains(target);
      if (!Directory(target).existsSync()) {
        skipped++;
        _writeLine('Skipped missing ${isWorkspace ? 'workspace' : 'data directory'}: $target');
        continue;
      }
      var removed = target == dataDir && removeDataDirSkills(target);
      if (isWorkspace && await removeWorkspaceSkills(target)) removed = true;
      if (removed) {
        cleaned++;
        _writeLine('Cleaned workflow skill ${isWorkspace ? 'links' : 'copies'}: $target');
      } else {
        unchanged++;
        _writeLine('Checked, nothing removed: $target');
      }
    }

    _writeLine('Workflow skill cleanup complete: $cleaned cleaned, $unchanged unchanged, $skipped skipped.');
    _exitFn(0);
  }

  Set<String> _workspaces(DartclawConfig config) {
    final targets = <String>{};
    for (final path in configuredProjectDirectories(config)) {
      targets.add(_normalizePath(path));
    }
    for (final path in argResults!['workspace'] as List<String>) {
      final trimmed = path.trim();
      if (trimmed.isNotEmpty) targets.add(_normalizePath(trimmed));
    }
    if (argResults!['include-cwd'] as bool || (targets.isEmpty && config.projects.definitions.isEmpty)) {
      targets.add(_normalizePath(_currentDirectory));
    }
    for (final definition in config.agent.definitions) {
      if (definition.workspace case final workspace?) targets.add(_normalizePath(workspace.directory));
    }
    return targets;
  }
}

String _normalizePath(String path) => p.normalize(p.absolute(path));
