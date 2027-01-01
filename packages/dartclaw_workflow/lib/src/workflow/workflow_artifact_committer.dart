import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show ProjectService, Task;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show StorageException;

import 'workflow_definition.dart'
    show OutputConfig, OutputFormat, WorkflowDefinition, WorkflowGitArtifactsStrategy, WorkflowStep;
import 'workflow_run.dart' show WorkflowRun;

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'step_config_policy.dart' as step_config_policy;
import 'produced_artifact_resolver.dart';
import 'workflow_context.dart';
import 'workflow_run_repository.dart';
import 'workflow_context_persistence.dart';
import 'workflow_effect_result.dart';

import 'workflow_git_port.dart';
import 'workflow_run_paths.dart';
import 'workflow_template_engine.dart';

final _log = Logger('WorkflowArtifactCommitter');

const _artifactCommitAuthorName = 'DartClaw Workflow';
const _artifactCommitAuthorEmail = 'workflow@dartclaw.local';

/// Policy inputs needed to commit path artifacts after a successful step.
final class ArtifactCommitPolicy {
  final WorkflowRun run;
  final WorkflowRunRepository? repository;
  final WorkflowDefinition definition;
  final WorkflowStep step;
  final WorkflowContext context;
  final Task task;
  final ProjectService? projectService;
  final String dataDir;
  final WorkflowTemplateEngine templateEngine;
  final WorkflowGitPort? workflowGitPort;

  const new({
    required this.run,
    this.repository,
    required this.definition,
    required this.step,
    required this.context,
    required this.task,
    required this.projectService,
    required this.dataDir,
    required this.templateEngine,
    this.workflowGitPort,
  });
}

/// Outcome of an artifact auto-commit attempt.
final class ArtifactCommitResult {
  final List<String> committedPaths;
  final String? commitSha;
  final String? failureReason;
  final bool fatal;

  const new _({this.committedPaths = const <String>[], this.commitSha, this.failureReason, this.fatal = false});

  const new skipped() : this._();

  const new committed({required List<String> committedPaths, required String commitSha})
    : this._(committedPaths: committedPaths, commitSha: commitSha);

  const new failed({required String failureReason, required bool fatal})
    : this._(failureReason: failureReason, fatal: fatal);

  bool get failed => failureReason != null;
}

