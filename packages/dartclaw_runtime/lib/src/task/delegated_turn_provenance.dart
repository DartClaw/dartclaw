import 'package:dartclaw_core/dartclaw_core.dart' show RunOrigin, Task, TurnProvenance;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ChannelType;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRunRepository;

/// The provenance a task or workflow-step turn carries: the identity of the chat requester it was delegated by.
///
/// A workflow-step task reads its run's origin, any other task its own. Both are host-captured from the requester's
/// own turn, so the turn context can name the requester without a model supplying it. A task or run that did not
/// start in a chat channel yields null, a non-channel turn. Throws [ArgumentError] when a stored channel type names
/// no [ChannelType], so a delegated turn fails rather than running unattributed.
Future<TurnProvenance?> delegatedTurnProvenance(Task task, WorkflowRunRepository? runs) async {
  final runId = task.workflowRunId;
  if (runId != null) {
    final run = await runs?.getById(runId);
    return run == null ? null : originProvenance(run.origin);
  }
  return originProvenance(task.origin);
}

/// Provenance for a turn delegated by the chat turn [origin] was captured from, or null when [origin] is not a chat
/// origin.
///
/// The turn is marked [TurnProvenance.delegated]: a gate may let it write as its requester, but one that needs a
/// human present (run approvals) refuses it. [includeSender] is false where the stored sender is not the one acting,
/// as for a push-back, which the review seam cannot attribute to whoever pushed.
TurnProvenance? originProvenance(RunOrigin origin, {bool includeSender = true}) {
  final chat = origin.chat;
  if (chat == null) return null;
  return TurnProvenance.channel(
    channelType: ChannelType.values.byName(chat.channelType),
    recipientId: chat.recipientId,
    threadId: origin.threadId,
    sessionKey: chat.sessionKey,
    senderId: includeSender ? origin.senderId : null,
    delegated: true,
  );
}
