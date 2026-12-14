import 'package:path/path.dart' as p;

final _workflowPathIdPattern = RegExp(r'^[A-Za-z0-9_-]+$');

/// Returns the absolute workflow run directory for [runId] under [dataDir].
String workflowRunDir({required String dataDir, required String runId}) {
  _validateWorkflowRunId(runId);
  return p.normalize(p.absolute(dataDir, 'workflows', 'runs', runId));
}

/// Returns the persisted workflow context JSON path for [runId].
String workflowRunContextJson({required String dataDir, required String runId}) =>
    p.join(workflowRunDir(dataDir: dataDir, runId: runId), 'context.json');

/// Returns the absolute runtime-artifacts directory for [runId] under [dataDir].
String workflowRuntimeArtifactsDir({required String dataDir, required String runId}) =>
    p.join(workflowRunDir(dataDir: dataDir, runId: runId), 'runtime-artifacts');

/// Returns the directory for merge-resolve attempt artifacts for [runId].
String workflowMergeResolveAttemptsDir({required String dataDir, required String runId}) =>
    p.join(workflowRuntimeArtifactsDir(dataDir: dataDir, runId: runId), 'merge-resolve');

/// Environment variable name carrying the host-created per-attempt artifacts
/// directory, exported into every workflow task's spawn environment.
///
/// An agent references `"$DARTCLAW_STEP_ARTIFACTS_DIR"` in shell invocations
/// instead of retyping a UUID-bearing absolute path (transcription-proofing),
/// and the host captures review artifacts deterministically from the same dir.
const String stepArtifactsDirEnvVar = 'DARTCLAW_STEP_ARTIFACTS_DIR';

/// Returns the host-owned artifacts directory for one workflow task attempt.
///
/// The task ID keeps every retry, iteration and loop occurrence disjoint.
String workflowTaskArtifactsDir({required String dataDir, required String runId, required String taskId}) {
  if (!_workflowPathIdPattern.hasMatch(taskId)) {
    throw ArgumentError.value(taskId, 'taskId', 'must contain only letters, digits, underscores, and hyphens');
  }
  return p.join(workflowRuntimeArtifactsDir(dataDir: dataDir, runId: runId), 'steps', taskId);
}

void _validateWorkflowRunId(String runId) {
  if (!_workflowPathIdPattern.hasMatch(runId)) {
    throw ArgumentError.value(runId, 'runId', 'must contain only letters, digits, underscores, and hyphens');
  }
}
