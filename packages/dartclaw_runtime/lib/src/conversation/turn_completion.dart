import 'dart:convert';

import 'package:uuid/uuid.dart';

import 'package:crypto/crypto.dart' show sha256;
import 'package:dartclaw_core/dartclaw_core.dart'
    show AllowlistRowRef, ChannelMessage, GroupEntry, MessageService, TurnStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ConversationRetention, ExecutionMode, Message;

import '../concurrency/session_mutation_coordinator.dart';

/// A terminal original's durable link to the request and its attempt.
final class TurnCompletion(
  final String requestId,
  final String turnId,
  final TurnStatus status, {
  final int? position,
  final String? channelReplayScope,
  final String? workflowGrant,
}) {
  /// Direct and worker surfaces bind the original to their reserved turn.
  static Future<Message> admit(
    MessageService messages, {
    required String sessionId,
    required String? turnId,
    required String content,
    String? metadata,
    String? submissionId,
    String? replayScope,
    List<ChannelMessage> channelInputs = const [],
  }) {
    if (turnId == null || messages.conversations == null) {
      return messages.insertMessage(sessionId: sessionId, role: 'user', content: content, metadata: metadata);
    }
    const uuid = Uuid();
    final intent = sha256.convert(utf8.encode(jsonEncode([content, metadata, replayScope]))).toString();
    return messages.insertMessageWithIdentity(
      role: 'user',
      sessionId: sessionId,
      messageId: uuid.v4(),
      content: content,
      metadata: metadata,
      createdAt: DateTime.now(),
      channelInputs: channelInputs,
      admission: (turnId: turnId, submissionId: submissionId ?? uuid.v4(), revisionId: uuid.v4(), intent: intent),
    );
  }

  static const _key = 'turnCompletion';

  // All runners that write through the same message store share the completion sequence.
  static final _settlement = Expando<SessionMutationCoordinator>();

  static Future<T> withSettlement<T>(MessageService messages, String sessionId, Future<T> Function() action) =>
      (_settlement[messages] ??= SessionMutationCoordinator()).run(sessionId, action);

  static Future<Message> persistFailure(
    MessageService messages, {
    required String sessionId,
    required String? requestId,
    required String turnId,
    required TurnStatus status,
    required String content,
    int? expectedLifetime,
  }) => _terminal(messages, sessionId, requestId, turnId, content, status, expectedLifetime, null, null);

  static Future<Message> persistSuccess(
    MessageService messages, {
    required String sessionId,
    required String? requestId,
    required String turnId,
    required String answer,
    int? expectedLifetime,
    String? channelReplayScope,
    String? workflowGrant,
  }) => _terminal(
    messages,
    sessionId,
    requestId,
    turnId,
    answer,
    TurnStatus.completed,
    expectedLifetime,
    channelReplayScope,
    workflowGrant,
  );

  static Future<Message> _terminal(
    MessageService messages,
    String sessionId,
    String? requestId,
    String turnId,
    String answer,
    TurnStatus status,
    int? expectedLifetime,
    String? channelReplayScope,
    String? workflowGrant,
  ) async {
    final success = status == TurnStatus.completed;
    String? wire(int? position) => encode(
      requestId,
      turnId,
      status,
      position: position,
      channelReplayScope: channelReplayScope,
      workflowGrant: workflowGrant,
    );
    if (requestId == null || !success && messages.conversations == null) {
      return messages.insertMessage(sessionId: sessionId, role: 'assistant', content: answer, metadata: wire(null));
    }
    Future<Message> store({int? position}) => messages.insertMessageWithIdentity(
      sessionId: sessionId,
      messageId: const Uuid().v4(),
      role: 'assistant',
      content: answer,
      createdAt: DateTime.now(),
      metadata: wire(position),
      expectedLifetime: expectedLifetime,
      settlement: (
        turnId: turnId,
        requestId: requestId,
        completed: success,
        findingsScope: success && workflowGrant == null ? channelReplayScope ?? 'personal' : null,
        encode: wire,
      ),
    );
    if (messages.conversations != null &&
        (!success || await messages.retentionForSession?.call(sessionId) != ConversationRetention.process)) {
      return store();
    }
    return withSettlement(messages, sessionId, () async {
      final originals = await messages.getMessages(sessionId);
      if (!originals.any((original) => original.id == requestId && original.role == 'user')) {
        throw StateError('The admitted request is unavailable');
      }
      var position = 0;
      for (final original in originals.where((original) => original.role == 'assistant')) {
        final completion = decode(original.metadata);
        if (completion == null) continue;
        if (completion.turnId == turnId) {
          if (completion.requestId == requestId &&
              completion.status == TurnStatus.completed &&
              completion.channelReplayScope == channelReplayScope &&
              completion.workflowGrant == workflowGrant &&
              original.content == answer) {
            return original;
          }
          throw StateError('The turn already has a different terminal original');
        }
        final previous = completion.position;
        if (previous != null && previous > position) position = previous;
      }
      return store(position: position + 1);
    });
  }

  static String? encode(
    String? requestId,
    String turnId,
    TurnStatus status, {
    int? position,
    String? channelReplayScope,
    String? workflowGrant,
  }) => requestId == null
      ? null
      : jsonEncode({
          _key: {
            'requestId': requestId,
            'turnId': turnId,
            'status': status.name,
            'position': ?position,
            channelReplayScopeKey: ?channelReplayScope,
            workflowContinuityGrantKey: ?workflowGrant,
          },
        });

  static TurnCompletion? decode(String? metadata) {
    if (metadata == null) return null;
    try {
      final decoded = jsonDecode(metadata);
      if (decoded case {
        _key:
            final Map<String, dynamic> link &&
            {'requestId': final String requestId, 'turnId': final String turnId, 'status': final String status},
      }) {
        final terminal = TurnStatus.values.where((value) => value.name == status).firstOrNull;
        final position = link['position'];
        final scope = link[channelReplayScopeKey];
        final grant = link[workflowContinuityGrantKey];
        if (terminal == null ||
            requestId.isEmpty ||
            turnId.isEmpty ||
            (position != null && (position is! int || position < 1 || terminal != TurnStatus.completed)) ||
            (scope != null && (scope is! String || scope.isEmpty || terminal != TurnStatus.completed)) ||
            (grant != null && (grant is! String || grant.isEmpty || terminal != TurnStatus.completed))) {
          return null;
        }
        return TurnCompletion(
          requestId,
          turnId,
          terminal,
          position: position as int?,
          channelReplayScope: scope as String?,
          workflowGrant: grant as String?,
        );
      }
      return null;
    } on FormatException {
      return null;
    }
  }
}

/// Speaker metadata prepared from the channel admission, never from message text.
final class ChannelSpeaker(final String? id, final String? displayName) {
  /// Frame the speaker in the user input while keeping it out of privileged instructions.
  String frame(String text) {
    final speaker = jsonEncode({'id': id, 'name': ?displayName}).replaceAll('<', r'\u003c');
    return '[Channel sender $speaker]\n$text';
  }
}

/// Opaque grant of the admitted channel request, copied into successful completion metadata.
const channelReplayScopeKey = 'channelReplayScope';

const workflowContinuityGrantKey = 'workflowContinuityGrant';

const channelSpeakerKey = 'channelSpeaker';

/// Identifies the grant and execution binding under which a channel answer was admitted.
String? channelReplayScope(
  AllowlistRowRef? ref,
  GroupEntry? row, {
  required ExecutionMode? mode,
  required String? profile,
}) {
  if (ref == null || row == null || ref.rowId != row.id) return null;
  final parts = [ref.id, row.agent, row.domains?.values, row.development, mode?.name, profile];
  return sha256.convert(utf8.encode(jsonEncode(parts))).toString();
}
