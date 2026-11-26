import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowDefinition, WorkflowRunRepository, definitionRecordsImprovementProposals, workflowRunProjectId;

import '../task/workflow_start_precondition_exception.dart';
import 'improvement_signal_reader.dart' show improvementWindowBounds;

/// Refuses an improvement run the host cannot serve, before its run row exists.
///
/// One improvement run per project at a time (single-flight), a readable `SINCE`/`UNTIL` window, and a proposal
/// store to record into. The active-run check reads before the insert with no lock: two starts in the same instant
/// could both pass, which one administrator starting runs by hand does not do.
final class ImprovementStartGuard {
  /// Creates the guard over the runtime's [runs]; [hasProposalStore] is false on the file store.
  new(this._runs, {required bool hasProposalStore}) : _hasProposalStore = hasProposalStore;

  final WorkflowRunRepository _runs;
  final bool _hasProposalStore;

  /// Throws [WorkflowStartPreconditionException] when [definition] records improvement proposals and a start with
  /// [variables] cannot run: no proposal store, a bad window, or an active run of [definition] on the same project.
  ///
  /// The project is [projectId] when the start names one, since that is what the run binds to, else `PROJECT`.
  Future<void> check(WorkflowDefinition definition, Map<String, String> variables, {String? projectId}) async {
    if (!definitionRecordsImprovementProposals(definition)) return;
    if (!_hasProposalStore) {
      throw WorkflowStartPreconditionException(
        'Workflow "${definition.name}" records improvement proposals, which need the hosted PostgreSQL store; '
        'this runtime has none.',
      );
    }
    try {
      improvementWindowBounds(variables);
    } on FormatException catch (error) {
      throw WorkflowStartPreconditionException(error.message);
    }
    final project = (projectId ?? variables['PROJECT'])?.trim() ?? '';
    for (final status in WorkflowRunStatus.values.where((status) => !status.terminal)) {
      for (final run in await _runs.list(status: status, definitionName: definition.name)) {
        if (workflowRunProjectId(run) == project) {
          throw WorkflowStartPreconditionException(
            'Project "$project" already has an active improvement run: ${run.id} (${run.status.name}). '
            'Start another once it finishes, or cancel it.',
          );
        }
      }
    }
  }
}
