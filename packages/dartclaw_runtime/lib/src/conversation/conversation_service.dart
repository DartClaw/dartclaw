import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../api/sse_broadcast.dart';
import '../concurrency/session_mutation_coordinator.dart';
import '../memory/daily_log_record.dart';
import '../runtime_tool_history.dart';
import '../turn_manager.dart'
    show ResolvedConversationDestination, TurnAdmissionClosedException, TurnManager, presentContextTelemetry;
import '../turn_wait_status.dart';
import 'admitted_exchanges.dart';
import 'conversation_clear.dart';
import 'turn_attachments.dart';

part 'conversation_service_branching.dart';
part 'conversation_service_persistence.dart';

typedef ConversationFailpoint = FutureOr<void> Function(String boundary, ConversationSubmissionClaim submission);
typedef ToolApprovalResponder = Future<void> Function(String sessionId, String turnId, String requestId, bool approved);
typedef ToolApprovalValidator = bool Function(String sessionId, String turnId, String requestId);
typedef ConversationReferenceValidator = Future<void> Function(List<Map<String, dynamic>> references);
typedef ConversationBranchFailpoint = FutureOr<void> Function(String boundary, ConversationBranchLink branch);
typedef ConversationWorkSignalObserver = Future<void> Function(String sessionId);
typedef ProcessAttachmentResolver = Map<String, dynamic>? Function(String sessionId, String attachmentId);
typedef ProcessAttachmentCopier = void Function(String sourceSessionId, String destinationSessionId, List<String> ids);

final class ConversationMutationException implements Exception {
  final int statusCode;
  final String code;
  final String message;
  final ConversationState? current;

  const new(this.statusCode, this.code, this.message, {this.current});
}

final class ConversationAdmission {
  final ConversationSubmissionClaim submission;
  final ConversationState snapshot;
  final bool replayed;

  const new({required this.submission, required this.snapshot, required this.replayed});

  Map<String, Object?> toJson() => {
    'submission_id': submission.submissionId,
    'revision_id': submission.revisionId,
    'message_id': submission.messageId,
    'attempt_id': submission.attemptId,
    'queue_id': submission.queueId,
    'turn_id': submission.turnId,
    'state': submission.workState.name,
    'conversation_revision': snapshot.revision,
    'replayed': replayed,
  };
}

/// Owns recoverable ordinary-conversation admission and serialized queue/control transitions.
final class ConversationService {
  static const _uuid = Uuid();

  static final _log = Logger('ConversationService');
  static final _attachmentIdPattern = RegExp(r'^[0-9a-fA-F-]{36}$');
  static const _maxDisplayPayloadChars = 64 * 1024;

  final SessionService sessions;
  final MessageService messages;
  final TurnManager turns;
  final SessionMutationCoordinator mutations;
  final SseBroadcast? updates;
  final DateTime Function() clock;
  final ConversationFailpoint? failpoint;
  final MessageRedactor _redactor;
  final ToolApprovalResponder? approvalResponder;
  final ToolApprovalValidator? approvalValidator;
  final ConversationReferenceValidator? referenceValidator;
  final ConversationBranchFailpoint? branchFailpoint;
  final ProjectService? projects;
  final String ownerWorkspaceDir;
  final Map<String, EffectiveContextCapabilities> contextCapabilities;
  final String defaultProvider;
  final LogicalAgentSessionService? titleAgents;
  final Map<String, Future<void>> _recoveries = {};
  final Set<Future<void>> _pendingWork = {};
  bool _stopping = false;
  ConversationWorkSignalObserver? _turnStartedObserver;
  ConversationWorkSignalObserver? _inputRequestedObserver;
  final ProcessAttachmentResolver? processAttachmentResolver;
  final ProcessAttachmentCopier? processAttachmentCopier;
  final void Function(String)? clearProcessAttachments;

  new({
    required this.sessions,
    required this.messages,
    required this.turns,
    required this.mutations,
    this.updates,
    DateTime Function()? clock,
    this.failpoint,
    MessageRedactor? redactor,
    this.approvalResponder,
    this.approvalValidator,
    this.referenceValidator,
    this.branchFailpoint,
    this.projects,
    required this.ownerWorkspaceDir,
    this.contextCapabilities = const {},
    this.defaultProvider = 'claude',
    this.titleAgents,
    this.processAttachmentResolver,
    this.processAttachmentCopier,
    this.clearProcessAttachments,
  }) : clock = clock ?? DateTime.now,
       _redactor = redactor ?? MessageRedactor();

  /// Prevents new dispatch and holds queued work while existing turns settle.
  ///
  /// The flag is set before this returns. The returned future waits for accepted mutations, and one of those may be
  /// waiting for a lane held by an active turn, so a caller that cancels turns must do so without awaiting it first.
  Future<void> beginShutdown() {
    _stopping = true;
    return mutations.drain();
  }

  /// Waits for retained outcomes and background writes before storage closes.
  Future<void> drain() async {
    while (_pendingWork.isNotEmpty) {
      await Future.wait(_pendingWork.toList(), eagerError: false);
    }
  }

  void setInboxObservers({
    required ConversationWorkSignalObserver turnStarted,
    required ConversationWorkSignalObserver inputRequested,
  }) {
    if (_turnStartedObserver != null || _inputRequestedObserver != null) {
      throw StateError('Conversation inbox observers are already registered');
    }
    _turnStartedObserver = turnStarted;
    _inputRequestedObserver = inputRequested;
  }

  Session requireSession(Session? session, {bool writable = false}) {
    if (session == null) {
      throw const ConversationMutationException(404, 'SESSION_NOT_FOUND', 'Session not found');
    }
    if (writable && session.type == SessionType.archive) {
      throw const ConversationMutationException(403, 'FORBIDDEN', 'Cannot send to archived session');
    }
    if (writable && session.type == SessionType.task) {
      throw const ConversationMutationException(403, 'FORBIDDEN', 'Task sessions are managed via the task API');
    }
    return session;
  }

  /// With [currentOnly], reads just the live work and pending approvals instead of the whole history.
  /// A file-backed or process-retained session still returns everything it holds.
  Future<ConversationState> snapshot(String sessionId, {bool currentOnly = false}) =>
      _snapshot(sessionId, currentOnly: currentOnly);

  Future<EffectiveConversationContext> newChatContext(String? projectId) => _newChatContext(projectId);

  Future<void> initializeNewChat(String sessionId, EffectiveConversationContext context) =>
      _initializeNewChat(sessionId, context);

  /// Atomically stages the full context used by subsequently admitted turns.
  Future<ConversationState> updateContext({
    required String sessionId,
    required int expectedRevision,
    required String? projectId,
    required String directory,
    required String provider,
    String? model,
    String? effort,
    List<Map<String, dynamic>> attachments = const [],
    List<Map<String, dynamic>> references = const [],
  }) => _updateContext(
    sessionId: sessionId,
    expectedRevision: expectedRevision,
    projectId: projectId,
    directory: directory,
    provider: provider,
    model: model,
    effort: effort,
    attachments: attachments,
    references: references,
  );

  Future<ConversationState> recordTelemetry(String sessionId, SessionContextTelemetry telemetry) =>
      _recordTelemetry(sessionId, telemetry);

  Future<List<Message>> visibleMessages(String sessionId) => _visibleMessages(sessionId);

