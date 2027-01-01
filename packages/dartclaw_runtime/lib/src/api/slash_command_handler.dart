import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

import '../conversation/conversation_service.dart' show ConversationMutationException;
import '../emergency/emergency_stop_handler.dart';
import '../governance/budget_enforcer.dart';
import '../governance/pause_controller.dart';
import '../session/session_reset_service.dart';
import '../task/task_service.dart';

/// Handles parsed Google Chat slash commands.
class SlashCommandHandler implements SlashCommandExecutor {
  static final _log = Logger('SlashCommandHandler');
  static final _uuid = Uuid();

  final TaskService? _taskService;
  final SessionService? _sessionService;
  final ChannelManager? _channelManager;
  final SessionResetService? _resetService;
  final ({AllowlistRowRef? reference, String? bindingProof}) Function(String? groupId, String peerId)? _workGrantFor;
  final BudgetEnforcer? _budgetEnforcer;
  final PauseController? _pauseController;
  final Future<EmergencyStopResult> Function(String stoppedBy)? _onEmergencyStop;
  final bool Function(String senderId)? _isAdmin;
  final Future<void> Function(List<PausedChannelTurn>)? _onDrain;
  final ChatCardBuilder _cardBuilder;
  final HtmlEscape _htmlEscape;

  new({
    TaskService? taskService,
    SessionService? sessionService,
    ChannelManager? channelManager,
    SessionResetService? resetService,
    ({AllowlistRowRef? reference, String? bindingProof}) Function(String? groupId, String peerId)? workGrantFor,
    BudgetEnforcer? budgetEnforcer,
    PauseController? pauseController,
    Future<EmergencyStopResult> Function(String stoppedBy)? onEmergencyStop,
    bool Function(String senderId)? isAdmin,

    /// Replays the original messages when `/resume` drains the queue.
    Future<void> Function(List<PausedChannelTurn>)? onDrain,
    ChatCardBuilder? cardBuilder,
  }) : _taskService = taskService,
       _sessionService = sessionService,
       _channelManager = channelManager,
       _resetService = resetService,
       _workGrantFor = workGrantFor,
       _budgetEnforcer = budgetEnforcer,
       _pauseController = pauseController,
       _onEmergencyStop = onEmergencyStop,
       _isAdmin = isAdmin,
       _onDrain = onDrain,
       _cardBuilder = cardBuilder ?? const ChatCardBuilder(),
       _htmlEscape = const HtmlEscape(HtmlEscapeMode.element);

  /// Executes [command] and returns a Cards v2 webhook response payload.
  @override
  Future<Map<String, dynamic>> handle(
    SlashCommand command, {
    required String spaceName,
    required String senderJid,
    String? senderDisplayName,
    String? spaceType,
    String? sourceMessageId,
    String? threadId,
  }) async {
    switch (command.name) {
      case 'new':
        return _handleNew(
          command.arguments,
          spaceName: spaceName,
          senderJid: senderJid,
          senderDisplayName: senderDisplayName,
          spaceType: spaceType,
          sourceMessageId: sourceMessageId,
          threadId: threadId,
        );
      case 'reset':
        return _handleReset(spaceName: spaceName, senderJid: senderJid, spaceType: spaceType, threadId: threadId);
      case 'status':
        return _handleStatus();
      case 'pause':
        return _handlePause(senderJid: senderJid, senderDisplayName: senderDisplayName);
      case 'resume':
        return _handleResume(senderJid: senderJid);
      case 'stop':
        return _handleStop(senderJid: senderJid, senderDisplayName: senderDisplayName);
      default:
        return _unknownCommand();
    }
  }

