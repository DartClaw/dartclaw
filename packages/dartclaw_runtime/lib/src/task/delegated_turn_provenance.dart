import 'package:dartclaw_core/dartclaw_core.dart' show RunOrigin, Task, TurnProvenance;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ChannelType;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRunRepository;

/// The provenance a task or workflow-step turn carries: the identity of the chat requester it was delegated by.
///
/// A workflow-step task reads its run's origin, any other task its own. Both are host-captured from the requester's
/// own turn, so the turn context can name the requester without a model supplying it. A task or run that did not
/// start in a chat channel yields null, a non-channel turn. An unreadable origin or an unknown channel type fails
/// the delegated turn before it can start.
Future<TurnProvenance?> delegatedTurnProvenance(Task task, WorkflowRunRepository? runs) async {
  final runId = task.workflowRunId;
  if (runId != null) {
    final run = await runs?.getById(runId);
    return run == null ? null : originProvenance(run.origin);
  }
  return originProvenance(task.decodeOrigin());
}

/// Provenance for a turn delegated by the chat turn [origin] was captured from, or null when [origin] is not a chat
/// origin.
///
/// The turn is marked [TurnProvenance.delegated]: a gate may let it write as its requester, but one that needs a
/// human present (run approvals) refuses it. [includeSender] is false where the stored sender is not the one acting,
/// as for a push-back, which the review seam cannot attribute to whoever pushed.
TurnProvenance? originProvenance(RunOrigin origin, {bool includeSender = true}) {
  final row = origin.admittingRow;
  final channelType = origin.channelType;
  if (channelType == null) {
    if (row != null) throw const FormatException('Invalid run origin: admittingRow requires a channel type');
    return null;
  }
  return TurnProvenance.channel(
    channelType: ChannelType.values.byName(channelType),
    recipientId: origin.recipientId,
    threadId: origin.threadId,
    sessionKey: origin.sessionKey,
    senderId: includeSender ? origin.senderId : null,
    admittingRow: row,
    delegated: true,
  );
}