  Future<Map<String, Object?>> historyWindow(
    String sessionId, {
    int count = 200,
    int? beforeCursor,
    String? aroundMessageId,
  }) async {
    if (count < 1 || count > 200) {
      throw const ConversationMutationException(400, 'INVALID_HISTORY_WINDOW', 'count must be between 1 and 200');
    }
    if (beforeCursor != null && aroundMessageId != null) {
      throw const ConversationMutationException(
        400,
        'INVALID_HISTORY_WINDOW',
        'before_cursor and around_message_id cannot be combined',
      );
    }
    final state = await snapshot(sessionId);
    final List<Message> bounded;
    var targetState = 'available';
    if (aroundMessageId != null) {
      try {
        bounded = await messages.getMessagesAroundWhere(
          sessionId,
          aroundMessageId,
          include: (message) => state.includesMessage(message.id),
          before: count ~/ 2,
          after: count - (count ~/ 2) - 1,
        );
      } on ArgumentError {
        throw const ConversationMutationException(400, 'INVALID_MESSAGE_ID', 'around_message_id is malformed');
      }
      if (bounded.isEmpty) targetState = 'unavailable';
    } else if (beforeCursor != null) {
      bounded = await messages.getMessagesBeforeWhere(
        sessionId,
        beforeCursor,
        include: (message) => state.includesMessage(message.id),
        count: count + 1,
      );
    } else {
      bounded = await messages.getMessagesTailWhere(
        sessionId,
        include: (message) => state.includesMessage(message.id),
        count: count + 1,
      );
    }
    var hasEarlier = false;
    late final List<Message> visible;
    if (aroundMessageId != null) {
      visible = bounded;
      if (visible.isNotEmpty) {
        hasEarlier = (await messages.getMessagesBeforeWhere(
          sessionId,
          visible.first.cursor,
          include: (message) => state.includesMessage(message.id),
          count: 1,
        )).isNotEmpty;
      }
    } else {
      hasEarlier = bounded.length > count;
      visible = hasEarlier ? bounded.sublist(1) : bounded;
    }
    final visibleIds = visible.map((message) => message.id).toSet();
    final claimsByMessageId = <String, ConversationSubmissionClaim>{
      for (final submission in state.submissions)
        if (state.includesMessage(submission.messageId)) submission.messageId: submission,
    };
    final attempts = state.submissions
        .where((submission) => visibleIds.contains(submission.messageId))
        .map((submission) => submission.attemptId)
        .nonNulls
        .toSet();
    if (visible case [final first, ...]) {
      if (!claimsByMessageId.containsKey(first.id)) {
        final preceding = await messages.getMessagesBeforeWhere(
          sessionId,
          first.cursor,
          include: (message) => claimsByMessageId.containsKey(message.id),
          count: 1,
        );
        if (preceding.lastOrNull case final message?) {
          if (claimsByMessageId[message.id]?.attemptId case final attemptId?) attempts.add(attemptId);
        }
      }
    }
    return {
      'revision': state.revision,
      'messages': visible.map(_redactedMessageJson).toList(growable: false),
      'records': state.records
          .where(
            (record) =>
                attempts.contains(record.attemptId) ||
                (record.kind == ConversationRecordKind.contextChange &&
                    beforeCursor == null &&
                    aroundMessageId == null),
          )
          .map((record) => record.toJson())
          .toList(),
      'branches': state.branches
          .where(
            (branch) =>
                branch.completed &&
                (visibleIds.contains(branch.sourceMessageId) || visibleIds.contains(branch.destinationMessageId)),
          )
          .map((branch) => branch.toJson())
          .toList(growable: false),
      'has_earlier': hasEarlier,
      'earliest_cursor': visible.firstOrNull?.cursor,
      if (aroundMessageId != null) 'target': {'message_id': aroundMessageId, 'state': targetState},
    };
  }

  Map<String, Object?> _redactedMessageJson(Message message) => {
    ..._messageJson(message),
    'content': _redactor.redact(message.content),
  };

  /// Builds export data from the same bounded, visible history projection served to the UI.
  Future<Map<String, Object?>> preparedExport(
    String sessionId, {
    required FutureOr<Map<String, Object?>> Function(ConversationAttachmentManifest attachment) attachmentAvailability,
  }) async {
    final pages = <Map<String, Object?>>[];
    int? before;
    do {
      final page = await historyWindow(sessionId, count: 200, beforeCursor: before);
      pages.add(page);
      if (page['has_earlier'] != true) break;
      before = page['earliest_cursor'] as int?;
    } while (before != null);
    final state = await snapshot(sessionId);
    final server = messages.conversations?.attachments;
    final durable = server != null && (await sessions.getSession(sessionId))?.retention.isDurable == true;
    final visible = pages.reversed
        .expand((page) => page['messages']! as List)
        .cast<Map<String, Object?>>()
        .toList(growable: false);
    final visibleIds = visible.map((message) => message['id']! as String).toSet();
    final accepted = durable
        ? (await server.manifest(sessionId, visibleMessages: visibleIds)).map(ConversationAttachmentManifest.fromJson)
        : state.submissions
              .where((submission) => visibleIds.contains(submission.messageId))
              .expand((submission) => submission.attachments);
    final recordIds = <String>{};
    return {
      'messages': visible,
      'records': pages.reversed
          .expand((page) => page['records']! as List)
          .where((record) => record is Map && record['id'] is String && recordIds.add(record['id'] as String))
          .toList(growable: false),
      'branches': pages.reversed.expand((page) => page['branches']! as List).toSet().toList(growable: false),
      'attachments': [
        for (final attachment in accepted.toSet())
          {
            ...attachment.toJson(),
            'filename': _redactor.redact(attachment.filename),
            ...await attachmentAvailability(attachment),
          },
      ],
    };
  }

  Future<ConversationDisplayRecord> recordToolTransition({
    required String sessionId,
    required String attemptId,
    required String turnId,
    required String toolId,
    required String toolName,
    required ConversationRecordState state,
    Object? arguments,
    Object? result,
    int? elapsedMs,
  }) => mutations.run(sessionId, () async {
    final snapshot = await sessions.getDispatchState(sessionId, turnId: turnId, recordIds: [toolId]);
    _requireAttempt(snapshot, attemptId, turnId);
    return _recordToolTransition(
      sessionId,
      snapshot,
      attemptId: attemptId,
      turnId: turnId,
      toolId: toolId,
      toolName: toolName,
      state: state,
      arguments: arguments,
      result: result,
      elapsedMs: elapsedMs,
    );
  });

