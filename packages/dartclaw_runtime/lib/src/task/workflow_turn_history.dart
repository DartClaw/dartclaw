import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' show MessageService, admittedRequestIdKey;

import '../conversation/admitted_exchanges.dart';
import '../conversation/turn_completion.dart';

/// Admits each workflow prompt against the step's retained-input authority.
final class WorkflowTurnHistory {
  new({
    required MessageService messages,
    required String? runId,
    required List<String>? allowedTools,
    required bool readOnly,
  }) : _messages = messages,
       // The finalizer retains its own step's authorized inputs. StepTurnRunner
       // enforces its separate empty execution grant on every finalizer turn.
       _grant = jsonEncode([runId, allowedTools == null ? null : (allowedTools.toSet().toList()..sort()), readOnly]);

  final MessageService _messages;
  final String _grant;

  Future<List<Map<String, dynamic>>> admit(
    String sessionId,
    String prompt, {
    required String turnId,
    String? channelScope,
  }) async {
    final active = await TurnCompletion.admit(
      _messages,
      sessionId: sessionId,
      turnId: turnId,
      content: prompt,
      replayScope: channelScope,
    );
    return [
      {
        ...admittedUserEntry(active),
        admittedRequestIdKey: active.id,
        channelReplayScopeKey: ?channelScope,
        workflowContinuityGrantKey: _grant,
      },
    ];
  }
}
