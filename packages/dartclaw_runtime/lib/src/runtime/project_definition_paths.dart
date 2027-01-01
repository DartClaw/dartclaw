import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;

import '../task/host_worktree_git.dart' show resolveHostGitCommonDir;
import '../task/worktree_manager.dart' show WorktreeException;

String configuredProjectDirectory(DartclawConfig config, ProjectDefinition definition) {
  return definition.localPath ?? p.join(config.projectsClonesDir, definition.id);
}

List<String> configuredProjectDirectories(DartclawConfig config) {
  return config.projects.definitions.values
      .map((definition) => configuredProjectDirectory(config, definition))
      .toList();
}

/// The git common dir of the project checkout at [projectDir], or null when it is no git repository.
///
/// Git reads [projectDir]'s own `.git`, so pass only a host-owned checkout, never a task worktree or agent workspace.
Future<String?> projectGitCommonDir(String projectDir) async {
  if (!Directory(projectDir).existsSync()) return null;
  try {
    return await resolveHostGitCommonDir(projectDir);
  } on WorktreeException {
    return null;
  }
}