  Future<ConversationDisplayRecord> _recordToolTransition(
    String sessionId,
    ConversationState snapshot, {
    required String attemptId,
    required String turnId,
    required String toolId,
    required String toolName,
    required ConversationRecordState state,
    Object? arguments,
    Object? result,
    int? elapsedMs,
  }) async {
    final existing = snapshot.findRecord(toolId);
    final redactedToolName = _displayText(toolName);
    if (existing != null &&
        (existing.kind != ConversationRecordKind.tool ||
            existing.attemptId != attemptId ||
            existing.turnId != turnId ||
            existing.label != redactedToolName)) {
      throw const ConversationMutationException(409, 'HISTORY_IDENTITY_CONFLICT', 'Tool identity is already in use');
    }
    if (existing != null && _isTerminalRecordState(existing.state)) return existing;
    final now = clock().toUtc();
    final encodedArguments = arguments == null ? null : _displayPayload(arguments);
    final encodedResult = result == null ? null : _displayPayload(result);
    final truncated = (encodedArguments?.truncated ?? false) || (encodedResult?.truncated ?? false);
    if (existing != null &&
        existing.state == state &&
        (encodedResult == null || existing.result == encodedResult.text) &&
        (elapsedMs == null || existing.elapsedMs == elapsedMs) &&
        (!truncated || existing.isTruncated)) {
      return existing;
    }
    final record = existing == null
        ? ConversationDisplayRecord(
            id: toolId,
            attemptId: attemptId,
            turnId: turnId,
            kind: ConversationRecordKind.tool,
            state: state,
            label: redactedToolName,
            arguments: encodedArguments?.text,
            result: encodedResult?.text,
            isTruncated: truncated,
            elapsedMs: elapsedMs,
            createdAt: now,
            updatedAt: now,
          )
        : existing.copyWith(
            state: state,
            result: encodedResult?.text,
            isTruncated: existing.isTruncated || truncated,
            elapsedMs: elapsedMs,
            updatedAt: now,
          );
    await _persistSnapshot(sessionId, snapshot.putRecord(record));
    return record;
  }

  Future<void> retainRuntimeToolEvent(String sessionId, String turnId, BridgeEvent event) async {
    final toolId = switch (event) {
      ToolUseEvent(:final toolId) || ToolResultEvent(:final toolId) => toolId,
      _ => null,
    };
    if (toolId == null) return;
    await _runCallback(sessionId, turnId, toolId, (snapshot, attemptId) async {
      if (attemptId == null) return;
      if (event is ToolUseEvent) {
        await _recordToolTransition(
          sessionId,
          snapshot,
          attemptId: attemptId,
          turnId: turnId,
          toolId: event.toolId,
          toolName: event.toolName,
          state: ConversationRecordState.running,
          arguments: event.input,
        );
      } else if (event is ToolResultEvent) {
        await _recordToolTransition(
          sessionId,
          snapshot,
          attemptId: attemptId,
          turnId: turnId,
          toolId: event.toolId,
          toolName: snapshot.findRecord(event.toolId)?.label ?? 'tool',
          state: event.isError ? ConversationRecordState.failed : ConversationRecordState.succeeded,
          result: event.output,
        );
      }
    });
  }

  Future<ConversationDisplayRecord> recordApprovalRequest({
    required String sessionId,
    required String attemptId,
    required String turnId,
    required String requestId,
    required String action,
    required Object target,
    required DateTime expiresAt,
  }) => mutations.run(sessionId, () async {
    final snapshot = await sessions.getDispatchState(sessionId, turnId: turnId, recordIds: [requestId]);
    _requireAttempt(snapshot, attemptId, turnId);
    return _recordApprovalRequest(
      sessionId,
      snapshot,
      attemptId: attemptId,
      turnId: turnId,
      requestId: requestId,
      action: action,
      target: target,
      expiresAt: expiresAt,
    );
  });

  Future<ConversationDisplayRecord> _recordApprovalRequest(
    String sessionId,
    ConversationState snapshot, {
    required String attemptId,
    required String turnId,
    required String requestId,
    required String action,
    required Object target,
    required DateTime expiresAt,
  }) async {
    final existing = snapshot.findRecord(requestId);
    if (existing != null) {
      final redactedTarget = _displayPayload(target).text;
      if (existing.kind == ConversationRecordKind.approval &&
          existing.attemptId == attemptId &&
          existing.turnId == turnId &&
          existing.label == _displayText(action) &&
          existing.arguments == redactedTarget &&
          existing.expiresAt == expiresAt.toUtc()) {
        return existing;
      }
      throw const ConversationMutationException(409, 'HISTORY_IDENTITY_CONFLICT', 'Request identity is already in use');
    }
    final now = clock().toUtc();
    final record = ConversationDisplayRecord(
      id: requestId,
      attemptId: attemptId,
      turnId: turnId,
      kind: ConversationRecordKind.approval,
      state: ConversationRecordState.pending,
      label: _displayText(action),
      arguments: _displayPayload(target).text,
      expiresAt: expiresAt.toUtc(),
      createdAt: now,
      updatedAt: now,
    );
    await _persistSnapshot(sessionId, snapshot.putRecord(record));
    final observer = _inputRequestedObserver;
    if (observer != null) unawaited(_trackWork(observer(sessionId)));
    return record;
  }

  Future<void> retainRuntimeApproval(RuntimeToolApprovalRequest request) => _trackWork(
    _runCallback(request.sessionId, request.turnId, request.requestId, (snapshot, attemptId) async {
      if (attemptId == null) {
        throw const ConversationMutationException(
          409,
          'APPROVAL_ATTEMPT_UNAVAILABLE',
          'Approval request has no owning attempt',
        );
      }
      await _recordApprovalRequest(
        request.sessionId,
        snapshot,
        attemptId: attemptId,
        turnId: request.turnId,
        requestId: request.requestId,
        action: request.action,
        target: request.target,
        expiresAt: request.expiresAt,
      );
    }),
  );

  Future<void> closeRuntimeApproval(String sessionId, String turnId, String requestId, bool approved, bool expired) =>
      _trackWork(
        mutations.run(sessionId, () async {
          var state = await sessions.getDispatchState(sessionId, recordIds: [requestId]);
          final request = state.findRecord(requestId);
          if (request == null || request.kind != ConversationRecordKind.approval || request.turnId != turnId) return;
          if (request.state != ConversationRecordState.pending && request.state != ConversationRecordState.resolving) {
            return;
          }
          final closed = request.copyWith(
            state: expired
                ? ConversationRecordState.expired
                : approved
                ? ConversationRecordState.approved
                : ConversationRecordState.rejected,
            updatedAt: clock().toUtc(),
          );
          state = state.putRecord(closed);
          await _persistSnapshot(sessionId, state);
        }),
      );

  Future<ConversationDisplayRecord> resolveApproval({
    required String sessionId,
    required String attemptId,
    required String turnId,
    required String requestId,
    required bool approved,
    int? expectedRevision,
  }) => mutations.run(sessionId, () async {
    var snapshot = await sessions.getDispatchState(sessionId, turnId: turnId, recordIds: [requestId]);
    if (expectedRevision != null && snapshot.revision != expectedRevision) {
      throw ConversationMutationException(409, 'STALE_CONVERSATION_REVISION', 'Conversation state changed');
    }
    _requireAttempt(snapshot, attemptId, turnId);
    final request = snapshot.findRecord(requestId);
    if (request == null || request.kind != ConversationRecordKind.approval) {
      throw const ConversationMutationException(404, 'APPROVAL_NOT_FOUND', 'Approval request is unavailable');
    }
    if (request.attemptId != attemptId || request.turnId != turnId) {
      throw const ConversationMutationException(
        409,
        'APPROVAL_MISMATCH',
        'Approval request does not belong to this attempt',
      );
    }
    if (request.state != ConversationRecordState.pending) return request;
    final now = clock().toUtc();
    if (!request.expiresAt!.isAfter(now)) {
      final expired = request.copyWith(state: ConversationRecordState.expired, updatedAt: now);
      snapshot = snapshot.putRecord(expired);
      await _persistSnapshot(sessionId, snapshot);
      return expired;
    }
    final responder = approvalResponder;
    if (responder == null || approvalValidator?.call(sessionId, turnId, requestId) != true) {
      throw const ConversationMutationException(
        409,
        'APPROVAL_UNAVAILABLE',
        'This provider cannot accept runtime approval',
      );
    }
    final resolving = request.copyWith(state: ConversationRecordState.resolving, updatedAt: now);
    snapshot = snapshot.putRecord(resolving);
    await _persistSnapshot(sessionId, snapshot);
    try {
      await responder(sessionId, turnId, requestId, approved);
    } catch (_) {
      final unavailable = resolving.copyWith(
        state: ConversationRecordState.unavailable,
        result: 'Decision delivery could not be confirmed',
        updatedAt: clock().toUtc(),
      );
      snapshot = snapshot.putRecord(unavailable);
      await _persistSnapshot(sessionId, snapshot);
      throw const ConversationMutationException(
        409,
        'APPROVAL_UNAVAILABLE',
        'Approval request is no longer live at the provider',
      );
    }
    final resolved = resolving.copyWith(
      state: approved ? ConversationRecordState.approved : ConversationRecordState.rejected,
      updatedAt: clock().toUtc(),
    );
    snapshot = snapshot.putRecord(resolved);
    await _persistSnapshot(sessionId, snapshot);
    return resolved;
  });

