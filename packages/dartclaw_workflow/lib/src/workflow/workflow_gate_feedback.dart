import 'package:dartclaw_core/dartclaw_core.dart'
    show ReviewFeedback, ReviewFeedbackRepository, ReviewFeedbackResolution, ReviewResolver, ReviewResolverKind;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ExecutionRepositoryTransactor;
import 'package:uuid/uuid.dart';

import 'workflow_approval_interaction.dart' show WorkflowApprovalResolver, WorkflowApprovalSource;
import 'workflow_context.dart' show WorkflowContext;
import 'workflow_run.dart' show WorkflowRun;

/// The resolver of a gate the `workflow.approvals` policy approved.
// The same value as dartclaw_runtime's `systemReviewResolver`, which this package cannot import.
const systemGateResolver = ReviewResolver(kind: ReviewResolverKind.system, surface: 'system');

/// The project [run] targets: its `PROJECT` variable, else the one its context carries, trimmed; `null` when neither
/// names one.
String? workflowRunProjectId(WorkflowRun run) {
  final fromRun = run.variablesJson['PROJECT']?.trim();
  if (fromRun != null && fromRun.isNotEmpty) return fromRun;

  final variables = run.contextJson['variables'];
  if (variables is Map) {
    final fromContext = variables['PROJECT'];
    if (fromContext is String && fromContext.trim().isNotEmpty) {
      return fromContext.trim();
    }
  }
  return null;
}

/// The request-changes rounds [context] records for gate [stepId], `null` when it records none.
int? workflowGateRevision(WorkflowContext context, String stepId) => switch (context['$stepId.approval.revision']) {
  final num round => round.toInt(),
  _ => null,
};

/// The resolver a gate row records for [resolver]: surface `web` for the web, else the chat channel the click or turn
/// came from.
///
/// Throws [ArgumentError] for a chat resolution that carries no channel type.
ReviewResolver gateReviewResolver(WorkflowApprovalResolver resolver) {
  final surface = resolver.source == WorkflowApprovalSource.web ? 'web' : resolver.channelType;
  if (surface == null) {
    throw ArgumentError.value(resolver.source.name, 'resolver', 'A chat resolution needs its channel type');
  }
  return ReviewResolver(
    kind: resolver.kind,
    surface: surface,
    id: resolver.senderId,
    displayName: resolver.displayName,
  );
}

/// The feedback row recording [resolver]'s [resolution] of [run]'s gate [stepId] at [at]: the one gate row builder.
///
/// [revision] is the gate's `<step>.approval.revision` after the resolution, `null` when it has none. [text] is
/// stored trimmed; an approval stores none.
ReviewFeedback workflowGateFeedback(
  WorkflowRun run,
  String stepId,
  ReviewFeedbackResolution resolution, {
  String? text,
  int? revision,
  required ReviewResolver resolver,
  required DateTime at,
}) => ReviewFeedback(
  id: const Uuid().v4(),
  runId: run.id,
  projectId: workflowRunProjectId(run),
  stepId: stepId,
  revision: revision,
  resolution: resolution,
  text: resolution == ReviewFeedbackResolution.approved ? '' : text?.trim() ?? '',
  resolver: resolver,
  createdAt: at,
);

/// The one writer of gate rows: each commits in the transaction of the run-context update it records, so a gate
/// resolution never takes effect without its row.
final class WorkflowGateFeedback {
  /// Creates the writer appending to [_repository] inside transactions of [_transactor], which must share its backend.
  const new(this._repository, this._transactor);

  final ReviewFeedbackRepository _repository;
  final ExecutionRepositoryTransactor _transactor;

  /// Runs [update] and appends [row] in one transaction, returning whether [update] did.
  ///
  /// When [update] returns `false`, as a conditional update that lost to a concurrent writer does, nothing is
  /// appended. A failed append rolls [update] back and rethrows. [update] must not open a transaction of its own,
  /// because a nested one throws.
  Future<bool> commit(ReviewFeedback row, Future<bool> Function() update) async {
    try {
      await _transactor.transaction(() async {
        if (!await update()) throw const _LostUpdate();
        await _repository.append(row);
      });
      return true;
    } on _LostUpdate {
      return false;
    }
  }
}

final class _LostUpdate implements Exception {
  const new();
}
