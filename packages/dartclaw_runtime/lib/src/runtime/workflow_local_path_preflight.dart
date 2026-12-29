import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show WorkflowStartPreconditionException;
import 'package:logging/logging.dart';

final _log = Logger('WorkflowLocalPathPreflight');

/// Refuses a run on a local-path [project] whose checkout is not safe to work in.
Future<void> ensureWorkflowProjectReady({
  required Project project,
  required bool allowDirty,
  bool hasExplicitBranch = false,
}) async {
  if (project.id == '_local' || project.remoteUrl.isNotEmpty) {
    return;
  }

  await ensureWorkflowLocalPathProjectReady(
    projectId: project.id,
    localPath: project.localPath,
    configuredBranch: project.defaultBranch,
    allowDirty: allowDirty,
    hasExplicitBranch: hasExplicitBranch,
  );
}

Future<void> ensureWorkflowLocalPathProjectReady({
  required String projectId,
  required String localPath,
  required String configuredBranch,
  required bool allowDirty,
  bool hasExplicitBranch = false,
}) async {
  final status = await runGit(const ['status', '--porcelain=v2', '--branch'], workingDirectory: localPath);
  if (status.exitCode != 0) {
    final stderr = (status.stderr as String).trim();
    throw WorkflowStartPreconditionException(
      'Failed to inspect local-path project "$projectId": ${stderr.isEmpty ? "git status failed" : stderr}',
    );
  }

  final parsed = _parseStatus(status.stdout as String);
  final branchMismatch = configuredBranch.isNotEmpty
      ? parsed.observedBranch != configuredBranch
      : (!hasExplicitBranch && parsed.observedBranch == '(detached)');
  final dirty = parsed.dirtyPathCount > 0;
  if (branchMismatch || dirty) {
    final branchExpectation = configuredBranch.isEmpty ? 'an attached branch' : '"$configuredBranch"';
    final message =
        'Local-path project "$projectId" is not safe to mutate: observed branch '
        '"${parsed.observedBranch}", expected $branchExpectation, dirty path count ${parsed.dirtyPathCount}.';
    if (!allowDirty) {
      throw WorkflowStartPreconditionException('$message Re-run with --allow-dirty-localpath to override.');
    }
    _log.warning('$message Proceeding because --allow-dirty-localpath was set.');
  }
}

/// Refuses a run that may publish through [checkout]'s own `origin` when there is none.
Future<void> ensureWorkflowOrigin(String checkout) async {
  final origin = await runGit(const ['remote', 'get-url', 'origin'], workingDirectory: checkout);
  if (origin.exitCode == 0) return;
  final stderr = (origin.stderr as String).trim();
  throw WorkflowStartPreconditionException(
    'Publish requires an origin remote in $checkout.${stderr.isEmpty ? "" : " $stderr"} '
    'Add one, or start with --inline to end the run locally.',
  );
}

({String observedBranch, int dirtyPathCount}) _parseStatus(String stdout) {
  var observedBranch = '(detached)';
  var dirtyPathCount = 0;
  for (final rawLine in stdout.split('\n')) {
    final line = rawLine.trimRight();
    if (line.isEmpty) {
      continue;
    }
    if (line.startsWith('# branch.head ')) {
      observedBranch = line.substring('# branch.head '.length).trim();
      continue;
    }
    if (line.startsWith('1 ') || line.startsWith('2 ') || line.startsWith('u ') || line.startsWith('? ')) {
      dirtyPathCount++;
    }
  }
  return (observedBranch: observedBranch, dirtyPathCount: dirtyPathCount);
}
