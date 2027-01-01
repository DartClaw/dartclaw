part of 'service_wiring.dart';

final _notificationsLog = Logger('DartclawRuntime');

/// Starts the subscriber that posts workflow run lifecycle to chat, or returns `null` without a channel manager.
///
/// It runs after the channels register, so `workflow.chat_notifications` can be checked against them: a
/// channel that is not registered, or a recipient it does not own, warns here and leaves runs started outside
/// chat with nowhere to post.
@visibleForTesting
WorkflowRunNotificationSubscriber? wireRunNotifications({
  required DartclawConfig config,
  required EventBus eventBus,
  required Future<WorkflowRun?> Function(String runId) lookupRun,
  required ChannelManager? channelManager,
  required RunThreadBindingStore? threadBindings,
  IssueApprovalInteraction? issueInteraction,
  BindApprovalPost? bindPost,
  ChannelWorkAuthority workAuthority = const ChannelWorkAuthority.unavailable(),
  SourceLinkSharing? sourceLinks,
}) {
  if (channelManager == null) return null;

  var configured = config.workflow.chatNotifications;
  if (configured != null) {
    final target = channelManager.channels.where((channel) => channel.type == configured!.channel).firstOrNull;
    if (target == null) {
      _notificationsLog.warning(
        'workflow.chat_notifications.channel "${configured.channel.name}" has no registered channel; '
        'runs started outside chat will post nothing',
      );
      configured = null;
    } else if (!target.ownsJid(configured.recipient)) {
      _notificationsLog.warning(
        'workflow.chat_notifications.recipient "${configured.recipient}" is not a ${configured.channel.name} '
        'conversation; runs started outside chat will post nothing',
      );
      configured = null;
    }
  }

  return WorkflowRunNotificationSubscriber(
    lookupRun: lookupRun,
    channelManager: channelManager,
    configured: configured,
    threadBindings: threadBindings,
    baseUrl: config.server.baseUrl,
    issueInteraction: issueInteraction,
    bindPost: bindPost,
    authority: workAuthority,
    sourceLinks: sourceLinks,
  )..subscribe(eventBus);
}

/// Builds the one run-approval authority over [workflows], gating chat and tool resolutions and classifying a
/// clicking sender for its gate feedback row, both against `governance.admin_senders` in [config].
@visibleForTesting
WorkflowRunControl wireRunControl({
  required DartclawConfig config,
  required WorkflowService workflows,
  required GuardAuditLogger auditLogger,
  ChannelWorkAuthority workAuthority = const ChannelWorkAuthority.unavailable(),
}) => WorkflowRunControl(
  workflows: workflows,
  workAuthority: workAuthority,
  configuredNotifications: config.workflow.chatNotifications,
  isAdmin: config.governance.isAdmin,
  channelResolver: (channelType, senderId, displayName) => channelReviewResolver(
    channelType: channelType,
    senderId: senderId,
    displayName: displayName,
    adminSenders: config.governance.adminSenders,
  ),
  auditLogger: auditLogger,
);

/// Drops the thread bindings of runs that ended while the server was stopped or no longer exist.
@visibleForTesting
Future<void> reconcileRunThreads(RunThreadBindingStore store, {required WorkflowService workflows}) async {
  final active = (await workflows.summaries()).where((run) => !run.status.terminal);
  final pruned = await store.retainRuns({for (final run in active) run.id});
  if (pruned > 0) _notificationsLog.info('Pruned $pruned stale run thread binding(s) during startup reconciliation');
}

