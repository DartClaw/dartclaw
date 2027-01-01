import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowApprovalInteraction,
        WorkflowApprovalPost,
        WorkflowApprovalSource,
        WorkflowExecutionSurfaceHold,
        WorkflowFollowUpLabel,
        WorkflowRun,
        workflowFollowUp,
        workflowRevisionState;
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';

import 'channel_notification_delivery.dart';
import '../knowledge/source_link_sharing.dart';
import 'channel_work_authority.dart';

const _maxPostedTextLength = 1000;

final _rendersDifferently = RegExp('[&<>~*`\u200B-\u200F\u202A-\u202E\u2060-\u2064\u2066-\u2069\uFEFF]');

typedef _Event = WorkflowChatNotificationEvent;

/// Issues an interaction for a pending step and its displayed execution-surface candidate, if any.
typedef IssueApprovalInteraction = Future<WorkflowApprovalInteraction?> Function(
  String runId,
  String stepId, {
  String? executionSurfaceCandidate,
});

/// Binds a sent [post] to the interaction holding [nonce]; `false` when that interaction is gone.
typedef BindApprovalPost = Future<bool> Function(
  String runId, {
  required String nonce,
  required WorkflowApprovalPost post,
});

/// Posts a workflow run's lifecycle to chat: started, awaiting approval, and
/// finished or failed, plus a line per step when `step_completed` is selected.
///
/// A run started from a chat turn posts to where it was started: into its
/// origin thread when the channel threads and one was recorded, else, on a
/// channel that does not thread, as plain messages to the origin recipient. A
/// threaded channel with no recorded thread falls to the configured
/// notification channel, as does any run started outside chat, with one thread
/// per run when that channel threads. A run of unknown origin posts nowhere,
/// and a run never posts to both places.
///
/// On a channel that threads, an approval post carries Approve and Reject for the interaction issued
/// with [IssueApprovalInteraction], bound to the post once sent. An execution-surface hold whose text the post cannot
/// show whole gets a path count and the run page instead, and no buttons. Every resolution of that approval,
/// whichever surface made it, and a run that ends with it unresolved, edit the bound post once to say
/// what happened and carry no buttons.
///
/// A post never blocks or fails the run, and a refused one is dropped after a
/// warning that names the run.
class WorkflowRunNotificationSubscriber {
  static final _log = Logger('WorkflowRunNotificationSubscriber');

  final Future<WorkflowRun?> Function(String runId) _lookupRun;
  final ChannelManager _channelManager;
  final WorkflowChatNotificationsConfig? _configured;
  final RunThreadBindingStore? _threadBindings;
  final String? _baseUrl;
  final IssueApprovalInteraction? _issueInteraction;
  final BindApprovalPost? _bindPost;
  final ChannelNotificationDelivery _delivery;
  final Map<String, Future<void>> _chains = {};
  final Set<String> _editWarned = {};
  StreamSubscription<WorkflowLifecycleEvent>? _subscription;

  /// Creates a subscriber that loads each run through [lookupRun].
  ///
  /// [configured] is the notification channel for runs started outside chat,
  /// `null` when none is usable. A configured channel that threads needs
  /// [threadBindings] to keep one thread per run; without one its posts go out
  /// as plain messages. [baseUrl] is the deployment's public URL, used to link
  /// the run page from an approval post. Without [issueInteraction] and [bindPost] no approval post
  /// carries buttons.
  new({
    required Future<WorkflowRun?> Function(String runId) lookupRun,
    required ChannelManager channelManager,
    WorkflowChatNotificationsConfig? configured,
    RunThreadBindingStore? threadBindings,
    String? baseUrl,
    IssueApprovalInteraction? issueInteraction,
    BindApprovalPost? bindPost,
    ChannelWorkAuthority authority = const ChannelWorkAuthority.unavailable(),
    SourceLinkSharing? sourceLinks,
  }) : _lookupRun = lookupRun,
       _channelManager = channelManager,
       _configured = configured,
       _threadBindings = threadBindings,
       _baseUrl = baseUrl,
       _issueInteraction = issueInteraction,
       _bindPost = bindPost,
       _delivery = ChannelNotificationDelivery(
         claims: channelManager.queue.claims,
         authority: authority,
         sourceLinks: sourceLinks,
       );

  Set<_Event> get _events => _configured?.events ?? WorkflowChatNotificationsConfig.defaultEvents;