  Future<ConversationAdmission> retry({
    required String sessionId,
    required String sourceAttemptId,
    required String mutationId,
  }) async {
    final sourceState = await snapshot(sessionId);
    final repeated = sourceState.findBranch(mutationId);
    if (repeated != null) {
      if (repeated.kind != ConversationBranchKind.retry ||
          repeated.sourceSessionId != sessionId ||
          repeated.sourceAttemptId != sourceAttemptId) {
        throw const ConversationMutationException(
          409,
          'HISTORY_IDENTITY_CONFLICT',
          'Mutation identity belongs to a different recovery action',
        );
      }
      final current = await snapshot(repeated.destinationSessionId);
      final submission = current.submissions
          .where((item) => item.messageId == repeated.destinationMessageId)
          .firstOrNull;
      if (submission == null) {
        throw const ConversationMutationException(409, 'RECOVERY_INTEGRITY_FAILED', 'Linked retry is incomplete');
      }
      return ConversationAdmission(submission: submission, snapshot: current, replayed: true);
    }
    final source = sourceState.submissions.where((item) => item.attemptId == sourceAttemptId).firstOrNull;
    if (source == null) {
      throw const ConversationMutationException(404, 'ATTEMPT_NOT_FOUND', 'Source attempt is unavailable');
    }
    final failedOrCancelled =
        source.workState == ConversationWorkState.failed || source.workState == ConversationWorkState.cancelled;
    final retryable = switch ((messages.conversations, source.turnId)) {
      (final store?, final turn?) when failedOrCancelled || source.workState == ConversationWorkState.uncertain =>
        await store.canRetryProvider(turn, failedOrCancelled: failedOrCancelled),
      _ => failedOrCancelled,
    };
    if (!retryable) {
      throw const ConversationMutationException(
        409,
        'ATTEMPT_NOT_RETRYABLE',
        'Only failed or cancelled attempts can retry',
      );
    }
    await _revalidateContext(source.admittedContext!);
    return mutations.run(
      sessionId,
      () => _submitLocked(
        sessionId: sessionId,
        submissionId: mutationId,
        revisionId: '$mutationId-retry',
        message: source.message,
        attachments: [
          for (final attachment in source.attachments) {'id': attachment.id},
        ],
        references: source.references,
        retainedContext: source.admittedContext,
        expectedLifetime: sourceState.lifetime,
        retryOf: source,
      ),
    );
  }

  Future<Map<String, Object?>> branchFromMessage({
    required String sessionId,
    required String sourceMessageId,
    required String mutationId,
    required ConversationBranchKind kind,
    String? editedMessage,
    int? expectedRevision,
  }) => mutations.run(sessionId, () async {
    if (kind == ConversationBranchKind.retry) {
      throw const ConversationMutationException(400, 'INVALID_BRANCH_KIND', 'Retry uses an attempt boundary');
    }
    var sourceState = await sessions.getConversationState(sessionId);
    final intent = sha256
        .convert(utf8.encode(jsonEncode([kind.name, sourceMessageId, editedMessage?.trim()])))
        .toString();
    final repeated = sourceState.findBranch(mutationId);
    if (repeated != null) {
      if (repeated.intent != intent ||
          repeated.kind != kind ||
          repeated.sourceSessionId != sessionId ||
          repeated.sourceMessageId != sourceMessageId) {
        throw const ConversationMutationException(
          409,
          'HISTORY_IDENTITY_CONFLICT',
          'Mutation identity belongs to a different recovery action',
        );
      }
      if (repeated.completed) {
        final destination = await sessions.getSession(repeated.destinationSessionId);
        if (destination == null ||
            destination.type == SessionType.archive ||
            (await sessions.getConversationState(destination.id)).lifetime != 0) {
          throw const ConversationMutationException(
            409,
            'STALE_CONVERSATION_LIFETIME',
            'The destination has been retired',
          );
        }
        await _revalidateContext((await sessions.getConversationState(destination.id)).nextContext!);
        return repeated.toJson();
      }
    }
    if (repeated == null && expectedRevision != null && sourceState.revision != expectedRevision) {
      throw ConversationMutationException(
        409,
        'STALE_CONVERSATION_REVISION',
        'Conversation changed since this action was shown',
        current: sourceState,
      );
    }
    final sourceSession = await sessions.getSession(sessionId);
    if (sourceSession == null) {
      throw const ConversationMutationException(404, 'SESSION_NOT_FOUND', 'Source conversation is unavailable');
    }
    if (sourceSession.type == SessionType.channel ||
        sourceSession.type == SessionType.cron ||
        sourceSession.type == SessionType.task ||
        sourceSession.type == SessionType.logicalAgent ||
        sourceSession.type == SessionType.archive) {
      throw const ConversationMutationException(409, 'BRANCH_UNAVAILABLE', 'This conversation type cannot be branched');
    }
    final sourceMessages = await messages.getMessages(sessionId);
    final sourceMessage = sourceMessages.where((message) => message.id == sourceMessageId).firstOrNull;
    if (sourceMessage == null || !sourceState.includesMessage(sourceMessageId)) {
      throw const ConversationMutationException(404, 'MESSAGE_NOT_FOUND', 'Source message is unavailable');
    }
    final exchanges = selectAdmittedExchanges(sourceMessages);
    final boundary = exchanges.indexWhere(
      (exchange) => exchange.request.id == sourceMessageId || exchange.answer.id == sourceMessageId,
    );
    final boundaryExchange = boundary < 0 ? null : exchanges[boundary];
    final sourceClaim = sourceState.submissions.where((item) => item.messageId == sourceMessageId).firstOrNull;
    final ownerClaim = boundaryExchange == null
        ? sourceClaim
        : _submissionForTurn(sourceState, boundaryExchange.completion.turnId);
    if (ownerClaim != null && !ownerClaim.workState.isTerminal) {
      throw const ConversationMutationException(409, 'MESSAGE_NOT_COMPLETE', 'Active history cannot be branched');
    }
    if (kind == ConversationBranchKind.edit && sourceMessage.role != 'user') {
      throw const ConversationMutationException(409, 'EDIT_SOURCE_INVALID', 'Edit and continue requires a user prompt');
    }
    if (kind == ConversationBranchKind.fork && boundaryExchange == null) {
      throw const ConversationMutationException(
        409,
        'HISTORY_CUTOFF_UNAVAILABLE',
        'The selected original has no proven exchange boundary. Edit the request or start a new conversation.',
      );
    }
    final text = editedMessage?.trim();
    if (kind == ConversationBranchKind.edit && (text == null || text.isEmpty)) {
      throw const ConversationMutationException(400, 'INVALID_MESSAGE', 'Edited message must not be empty');
    }
    final prefix = exchanges.take(boundary < 0 ? 0 : boundary + (kind == ConversationBranchKind.fork ? 1 : 0)).toList();
    final editedReferences = kind == ConversationBranchKind.edit
        ? sourceClaim?.references ?? _originalReferences(sourceMessage)
        : const <Map<String, dynamic>>[];
    final retainedReferences = [
      for (final exchange in prefix)
        ...(_submissionForTurn(sourceState, exchange.completion.turnId)?.references ??
            _originalReferences(exchange.request)),
      ...editedReferences,
    ];
    final context = await _branchDestinationContext(sourceSession, sourceState, ownerClaim, repeated);
    await _validateReferences(context, retainedReferences);
    var branch =
        repeated ??
        ConversationBranchLink(
          mutationId: mutationId,
          intent: intent,
          kind: kind,
          sourceSessionId: sessionId,
          sourceMessageId: sourceMessageId,
          sourceAttemptId: ownerClaim?.attemptId,
          destinationSessionId: _uuid.v4(),
          destinationMessageId: const Uuid().v5(Namespace.url.value, 'dartclaw:branch:$sessionId:$mutationId'),
          creationPending: true,
          completed: false,
          createdAt: clock().toUtc(),
        );
    if (await _usesPostgres(sessionId)) {
      return _commitBranch(
        sourceSession,
        sourceState,
        branch,
        context,
        prefix,
        sourceMessage,
        sourceClaim,
        editedReferences,
        text,
      );
    }
    if (repeated == null) {
      sourceState = sourceState.putBranch(branch);
      await _persistSnapshot(sessionId, sourceState);
      await branchFailpoint?.call('branch_reserved', branch);
    }
    final destinationId = branch.destinationSessionId;
    // Lock parent before child. Retire the creation permission before a delete
    // can remove the destination and its proof of an admitted edit.
    if (branch.creationPending) {
      await mutations.run(destinationId, () async {
        await _ensureBranchDestination(sourceSession, destinationId);
        branch = branch.copyWith(creationPending: false);
        sourceState = sourceState.putBranch(branch);
        await _persistSnapshot(sessionId, sourceState);
      });
    }
    await _ensureRecovered(destinationId);
    return mutations.run(
      destinationId,
      () => _continueBranchLocked(
        destinationContext: context,
        sourceSession: sourceSession,
        sourceState: sourceState,
        sourceMessage: sourceMessage,
        sourceClaim: sourceClaim,
        editedReferences: editedReferences,
        prefix: prefix,
        editedMessage: text,
        branch: branch,
      ),
    );
  });