  Future<Map<String, dynamic>> _handleNew(
    String arguments, {
    required String spaceName,
    required String senderJid,
    String? senderDisplayName,
    String? spaceType,
    String? sourceMessageId,
    String? threadId,
  }) async {
    final taskService = _taskService;
    if (taskService == null) {
      return _cardBuilder.errorNotification(
        title: 'Service Unavailable',
        errorSummary: 'Could not create task -- task service is not available.',
      );
    }

    final String description;
    try {
      description = _newTaskDescription(arguments);
    } on RetiredTaskTypeException {
      return _cardBuilder.errorNotification(title: 'Task Type Retired', errorSummary: retiredResearchTaskTypeMessage);
    } on MissingWorktreeDeclarationException {
      return _cardBuilder.errorNotification(title: 'Task Type Retired', errorSummary: retiredCodingWorktreeMessage);
    }
    if (description.isEmpty) {
      return _cardBuilder.errorNotification(title: 'Missing Description', errorSummary: 'Usage: /new <description>');
    }

    final groupId = resolveGroupJid(spaceType: spaceType ?? '', spaceName: spaceName);
    try {
      final grant = _workGrantFor?.call(groupId, senderJid);
      final origin = RunOrigin(
        surface: ChannelType.googlechat.name,
        channelType: ChannelType.googlechat.name,
        recipientId: spaceName,
        threadId: threadId,
        sessionKey: _deriveSessionKey(spaceName: spaceName, senderJid: senderJid, groupId: groupId, threadId: threadId),
        senderId: senderJid,
        admittingRow: grant?.reference,
        requestId: sourceMessageId,
        workBindingProof: grant?.bindingProof,
      );
      final task = await taskService.create(
        id: _uuid.v4(),
        title: description,
        description: description,
        autoStart: true,
        createdBy: senderDisplayName,
        trigger: 'slash_command',
        origin: origin,
      );

      final statusWord = task.status == TaskStatus.draft ? 'drafted' : 'created';
      final queuedNote = task.status == TaskStatus.queued ? ' -- Queued (will start when a slot opens)' : '';
      return _cardBuilder.taskNotification(
        taskId: task.id,
        title: 'Task $statusWord: ${task.title}$queuedNote',
        status: task.status.name,
        description: task.description,
        createdAt: task.createdAt,
      );
    } on WorkAdmissionRefused catch (error) {
      return _cardBuilder.errorNotification(title: 'Channel Work Refused', errorSummary: error.message);
    } on MissingWorktreeDeclarationException catch (error) {
      return _cardBuilder.errorNotification(title: 'Worktree Declaration Required', errorSummary: error.toString());
    } catch (error, stackTrace) {
      _log.warning('Failed to create task from /new command', error, stackTrace);
      return _cardBuilder.errorNotification(
        title: 'Task Creation Failed',
        errorSummary: 'Could not create task -- service unavailable.',
      );
    }
  }

  String _newTaskDescription(String arguments) {
    final description = arguments.trim();
    final separator = description.indexOf(':');
    if (separator < 0) {
      return description;
    }

    final prefix = description.substring(0, separator).trim().toLowerCase();
    if (prefix == retiredResearchTaskType) {
      throw const RetiredTaskTypeException();
    }
    if (prefix == retiredCodingTaskType) {
      throw const MissingWorktreeDeclarationException();
    }
    return description;
  }

  Future<Map<String, dynamic>> _handleReset({
    required String spaceName,
    required String senderJid,
    required String? spaceType,
    required String? threadId,
  }) async {
    final sessions = _sessionService;
    final reset = _resetService;
    if (sessions == null || reset == null) {
      return _cardBuilder.errorNotification(
        title: 'Service Unavailable',
        errorSummary: 'Could not reset session -- reset service is not available.',
      );
    }
    final groupId = resolveGroupJid(spaceType: spaceType ?? '', spaceName: spaceName);
    final admitted = ChannelMessage(
      channelType: ChannelType.googlechat,
      senderJid: senderJid,
      groupJid: groupId,
      text: '',
      metadata: {'spaceName': spaceName, threadIdMetadataKey: ?threadId},
    );
    final sessionKey = _deriveSessionKey(
      spaceName: spaceName,
      senderJid: senderJid,
      groupId: groupId,
      threadId: threadId,
    );
    try {
      final session = await sessions.getByKey(sessionKey);
      if (session == null) {
        return _cardBuilder.confirmationCard(title: 'Session Reset', message: 'No active session to reset.');
      }
      await reset.resetSession(session.id, expectedKey: sessionKey, command: admitted);
      return _cardBuilder.confirmationCard(
        title: 'Session Reset',
        message: 'Session archived. Your next message will start a fresh session.',
      );
    } on ConversationMutationException catch (error) {
      return _cardBuilder.errorNotification(title: 'Session Reset Failed', errorSummary: error.message);
    } catch (error, stackTrace) {
      _log.warning('Failed to reset Google Chat session for key $sessionKey', error, stackTrace);
      return _cardBuilder.errorNotification(
        title: 'Session Reset Failed',
        errorSummary: 'Could not reset session -- service unavailable.',
      );
    }
  }

