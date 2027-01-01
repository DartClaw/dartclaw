import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:logging/logging.dart';

import '../knowledge/source_link_sharing.dart';
import 'channel_notification_delivery.dart';
import 'channel_work_authority.dart';
import 'task_service.dart';

/// Sends channel notifications for channel-originated task status changes.
///
/// Uses the task's original route and renders native notifications on capable channels.
class TaskNotificationSubscriber {
  static final _log = Logger('TaskNotificationSubscriber');

  final TaskService _tasks;
  final ChannelManager _channelManager;
  final ChannelNotificationDelivery _delivery;

  /// Public base URL used to link a review-ready task, or `null` when the
  /// deployment declares none and the notification can only name the
  /// conversational path.
  final String? _baseUrl;
  StreamSubscription<TaskStatusChangedEvent>? _subscription;

  /// Posts to the current original conversation.
  new({
    required TaskService tasks,
    required ChannelManager channelManager,
    ChannelWorkAuthority authority = const ChannelWorkAuthority.unavailable(),
    String? baseUrl,
    SourceLinkSharing? sourceLinks,
  }) : _baseUrl = baseUrl,
       _tasks = tasks,
       _channelManager = channelManager,
       _delivery = ChannelNotificationDelivery(
         claims: channelManager.queue.claims,
         authority: authority,
         sourceLinks: sourceLinks,
       );

  void subscribe(EventBus eventBus) {
    _subscription ??= eventBus.on<TaskStatusChangedEvent>().listen((event) {
      unawaited(_onTaskStatusChanged(event));
    });
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
    _subscription = null;
  }

  Future<void> _onTaskStatusChanged(TaskStatusChangedEvent event) async {
    if (!_isNotifiable(event)) {
      return;
    }
    try {
      await _notify(event);
    } finally {
      if (event.newStatus.terminal) _delivery.forget('task ${event.taskId}');
    }
  }

  Future<void> _notify(TaskStatusChangedEvent event) async {
    final task = await _tasks.get(event.taskId);
    if (task == null) {
      _log.warning('Task ${event.taskId} not found while preparing channel notification');
      return;
    }

    final origin = task.deliveryOrigin;
    if (!origin.isChannelOrigin) return;
    final subject = 'task ${task.id}';
    final destination = _delivery.originRoute(_channelManager, origin, subject);
    if (destination == null) return;
    final (:channel, :route, :canDeliver) = destination;
    final text = _notificationText(task, event);
    if (text == null) {
      return;
    }

    final notification = ChannelNotification(
      kind: ChannelNotificationKind.task,
      id: task.id,
      text: text,
      title: task.title,
      status: event.newStatus.name,
      body: task.description,
      error: _errorSummary(task),
      requestedBy: task.createdBy,
      createdAt: task.createdAt,
      updatedAt: event.timestamp,
      reviewActions: event.newStatus == TaskStatus.review,
    );
    final threads = channel.threadedNotifications;
    final response = _delivery.guard(
      threads?.render(notification) ?? ChannelResponse(text: text),
      canDeliver,
      recipient: origin.admittingRow,
    );
    final threadId = route.threadId;
    if (threads != null && threadId != null) {
      await _delivery.sendInThread(
        channel,
        threads,
        route.recipientId,
        response,
        notification: notification,
        threadId: threadId,
        subject: subject,
      );
    } else {
      await _delivery.sendRendered(channel, route.recipientId, response, notification: notification, subject: subject);
    }
  }

  bool _isNotifiable(TaskStatusChangedEvent event) => switch ((event.oldStatus, event.newStatus)) {
    (TaskStatus.queued, TaskStatus.running) => true,
    (TaskStatus.running, TaskStatus.review) => true,
    (TaskStatus.review, TaskStatus.accepted) => true,
    (TaskStatus.review, TaskStatus.rejected) => true,
    (TaskStatus.running, TaskStatus.failed) => true,
    _ => false,
  };

  /// Names the task and both ways to act on it.
  ///
  /// A channel without an interactive card had no call to action once the
  /// host-side accept/reject grammar was removed — the notification announced
  /// work and left the reader with nowhere to go. Neither route named here is a
  /// grammar: the host parses no reply, and "tell me" reaches the agent, which
  /// decides for itself whether to call the review tool.
  String _reviewReadyMessage(Task task) {
    final url = publicPageUrl(_baseUrl, '/tasks/${task.id}');
    final where = url == null ? 'Review it in the web UI' : 'Review it at $url';
    return "Task '${task.title}' needs review. $where, or tell me here to accept or reject it.";
  }

  String? _notificationText(Task task, TaskStatusChangedEvent event) => switch ((event.oldStatus, event.newStatus)) {
    (TaskStatus.queued, TaskStatus.running) => "Task '${task.title}' is now running.",
    (TaskStatus.running, TaskStatus.review) => _reviewReadyMessage(task),
    (TaskStatus.review, TaskStatus.accepted) =>
      task.worktreeJson == null ? "Task '${task.title}' accepted." : "Task '${task.title}' accepted. Changes merged.",
    (TaskStatus.review, TaskStatus.rejected) => "Task '${task.title}' rejected. Changes discarded.",
    (TaskStatus.running, TaskStatus.failed) => _failedMessage(task),
    _ => null,
  };

  String _failedMessage(Task task) {
    final summary = _errorSummary(task);
    if (summary != null) {
      final suffix = RegExp(r'[.!?]$').hasMatch(summary) ? '' : '.';
      return "Task '${task.title}' failed: $summary$suffix";
    }
    return "Task '${task.title}' failed.";
  }

  String? _errorSummary(Task task) {
    final rawSummary = task.configJson['errorSummary'];
    if (rawSummary is String && rawSummary.trim().isNotEmpty) {
      return rawSummary.trim();
    }
    return null;
  }
}