/// Commits any path outputs produced by [policy.step].
Future<ArtifactCommitResult> maybeCommitStepArtifacts(ArtifactCommitPolicy policy) async {
  final definition = policy.definition;
  final step = policy.step;
  final artifacts = definition.gitStrategy?.artifacts;
  final hasProducer = workflowHasArtifactProducer(definition);
  final shouldCommit = artifacts?.commit ?? hasProducer;
  if (!shouldCommit) return const ArtifactCommitResult.skipped();
  if (artifacts == null && !hasProducer) return const ArtifactCommitResult.skipped();

  final resolver = const ProducedArtifactResolver();
  final outputValues = <String, Object?>{
    for (final key in step.outputKeys)
      if (policy.context.data.containsKey(key)) key: policy.context.data[key],
  };
  final planDir = _planDirFromOutputs(outputValues);
  final runtimeArtifactsRoot = _runtimeArtifactsRoot(policy);
  final preliminaryArtifacts = resolver.resolve(
    step: step,
    outputs: outputValues,
    planDir: planDir,
    runtimeArtifactsRoot: runtimeArtifactsRoot,
  );
  if (preliminaryArtifacts.requiredPaths.isEmpty) {
    return const ArtifactCommitResult.skipped();
  }

  final failureIsFatal = artifactCommitFailureIsFatal(policy);
  final git = policy.workflowGitPort;
  if (git == null) {
    final reason = "artifact-commit: no WorkflowGitPort configured for step '${step.id}'";
    _log.warning(reason);
    return ArtifactCommitResult.failed(failureReason: reason, fatal: failureIsFatal);
  }

  final ResolvedArtifactProject? resolved;
  try {
    resolved = await resolveArtifactCommitProject(
      definition: definition,
      step: step,
      context: policy.context,
      strategy: artifacts ?? const WorkflowGitArtifactsStrategy(),
      projectService: policy.projectService,
      dataDir: policy.dataDir,
      templateEngine: policy.templateEngine,
    );
  } on FormatException catch (e) {
    final reason = "artifact-commit: invalid project id for step '${step.id}': ${e.message}";
    _log.warning(reason);
    return ArtifactCommitResult.failed(failureReason: reason, fatal: failureIsFatal);
  }
  if (resolved == null) {
    _log.warning(
      "artifact-commit: step '${step.id}' produced paths but no project id "
      'could be resolved (checked gitStrategy.artifacts.project and '
      'the workflow-level project binding)',
    );
    return ArtifactCommitResult.failed(
      failureReason: "artifact-commit: no project id resolved for step '${step.id}'",
      fatal: failureIsFatal,
    );
  }
  final worktreeDir = (policy.task.worktreeJson?['path'] as String?)?.trim();
  // A task worktree stays the target even when it or its `.git` is gone: the
  // commit fails rather than landing in the project checkout instead.
  final projectDir = resolved.dir;
  final checkoutDir = worktreeDir == null || worktreeDir.isEmpty ? projectDir : worktreeDir;

  if (!Directory(checkoutDir).existsSync()) {
    _log.warning(
      "artifact-commit: step '${step.id}' resolved project '${resolved.projectId}' "
      "but directory '$checkoutDir' does not exist – skipping commit",
    );
    return ArtifactCommitResult.failed(
      failureReason: "artifact-commit: directory '$checkoutDir' does not exist",
      fatal: failureIsFatal,
    );
  }

  final List<String> producedPaths;
  try {
    final producedArtifacts = resolver.resolve(
      step: step,
      outputs: outputValues,
      planDir: planDir,
      projectRoot: checkoutDir,
      runtimeArtifactsRoot: runtimeArtifactsRoot,
    );
    producedPaths = producedArtifacts.requiredPaths;
  } on FormatException catch (e) {
    final reason = "artifact-commit: unsafe produced artifact path for step '${step.id}': ${e.message}";
    _log.warning(reason);
    return ArtifactCommitResult.failed(failureReason: reason, fatal: failureIsFatal);
  }
  if (producedPaths.isEmpty) return const ArtifactCommitResult.skipped();

  final messageTemplate = artifacts?.commitMessage ?? 'chore(workflow): {{step.id}} artifacts';
  final resolvedMessage = policy.templateEngine
      .resolve(
        messageTemplate
            .replaceAll('{{runId}}', policy.run.id)
            .replaceAll('{{step.id}}', step.id)
            .replaceAll('{{step.name}}', step.name),
        policy.context,
      )
      .trim();
  final commitMessage = resolvedMessage.isEmpty ? 'chore(workflow): ${step.id} artifacts' : resolvedMessage;

  Future<Map<String, dynamic>> stageAndCommit(String? _) async {
    await git.add(checkoutDir, producedPaths, projectDir: projectDir);
    final staged = await git.diffNameOnly(checkoutDir, projectDir: projectDir, cached: true);
    if (staged.isEmpty) return {};
    final commit = await git.commit(
      checkoutDir,
      projectDir: projectDir,
      message: commitMessage,
      authorName: _artifactCommitAuthorName,
      authorEmail: _artifactCommitAuthorEmail,
    );
    return {'sha': commit.sha, 'staged': staged};
  }

  try {
    final result =
        await policy.repository?.dispatch(policy.run.id, 'commit:${policy.task.id}', [
          projectDir,
          checkoutDir,
          producedPaths,
          commitMessage,
        ], stageAndCommit) ??
        await stageAndCommit(null);
    final missingAtHead = await _pathsMissingAtHead(git, checkoutDir, producedPaths, projectDir: projectDir);
    if (missingAtHead.isNotEmpty) {
      return _missingAtHeadFailure(missingAtHead, stepId: step.id, fatal: failureIsFatal);
    }
    final receipt = WorkflowEffectResult.commit(result);
    if (receipt == null) return const ArtifactCommitResult.skipped();
    final (:staged, :sha) = receipt;
    _log.info(
      "artifact-commit: committed ${staged.length} file(s) in '$checkoutDir' "
      "after step '${step.id}' with message '$commitMessage'",
    );
    return ArtifactCommitResult.committed(committedPaths: staged, commitSha: sha);
  } on StorageException {
    rethrow;
  } on WorkflowGitException catch (e) {
    final reason = "artifact-commit: ${e.message} in '$checkoutDir'";
    _log.warning('$reason: ${e.stderr.isNotEmpty ? e.stderr : e.stdout}');
    return ArtifactCommitResult.failed(failureReason: reason, fatal: failureIsFatal);
  } catch (e) {
    if (policy.repository?.effects != null) rethrow;
    final reason = "artifact-commit: unexpected error for step '${step.id}' in '$checkoutDir': $e";
    _log.warning(reason);
    return ArtifactCommitResult.failed(failureReason: reason, fatal: failureIsFatal);
  }
}

