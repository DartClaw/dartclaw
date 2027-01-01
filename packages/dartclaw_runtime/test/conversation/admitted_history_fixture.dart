import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/src/conversation/conversation_service.dart';
import 'package:dartclaw_runtime/src/conversation/human_command_catalog.dart';
import 'package:dartclaw_runtime/src/conversation/product_conversation_search.dart';
import 'package:dartclaw_runtime/src/conversation/turn_attachments.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness, InMemoryFullTextIndex;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

final class AdmittedHistoryFixture {
  final root = Directory.systemTemp.createTempSync('dartclaw_admitted_history_');
  late SessionService sessions;
  late MessageService messages;
  late MemoryFileService memory;
  late FakeAgentHarness harness;
  late ExecutionCoordinator coordinator;
  late TurnManager turns;
  late TurnRunner runner;
  late ConversationService conversation;
  late Handler handler;

  final GuardChain? guards;
  final ConversationFailpoint? failpoint;

  final bool resetRoutes;
  final bool workerLane;
  final Future<void> Function(TurnOutcome)? afterOutcome;

  new({this.guards, this.failpoint, this.resetRoutes = false, this.workerLane = false, this.afterOutcome});

  void open() {
    sessions = SessionService(baseDir: root.path);
    messages = MessageService(
      baseDir: root.path,
      retentionForSession: (id) async => (await sessions.getSession(id))?.retention,
    );
    memory = MemoryFileService(corpusService: MemoryCorpusService(workspaceDir: root.path));
    harness = FakeAgentHarness();
    TurnRunner makeRunner(FakeAgentHarness worker) => TurnRunner(
      harness: worker,
      messages: messages,
      behavior: BehaviorFileService(workspaceDir: root.path, personalMemoryEnabled: false),
      sessions: sessions,
      memoryFile: memory,
      guardChain: guards,
      turnLimits: const TurnLimitsConfig.defaults(),
      providerId: 'claude',
    );
    runner = makeRunner(harness);
    final primary = workerLane ? makeRunner(FakeAgentHarness()) : runner;
    coordinator = ExecutionCoordinator(
      providerCapacities: workerLane ? const {'claude': 1} : const {},
      primary: primary,
      admitExecution: (request) => primary.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
      releaseAdmission: primary.releaseAdmission,
      createWorker: (_) async {
        if (!workerLane) throw StateError('This fixture uses the configured primary runner');
        return runner;
      },
    );
    turns = _FixtureTurnManager(coordinator, sessions, afterOutcome);
    handler = localAdminMiddleware()(
      sessionRoutes(
        sessions,
        messages,
        turns,
        ownerWorkspaceDir: root.path,
        resetService: resetRoutes ? SessionResetService(sessions: sessions, messages: messages) : null,
        commandCatalog: resetRoutes ? HumanCommandCatalog(harnessFactory: HarnessFactory()) : null,
        conversationSearch: resetRoutes
            ? ProductConversationSearchService(
                search: ConversationSearchService(index: InMemoryFullTextIndex()),
                sessions: sessions,
                messages: messages,
              )
            : null,
        conversationFailpoint: failpoint,
        onConversationCreated: (service) => conversation = service,
      ).call,
    );
  }

  Future<void> close() async {
    await conversation.beginShutdown();
    await coordinator.dispose();
    await conversation.drain();
    await messages.dispose();
    await memory.corpusService.close();
  }

  Future<void> restart() async {
    await close();
    open();
  }

  Future<void> dispose() async {
    await close();
    await root.delete(recursive: true);
  }

  Future<void> stage(String sessionId, String id, String filename, List<int> bytes) => writeStagedAttachment(
    '${root.path}/$sessionId/attachments',
    stagedAttachmentMetadata(id: id, filename: filename, mediaType: 'image/png', bytes: bytes, owner: 'staged'),
    bytes,
  );

  Future<Response> send(String sessionId, String text, String key, {String? attachmentId}) async => handler(
    Request(
      'POST',
      Uri.parse('http://localhost/api/sessions/$sessionId/send'),
      headers: const {'content-type': 'application/json', 'accept': 'application/json'},
      body: jsonEncode({
        'submission_id': key,
        'revision_id': '$key-first',
        'message': text,
        if (attachmentId != null)
          'attachments': [
            {'id': attachmentId},
          ],
      }),
    ),
  );

  Future<TurnOutcome> finish(String sessionId, String turnId, String answer) async {
    harness.completeSuccess(TurnResult(finalText: answer));
    final result = await turns.waitForOutcome(sessionId, turnId);
    await runner.waitForExecutionSettled(sessionId, turnId);
    await conversation.drain();
    expect(result.status, TurnStatus.completed);
    return result;
  }
}

final class _FixtureTurnManager extends TurnManager {
  new(ExecutionCoordinator coordinator, SessionService sessions, this.afterOutcome)
    : super.fromCoordinator(
        coordinator: coordinator,
        turnLimits: const TurnLimitsConfig.defaults(),
        sessions: sessions,
      );

  final Future<void> Function(TurnOutcome)? afterOutcome;

  @override
  Future<TurnOutcome> waitForOutcome(String sessionId, String turnId) async {
    final outcome = await super.waitForOutcome(sessionId, turnId);
    await afterOutcome?.call(outcome);
    return outcome;
  }
}