  void subscribe(EventBus eventBus) {
    _subscription ??= eventBus.on<WorkflowLifecycleEvent>().listen(_onEvent);
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
    _subscription = null;
    await settled();
  }

  /// Completes once every received event of [runId] (or of every run) has been handled, including events received
  /// meanwhile.
  @visibleForTesting
  Future<void> settled([String? runId]) async {
    while (true) {
      final pending = [
        for (final MapEntry(:key, :value) in _chains.entries)
          if (runId == null || key == runId) value,
      ];
      if (pending.isEmpty) return;
      await Future.wait(pending);
    }
  }

  void _onEvent(WorkflowLifecycleEvent event) {
    final kind = _kindOf(event);
    final resolved = event is WorkflowApprovalResolvedEvent;
    if (kind == null && !resolved) return;
    final terminal = event is WorkflowRunStatusChangedEvent && event.newStatus.terminal;
    final post = kind != null && _events.contains(kind);
    if (!post && !terminal && !resolved) return;

    // One chain per run keeps its posts in event order and lets the first one
    // open the thread before a later one looks for it; other runs never wait.
    final runId = event.runId;
    final previous = _chains[runId] ?? Future<void>.value();
    late final Future<void> chain;
    chain = previous
        .then((_) async {
          try {
            if (event is WorkflowApprovalResolvedEvent) await _editResolved(event);
            if (terminal) await _editUnresolved(runId);
            if (kind != null && post) await _post(event, kind);
          } finally {
            if (terminal) await _closeRun(runId);
          }
        })
        .catchError((Object error, StackTrace stackTrace) {
          _log.warning('Failed to post workflow run $runId notification', error, stackTrace);
        })
        .whenComplete(() {
          if (identical(_chains[runId], chain)) _chains.remove(runId);
        });
    _chains[runId] = chain;
  }

  _Event? _kindOf(WorkflowLifecycleEvent event) => switch (event) {
    WorkflowRunStatusChangedEvent(:final oldStatus, :final newStatus) => switch (newStatus) {
      WorkflowRunStatus.running when oldStatus == WorkflowRunStatus.pending => _Event.started,
      WorkflowRunStatus.completed || WorkflowRunStatus.cancelled => _Event.finished,
      WorkflowRunStatus.failed => _Event.failed,
      _ => null,
    },
    WorkflowApprovalRequestedEvent() => _Event.awaitingApproval,
    WorkflowStepCompletedEvent() => _Event.stepCompleted,
    _ => null,
  };

  Future<void> _post(WorkflowLifecycleEvent event, _Event kind) async {
    final run = await _lookupRun(event.runId);
    if (run == null) {
      _log.warning('Workflow run ${event.runId} not found while preparing a channel notification');
      return;
    }
    if (run.origin.surface == 'unknown') return;

    final hold = event is WorkflowApprovalRequestedEvent ? WorkflowExecutionSurfaceHold.read(run.contextJson) : null;
    final notification = _notificationFor(run, event, kind, hold: hold);
    if (notification == null) return;
    final subject = 'workflow run ${run.id}';
    final origin = run.origin;
    if (origin.isChannelOrigin) {
      final destination = _delivery.originRoute(_channelManager, origin, subject);
      if (destination == null) return;
      final (:channel, :route, :canDeliver) = destination;
      final threads = channel.threadedNotifications;
      final threadId = route.threadId;
      if (threads != null && threadId != null) {
        final interaction = await _issue(run, event, hold);
        final post = await _delivery.sendInThread(
          channel,
          threads,
          route.recipientId,
          _delivery.guard(
            threads.render(_withActions(notification, interaction, run)),
            canDeliver,
            recipient: origin.admittingRow,
          ),
          notification: notification,
          threadId: threadId,
          subject: subject,
        );
        await _bind(run, interaction, channel, route.recipientId, post);
      } else {
        final response = threads?.render(notification) ?? ChannelResponse(text: notification.text);
        await _delivery.sendRendered(
          channel,
          route.recipientId,
          _delivery.guard(response, canDeliver, recipient: origin.admittingRow),
          notification: notification,
          subject: subject,
        );
      }
      return;
    }

    final configured = _configured;
    final channel = configured == null ? null : _channelOf(configured.channel.name);
    if (configured == null || channel == null) return;
    final threads = channel.threadedNotifications;
    final store = _threadBindings;
    if (threads == null || store == null) {
      await _delivery.sendPlain(channel, configured.recipient, notification, subject: subject);
      return;
    }

    final interaction = await _issue(run, event, hold);
    final response = _delivery.guard(threads.render(_withActions(notification, interaction, run)), () => true);
    final channelType = channel.type.name;
    final binding = store.lookupByRun(run.id).where((b) => b.channelType == channelType).firstOrNull;
    if (binding != null) {
      final post = await _delivery.sendInThread(
        channel,
        threads,
        configured.recipient,
        response,
        notification: notification,
        threadId: binding.threadId,
        subject: subject,
      );
      await _bind(run, interaction, channel, configured.recipient, post);
      return;
    }
    final post = await _delivery.sendInNewThread(
      channel,
      threads,
      configured.recipient,
      response,
      notification: notification,
      threadKey: 'run-${run.id}',
      subject: subject,
    );
    if (post == null) return;
    await _bind(run, interaction, channel, configured.recipient, post);
    try {
      await store.create(RunThreadBinding(channelType: channelType, threadId: post.threadId, runId: run.id));
    } catch (error, stackTrace) {
      _log.warning('Failed to bind thread ${post.threadId} to workflow run ${run.id}', error, stackTrace);
    }
  }