  Future<Map<String, dynamic>> resolveAttachment(String sessionId, String attachmentId) async {
    if (!_attachmentIdPattern.hasMatch(attachmentId)) {
      throw const ConversationMutationException(400, 'UNKNOWN_ATTACHMENT', 'Attachment was not uploaded');
    }
    final session = await sessions.getSession(sessionId);
    if (session?.retention == ConversationRetention.process) {
      final resolved = processAttachmentResolver?.call(sessionId, attachmentId);
      if (resolved == null) {
        throw const ConversationMutationException(400, 'UNKNOWN_ATTACHMENT', 'Attachment was not uploaded');
      }
      return resolved;
    }
    if (messages.conversations?.attachments case final store?) {
      return readProtectedAttachment(store, sessionId, attachmentId);
    }
    return readStagedAttachment(_attachmentsDir(sessionId), attachmentId);
  }

  String _attachmentsDir(String sessionId) => p.join(messages.baseDir, sessionId, 'attachments');

  Future<ConversationAdmission> submit({
    required String sessionId,
    required String submissionId,
    required String revisionId,
    required String message,
    required List<Map<String, dynamic>> attachments,
    required List<Map<String, dynamic>> references,
    EffectiveConversationContext? retainedContext,
    int? expectedLifetime,
  }) async {
    _requireAdmission();
    return _ensureRecovered(sessionId).then(
      (_) => mutations.run(
        sessionId,
        () => _submitLocked(
          sessionId: sessionId,
          submissionId: submissionId,
          revisionId: revisionId,
          message: message,
          attachments: attachments,
          references: references,
          retainedContext: retainedContext,
          expectedLifetime: expectedLifetime,
        ),
      ),
    );
  }

  Future<ConversationAdmission> steer({
    required String sessionId,
    required String turnId,
    required int expectedRevision,
    required String submissionId,
    required String revisionId,
    required String message,
    required List<Map<String, dynamic>> attachments,
    required List<Map<String, dynamic>> references,
  }) async {
    _requireAdmission();
    await _ensureRecovered(sessionId);
    return mutations.run(
      sessionId,
      () => _submitLocked(
        sessionId: sessionId,
        submissionId: submissionId,
        revisionId: revisionId,
        message: message,
        attachments: attachments,
        references: references,
        steerTurnId: turnId,
        expectedRevision: expectedRevision,
      ),
    );
  }

