import 'package:dartclaw_core/dartclaw_core.dart' show AgentHarness, TurnOutcome, TurnProvenance, TurnStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../turn_runner.dart';

/// Runs one workflow step turn on a leased [TurnRunner].
final class StepTurnRunner {
  static const stepAgentName = 'workflow-step';

  final TurnRunner _runner;
  ({String sessionId, String turnId})? _execution;
  bool _stopping = false;

  bool get isStopping => _stopping;

  AgentHarness get harness => _runner.harness;

  String? channelReplayGrantFor(TurnProvenance? provenance) => _runner.channelReplayGrantFor(provenance);

  static TurnOutcome cancelledOutcome(String sessionId) => TurnOutcome(
    turnId: 'workflow-oneshot-cancelled',
    sessionId: sessionId,
    status: TurnStatus.cancelled,
    completedAt: DateTime.now(),
  );

  Future<void> stop() async {
    _stopping = true;
    final execution = _execution;
    if (execution != null) {
      await _runner.stopTaskTurn(execution.sessionId, execution.turnId);
    }
  }

  new(this._runner);

  Future<TurnOutcome> runStepTurn({
    required String sessionId,
    required Future<List<Map<String, dynamic>>> Function(String turnId) admit,
    String? directory,
    String? model,
    String? effort,
    String? taskId,
    List<String>? allowedTools,
    bool readOnly = false,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    Duration? turnTimeout,
    TurnProvenance? provenance,
  }) async {
    if (_stopping) return cancelledOutcome(sessionId);
    final turnId = await _runner.reserveAdmittedTurn(
      sessionId,
      agentName: stepAgentName,
      directory: directory,
      model: model,
      effort: effort,
      taskId: taskId,
      turnTimeout: turnTimeout,
      allowedTools: allowedTools,
      readOnly: readOnly,
      maxTurns: maxTurns,
      outputSchema: outputSchema,
      outputSchemaWhenSupported: true,
      providerSessionId: providerSessionId,
      requestProviderSessionResume: requestProviderSessionResume,
      promptScope: PromptScope.task,
      provenance: provenance,
    );

    if (_stopping) {
      _runner.waitForOutcome(sessionId, turnId).ignore();
      _runner.releaseTurn(sessionId, turnId);
      return cancelledOutcome(sessionId);
    }

    _execution = (sessionId: sessionId, turnId: turnId);
    try {
      final messages = await admit(turnId);
      if (_stopping) {
        _runner.waitForOutcome(sessionId, turnId).ignore();
        _runner.releaseTurn(sessionId, turnId);
        return cancelledOutcome(sessionId);
      }
      _runner.executeTurn(sessionId, turnId, messages, source: 'task', agentName: stepAgentName);
      return await _runner.waitForOutcome(sessionId, turnId);
    } catch (_) {
      if (_runner.isActiveTurn(sessionId, turnId)) _runner.releaseTurn(sessionId, turnId);
      rethrow;
    } finally {
      try {
        await _runner.waitForExecutionSettled(sessionId, turnId);
      } finally {
        _execution = null;
      }
    }
  }
}