void _configureChannelWarningNotifiers({
  required ExecutionCoordinator executions,
  required TaskService taskService,
  required ChannelManager? channelManager,
  required ChannelWorkAuthority workAuthority,
  SourceLinkSharing? sourceLinks,
}) {
  if (channelManager == null) return;
  final delivery = ChannelNotificationDelivery(authority: workAuthority, sourceLinks: sourceLinks);

  void configure(TurnRunner runner) {
    runner.budgetWarningNotifier = (sessionId, result, {required blocking, provenance, taskId}) {
      final suffix = blocking ? ' New turns will be blocked until the budget resets.' : '';
      return sendNotificationToOriginChannel(
        sessionId: sessionId,
        text:
            'Warning: daily token budget is at ${result.percentage}% (${result.tokensUsed}/${result.limit} tokens).$suffix',
        label: 'budget warning',
        taskService: taskService,
        channelManager: channelManager,
        delivery: delivery,
        provenance: provenance,
        taskId: taskId,
      );
    };
    runner.loopDetectionNotifier = (sessionId, detection, action, {provenance, taskId}) {
      final suffix = action == 'abort' ? ' The task has been cancelled.' : '';
      return sendNotificationToOriginChannel(
        sessionId: sessionId,
        text: 'Loop detected: ${detection.message}. Action: $action.$suffix',
        label: 'loop detection',
        taskService: taskService,
        channelManager: channelManager,
        delivery: delivery,
        provenance: provenance,
        taskId: taskId,
      );
    };
  }

  _configureCurrentAndFutureRunners(executions, configure);
}

/// Sends a warning using the admitted channel turn or the task's stored delivery origin.
@visibleForTesting
Future<void> sendNotificationToOriginChannel({
  required String sessionId,
  required String text,
  required String label,
  required TaskService taskService,
  required ChannelManager channelManager,
  required ChannelNotificationDelivery delivery,
  TurnProvenance? provenance,
  String? taskId,
}) async {
  final task = taskId == null ? null : await taskService.get(taskId);
  if (taskId != null && task == null) return;
  final origin = task == null
      ? mcpCallerOrigin(provenance)
      : task.workflowRunId == null
      ? task.deliveryOrigin
      : await taskService.workOrigin(task);
  if (!origin.isChannelOrigin) return;
  await delivery.sendTextToOrigin(
    channelManager,
    origin,
    text,
    '$label for ${task?.id ?? sessionId} request ${provenance?.requestId ?? task?.version}',
  );
}

void _configureCurrentAndFutureRunners(ExecutionCoordinator executions, void Function(TurnRunner runner) configure) {
  for (final runner in executions.runners) {
    configure(runner);
  }
  executions.events.where((event) => event.kind == ExecutionEventKind.runnerCreated).listen((event) {
    final runner = event.runner;
    if (runner != null) configure(runner);
  });
}

