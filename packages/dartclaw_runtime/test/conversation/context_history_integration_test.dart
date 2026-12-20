import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/src/conversation/conversation_service.dart' show ConversationService;
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart' show TurnCompletion;
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart' show dispatchChannelTurn;
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness, FakeProjectService;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../test_utils.dart';
import 'admitted_history_fixture.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));

  // ADR-016 retains DartClaw's own admitted transcript across provider restarts.
  test('sends only the admitted queued request and files after settlement', () async {
    final fixture = AdmittedHistoryFixture()..open();
    addTearDown(fixture.dispose);
    final id = (await fixture.sessions.createSession()).id;
    const file = '93b10f1a-149f-4e06-9b06-e6d50de6bc15';
    await fixture.stage(id, file, 'later.png', [1, 2, 3]);

    Future<Map<String, dynamic>> submit(String text, String key, {String? attachment}) async {
      final response = await fixture.send(id, text, key, attachmentId: attachment);
      expect(response.statusCode, 202);
      return jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    }

    final a = await submit('first prompt', 'first');
    await fixture.harness.turnInvoked;
    expect(fixture.harness.lastMessages!.map((entry) => entry['content']), ['first prompt']);
    expect(fixture.harness.lastMessages!.single['images'], isNull);
    final b = await submit('draft second prompt', 'second', attachment: file);
    final removed = await submit('removed prompt', 'removed');
    final changed = await _jsonRequest(
      fixture.handler,
      'PATCH',
      '/api/sessions/$id/queue/${b['queue_id']}',
      200,
      body: {
        'conversation_revision': removed['conversation_revision'],
        'revision_id': 'second-edited',
        'message': 'edited second prompt',
        'attachments': [
          {'id': file},
        ],
      },
    );
    await _jsonRequest(
      fixture.handler,
      'DELETE',
      '/api/sessions/$id/queue/${removed['queue_id']}',
      200,
      body: {'conversation_revision': changed['conversation_revision']},
    );

    fixture.harness.emit(ToolUseEvent(toolName: 'file_read', toolId: 'first-read', input: const {'path': 'first.txt'}));
    await pumpEventQueue();
    fixture.harness.completeSuccess(TurnResult(finalText: 'first answer'));
    expect((await fixture.turns.waitForOutcome(id, a['turn_id'] as String)).status, TurnStatus.completed);
    await fixture.harness.turnInvoked;
    final bInput = fixture.harness.lastMessages!;
    final dailyLog = Directory('${fixture.root.path}/memory').listSync().whereType<File>().single.readAsStringSync();
    expect(dailyLog, contains('first prompt'));
    expect(dailyLog, isNot(anyOf(contains('second prompt'), contains('removed prompt'), contains('later.png'))));
    expect(bInput.take(2).map((entry) => (entry['role'], entry['content'])), [
      ('user', 'first prompt'),
      ('assistant', 'first answer'),
    ]);
    expect(bInput, hasLength(3));
    expect(bInput.last['content'], allOf(startsWith('edited second prompt'), contains('later.png')));
    expect(bInput.last['images'], [
      {'mediaType': 'image/png', 'data': 'AQID'},
    ]);

    final state = await fixture.sessions.getConversationState(id);
    await fixture.finish(id, state.findSubmission('second')!.turnId!, 'second answer');
    await fixture.restart();
    final c = await submit('third prompt', 'third');
    await fixture.harness.turnInvoked;
    final cInput = fixture.harness.lastMessages!;
    expect(cInput.map((entry) => entry['role']), ['user', 'assistant', 'user', 'assistant', 'user']);
    expect(cInput.map((entry) => entry['content']), [
      'first prompt',
      'first answer',
      allOf(startsWith('edited second prompt'), contains('later.png')),
      'second answer',
      'third prompt',
    ]);
    expect(cInput.any((entry) => entry.containsKey('images')), isFalse);
    await fixture.finish(id, c['turn_id'] as String, 'third answer');
  });

  for (final (type, name) in [
    (SessionType.logicalAgent, 'sends only the admitted queued request and files after settlement on the direct route'),
    (SessionType.channel, 'a direct web send without a loaded channel grant omits earlier channel exchanges'),
  ]) {
    test(name, () async {
      final personal = type == SessionType.logicalAgent;
      final fixture = AdmittedHistoryFixture(workerLane: personal)..open();
      addTearDown(fixture.dispose);
      const peer = 'U0ANA';
      final sessionKey = personal
          ? SessionKey.logicalAgentSession(agentId: 'ana', conversationId: 'direct-replay')
          : SessionKey.dmPerChannelContact(channelType: 'slack', peerId: peer);
      final session = await fixture.sessions.getOrCreateByKey(
        sessionKey,
        type: type,
        provider: personal ? 'claude' : null,
      );
      final id = session.id;
      if (!personal) {
        final started = fixture.harness.turnInvoked;
        final dispatch = dispatchChannelTurn(
          sessions: fixture.sessions,
          messages: fixture.messages,
          turnManagerGetter: () => fixture.turns,
          sessionKey: sessionKey,
          message: 'Admitted Slack request',
          channelType: ChannelType.slack,
          senderJid: peer,
          admittingPolicy: const GroupEntry(id: peer, development: true),
          provenance: TurnProvenance.channel(
            channelType: ChannelType.slack,
            recipientId: peer,
            sessionKey: sessionKey,
            senderId: peer,
            admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.dm, peer),
          ),
        );
        await started;
        await fixture.finish(id, fixture.turns.activeTurnId(id)!, 'Admitted Slack answer');
        expect(await dispatch, 'Admitted Slack answer');
        final originals = await fixture.messages.getMessages(id);
        expect(TurnCompletion.decode(originals.last.metadata)?.channelReplayScope, isA<String>());
      }
      const file = '93b10f1a-149f-4e06-9b06-e6d50de6bc15';
      await fixture.stage(id, file, 'direct.png', [4, 5, 6]);
      final started = fixture.harness.turnInvoked;
      expect((await fixture.send(id, 'direct prompt', 'direct', attachmentId: file)).statusCode, 200);
      await started;
      final turn = fixture.turns.activeTurnId(id)!;
      final input = fixture.harness.lastMessages!;
      await fixture.finish(id, turn, 'direct answer');
      expect(input, hasLength(1));
      expect(input.single['content'], allOf(startsWith('direct prompt'), contains('direct.png')));
      expect(input.single['images'], [
        {'mediaType': 'image/png', 'data': 'BAUG'},
      ]);

      await fixture.restart();
      expect((await fixture.messages.getMessages(id)).map((message) => message.content), [
        if (!personal) ...['Admitted Slack request', 'Admitted Slack answer'],
        'direct prompt',
        'direct answer',
      ]);
      expect((await fixture.send(id, 'direct follow-up', 'second-direct')).statusCode, 200);
      await fixture.harness.turnInvoked;
      final next = fixture.harness.lastMessages!;
      await fixture.finish(id, fixture.turns.activeTurnId(id)!, 'follow-up answer');
      expect(next.map((entry) => entry['content']), [
        if (personal) ...[allOf(startsWith('direct prompt'), contains('direct.png')), 'direct answer'],
        'direct follow-up',
      ]);
      expect(next.any((entry) => entry.containsKey('images')), isFalse);
    });
  }

  test('sends only the admitted queued request and files after settlement of held work', () async {
    final fixture = AdmittedHistoryFixture()..open();
    addTearDown(fixture.dispose);
    final id = (await fixture.sessions.createSession()).id;
    final response = await fixture.send(id, 'failed input', 'failed');
    final active = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    await fixture.harness.turnInvoked;
    await fixture.send(id, 'held input', 'held');
    fixture.harness.completeSuccess(TurnResult(stopReason: 'error', error: 'failed answer'));
    expect((await fixture.turns.waitForOutcome(id, active['turn_id'] as String)).status, TurnStatus.failed);
    await fixture.conversation.drain();
    final state = await fixture.sessions.getConversationState(id);
    expect(state.findSubmission('held')!.workState, ConversationWorkState.held);
    expect(fixture.harness.turnCallCount, 1);

    final released = await _jsonRequest(
      fixture.handler,
      'POST',
      '/api/sessions/$id/queue/release',
      202,
      body: {'conversation_revision': state.revision},
    );
    await fixture.harness.turnInvoked;
    expect(fixture.harness.lastMessages!.map((entry) => entry['content']), ['held input']);
    await fixture.finish(id, released['turn_id'] as String, 'held answer');
  });

  test('queued context survives live tool approval and telemetry settlement', () async {
    final root = Directory.systemTemp.createTempSync('context_history_integration_');
    final dataDirectory = Directory('${root.path}/state')..createSync();
    final projectA = Directory('${root.path}/project-a')..createSync();
    final projectB = Directory('${root.path}/project-b')..createSync();
    File('${projectA.path}/TOOLS.md').writeAsStringSync('Lifecycle integration behavior');

    final sessions = SessionService(baseDir: dataDirectory.path);
    final messages = MessageService(baseDir: dataDirectory.path);
    final harness = _ApprovalHarness();
    final runner = TurnRunner(
      harness: harness,
      messages: messages,
      behavior: BehaviorFileService(workspaceDir: projectA.path, personalMemoryEnabled: false),
      sessions: sessions,
      turnLimits: const TurnLimitsConfig.defaults(),
      providerId: 'claude',
    );
    final coordinator = ExecutionCoordinator(
      providerCapacities: const {},
      primary: runner,
      admitExecution: (request) => runner.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
      releaseAdmission: runner.releaseAdmission,
      createWorker: (_) => throw StateError('This fixture uses the configured primary runner'),
    );
    final turns = TurnManager.fromCoordinator(
      coordinator: coordinator,
      turnLimits: const TurnLimitsConfig.defaults(),
      sessions: sessions,
    );
    final projects = FakeProjectService(
      localProject: _project('project-a', 'Project A', projectA.path),
      projects: [_project('project-b', 'Project B', projectB.path)],
      defaultProjectId: 'project-a',
    );
    late ConversationService service;
    final handler = localAdminMiddleware()(
      sessionRoutes(
        sessions,
        messages,
        turns,

        projectService: projects,
        contextCapabilities: const {'claude': EffectiveContextCapabilities(model: true, effort: true)},
        ownerWorkspaceDir: sessions.baseDir,
        onConversationCreated: (created) => service = created,
      ).call,
    );
    addTearDown(() async {
      final stopping = service.beginShutdown();
      if (harness.hasPendingTurn) harness.completeSuccess();
      await stopping;
      await coordinator.dispose();
      await service.drain();
      await messages.dispose();
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    final session = await sessions.createSession();
    var stateJson = await _jsonRequest(handler, 'GET', '/api/sessions/${session.id}/conversation-state', 200);
    stateJson = await _jsonRequest(
      handler,
      'PATCH',
      '/api/sessions/${session.id}/context',
      200,
      body: {
        'conversation_revision': stateJson['revision'],
        'project_id': 'project-a',
        'directory': projectA.path,
        'provider': 'claude',
        'model': 'opus',
        'effort': 'high',
      },
    );

    final active = await _jsonRequest(
      handler,
      'POST',
      '/api/sessions/${session.id}/send',
      202,
      body: const {
        'submission_id': 'context-a',
        'revision_id': 'context-a-r1',
        'message': 'Run the first turn under context A',
      },
    );
    final activeAttemptId = active['attempt_id'] as String;
    final activeTurnId = active['turn_id'] as String;
    await harness.turnInvoked;
    expect(harness.context?.allowOperatorApproval, isTrue);
    expect(harness.lastDirectory, projectA.resolveSymbolicLinksSync());
    expect(harness.lastModel, 'opus');
    expect(harness.lastEffort, 'high');

    harness.emit(
      ToolUseEvent(
        toolName: 'shell',
        toolId: 'context-tool',
        input: const {'authorization': 'Bearer lifecycle-secret', 'command': 'inspect'},
      ),
    );
    harness.emit(ToolResultEvent(toolId: 'context-tool', output: 'inspection complete', isError: false));
    harness.requestApproval(
      requestId: 'context-approval',
      action: 'Write file',
      input: const {'authorization': 'Bearer approval-secret', 'path': '/workspace/result.txt'},
    );
    await _eventually(() async {
      final state = await sessions.getConversationState(session.id);
      return state.findRecord('context-tool')?.state == ConversationRecordState.succeeded &&
          state.findRecord('context-approval')?.state == ConversationRecordState.pending;
    });

    stateJson = await _jsonRequest(handler, 'GET', '/api/sessions/${session.id}/conversation-state', 200);
    await _jsonRequest(
      handler,
      'PATCH',
      '/api/sessions/${session.id}/context',
      200,
      body: {
        'conversation_revision': stateJson['revision'],
        'project_id': 'project-a',
        'directory': projectA.path,
        'provider': 'claude',
        'model': 'sonnet',
        'effort': 'medium',
      },
    );
    final queued = await _jsonRequest(
      handler,
      'POST',
      '/api/sessions/${session.id}/send',
      202,
      body: const {
        'submission_id': 'context-b',
        'revision_id': 'context-b-r1',
        'message': 'Run the queued turn under context B',
      },
    );
    expect(queued['state'], 'queued');
    expect(queued['queue_id'], isNotNull);

    final whileActive = await sessions.getConversationState(session.id);
    expect(whileActive.currentContext?.projectId, 'project-a');
    expect(whileActive.currentContext?.model, 'opus');
    expect(whileActive.nextContext?.projectId, 'project-a');
    expect(whileActive.nextContext?.model, 'sonnet');
    expect(whileActive.findSubmission('context-a')?.admittedContext?.model, 'opus');
    expect(whileActive.findSubmission('context-b')?.admittedContext?.model, 'sonnet');

    Future<Map<String, dynamic>> approve() => _jsonRequest(
      handler,
      'POST',
      '/api/sessions/${session.id}/approvals/context-approval',
      200,
      body: {'attempt_id': activeAttemptId, 'turn_id': activeTurnId, 'decision': 'approve'},
    );

    final decisions = await Future.wait([approve(), approve()]);
    expect(decisions.map((decision) => decision['state']), everyElement('approved'));
    expect(harness.responseCount, 1);
    expect(harness.lastApproved, isTrue);

    harness.emit(SystemInitEvent(contextWindow: 200000));
    harness.completeSuccess(TurnResult(inputTokens: 37, outputTokens: 5));
    final outcome = await turns.waitForOutcome(session.id, activeTurnId);
    expect(outcome.status, TurnStatus.completed);
    expect(outcome.inputTokens, 37);
    expect(outcome.outputTokens, 5);
    await runner.waitForExecutionSettled(session.id, activeTurnId);
    await _eventually(() async => harness.turnCallCount == 2);

    expect(harness.lastDirectory, projectA.resolveSymbolicLinksSync());
    expect(harness.lastModel, 'sonnet');
    expect(harness.lastEffort, 'medium');

    final reloadedSessions = SessionService(baseDir: dataDirectory.path);
    final persisted = await reloadedSessions.getConversationState(session.id);
    final tool = persisted.findRecord('context-tool');
    final approval = persisted.findRecord('context-approval');
    final queuedClaim = persisted.findSubmission('context-b');

    expect(persisted.findSubmission('context-a')?.workState, ConversationWorkState.completed);
    expect(persisted.findSubmission('context-a')?.admittedContext?.model, 'opus');
    expect(queuedClaim?.workState, ConversationWorkState.running);
    expect(queuedClaim?.queueId, queued['queue_id']);
    expect(queuedClaim?.admittedContext?.projectId, 'project-a');
    expect(queuedClaim?.admittedContext?.model, 'sonnet');
    expect(persisted.queue.map((claim) => claim.submissionId), contains('context-b'));
    expect(tool?.state, ConversationRecordState.succeeded);
    expect(tool?.arguments, isNot(contains('lifecycle-secret')));
    expect(tool?.arguments, contains('***'));
    expect(tool?.result, 'inspection complete');
    expect(approval?.state, ConversationRecordState.approved);
    expect(approval?.arguments, isNot(contains('approval-secret')));
    expect(approval?.arguments, contains('***'));
    expect(persisted.telemetry?.source, 'claude');
    expect(persisted.telemetry?.availability, ContextMeasurementAvailability.unavailable);
    expect(persisted.telemetry?.usedTokens, isNull);
    expect(persisted.telemetry?.contextWindowTokens, isNull);

    final queuedTurnId = queuedClaim!.turnId!;
    harness.completeSuccess(TurnResult(inputTokens: 11, outputTokens: 2));
    expect((await turns.waitForOutcome(session.id, queuedTurnId)).status, TurnStatus.completed);
    await runner.waitForExecutionSettled(session.id, queuedTurnId);
  });
}

Project _project(String id, String name, String directory) => Project(
  id: id,
  name: name,
  remoteUrl: '',
  localPath: directory,
  defaultBranch: 'main',
  status: ProjectStatus.ready,
  createdAt: DateTime.utc(2026, 9, 14),
);

Future<Map<String, dynamic>> _jsonRequest(
  Handler handler,
  String method,
  String path,
  int expectedStatus, {
  Map<String, dynamic>? body,
}) async {
  final response = await handler(
    Request(
      method,
      Uri.parse('http://localhost$path'),
      headers: body == null ? const {} : const {'content-type': 'application/json', 'accept': 'application/json'},
      body: body == null ? null : jsonEncode(body),
    ),
  );
  final text = await response.readAsString();
  expect(response.statusCode, expectedStatus, reason: text);
  return jsonDecode(text) as Map<String, dynamic>;
}

Future<void> _eventually(Future<bool> Function() condition) async {
  for (var attempt = 0; attempt < 200; attempt += 1) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('Condition did not become true');
}

final class _ApprovalHarness extends FakeAgentHarness implements HarnessTurnContextSink, HarnessToolApprovalResponder {
  HarnessTurnContext? context;
  String? _pendingRequestId;
  int responseCount = 0;
  bool? lastApproved;

  @override
  HarnessTurnContext? get activeTurnContext => context;

  @override
  void setTurnContext(HarnessTurnContext? context) {
    this.context = context;
  }

  void requestApproval({required String requestId, required String action, required Map<String, dynamic> input}) {
    final active = context;
    if (active == null || !active.allowOperatorApproval) throw StateError('Operator approval is unavailable');
    _pendingRequestId = requestId;
    emit(
      ToolApprovalWaitEvent(
        requestId: requestId,
        toolName: action,
        input: input,
        operatorActionable: true,
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
      ),
    );
  }

  @override
  bool canResolveToolApproval({required String turnId, required String requestId}) =>
      context?.turnId == turnId && _pendingRequestId == requestId;

  @override
  Future<void> resolveToolApproval({required String turnId, required String requestId, required bool approved}) async {
    if (!canResolveToolApproval(turnId: turnId, requestId: requestId)) throw StateError('Approval is unavailable');
    _pendingRequestId = null;
    responseCount += 1;
    lastApproved = approved;
    emit(ToolApprovalResolvedEvent(requestId: requestId, approved: approved));
  }
}
