import 'dart:async' show Timer;

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show
        EventBus,
        ReviewFeedbackResolution,
        WorkflowApprovalRequestedEvent,
        WorkflowApprovalResolvedEvent,
        WorkflowRunStatusChangedEvent,
        systemReviewResolver;
import 'package:logging/logging.dart';

import 'workflow_definition.dart' show ActionNode, WorkflowStep, WorkflowTaskType;
import 'workflow_run.dart' show WorkflowRun;
import 'workflow_run_repository.dart';

import 'workflow_approval_interaction.dart' show workflowRevisionContextKey;
import 'workflow_approval_policy.dart';
import 'workflow_context.dart';
import 'workflow_gate_feedback.dart';
import 'workflow_runner_types.dart';
import 'workflow_template_engine.dart';

final _log = Logger('ApprovalStepRunner');

/// Runs a normalized approval action node.
Future<StepOutcome> approvalStepRun(ActionNode node, StepExecutionContext ctx) async {
  final definition = ctx.definition;
  final run = ctx.run;
  final context = ctx.workflowContext;
  if (definition == null || run == null || context == null) {
    throw StateError('approvalStepRun requires run, definition, and workflowContext on StepExecutionContext.');
  }
  final step = definition.steps.firstWhere((candidate) => candidate.id == node.stepId);
  final paused = await executeApprovalStep(
    run: run,
    step: step,
    context: context,
    stepIndex: definition.steps.indexOf(step),
    templateEngine: ctx.templateEngine ?? WorkflowTemplateEngine(),
    dependencies: ApprovalStepDependencies(
      eventBus: ctx.eventBus,
      repository: ctx.repository,
      persistContext: (_, _) async {},
      cancelRun: (_, _) async {},
      approvalTimers: <String, Timer>{},
      gateFeedback: ctx.gateFeedback,
    ),
  );
  if (!paused) {
    return StepOutcome(
      step: step,
      success: true,
      outcome: 'succeeded',
      outcomeReason: 'approval auto-resolved: ${step.id}',
    );
  }
  return StepOutcome(
    step: step,
    success: false,
    awaitingApproval: true,
    outcome: 'needsInput',
    outcomeReason: 'approval required: ${step.id}',
  );
}

/// Dependencies needed by approval step execution.
final class ApprovalStepDependencies {
  final EventBus eventBus;
  final WorkflowRunRepository repository;
  final Future<void> Function(String runId, WorkflowContext context) persistContext;
  final Future<void> Function(WorkflowRun run, String reason) cancelRun;
  final Map<String, Timer> approvalTimers;

  /// The writer of a policy approval's `system` row; `null` where no feedback store is kept.
  final WorkflowGateFeedback? gateFeedback;

  const new({
    required this.eventBus,
    required this.repository,
    required this.persistContext,
    required this.cancelRun,
    required this.approvalTimers,
    this.gateFeedback,
  });
}