  Future<ConversationAdmission> _submitLocked({
    required String sessionId,
    required String submissionId,
    required String revisionId,
    required String message,
    required List<Map<String, dynamic>> attachments,
    required List<Map<String, dynamic>> references,
    EffectiveConversationContext? retainedContext,
    int? expectedLifetime,
    String? steerTurnId,
    ConversationSubmissionClaim? retryOf,
    int? expectedRevision,
  }) async {
    _requireAdmission();
    requireSession(await sessions.getSession(sessionId), writable: true);
    // A refused steer returns the current state to its caller. An ordinary submission returns only its revision.
    var state = await sessions.getConversationState(sessionId, withRecords: steerTurnId != null);
    if (expectedLifetime != null && state.lifetime != expectedLifetime) {
      throw ConversationMutationException(
        409,
        'STALE_CONVERSATION_LIFETIME',
        'Conversation was cleared before the request was accepted',
        current: state,
      );
    }
    state = await _ensureContext(sessionId, state, persist: false);
    if (expectedRevision != null) _requireRevision(state, expectedRevision);
    if (steerTurnId != null) {
      final status = turns.turnStatus(sessionId);
      if (status.turnId != steerTurnId) {
        throw ConversationMutationException(
          409,
          'STALE_CONVERSATION_TURN',
          'The displayed turn is no longer active',
          current: state,
        );
      }
      if (!status.canCancel) {
        throw ConversationMutationException(
          409,
          'STEER_UNSUPPORTED',
          'Steer requires a cancellable active turn',
          current: state,
        );
      }
      if (_submissionForTurn(state, steerTurnId) == null) {
        throw ConversationMutationException(
          409,
          'STALE_CONVERSATION_TURN',
          'The displayed turn is no longer active',
          current: state,
        );
      }
    }
    final admittedContext = retainedContext ?? state.nextContext!;
    await _revalidateContext(admittedContext);
    await _validateReferences(admittedContext, references);
    final manifests = await _attachmentManifests(sessionId, attachments);
    final payloadDigest = _payloadDigest(
      revisionId: revisionId,
      message: message,
      attachments: manifests,
      references: references,
    );
    final existing = state.findSubmission(submissionId);
    if (retryOf != null && state.findBranch(submissionId)?.sourceAttemptId != retryOf.attemptId && existing != null) {
      throw const ConversationMutationException(
        409,
        'HISTORY_IDENTITY_CONFLICT',
        'Retry identity already belongs to another operation',
      );
    }
    if (existing != null) {
      if (existing.revisionId != revisionId || existing.payloadDigest != payloadDigest) {
        throw ConversationMutationException(
          409,
          'SUBMISSION_CONFLICT',
          'Submission identity already names a different revision',
          current: state,
        );
      }
      final recovered = await _recoverExisting(sessionId, state, existing);
      return ConversationAdmission(submission: recovered.submission, snapshot: recovered.snapshot, replayed: true);
    }
    if (steerTurnId != null) {
      state = await _stopLocked(sessionId, steerTurnId, state, rejectCompleted: true);
    }

    final now = clock().toUtc();
    final queued = turns.isActive(sessionId) || _hasBlockingDispatch(state) || _hasQueuedWork(state);
    var submission = _claim(
      submissionId: submissionId,
      revisionId: revisionId,
      messageId: _uuid.v4(),
      message: message,
      queued: queued,
      payloadDigest: payloadDigest,
      references: references,
      manifests: manifests,
      admittedContext: admittedContext,
      now: now,
    );
    if (retryOf != null) {
      state = state.putBranch(
        ConversationBranchLink(
          mutationId: submissionId,
          kind: ConversationBranchKind.retry,
          sourceSessionId: sessionId,
          sourceMessageId: retryOf.messageId,
          sourceAttemptId: retryOf.attemptId,
          destinationSessionId: sessionId,
          destinationMessageId: submission.messageId,
          destinationAttemptId: submission.attemptId,
          createdAt: now,
        ),
      );
    }
    var next = state.put(submission);
    if (!await _usesPostgres(sessionId)) await _persist(sessionId, next, submission, 'preparing_claim');
    final committed = await _completeDurableSequence(sessionId, next, submission);
    submission = committed.submission;
    next = committed.snapshot;
    await sessions.setAutomaticTitleFallback(sessionId, _fallbackTitle(message));
    if (queued) return ConversationAdmission(submission: submission, snapshot: next, replayed: false);
    return _dispatch(sessionId, next, submission, replayed: false);
  }

  ConversationSubmissionClaim _claim({
    required String submissionId,
    required String revisionId,
    required String messageId,
    required String message,
    required bool queued,
    required String payloadDigest,
    required List<Map<String, dynamic>> references,
    required List<ConversationAttachmentManifest> manifests,
    required EffectiveConversationContext admittedContext,
    required DateTime now,
    SubmissionCommitState commitState = SubmissionCommitState.preparing,
  }) => ConversationSubmissionClaim(
    submissionId: submissionId,
    revisionId: revisionId,
    messageId: messageId,
    attemptId: queued ? null : _uuid.v4(),
    queueId: queued ? _uuid.v4() : null,
    payloadDigest: payloadDigest,
    message: message,
    references: references,
    attachments: manifests,
    commitState: commitState,
    workState: queued ? ConversationWorkState.queued : ConversationWorkState.accepted,
    createdAt: now,
    updatedAt: now,
    admittedContext: admittedContext,
  );

  Future<ConversationAdmission> editQueueItem({
    required String sessionId,
    required String queueId,
    required int expectedRevision,
    required String revisionId,
    required String message,
    required List<Map<String, dynamic>> attachments,
    required List<Map<String, dynamic>> references,
  }) => _ensureRecovered(sessionId).then(
    (_) => mutations.run(sessionId, () async {
      final state = await sessions.getConversationState(sessionId);
      _requireRevision(state, expectedRevision);
      final current = _mutableQueueItem(state, queueId);
      final admittedContext = current.admittedContext;
      if (references.isNotEmpty && admittedContext == null) {
        throw ConversationMutationException(
          409,
          'QUEUE_CONTEXT_UNAVAILABLE',
          'Queued item has no admitted reference context',
          current: state,
        );
      }
      if (admittedContext != null) await _validateReferences(admittedContext, references);
      final manifests = await _attachmentManifests(sessionId, attachments);
      final digest = _payloadDigest(
        revisionId: revisionId,
        message: message,
        attachments: manifests,
        references: references,
      );
      final updated = current.copyWith(
        revisionId: revisionId,
        replacesRevisionId: current.revisionId,
        payloadDigest: digest,
        message: message,
        references: references,
        attachments: manifests,
        commitState: SubmissionCommitState.preparing,
        updatedAt: clock().toUtc(),
      );
      final next = state.put(updated);
      if (!await _usesPostgres(sessionId)) await _persist(sessionId, next, updated, 'queue_edit_preparing');
      return _completeDurableSequence(sessionId, next, updated);
    }),
  );

  Future<ConversationAdmission> removeQueueItem({
    required String sessionId,
    required String queueId,
    required int expectedRevision,
  }) => _ensureRecovered(sessionId).then(
    (_) => mutations.run(sessionId, () async {
      final state = await sessions.getConversationState(sessionId);
      _requireRevision(state, expectedRevision);
      final current = _submissionForQueue(state, queueId);
      if (current == null) {
        throw ConversationMutationException(404, 'QUEUE_ITEM_NOT_FOUND', 'Queue item not found', current: state);
      }
      if (current.workState == ConversationWorkState.removed) {
        return ConversationAdmission(submission: current, snapshot: state, replayed: true);
      }
      if (!_isPendingQueueItem(current)) {
        throw ConversationMutationException(409, 'QUEUE_ITEM_ALREADY_SENT', 'Already sent', current: state);
      }
      final removed = current.copyWith(workState: ConversationWorkState.removed, updatedAt: clock().toUtc());
      await _writeWorkRecords(sessionId, removed, allowUpdate: true);
      final next = state.put(removed);
      await _persist(sessionId, next, removed, 'queue_remove');
      return ConversationAdmission(submission: removed, snapshot: next, replayed: false);
    }),
  );

  Future<ConversationAdmission> releaseNext({required String sessionId, required int expectedRevision}) =>
      _ensureRecovered(sessionId).then(
        (_) => mutations.run(sessionId, () async {
          final state = await sessions.getConversationState(sessionId);
          _requireRevision(state, expectedRevision);
          if (_hasBlockingDispatch(state) || turns.isActive(sessionId)) {
            throw ConversationMutationException(
              409,
              'DISPATCH_ACTIVE',
              'Active work must settle first',
              current: state,
            );
          }
          final current = state.queue.where(_isPendingQueueItem).firstOrNull;
          if (current == null) {
            throw ConversationMutationException(
              404,
              'QUEUE_ITEM_NOT_FOUND',
              'No held queue item is available',
              current: state,
            );
          }
          if (current.commitState != SubmissionCommitState.committed) {
            throw ConversationMutationException(
              409,
              'SUBMISSION_INTEGRITY_FAILED',
              'Held work failed verification',
              current: state,
            );
          }
          final released = current.copyWith(
            attemptId: _uuid.v4(),
            workState: ConversationWorkState.accepted,
            updatedAt: clock().toUtc(),
          );
          await _writeWorkRecords(sessionId, released, allowUpdate: true);
          final next = state.put(released);
          await _persist(sessionId, next, released, 'queue_release');
          return _dispatch(sessionId, next, released, replayed: false);
        }),
      );