  Future<Map<String, dynamic>> _handleStatus() async {
    final sections = <Map<String, dynamic>>[];

    // Pause state — insert first when paused (highest visibility).
    final pauseController = _pauseController;
    if (pauseController != null && pauseController.isPaused) {
      sections.add({
        'header': 'Agent Status',
        'widgets': [
          {
            'decoratedText': {
              'topLabel': 'PAUSED',
              'text': '<font color="#FFA500"><b>Paused by ${pauseController.pausedBy ?? 'admin'}</b></font>',
              'wrapText': true,
            },
          },
          {
            'decoratedText': {
              'topLabel': 'Queue',
              'text': '${pauseController.queueDepth} message${pauseController.queueDepth == 1 ? '' : 's'} queued',
            },
          },
        ],
      });
    }

    final taskService = _taskService;
    if (taskService != null) {
      final tasks = await taskService.list();
      final activeTasks = tasks.where((task) => !task.status.terminal).toList();
      if (activeTasks.isEmpty) {
        sections.add({
          'header': 'Active Tasks (0)',
          'widgets': [
            {
              'textParagraph': {'text': 'No active tasks.'},
            },
          ],
        });
      } else {
        final taskWidgets = <Map<String, dynamic>>[];
        for (final task in activeTasks.take(10)) {
          taskWidgets.add({
            'decoratedText': {
              'topLabel': _statusLabel(task.status),
              'text': _htmlEscape.convert(task.title),
              'wrapText': true,
            },
          });
        }
        if (activeTasks.length > 10) {
          taskWidgets.add({
            'textParagraph': {'text': '... and ${activeTasks.length - 10} more'},
          });
        }
        sections.add({'header': 'Active Tasks (${activeTasks.length})', 'widgets': taskWidgets});
      }
    }

    final sessionService = _sessionService;
    if (sessionService != null) {
      final sessions = await sessionService.listSessions();
      final activeCount = sessions.where((session) => session.type != SessionType.archive).length;
      sections.add({
        'header': 'Sessions',
        'widgets': [
          {
            'decoratedText': {
              'topLabel': 'Active',
              'text': '$activeCount active session${activeCount == 1 ? '' : 's'}',
            },
          },
        ],
      });
    }

    final budgetEnforcer = _budgetEnforcer;
    if (budgetEnforcer != null) {
      final budgetStatus = await budgetEnforcer.status();
      if (budgetStatus.enabled) {
        final String pctText;
        if (budgetStatus.percentage >= 100) {
          pctText = '<font color="#FF0000"><b>EXHAUSTED (${budgetStatus.percentage}%)</b></font>';
        } else if (budgetStatus.percentage >= 80) {
          pctText = '<font color="#FFA500"><b>${budgetStatus.percentage}% used</b></font>';
        } else {
          pctText = '${budgetStatus.percentage}% used';
        }
        final actionText = budgetStatus.action == BudgetAction.block ? 'Block new turns' : 'Warn only';
        sections.add({
          'header': 'Token Budget',
          'widgets': [
            {
              'decoratedText': {
                'topLabel': 'Daily Usage',
                'text':
                    '$pctText — ${budgetStatus.tokensUsed}/${budgetStatus.budget} tokens${budgetStatus.tokenUsageComplete == false ? ' (incomplete)' : ''}',
                'wrapText': true,
              },
            },
            {
              'decoratedText': {'topLabel': 'Action at Limit', 'text': actionText},
            },
          ],
        });
      }
    }

    if (sections.isEmpty) {
      return _cardBuilder.confirmationCard(title: 'Status', message: 'No services available.');
    }

    return {
      'cardsV2': [
        {
          'cardId': 'status',
          'card': {
            'header': {'title': 'DartClaw Status', 'subtitle': 'Current overview'},
            'sections': sections,
          },
        },
      ],
    };
  }

  Future<Map<String, dynamic>> _handlePause({required String senderJid, String? senderDisplayName}) async {
    final pauseController = _pauseController;
    if (pauseController == null) {
      return _cardBuilder.errorNotification(
        title: 'Service Unavailable',
        errorSummary: 'Pause/resume is not configured.',
      );
    }

    if (!(_isAdmin?.call(senderJid) ?? true)) {
      return _cardBuilder.errorNotification(
        title: 'Permission Denied',
        errorSummary: 'Only admin senders can pause the agent.',
      );
    }

    final adminName = senderDisplayName ?? senderJid;
    final wasNewlyPaused = pauseController.pause(adminName);
    if (!wasNewlyPaused) {
      return _cardBuilder.confirmationCard(
        title: 'Already Paused',
        message: 'Agent is already paused by ${pauseController.pausedBy ?? adminName}.',
      );
    }

    return _cardBuilder.confirmationCard(
      title: 'Agent Paused',
      message: 'Agent paused by $adminName. Incoming messages will be queued. Use /resume to continue.',
    );
  }

