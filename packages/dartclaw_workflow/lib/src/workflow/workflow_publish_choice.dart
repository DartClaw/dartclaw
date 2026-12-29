import 'gate_evaluator.dart';
import 'workflow_context.dart';
import 'workflow_context_resolver.dart';
import 'workflow_definition.dart' show WorkflowDefinition, WorkflowGitStrategy, WorkflowGitWorktreeMode;
import 'workflow_run.dart' show WorkflowRun;

/// Run-context key of the run's recorded [WorkflowPublishChoice], written once by the engine.
const workflowPublishChoiceKey = 'publish.choice';

/// Run-context key of the reason a local ending left its work somewhere other than on the Project Base Branch, or
/// could not publish at all.
const workflowPublishLocalReasonKey = 'publish.local_reason';

/// Run-context key of the host's statement, written at start, whether the run can end locally:
/// [workflowLocalEndingAvailable] or [workflowLocalEndingUnavailable].
const workflowPublishLocalEndingKey = 'publish.local_ending';

const workflowLocalEndingAvailable = 'available';
const workflowLocalEndingUnavailable = 'unavailable';

/// The [workflowPublishLocalEndingKey] value of a run that can end locally when [available].
String workflowLocalEndingStatement({required bool available}) =>
    available ? workflowLocalEndingAvailable : workflowLocalEndingUnavailable;

/// The run-context keys a publish condition and its result live under; no step may declare one as an output.
const Set<String> reservedPublishOutputKeys = {
  workflowPublishChoiceKey,
  workflowPublishLocalReasonKey,
  workflowPublishLocalEndingKey,
};

/// `publish.local_reason` of a run started inline.
const workflowInlineLocalReason = 'an inline run has no branch to publish from';

/// `publish.local_reason` of an inline run whose checkout stands on no branch.
const workflowDetachedLocalReason =
    '$workflowInlineLocalReason, and its checkout is on a detached HEAD, so no branch holds the work';

/// How a run ends: through publish, or with its work left in the local repository.
enum WorkflowPublishChoice {
  publish,
  local;

  /// The choice [context] records, or null while it records none.
  static WorkflowPublishChoice? of(WorkflowContext context) =>
      values.asNameMap()[context[workflowPublishChoiceKey] as String?];
}

/// Whether [run] works in the checkout itself: its persisted definition has worktree mode `inline`, which an inline
/// start writes and a definition may declare.
bool isInlineWorkflowRun(WorkflowRun run) => switch (run.definitionJson['gitStrategy']) {
  final Map<Object?, Object?> strategy =>
    WorkflowGitStrategy.fromJson(Map<String, dynamic>.from(strategy)).worktree?.mode == WorkflowGitWorktreeMode.inline,
  _ => false,
};

/// Records [definition]'s publish choice in [context] and returns whether it did.
///
/// Does nothing when publish is off or a choice is recorded. Without a `publish.when` the choice is `publish`. With
/// one, it is evaluated once every key it reads has a value, or at once when [force] says that nothing later can wait
/// for it.
bool recordPublishChoice(
  WorkflowDefinition definition,
  WorkflowContext context,
  GateEvaluator gateEvaluator, {
  required bool force,
}) {
  final strategy = definition.gitStrategy;
  if (strategy?.publish != true || context[workflowPublishChoiceKey] != null) return false;
  final when = strategy?.publishWhen;
  if (when != null && !force) {
    final keys = GateEvaluator.leafConditions(when).map(GateEvaluator.referencedKey).nonNulls;
    if (!keys.every((key) => resolveContextKey(context, key) != null || context.variables.containsKey(key))) {
      return false;
    }
  }
  final choice = when == null || gateEvaluator.evaluate(when, context)
      ? WorkflowPublishChoice.publish
      : WorkflowPublishChoice.local;
  context[workflowPublishChoiceKey] = choice.name;
  return true;
}

/// The variables a host fills in at start when the start leaves them blank.
const _hostFilledVariables = {'PROJECT', 'BRANCH', 'BASE_BRANCH'};

/// Whether a run of [definition] started with [variables] can still publish: it does unless publish is off or those
/// values alone make its `publish.when` false.
///
/// [variables] carry the defaults applied, so a declared one that is absent stays empty for the whole run.
bool startMayPublish(
  WorkflowDefinition definition,
  Map<String, String> variables,
  GateEvaluator gateEvaluator, {
  required bool localEndingAvailable,
}) {
  final strategy = definition.gitStrategy;
  if (strategy?.publish != true) return false;
  final when = strategy?.publishWhen;
  if (when == null) return true;
  final context = WorkflowContext(
    variables: variables,
    data: {workflowPublishLocalEndingKey: workflowLocalEndingStatement(available: localEndingAvailable)},
  );
  bool isSettled(String? key) =>
      key == workflowPublishLocalEndingKey ||
      definition.variables.containsKey(key) &&
          !(_hostFilledVariables.contains(key) && (variables[key] ?? '').trim().isEmpty);
  return GateEvaluator.conditionGroups(when).any(
    (group) => group.every(
      (condition) => !isSettled(GateEvaluator.referencedKey(condition)) || gateEvaluator.evaluate(condition, context),
    ),
  );
}

/// Why a run with [context] cannot end locally although its choice is `local`, or null when nothing rules that out.
String? localEndingRefusal(WorkflowContext context, {required String? projectId}) {
  if (context[workflowPublishLocalEndingKey] != workflowLocalEndingUnavailable ||
      WorkflowPublishChoice.of(context) != WorkflowPublishChoice.local) {
    return null;
  }
  final project = projectId == null ? "This run's project" : 'Project "$projectId"';
  return '$project can only publish: DartClaw works in its own clone of the project, where a local ending would leave '
      'the work out of sight. Start the run without --inline and without choosing a local ending.';
}
