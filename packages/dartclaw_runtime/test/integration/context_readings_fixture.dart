import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner, TurnManager;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/api/sse_broadcast.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/concurrency/session_mutation_coordinator.dart';
import 'package:dartclaw_runtime/src/conversation/conversation_service.dart';
import 'package:dartclaw_runtime/src/execution_coordinator.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_runtime/src/turn_runner.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeCodexProcess;
import 'package:test/test.dart';

import '../conversation/provider_continuity_fixture.dart';

final class ContextReadingsFixture {
  final root = Directory.systemTemp.createTempSync('dartclaw_context_readings_');
  late final sessions = SessionService(baseDir: root.path);
  late final messages = MessageService(
    baseDir: root.path,
    retentionForSession: (id) async => (await sessions.getSession(id))?.retention ?? ConversationRetention.durable,
  );
  late final wire = ContinuityCodexWire(root);
  late final harness = wire.harness();
  final sse = SseBroadcast();
  final EventBus eventBus;
  final bool Function()? policy;
  final CompactionObservationWriter? writeCapture;
  final MessageRedactor? redactor;
  final warnings = <(String, int)>[];
  late final runner = buildRunner(harness, provider: 'codex');
  late final turns = TurnManager.fromCoordinator(
    coordinator: ExecutionCoordinator(primary: runner, providerCapacities: const {}, createWorker: (_) async => runner),
    turnLimits: const TurnLimitsConfig.defaults(),
  );
  late final conversations = ConversationService(
    sessions: sessions,
    messages: messages,
    turns: turns,
    mutations: SessionMutationCoordinator(),
    ownerWorkspaceDir: root.path,
    defaultProvider: 'codex',
  );

  TurnRunner buildRunner(AgentHarness harness, {required String provider}) => TurnRunner(
    turnLimits: const TurnLimitsConfig.defaults(),
    harness: harness,
    sessions: sessions,
    messages: messages,
    sseBroadcast: sse,
    eventBus: eventBus,
    providerPolicyScope: policy == null ? null : (_) => policy!(),
    writeCompactionObservation: writeCapture,
    redactor: redactor,
    providerId: provider,
    behavior: BehaviorFileService(workspaceDir: root.path, personalMemoryEnabled: false),
  );

  new(this.eventBus, {this.writeCapture, this.policy, this.redactor}) {
    addTearDown(() async {
      await conversations.beginShutdown();
      await turns.executions.dispose();
      await sse.dispose();
      await messages.dispose();
      await root.delete(recursive: true);
    });
    sse.subscribe().stream.transform(utf8.decoder).listen((frame) {
      if (!frame.startsWith('event: context_warning\n')) return;
      final body = jsonDecode(frame.split('data: ').last) as Map<String, dynamic>;
      warnings.add((body['sessionId'] as String, body['usagePercent'] as int));
    });
    turns.setContextTelemetryObserver((telemetry) async {
      await conversations.recordTelemetry(telemetry.sessionId, telemetry);
    });
  }

  Future<(int?, int?)> reading(Session session) async {
    final telemetry = (await conversations.snapshot(session.id)).telemetry!;
    return (telemetry.usedTokens, telemetry.contextWindowTokens);
  }

  Future<TurnOutcome> turn(
    Session session, {
    int? used,
    int? window,
    void Function(FakeCodexProcess, String, String)? before,
    bool settle = true,
    String? taskId,
    String response = 'Decision recorded',
  }) async {
    final result = await wire.drive(
      start(runner, session, taskId: taskId),
      response,
      beforeReply: (process, thread, turn) {
        if (used != null) {
          process.emitLine({
            'method': 'thread/tokenUsage/updated',
            'params': {
              'threadId': thread,
              'turnId': turn,
              'tokenUsage': {
                'last': {'inputTokens': used},
                'modelContextWindow': window,
              },
            },
          });
        }
        before?.call(process, thread, turn);
      },
      settle: settle,
    );
    expect(result.outcome.status, TurnStatus.completed, reason: result.outcome.errorMessage);
    return result.outcome;
  }

  Future<TurnOutcome> start(TurnRunner runner, Session session, {String? taskId}) async {
    await conversations.snapshot(session.id);
    final original = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'Keep this decision');
    final turn = await runner.reserveTurn(session.id, provenance: const TurnProvenance.web(), taskId: taskId);
    runner.executeTurn(session.id, turn, [
      {'role': 'user', 'content': original.content, admittedRequestIdKey: original.id},
    ], source: 'web');
    return runner.waitForOutcome(session.id, turn);
  }
}