  Future<Map<String, dynamic>> _handleResume({required String senderJid}) async {
    final pauseController = _pauseController;
    if (pauseController == null) {
      return _cardBuilder.errorNotification(
        title: 'Service Unavailable',
        errorSummary: 'Pause/resume is not configured.',
      );
    }

    if (!(_isAdmin?.call(senderJid) ?? true)) {
      return _cardBuilder.errorNotification(
        title: 'Permission Denied',
        errorSummary: 'Only admin senders can resume the agent.',
      );
    }

    if (!pauseController.isPaused) {
      return _cardBuilder.confirmationCard(title: 'Not Paused', message: 'Agent is not paused.');
    }

    final queueDepth = pauseController.queueDepth;
    final drained = pauseController.drain();
    if (drained != null && drained.isNotEmpty) {
      try {
        await _onDrain?.call(drained);
      } catch (e, st) {
        _log.warning('Failed to drain pause queue on /resume', e, st);
      }
    }

    final sessionCount = drained?.map((entry) => entry.sessionKey).toSet().length ?? 0;
    final message = queueDepth == 0
        ? 'Agent resumed. No messages were queued while paused.'
        : 'Agent resumed. $queueDepth queued message${queueDepth == 1 ? '' : 's'} '
              'from $sessionCount session${sessionCount == 1 ? '' : 's'} submitted for processing.';

    return _cardBuilder.confirmationCard(title: 'Agent Resumed', message: message);
  }

  Future<Map<String, dynamic>> _handleStop({required String senderJid, String? senderDisplayName}) async {
    final onEmergencyStop = _onEmergencyStop;
    if (onEmergencyStop == null) {
      return _cardBuilder.errorNotification(
        title: 'Service Unavailable',
        errorSummary: 'Emergency stop is not configured.',
      );
    }

    if (!(_isAdmin?.call(senderJid) ?? true)) {
      return _cardBuilder.errorNotification(
        title: 'Permission Denied',
        errorSummary: 'Only admin senders can stop the agent.',
      );
    }

    final trimmedName = senderDisplayName?.trim();
    final stoppedBy = (trimmedName != null && trimmedName.isNotEmpty) ? trimmedName : senderJid;
    final result = await onEmergencyStop(stoppedBy);
    final message = result.hadActivity
        ? 'All activity stopped by $stoppedBy. '
              '${result.turnsCancelled} turn${result.turnsCancelled == 1 ? '' : 's'} cancelled, '
              '${result.tasksCancelled} task${result.tasksCancelled == 1 ? '' : 's'} cancelled.'
        : 'No active tasks or turns to stop.';

    return _cardBuilder.confirmationCard(title: 'Emergency Stop', message: message);
  }

  Map<String, dynamic> _unknownCommand() {
    return _cardBuilder.errorNotification(
      title: 'Unknown Command',
      errorSummary: 'Unknown command. Available: /new, /reset, /status, /stop, /pause, /resume',
    );
  }

  String _deriveSessionKey({
    required String spaceName,
    required String senderJid,
    required String? groupId,
    String? threadId,
  }) {
    final channelManager = _channelManager;
    if (channelManager != null) {
      return channelManager.deriveSessionKey(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: senderJid,
          groupJid: groupId,
          text: '',
          metadata: {'spaceName': spaceName, threadIdMetadataKey: ?threadId},
        ),
      );
    }

    if (groupId == null) {
      return SessionKey.dmPerChannelContact(
        channelType: ChannelType.googlechat.name,
        peerId: senderJid,
        threadId: threadId,
      );
    }
    return SessionKey.groupShared(channelType: ChannelType.googlechat.name, groupId: groupId, threadId: threadId);
  }

  String _statusLabel(TaskStatus status) => switch (status) {
    TaskStatus.draft => 'Draft',
    TaskStatus.queued => 'Queued',
    TaskStatus.running => 'Running',
    TaskStatus.interrupted => 'Interrupted',
    TaskStatus.review => 'Needs Review',
    TaskStatus.accepted => 'Accepted',
    TaskStatus.rejected => 'Rejected',
    TaskStatus.cancelled => 'Cancelled',
    TaskStatus.failed => 'Failed',
  };
}