ArtifactCommitResult _missingAtHeadFailure(List<String> missingPaths, {required String stepId, required bool fatal}) {
  final reason = "artifact-commit: required artifacts missing at HEAD for step '$stepId': $missingPaths";
  _log.warning(reason);
  return ArtifactCommitResult.failed(failureReason: reason, fatal: fatal);
}

String _runtimeArtifactsRoot(ArtifactCommitPolicy policy) =>
    workflowRuntimeArtifactsDir(dataDir: policy.dataDir, runId: policy.run.id);

String _planDirFromOutputs(Map<String, Object?> outputs) {
  final explicitPlanPath = (outputs['plan'] as String?)?.trim();
  if (explicitPlanPath == null || explicitPlanPath.isEmpty) return '';
  return p.dirname(explicitPlanPath);
}

Future<List<String>> _pathsMissingAtHead(
  WorkflowGitPort git,
  String checkoutDir,
  List<String> paths, {
  required String projectDir,
}) async {
  final missing = <String>[];
  for (final path in paths) {
    if (!await git.pathExistsAtRef(checkoutDir, projectDir: projectDir, ref: 'HEAD', path: path)) {
      missing.add(path);
    }
  }
  return missing;
}

/// Returns true when a commit failure prevents downstream per-map-item worktrees
/// from inheriting artifacts through the workflow branch.
bool artifactCommitFailureIsFatal(ArtifactCommitPolicy policy) {
  if (policy.definition.gitStrategy?.artifacts?.commit != true) return false;
  return step_config_policy.requiresPerMapItemGitIsolation(
    policy.definition,
    policy.context,
    templateEngine: policy.templateEngine,
  );
}

/// True when a workflow contains at least one artifact-producing step.
bool workflowHasArtifactProducer(WorkflowDefinition definition) {
  for (final step in definition.steps) {
    final outputs = step.outputs;
    if (outputs == null) continue;
    for (final cfg in outputs.values) {
      if (_outputProducesArtifacts(cfg)) return true;
    }
  }
  return false;
}

bool _outputProducesArtifacts(OutputConfig cfg) => cfg.format == OutputFormat.path || cfg.presetName == 'story_specs';

/// Resolves the project working tree used for artifact commits.
Future<ResolvedArtifactProject?> resolveArtifactCommitProject({
  required WorkflowDefinition definition,
  required WorkflowStep step,
  required WorkflowContext context,
  required WorkflowGitArtifactsStrategy strategy,
  required ProjectService? projectService,
  required String dataDir,
  required WorkflowTemplateEngine templateEngine,
}) async {
  final projectId =
      templateEngine.resolveProjectId(strategy.project, context) ??
      templateEngine.resolveProjectId(definition.project, context);
  if (projectId == null) return null;
  if (!_validProjectId.hasMatch(projectId)) {
    throw FormatException('project id "$projectId" must match [A-Za-z0-9._-]+');
  }
  final project = await projectService?.get(projectId);
  final localPath = project?.localPath.trim();
  final dir = (localPath != null && localPath.isNotEmpty) ? localPath : p.join(dataDir, 'projects', projectId);
  return ResolvedArtifactProject(projectId: projectId, dir: dir, exists: Directory(dir).existsSync());
}

final _validProjectId = RegExp(r'^[A-Za-z0-9._-]+$');

/// Resolved artifact-commit target project.
final class ResolvedArtifactProject {
  final String projectId;
  final String dir;
  final bool exists;

  const new({required this.projectId, required this.dir, required this.exists});
}