  /// The interaction to put on an approval post, or `null` for any other post, a [hold] the post cannot show whole,
  /// an approval that is not pending (one the policy auto-resolved included) and a failed issue.
  Future<WorkflowApprovalInteraction?> _issue(
    WorkflowRun run,
    WorkflowLifecycleEvent event,
    WorkflowExecutionSurfaceHold? hold,
  ) async {
    final issue = _issueInteraction;
    if (issue == null || event is! WorkflowApprovalRequestedEvent) return null;
    if (hold != null && !_showsWhole(hold)) return null;
    try {
      return await issue(run.id, event.stepId, executionSurfaceCandidate: hold?.candidate);
    } catch (error, stackTrace) {
      _log.warning('Failed to issue the approval interaction of workflow run ${run.id}', error, stackTrace);
      return null;
    }
  }

  ChannelNotification _withActions(
    ChannelNotification notification,
    WorkflowApprovalInteraction? interaction,
    WorkflowRun run,
  ) {
    if (interaction == null) return notification;
    final changesOpen = workflowRevisionState(run)?.isOpen ?? false;
    return ChannelNotification(
      kind: notification.kind,
      id: notification.id,
      text: notification.text,
      title: notification.title,
      status: notification.status,
      body: notification.body,
      error: notification.error,
      requestedBy: notification.requestedBy,
      facts: notification.facts,
      createdAt: notification.createdAt,
      updatedAt: notification.updatedAt,
      actions: [
        for (final action in [
          ChannelRunApprovalAction.approve,
          ChannelRunApprovalAction.reject,
          if (changesOpen) ChannelRunApprovalAction.checkRequestChanges,
        ])
          ChannelNotificationAction(id: action.actionId, label: action.label),
      ],
      actionData: {
        runActionRunIdKey: notification.id,
        runActionStepIdKey: interaction.stepId,
        runActionNonceKey: interaction.nonce,
      },
    );
  }

  /// Binds [post], the message [interaction]'s buttons went out on, so a click on it is accepted.
  Future<void> _bind(
    WorkflowRun run,
    WorkflowApprovalInteraction? interaction,
    Channel channel,
    String recipientId,
    ThreadedPost? post,
  ) async {
    final bind = _bindPost;
    if (interaction == null || post == null || bind == null) return;
    try {
      final bound = await bind(
        run.id,
        nonce: interaction.nonce,
        post: WorkflowApprovalPost(
          channelType: channel.type.name,
          recipientId: recipientId,
          threadId: post.threadId,
          messageId: post.messageId,
        ),
      );
      if (!bound) _log.warning('The approval post of workflow run ${run.id} was resolved before it could be bound');
    } catch (error, stackTrace) {
      _log.warning('Failed to bind the approval post of workflow run ${run.id}', error, stackTrace);
    }
  }