  Future<ConversationState> stop({required String sessionId, required String turnId, int? expectedRevision}) =>
      _ensureRecovered(sessionId).then(
        (_) => mutations.run(sessionId, () async {
          var state = await sessions.getConversationState(sessionId);
          if (expectedRevision != null && state.revision != expectedRevision) {
            throw ConversationMutationException(
              409,
              'STALE_CONVERSATION_REVISION',
              'Conversation changed since this action was shown',
              current: state,
            );
          }
          return _stopLocked(sessionId, turnId, state);
        }),
      );

  Future<ConversationState> _stopLocked(
    String sessionId,
    String turnId,
    ConversationState state, {
    bool rejectCompleted = false,
  }) async {
    final current = _submissionForTurn(state, turnId);
    if (current == null) {
      final outcome = turns.recentOutcome(sessionId, turnId);
      if (outcome != null) return state;
      throw ConversationMutationException(404, 'TURN_NOT_FOUND', 'Turn not found', current: state);
    }
    if (current.workState == ConversationWorkState.stopping || current.workState.isTerminal) return state;
    var stopping = current.copyWith(workState: ConversationWorkState.stopping, updatedAt: clock().toUtc());
    state = state.put(stopping);
    await _writeWorkRecords(sessionId, stopping, allowUpdate: true);
    await _persist(sessionId, state, stopping, 'stopping');
    final TurnCancelResult result;
    try {
      result = await turns.cancelTurnById(sessionId, turnId, TurnCancelReason.operatorCancel);
    } on TurnCancelException {
      await _restoreRefusedStop(sessionId, state, current);
      rethrow;
    }
    stopping = stopping.copyWith(
      workState: result.status == TurnWaitState.completed
          ? ConversationWorkState.completed
          : ConversationWorkState.cancelled,
      updatedAt: clock().toUtc(),
    );
    state = _holdPending(state.put(stopping));
    await _writeWorkRecords(sessionId, stopping, allowUpdate: true);
    await _writeQueueRecords(sessionId, state);
    await _persist(sessionId, state, stopping, 'stop_confirmed');
    // Settle before refusing, so a steer that lost the race leaves no claim mid-stop.
    if (rejectCompleted && result.status == TurnWaitState.completed) {
      throw ConversationMutationException(
        409,
        'STALE_CONVERSATION_TURN',
        'The displayed turn completed before it could be steered',
        current: state,
      );
    }
    return state;
  }

  /// Called under [mutations] after continuity for this session ends.
  Future<void> clearForReset(String sessionId) async {
    final _ = _recoveries.remove(sessionId);
    final state = await _completeClear(sessionId);
    _broadcast(sessionId, state.revision);
  }

  Future<ConversationState> _completeClear(String sessionId) => clearConversation(
    sessions: sessions,
    messages: messages,
    sessionId: sessionId,
    now: clock(),
    clearProcessAttachments: clearProcessAttachments,
  );

  Future<ConversationState> recoverAfterRestart(String sessionId) => mutations.run(sessionId, () async {
    requireSession(await sessions.getSession(sessionId));
    var state = await sessions.getConversationState(sessionId);
    if (state.clearing) {
      state = await _completeClear(sessionId);
      _broadcast(sessionId, state.revision);
      return state;
    }
    for (final record in state.records.where(
      (record) => record.kind == ConversationRecordKind.approval && record.state == ConversationRecordState.resolving,
    )) {
      state = state.putRecord(
        record.copyWith(
          state: ConversationRecordState.unavailable,
          result: 'Decision delivery could not be confirmed after restart',
          updatedAt: clock().toUtc(),
        ),
      );
    }
    await _cleanupAttachmentPartials(sessionId, state);
    final interrupted = state.submissions.where((claim) => claim.turnId != null && !claim.workState.isTerminal);
    final completed = interrupted.isEmpty
        ? const <String, String>{}
        : await _usesPostgres(sessionId)
        ? await messages.conversations!.settledRequests(
            sessionId,
            state.lifetime,
            interrupted.map((claim) => claim.turnId!).toList(),
          )
        : {
            for (final pair in selectAdmittedExchanges(await messages.getMessages(sessionId)))
              pair.completion.turnId: pair.request.id,
          };
    for (final current in List<ConversationSubmissionClaim>.of(state.submissions)) {
      var updated = current;
      if (current.commitState == SubmissionCommitState.preparing) {
        try {
          final recovered = await _completeDurableSequence(sessionId, state, current);
          state = recovered.snapshot;
          updated = recovered.submission;
        } catch (error) {
          updated = current.copyWith(
            commitState: SubmissionCommitState.integrityFailed,
            workState: ConversationWorkState.held,
            detail: '$error',
            updatedAt: clock().toUtc(),
          );
          state = state.put(updated);
        }
      }
      if (updated.workState
          case ConversationWorkState.dispatching || ConversationWorkState.running || ConversationWorkState.stopping) {
        final proven = completed[updated.turnId] == updated.messageId;
        updated = updated.copyWith(
          workState: proven ? ConversationWorkState.completed : ConversationWorkState.uncertain,
          updatedAt: clock().toUtc(),
        );
        if (proven) await _writeWorkRecords(sessionId, updated, allowUpdate: true);
        state = state.put(updated);
      } else if (updated.workState == ConversationWorkState.queued) {
        updated = updated.copyWith(workState: ConversationWorkState.held, updatedAt: clock().toUtc());
        state = state.put(updated);
      }
    }
    await _writeQueueRecords(sessionId, state);
    await sessions.updateConversationState(sessionId, state);
    _broadcast(sessionId, state.revision);
    return state;
  });