extension _RuntimeChannelNotifications on _RuntimeAssembly {
  /// Delivers push-back feedback as a new turn on the session of the chat the task came from.
  ///
  /// The turn carries the origin channel as its provenance but no sender, because the review seam does not carry
  /// who pushed back: the shared-knowledge write gate then refuses it wherever admin senders are configured,
  /// rather than treating a channel session's turn as unattributed.
  ///
  /// The channels and turn manager are bound after this closure is installed.
  PushBackFeedbackDelivery _pushBackFeedbackDelivery(
    _WiringContext ctx,
    StorageWiring storage,
    SessionResetService resetService,
    ChannelWiring? Function() channelGetter,
  ) {
    return ({required Task task, required String feedback}) async {
      final taskId = task.id;
      final origin = task.deliveryOrigin;
      if (_channelDevelopment.workRefusal(origin) case final refusal?) throw StateError(refusal);
      final sessionKey = origin.chat!.sessionKey;
      final provenance = originProvenance(origin, includeSender: false)!;
      final channel = channelGetter();
      final ref = origin.admittingRow;
      final dmRoute = collapsedDmRoute(sessionKey, ref, provenance.recipientId);
      final turns = ctx.turnManagerGetter();
      var cancelled = false;
      final tasks = storage.taskService;
      final effects = tasks.effects;
      TaskEffect? dispatch;
      StreamSubscription<TaskStatusChangedEvent>? cancellation;

      void requireRevision(Task? current) {
        if (cancelled || current?.status != TaskStatus.running || current?.version != task.version) {
          throw StateError('The revision is no longer active.');
        }
      }

      Future<({String sessionId, String turnId, bool deferred})> admit({required bool deferIfBusy}) =>
          resetService.admitChannel(sessionKey, () async {
            final current = deferIfBusy ? await storage.sessions.getByKey(sessionKey) : null;
            if (current != null) {
              if (turns.activeTurnId(current.id) case final active?) {
                return (sessionId: current.id, turnId: active, deferred: true);
              }
            }
            if (_channelDevelopment.workRefusal(origin) case final refusal?) throw StateError(refusal);
            requireRevision(await storage.taskService.get(taskId));
            final row = ref == null ? null : channel?.allowlistRows?.rowFor(ref);
            final binding = channel?.bindingFor(row);
            final session = await getOrCreateChannelSession(storage.sessions, sessionKey, binding, dmRoute: dmRoute);
            if (_channelDevelopment.workRefusal(origin) case final refusal?) throw StateError(refusal);
            final replayScope = channel?.currentReplayScope(provenance);
            if (replayScope == null) {
              throw StateError('Channel work requires a current replay grant on its original route.');
            }
            final messages = [
              {
                'role': 'user',
                'content': '$feedback\n\n[DartClaw task under review: ${jsonEncode(taskId)}.]',
                channelReplayScopeKey: replayScope,
              },
            ];
            final overrides = resolveChannelTurnOverrides(sessionKey: sessionKey, config: config, row: row);
            final turnId = binding != null
                ? await binding.reserveTurn(
                    turns,
                    session.id,
                    provenance: provenance,
                    model: overrides.model,
                    effort: overrides.effort,
                  )
                : await turns.reserveTurn(
                    session.id,
                    isHumanInput: false,
                    promptScope: PromptScope.primary,
                    provenance: provenance,
                  );
            var dispatched = false;
            try {
              // This shared session can already be running another turn while a reply waits for transport.
              cancellation = ctx.eventBus.on<TaskStatusChangedEvent>().listen((event) async {
                if (event.taskId != taskId || event.newStatus != TaskStatus.cancelled) return;
                cancelled = true;
                if (!dispatched || !turns.isActiveTurn(session.id, turnId)) return;
                try {
                  await turns.cancelTurn(session.id);
                } catch (error) {
                  _notificationsLog.warning('Could not cancel revision for task $taskId (${error.runtimeType})');
                }
              });
              requireRevision(await storage.taskService.get(taskId));
              if (_channelDevelopment.workRefusal(origin) case final refusal?) throw StateError(refusal);
              dispatch = await effects?.claim(task, 'revision', turnId);
              if (_channelDevelopment.workRefusal(origin) case final refusal?) {
                if (dispatch case final claim?) await effects!.release(claim);
                throw StateError(refusal);
              }
              turns.executeTurn(
                session.id,
                turnId,
                messages,
                source: 'push-back',
                agentName: binding?.definition.id ?? 'main',
              );
              dispatched = true;
            } catch (_) {
              turns.waitForOutcome(session.id, turnId).ignore();
              turns.releaseTurn(session.id, turnId);
              rethrow;
            }
            return (sessionId: session.id, turnId: turnId, deferred: false);
          });

      try {
        var next = await admit(deferIfBusy: true);
        if (next.deferred) {
          await turns.waitForOutcome(next.sessionId, next.turnId);
          next = await admit(deferIfBusy: false);
        }
        final outcome = await turns.waitForOutcome(next.sessionId, next.turnId);
        final completed = outcome.status == TurnStatus.completed || outcome.responseRefused;
        if (dispatch case final claim?) {
          final result = completed ? TaskStatus.review : TaskStatus.interrupted;
          await effects!.confirm(claim, result.name);
          requireRevision(await tasks.get(taskId));
          await tasks.finishRevision(task, result);
        } else if (!completed) {
          throw StateError('Revision did not complete.');
        } else {
          requireRevision(await tasks.get(taskId));
        }
        if (!completed) return;
        final manager = channel?.channelManager;
        if (manager == null) return;
        final delivery = ChannelNotificationDelivery(authority: _workAuthority, sourceLinks: channel?.sourceLinks);
        final subject = 'push-back for task $taskId revision ${task.version}';
        if (outcome.responseRefused) {
          // Record the lost route without handing the withheld text to the transport.
          delivery.originRoute(manager, origin, subject);
        } else if (outcome.responseText case final reply? when reply.isNotEmpty) {
          await delivery.sendTextToOrigin(manager, origin, reply, subject, stillActive: () => !cancelled);
        }
      } finally {
        await cancellation?.cancel();
      }
    };
  }
}