  /// Edits the approval post to say who resolved the approval and how.
  Future<void> _editResolved(WorkflowApprovalResolvedEvent event) async {
    final run = await _lookupRun(event.runId);
    final interaction = run == null ? null : WorkflowApprovalInteraction.of(run);
    final resolution = interaction?.resolution;
    if (run == null || interaction == null || resolution == null || interaction.stepId != event.stepId) return;

    final verb = event.changesRequested
        ? 'Changes requested'
        : resolution.approved
        ? 'Approved'
        : 'Rejected';
    final round = event.changesRequested ? ' (${event.revision}/${event.maxRevisions})' : '';
    final name = switch (resolution.source) {
      WorkflowApprovalSource.button => resolution.displayName ?? resolution.senderId,
      _ => resolution.senderId,
    };
    final by = switch (resolution.source) {
      WorkflowApprovalSource.button => name == null ? '' : ' by $name',
      WorkflowApprovalSource.tool => name == null ? ' in chat' : ' by $name in chat',
      WorkflowApprovalSource.web || null => ' from the web UI or API',
    };
    await _edit(
      run,
      interaction,
      '$verb$by$round at ${_clock(resolution.at)}',
      event.changesRequested
          ? 'changes_requested'
          : resolution.approved
          ? 'approved'
          : 'rejected',
    );
  }

  /// Retires the buttons of a run that ended with its approval unresolved.
  Future<void> _editUnresolved(String runId) async {
    final run = await _lookupRun(runId);
    final interaction = run == null ? null : WorkflowApprovalInteraction.of(run);
    if (run == null || interaction == null || interaction.isResolved) return;
    await _edit(run, interaction, 'No longer pending: run ${run.status.name} at ${_clock(DateTime.now())}', 'closed');
  }

  Future<void> _edit(WorkflowRun run, WorkflowApprovalInteraction interaction, String text, String status) async {
    final post = interaction.post;
    if (post == null) return;
    final origin = run.origin;
    final isChannelOrigin = origin.isChannelOrigin;
    final destination = isChannelOrigin
        ? _delivery.originRoute(_channelManager, origin, 'workflow run ${run.id} approval edit')
        : null;
    final matchesRoute = isChannelOrigin
        ? destination?.route == post.route
        : ChannelWorkAuthority.matchesConfiguredDestination(_configured, post.route);
    if (origin.surface == RunOrigin.unknown.surface || !post.routeRecorded || !matchesRoute) {
      if (_editWarned.add(run.id)) {
        _log.warning('Approval edit refused for workflow run ${run.id}: original post unavailable');
      }
      return;
    }
    final channel = destination?.channel ?? _channelOf(post.channelType);
    final threads = channel?.threadedNotifications;
    var edited = false;
    Object? failure;
    if (channel != null && threads != null) {
      try {
        final response = threads.render(
          ChannelNotification(
            kind: ChannelNotificationKind.run,
            id: run.id,
            text: text,
            title: run.definitionName,
            status: status,
            // Block and card renderings show the body, not the fallback text.
            body: text,
            facts: {'Run': run.id, 'Step': interaction.stepId},
            createdAt: run.startedAt,
            updatedAt: DateTime.now(),
          ),
        );
        final permitted = destination?.canDeliver ?? () => true;
        edited =
            await ChannelClaims.send(
              _channelManager.queue.claims,
              ['edit', run.id, interaction.nonce, status],
              [post.channelType, post.recipientId, post.messageId],
              permitted,
              () => threads.edit(
                post.recipientId,
                post.messageId,
                _delivery.guard(response, permitted, recipient: origin.admittingRow),
              ),
            ) ??
            false;
      } catch (error) {
        failure = error;
      }
    }
    if (edited || !_editWarned.add(run.id)) return;
    _log.warning(
      'Could not edit the approval post of workflow run ${run.id} in ${post.channelType} ${post.recipientId}'
      '${failure == null ? '' : ' (${failure.runtimeType})'}',
    );
  }

  String _clock(DateTime time) {
    final utc = time.toUtc();
    return '${utc.hour.toString().padLeft(2, '0')}:${utc.minute.toString().padLeft(2, '0')} UTC';
  }

  /// Ends the run's thread binding once its terminal post, if any, has gone out.
  Future<void> _closeRun(String runId) async {
    _delivery.forget('workflow run $runId');
    _editWarned.remove(runId);
    final store = _threadBindings;
    if (store == null) return;
    try {
      await store.deleteByRun(runId);
    } catch (error, stackTrace) {
      _log.warning('Failed to remove the thread binding of workflow run $runId', error, stackTrace);
    }
  }