  Future<ConversationAdmission> _dispatch(
    String sessionId,
    ConversationState state,
    ConversationSubmissionClaim submission, {
    required bool replayed,
  }) async {
    if (submission.commitState != SubmissionCommitState.committed) {
      throw StateError('Only a committed submission may dispatch');
    }
    _requireAdmission();
    final context = submission.admittedContext ?? state.nextContext;
    if (context == null) throw StateError('Submission has no admitted context');
    final Message original;
    final Map<String, dynamic> input;
    try {
      await _revalidateContext(context);
      await _validateReferences(context, submission.references);
      (original, input) = await _verifyCommittedSubmission(sessionId, submission);
    } catch (error) {
      final failed = submission.copyWith(
        commitState: SubmissionCommitState.integrityFailed,
        workState: ConversationWorkState.held,
        detail: error is ConversationMutationException ? error.message : '$error',
        updatedAt: clock().toUtc(),
      );
      final failedState = state.put(failed);
      await _writeWorkRecords(sessionId, failed, allowUpdate: true);
      await _persist(sessionId, failedState, failed, 'integrity_failed');
      throw ConversationMutationException(
        409,
        'SUBMISSION_INTEGRITY_FAILED',
        'Committed submission failed integrity checks',
        current: failedState,
      );
    }
    var dispatching = submission.copyWith(workState: ConversationWorkState.dispatching, updatedAt: clock().toUtc());
    var next = (await _settleUncertainDispatches(sessionId, state)).put(dispatching).admitContext(context);
    await _writeWorkRecords(sessionId, dispatching, allowUpdate: true);
    await _persist(sessionId, next, dispatching, 'dispatch_marker');
    final String turnId;
    try {
      final session = await sessions.getSession(sessionId);
      turnId = await turns.reserveContextTurn(
        sessionId,
        provider: context.provider,
        directory: context.directory,
        model: context.model,
        effort: context.effort,
        promptScope: PromptScope.primary,
        origin: (channel: ChannelType.web.name, contact: null, group: false),
        provenance: TurnProvenance.web(sessionKey: session?.channelKey),
      );
    } on BusyTurnException {
      final (:submission, :snapshot) = await _undispatch(
        sessionId,
        next,
        dispatching,
        workState: ConversationWorkState.queued,
        detail: 'Waiting for provider capacity',
        boundary: 'dispatch_deferred',
      );
      unawaited(_redispatchWhenCapacityFrees(sessionId));
      return ConversationAdmission(submission: submission, snapshot: snapshot, replayed: replayed);
    } on TurnAdmissionClosedException {
      final (submission: _, :snapshot) = await _undispatch(
        sessionId,
        next,
        dispatching,
        workState: ConversationWorkState.held,
        detail: 'The server shut down before this message started',
        boundary: 'dispatch_refused_at_shutdown',
      );
      throw ConversationMutationException(503, 'SERVER_STOPPING', 'The server is shutting down', current: snapshot);
    } catch (error) {
      await _undispatch(
        sessionId,
        next,
        dispatching,
        workState: ConversationWorkState.held,
        detail: '$error',
        boundary: 'dispatch_failed',
      );
      rethrow;
    }
    dispatching = dispatching.copyWith(
      workState: ConversationWorkState.running,
      turnId: turnId,
      updatedAt: clock().toUtc(),
    );
    next = next.put(dispatching);
    await _writeWorkRecords(sessionId, dispatching, allowUpdate: true);
    await _persist(sessionId, next, dispatching, 'turn_reserved');
    final observer = _turnStartedObserver;
    if (observer != null) unawaited(_trackWork(observer(sessionId)));
    try {
      messages.publishMessage(original);
      turns.executeTurn(sessionId, turnId, [input], source: 'web');
      await _hit('turn_execute', dispatching);
      unawaited(_trackWork(_observeOutcome(sessionId, turnId)));
    } catch (_) {
      turns.releaseTurn(sessionId, turnId);
      rethrow;
    }
    return ConversationAdmission(submission: dispatching, snapshot: next, replayed: replayed);
  }

  /// Claims and applies the sole schema-bound title request for a conversation.
  Future<void> generateTitleAfterFirstExchange(String sessionId) async {
    final agents = titleAgents;
    if (agents == null) return;
    final session = await sessions.getSession(sessionId);
    if (session == null || !session.retention.isDurable) return;
    final claimed = await sessions.claimAutomaticTitle(sessionId);
    if (claimed == null) return;
    final first = selectAdmittedExchanges(await _visibleMessages(sessionId)).firstOrNull;
    if (first == null) return;
    final agent = AgentDefinition(
      id: 'session-title-$sessionId',
      description: 'Generate a concise conversation title',
      prompt: 'Return a concise title for the supplied first exchange.',
      // Reads untrusted conversation text; an empty set would be unrestricted on a host worker.
      allowedTools: const {TaskToolFilterGuard.noToolsPolicy},
      outputSchema: const {
        'type': 'object',
        'properties': {
          'title': {'type': 'string'},
        },
        'required': ['title'],
        'additionalProperties': false,
      },
    );
    final String title;
    try {
      final reply = await agents.runOneShot(
        agent: agent,
        message: jsonEncode({'user': first.request.content, 'assistant': first.answer.content}),
      );
      title = ((reply.value as Map)['title'] as String).trim();
    } on StateError {
      return;
    }
    if (title.isEmpty || title.length > 120) return;
    await sessions.applyAutomaticTitle(sessionId, title, expectedRevision: claimed.titleRevision);
  }

  Future<Map<String, dynamic>> messageForTurn(Message active) async {
    final sessionId = active.sessionId;
    final activeMetadata = originalMetadata(active);
    final staged = [
      if (activeMetadata?['attachments'] case final List<dynamic> attachments)
        for (final attachment in attachments.whereType<Map<String, dynamic>>())
          if (attachment['id'] case final String id) {...await resolveAttachment(sessionId, id), ...attachment},
    ];
    return _turnEntry(active, staged);
  }

  Future<Map<String, dynamic>> _turnEntry(Message active, List<Map<String, dynamic>> staged) async {
    final images = await turnImages(_attachmentsDir(active.sessionId), staged);
    return {
      ..._messageJson(active),
      ...admittedUserEntry(active, staged: staged),
      admittedRequestIdKey: active.id,
      if (images.isNotEmpty) 'images': images,
    };
  }

  void _requireAttempt(ConversationState state, String attemptId, String turnId) {
    for (final submission in state.submissions) {
      if (submission.attemptId == attemptId && submission.turnId == turnId) return;
    }
    throw const ConversationMutationException(409, 'ATTEMPT_MISMATCH', 'Attempt does not own this turn');
  }
}

Map<String, Object?> _messageJson(Message message) => {
  'id': message.id,
  'sessionId': message.sessionId,
  'role': message.role,
  'content': message.content,
  'cursor': message.cursor,
  'metadata': message.metadata == null ? null : _tryJson(message.metadata!),
  'createdAt': message.createdAt.toUtc().toIso8601String(),
};

Object? _tryJson(String value) {
  try {
    return jsonDecode(value);
  } on FormatException {
    return value;
  }
}

bool _sameContext(EffectiveConversationContext left, EffectiveConversationContext right) =>
    left.projectId == right.projectId &&
    left.directory == right.directory &&
    left.referenceRoot == right.referenceRoot &&
    left.provider == right.provider &&
    left.model == right.model &&
    left.effort == right.effort;

bool _isTerminalRecordState(ConversationRecordState state) =>
    state == ConversationRecordState.succeeded ||
    state == ConversationRecordState.failed ||
    state == ConversationRecordState.blocked;

String _payloadDigest({
  required String revisionId,
  required String message,
  required List<ConversationAttachmentManifest> attachments,
  required List<Map<String, dynamic>> references,
}) {
  final payload = jsonEncode({
    'revisionId': revisionId,
    'message': message,
    'attachments': attachments.map((attachment) => attachment.toJson()).toList(growable: false),
    'references': references,
  });
  return 'sha256:${sha256.convert(utf8.encode(payload))}';
}

String? _trimToNull(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

String _canonicalDirectory(String path) {
  final normalized = p.normalize(p.absolute(path));
  try {
    return p.normalize(Directory(normalized).resolveSymbolicLinksSync());
  } on FileSystemException {
    return normalized;
  }
}

String _fallbackTitle(String message) {
  final normalized = message.trim().replaceAll(RegExp(r'\s+'), ' ');
  final runes = normalized.runes.toList(growable: false);
  return runes.length <= 60 ? normalized : '${String.fromCharCodes(runes.take(57))}...';
}