/// Executes a `type: approval` step.
///
/// Returns `true` when the run pauses for manual approval.
Future<bool> executeApprovalStep({
  required WorkflowRun run,
  required WorkflowStep step,
  required WorkflowContext context,
  required int stepIndex,
  required WorkflowTemplateEngine templateEngine,
  required ApprovalStepDependencies dependencies,
}) async {
  assert(step.taskType == WorkflowTaskType.approval, 'approval runner received non-approval step ${step.id}');
  final message = templateEngine.resolve(step.prompts?.firstOrNull ?? '', context);
  final requestedAt = DateTime.now().toIso8601String();

  context['${step.id}.status'] = 'pending';
  context['${step.id}.approval.status'] = 'pending';
  context['${step.id}.approval.message'] = message;
  context['${step.id}.approval.requested_at'] = requestedAt;
  context['${step.id}.tokenCount'] = 0;

  final timeoutSeconds = step.timeoutSeconds;
  final approvalMeta = <String, dynamic>{
    '${step.id}.status': 'pending',
    '${step.id}.approval.status': 'pending',
    '${step.id}.approval.message': message,
    '${step.id}.approval.requested_at': requestedAt,
    '${step.id}.tokenCount': 0,
    '_approval.pending.stepId': step.id,
    '_approval.pending.stepIndex': stepIndex,
  };

  final requested = WorkflowApprovalRequestedEvent(
    runId: run.id,
    stepId: step.id,
    message: message,
    timeoutSeconds: timeoutSeconds,
    timestamp: DateTime.now(),
  );

  final policy = workflowApprovalPolicyFromRun(run);
  if (policy == WorkflowApprovalPolicy.auto) {
    dependencies.eventBus.fire(requested);
    final resolvedTime = DateTime.now();
    final resolvedAt = resolvedTime.toIso8601String();
    final reason = 'approval step auto-accepted by workflow.approvals=${policy.yamlValue}';
    final autoResolvedKey = '$approvalAutoResolvedPrefix${step.id}';
    final autoResolvedValue = approvalAutoResolvedValue(policy: policy, reason: reason, source: 'approval');
    context['${step.id}.status'] = 'accepted';
    context['${step.id}.approval.status'] = 'approved';
    context['${step.id}.approval.resolved_at'] = resolvedAt;
    context[autoResolvedKey] = autoResolvedValue;
    _log.info(
      "Workflow '${run.id}': auto-resolved approval step '${step.id}' "
      'with approval policy ${policy.yamlValue}: $reason',
    );
    final approvedRun = run.copyWith(
      currentStepIndex: stepIndex + 1,
      contextJson: {
        ...privateContextEntries(run.contextJson),
        ...context.toJson(),
        '${step.id}.status': 'accepted',
        '${step.id}.approval.status': 'approved',
        '${step.id}.approval.message': message,
        '${step.id}.approval.requested_at': requestedAt,
        '${step.id}.approval.resolved_at': resolvedAt,
        '${step.id}.tokenCount': 0,
        autoResolvedKey: autoResolvedValue,
      },
      updatedAt: DateTime.now(),
    );
    Future<bool> approve() async {
      await dependencies.repository.updateOwned(approvedRun);
      return true;
    }

    // A row that cannot be written throws out of the step, so the executor fails the run with the gate unapproved.
    final gateFeedback = dependencies.gateFeedback;
    if (gateFeedback == null) {
      await approve();
    } else {
      await gateFeedback.commit(
        workflowGateFeedback(
          run,
          step.id,
          ReviewFeedbackResolution.approved,
          revision: workflowGateRevision(context, step.id),
          resolver: systemReviewResolver,
          at: resolvedTime,
        ),
        approve,
      );
    }
    await dependencies.persistContext(run.id, context);
    dependencies.eventBus.fire(
      WorkflowApprovalResolvedEvent(
        runId: run.id,
        stepId: step.id,
        approved: true,
        feedback: reason,
        timestamp: DateTime.now(),
      ),
    );
    return false;
  }

  if (timeoutSeconds != null) {
    final deadline = DateTime.now().add(Duration(seconds: timeoutSeconds)).toIso8601String();
    context['${step.id}.approval.timeout_deadline'] = deadline;
    approvalMeta['${step.id}.approval.timeout_deadline'] = deadline;
  }

  final awaitingApprovalRun = run.copyWith(
    currentStepIndex: stepIndex + 1,
    status: WorkflowRunStatus.awaitingApproval,
    errorMessage: 'approval required: ${step.id}',
    // Pausing again at the gate ends a request-changes round, so its marker goes.
    contextJson: {
      ...privateContextEntries(run.contextJson, exclude: workflowRevisionContextKey),
      ...context.toJson(),
      ...approvalMeta,
    },
    updatedAt: DateTime.now(),
  );
  await dependencies.persistContext(run.id, context);
  await dependencies.repository.updateOwned(awaitingApprovalRun);

  // A subscriber reading the run on this event must find the pending approval.
  dependencies.eventBus.fire(requested);
  dependencies.eventBus.fire(
    WorkflowRunStatusChangedEvent(
      runId: run.id,
      definitionName: run.definitionName,
      oldStatus: run.status,
      newStatus: WorkflowRunStatus.awaitingApproval,
      errorMessage: 'approval required: ${step.id}',
      timestamp: DateTime.now(),
    ),
  );

  if (timeoutSeconds != null) {
    final timerKey = '${run.id}:${step.id}';
    dependencies.approvalTimers[timerKey] = Timer(Duration(seconds: timeoutSeconds), () async {
      dependencies.approvalTimers.remove(timerKey);
      final current = await dependencies.repository.getById(run.id);
      if (current == null || current.status != WorkflowRunStatus.awaitingApproval) return;
      final updatedContext = Map<String, dynamic>.from(current.contextJson)
        ..['${step.id}.status'] = 'cancelled'
        ..['${step.id}.approval.status'] = 'timed_out'
        ..['${step.id}.approval.cancel_reason'] = 'timeout';
      final withReason = current.copyWith(contextJson: updatedContext, updatedAt: DateTime.now());
      if (!await dependencies.repository.update(withReason, expectedStatus: WorkflowRunStatus.awaitingApproval)) return;
      await dependencies.cancelRun(withReason, 'approval timeout: ${step.id}');
    });
  }
  return true;
}

/// Cancels outstanding approval timers.
void cancelApprovalTimers(Map<String, Timer> approvalTimers) {
  for (final timer in approvalTimers.values) {
    timer.cancel();
  }
  approvalTimers.clear();
}