  Channel? _channelOf(String channelType) =>
      _channelManager.channels.where((candidate) => candidate.type.name == channelType).firstOrNull;

  ChannelNotification? _notificationFor(
    WorkflowRun run,
    WorkflowLifecycleEvent event,
    _Event kind, {
    required WorkflowExecutionSurfaceHold? hold,
  }) {
    final name = run.definitionName;
    final label = "Workflow '$name' (run ${run.id})";
    final facts = <String, String>{'Run': run.id};
    String text;
    String? body;
    String? error;
    switch (event) {
      case WorkflowApprovalRequestedEvent(:final stepId, :final message):
        facts['Step'] = stepId;
        body = switch (hold) {
          null => _truncate(message),
          _ when _showsWhole(hold) => hold.message,
          _ =>
            'Execution-surface changes need review before ${hold.publish ? 'publishing' : 'promoting'}: '
                '${hold.paths.length} path${hold.paths.length == 1 ? '' : 's'}'
                '${hold.attachments.isEmpty ? '' : ' and ${hold.attachments.length} pull request attachment${hold.attachments.length == 1 ? '' : 's'}'}. '
                'The list cannot be shown in full here; review and approve on the run page.',
        };
        final link = publicPageUrl(_baseUrl, '/workflows/${run.id}');
        if (link != null) facts['Run page'] = link;
        final revision = workflowRevisionState(run);
        if (revision != null) {
          facts['Revision'] = '${revision.count} of ${revision.max}';
          if (!revision.isOpen) {
            final limitNote = 'Request changes is not offered: the limit of ${revision.max} revisions is reached.';
            body = body.isEmpty ? limitNote : '$body\n$limitNote';
          }
        }
        text = ['$label is awaiting approval at step $stepId.', if (body.isNotEmpty) body, ?link].join('\n');
      case WorkflowStepCompletedEvent(
        :final stepName,
        :final stepIndex,
        :final totalSteps,
        :final success,
        :final outcome,
      ):
        text =
            "$label: step '$stepName' (${stepIndex + 1}/$totalSteps) ${outcome ?? (success ? 'succeeded' : 'failed')}.";
      case WorkflowRunStatusChangedEvent(:final newStatus, :final errorMessage):
        error = errorMessage == null ? null : _truncate(errorMessage);
        final followUp = newStatus == WorkflowRunStatus.completed ? workflowFollowUp(run) : null;
        if (followUp != null) {
          final path = '/tasks/${followUp.taskId}';
          body = '${followUp.label} → ${publicPageUrl(_baseUrl, path) ?? path}';
        }
        text = switch (newStatus) {
          WorkflowRunStatus.running => '$label started.',
          WorkflowRunStatus.cancelled => '$label was cancelled.',
          WorkflowRunStatus.failed => '$label failed${error == null ? '.' : ': $error'}',
          _ => ['$label finished.', ?body].join('\n'),
        };
      default:
        return null;
    }
    return ChannelNotification(
      kind: ChannelNotificationKind.run,
      id: run.id,
      text: text,
      title: name,
      // A cancelled run is selected by the `finished` event but must not be shown as finished.
      status: event is WorkflowRunStatusChangedEvent && event.newStatus == WorkflowRunStatus.cancelled
          ? 'cancelled'
          : kind.yamlValue,
      body: body == null || body.isEmpty ? null : body,
      error: error,
      facts: facts,
      createdAt: run.startedAt,
      updatedAt: event.timestamp,
    );
  }

  // Renderers escape and then clip again with the buttons attached (a Slack section clips at 3000 after `&` becomes
  // `&amp;`; a Google Chat card body truncates at 2000 after HTML escaping), and mrkdwn styling or bidi reordering can
  // make a listed path look removed, so a hold is offered for approval only when its whole text shows as written.
  // A mid-word `_` does not format, and snake_case paths are common.
  bool _showsWhole(WorkflowExecutionSurfaceHold hold) {
    final message = hold.message;
    return scrubAgentReportedText(message, maxLength: _maxPostedTextLength) == message &&
        !message.contains(_rendersDifferently);
  }

  String _truncate(String text) {
    final runes = text.runes;
    return runes.length <= _maxPostedTextLength ? text : String.fromCharCodes(runes.take(_maxPostedTextLength));
  }
}
