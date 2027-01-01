import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'turn_outcome.dart';
import 'turn_provenance.dart';

/// Manages agent turn lifecycle: start, stream, cancel, and drain.
///
/// Host-owned agent turn lifecycle boundary.
abstract interface class TurnManager {
  /// Number of runners currently available to accept a new task.
  int get availableRunnerCount;

  Iterable<String> get activeSessionIds;

  bool isActive(String sessionId);

  String? activeTurnId(String sessionId);

  bool isActiveTurn(String sessionId, String turnId);

  TurnOutcome? recentOutcome(String sessionId, String turnId);

  /// Reserves a new turn slot for [sessionId]; [workerPolicy] overrides the
  /// execution placement otherwise derived from the session's pinned routing.
  ///
  /// [outputSchemaWhenSupported] declares that the caller validates the result
  /// host-side: a harness without typed readback gets [outputSchema] only where
  /// its provider can constrain the reply to it, and none otherwise. Left false,
  /// the caller needs the typed payload, so a harness without readback is
  /// refused by name.
  ///
  /// [provenance] is the host-built record of where the turn came from; it
  /// reaches MCP tools that opt in to it and nothing a model wrote can alter it.
  Future<String> reserveTurn(
    String sessionId, {
    String agentName = 'main',
    String? directory,
    String? model,
    String? effort,
    String? systemPromptOverride,
    ExecutionPolicy? workerPolicy,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
    bool outputSchemaWhenSupported = false,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? taskId,
    Duration? turnTimeout,
    bool isHumanInput = false,
    PromptScope? promptScope,
    List<String>? allowedTools,
    TurnOrigin? origin,
    TurnProvenance? provenance,
  });

  void executeTurn(
    String sessionId,
    String turnId,
    List<Map<String, dynamic>> messages, {
    String? source,
    String agentName = 'main',
  });

  void releaseTurn(String sessionId, String turnId);

  /// Clears runner-local and provider-side continuity for [sessionId].
  Future<void> resetSessionContinuity(String sessionId);

  /// Reserves and immediately executes a turn; [outputSchemaWhenSupported]
  /// carries the same contract as on [reserveTurn].
  Future<String> startTurn(
    String sessionId,
    List<Map<String, dynamic>> messages, {
    String? source,
    String agentName = 'main',
    String? model,
    String? effort,
    String? systemPromptOverride,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
    bool outputSchemaWhenSupported = false,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? taskId,
    Duration? turnTimeout,
    bool isHumanInput = false,
    List<String>? allowedTools,
    bool readOnly = false,
    PromptScope? promptScope,
    TurnOrigin? origin,
    TurnProvenance? provenance,
  });

  Future<void> cancelTurn(String sessionId);

  Future<void> waitForCompletion(String sessionId, {Duration timeout = const Duration(seconds: 10)});

  Future<TurnOutcome> waitForOutcome(String sessionId, String turnId);

  Future<List<String>> detectAndCleanOrphanedTurns();

  bool consumeRecoveryNotice(String sessionId);

  void setTaskToolFilter(List<String>? allowedTools);

  void setTaskReadOnly(bool readOnly);
}
