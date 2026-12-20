import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowChatNotificationsConfig;

import 'task_service.dart';

/// Authority over channel work comes from its persisted origin and current loaded route.
final class ChannelWorkAuthority {
  const new(this._currentRow);
  const new unavailable() : _currentRow = _noRow;

  final GroupEntry? Function(RunOrigin) _currentRow;

  bool isCurrent(RunOrigin origin) {
    try {
      return _currentRow(origin) != null;
    } on FormatException {
      return false;
    } on ArgumentError {
      return false;
    }
  }

  /// Matches the admitted conversation even when the current sender differs from the original requester.
  bool allows(RunOrigin target, RunOrigin caller) {
    final chat = target.chat;
    return chat != null &&
        chat == caller.chat &&
        target.threadId == caller.threadId &&
        target.admittingRow != null &&
        target.admittingRow == caller.admittingRow &&
        isCurrent(caller) &&
        isCurrent(target);
  }

  /// Revalidates the actor at the destination supplied by the authenticated adapter.
  bool allowsInteraction(RunOrigin target, ChannelActionRoute route, String sender) {
    if (target.channelType != route.channelType ||
        target.recipientId != route.recipientId ||
        target.threadId != route.threadId ||
        !isCurrent(target)) {
      return false;
    }
    return isCurrent(
      RunOrigin(
        surface: target.surface,
        channelType: target.channelType,
        recipientId: target.recipientId,
        threadId: target.threadId,
        sessionKey: target.sessionKey,
        admittingRow: target.admittingRow,
        senderId: sender,
        workBindingProof: target.workBindingProof,
      ),
    );
  }

  Future<bool> allowsTask(TaskService tasks, Task task, RunOrigin caller) async {
    try {
      return allows(await tasks.workOrigin(task), caller);
    } on FormatException {
      return false;
    } on StateError {
      return false;
    }
  }

  /// Non-chat runs share approval authority through the deployment’s configured notification destination.
  static bool matchesConfiguredDestination(WorkflowChatNotificationsConfig? configured, ChannelActionRoute route) =>
      configured != null && configured.channel.name == route.channelType && configured.recipient == route.recipientId;

  static GroupEntry? _noRow(RunOrigin _) => null;
}
