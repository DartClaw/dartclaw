import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/runtime/harness_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/security_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/task/compaction_task_event_subscriber.dart';
import 'package:dartclaw_runtime/src/task/task_event_recorder.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_runtime/src/workspace/workspace_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import '../conversation/provider_continuity_fixture.dart';
import '../runtime/harness_wiring_fixture.dart';
import 'compaction_observation_fixture.dart';
import 'context_readings_fixture.dart';

Never _unexpectedExit(int code) => throw StateError('Unexpected exit($code) during harness wiring test');

Future<T> _pollFor<T>(T Function() read, bool Function(T) isReady) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  var value = read();
  while (!isReady(value) && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    value = read();
  }
  return value;
}

void main() {
  late Directory tempDir;
  late DartclawConfig config;
  late EventBus eventBus;
  StorageWiring? storage;
  SecurityWiring? security;
  HarnessWiring? harnessWiring;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_precompact_wiring_');
    config = DartclawConfig(
      server: ServerConfig(dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      agent: const AgentConfig(provider: 'claude'),
      providers: ProvidersConfig(
        entries: {
          'claude': ProviderEntry(
            executable: Platform.resolvedExecutable,
            poolSize: 1,
            options: const {'credentials_required': false},
          ),
        },
      ),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      gateway: const GatewayConfig(authMode: 'none'),
    );
    await writeWorkspacePromptFiles(config.workspaceDir);
    eventBus = EventBus();
  });

  tearDown(() async {
    await harnessWiring?.executions.dispose();
    await security?.dispose();
    await storage?.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<void> compact({
    String? row,
    bool bindAuthority = true,
    bool missingHook = false,
    bool checkTask = false,
    bool readOnlyCorpus = false,
  }) async {
    final workspace = readOnlyCorpus
        ? AgentWorkspace.managed(agentId: 'reader', dataDir: tempDir.path, ownerWorkspaceDir: config.workspaceDir)
        : null;
    if (workspace != null) {
      await WorkspaceService(dataDir: tempDir.path).prepareManagedAgents([workspace]);
      config = config.copyWith(
        agent: AgentConfig(
          provider: 'claude',
          definitions: [
            AgentDefinition(
              id: workspace.agentId,
              description: 'Read-only memory',
              prompt: '',
              allowedTools: const {'memory_search'},
              workspace: workspace,
            ),
          ],
        ),
      );
    }
    storage = await wireTestStorage(config: config, eventBus: eventBus, exitFn: _unexpectedExit);
    security = await wireTestSecurity(
      config: config,
      dataDir: tempDir.path,
      eventBus: eventBus,
      exitFn: _unexpectedExit,
    );
    final processes = <CapturingFakeProcess>[];
    final factory = HarnessFactory()
      ..register('claude', (factoryConfig) {
        return ClaudeCodeHarness(
          claudeExecutable: factoryConfig.executable,
          cwd: factoryConfig.cwd,
          turnTimeout: factoryConfig.turnTimeout,
          processFactory:
              (executable, arguments, {workingDirectory, environment, includeParentEnvironment = true}) async {
                final process = CapturingFakeProcess(
                  stdoutController: StreamController<List<int>>(),
                  completeExitOnKill: true,
                );
                processes.add(process);
                scheduleMicrotask(() {
                  process.emitStdout(jsonEncode({'type': 'control_response', 'response': {}}));
                });
                return process;
              },
          commandProbe: (_, _) async => ProcessResult(0, 0, '2.0.0', ''),
          delayFactory: (_) async {},
          environment: factoryConfig.environment,
          providerOptions: factoryConfig.providerOptions,
          onPermissionDenied: factoryConfig.onPermissionDenied,
          harnessConfig: factoryConfig.harnessConfig,
          historyConfig: factoryConfig.historyConfig,
          guardChain: factoryConfig.guardChain,
          auditLogger: factoryConfig.auditLogger,
          protocolAdapter: ClaudeProtocolAdapter(ownMcpToolCanonicals: factoryConfig.ownMcpToolCanonicals),
        );
      });
    harnessWiring = await wireTestHarness(
      config: config,
      dataDir: tempDir.path,
      harnessFactory: factory,
      exitFn: _unexpectedExit,
      storage: storage!,
      security: security!,
      eventBus: eventBus,
      serverRefGetter: () => throw UnimplementedError('serverRefGetter should not be called'),
    );

    final session = workspace == null
        ? await storage!.sessions.getOrCreateMainSession()
        : await storage!.sessions.createSession(workspace: workspace);
    final destination = storage!.memoryContextForWorkspace(workspace);
    if (workspace != null) {
      expect(destination?.allowsRead, isTrue);
      expect(destination?.allowsWrite, isFalse);
    }
    TurnProvenance provenance = const TurnProvenance.web();
    if (row != null) {
      if (bindAuthority) {
        harnessWiring!.knowledgeReadAuthority = KnowledgeReadAuthority(
          kg: storage!.kg,
          mcpClients: const [],
          allowlistRows: GroupConfigResolver.fromChannelEntries({
            ChannelType.slack: [
              GroupEntry(
                id: 'C0ENG',
                domains: DomainLabels.parse(['eng'], field: 'domains'),
              ),
            ],
          }),
        );
      }
      provenance = TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: 'channel-task',
        admittingRow: AllowlistRowRef.parse(row),
        delegated: true,
      );
    }
    final oldPairs = <Message>[];
    for (var index = 0; index < 6; index++) {
      final old = await storage!.messages.insertMessage(
        sessionId: session.id,
        role: 'user',
        content: 'Older decision $index',
      );
      oldPairs.add(old);
      await TurnCompletion.persistSuccess(
        storage!.messages,
        sessionId: session.id,
        requestId: old.id,
        turnId: 'earlier-$index',
        answer: 'Older response $index',
      );
    }
    final request = await storage!.messages.insertMessage(
      sessionId: session.id,
      role: 'user',
      content: 'Keep this decision before compaction.',
    );
    final keptAnswer = await TurnCompletion.persistSuccess(
      storage!.messages,
      sessionId: session.id,
      requestId: request.id,
      turnId: 'earlier-completed-turn',
      answer: 'Earlier answer ${'🧭' * (12 * 1024)}',
    );
    final blocked = await storage!.messages.insertMessage(
      sessionId: session.id,
      role: 'user',
      content: 'BLOCKED-MARKER',
    );
    await storage!.messages.insertMessage(
      sessionId: session.id,
      role: 'assistant',
      content: 'FAILED-REPLY-MARKER',
      metadata: TurnCompletion.encode(blocked.id, 'blocked', TurnStatus.failed),
    );
    final otherScope = await storage!.messages.insertMessage(
      sessionId: session.id,
      role: 'user',
      content: 'PRIVATE-GRANT-MARKER',
    );
    await TurnCompletion.persistSuccess(
      storage!.messages,
      sessionId: session.id,
      requestId: otherScope.id,
      turnId: 'different-grant',
      answer: 'PRIVATE-ANSWER-MARKER',
      channelReplayScope: 'unrelated-grant',
    );
    await storage!.messages.insertMessage(sessionId: session.id, role: 'user', content: 'PENDING-MARKER');
    await storage!.messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'UNPROVEN-MARKER');
    final active = await storage!.messages.insertMessage(sessionId: session.id, role: 'user', content: 'Compact now');
    final originalsBefore = await storage!.messages.getMessages(session.id);
    final stateBefore = await storage!.sessions.getConversationState(session.id);
    final events = <CompactionLifecycleEvent>[];
    final eventSubscription = eventBus.on<CompactionLifecycleEvent>().listen(events.add);
    addTearDown(eventSubscription.cancel);
    final taskId = checkTask ? 'running-task' : null;
    final taskEvents = InMemoryTaskEventService();
    addTearDown(taskEvents.close);
    if (taskId != null) {
      final repo = InMemoryTaskRepository();
      final tasks = TaskService(repo);
      addTearDown(tasks.dispose);
      await repo.insert(
        Task(
          id: taskId,
          title: 'Run',
          description: 'Compact',
          status: TaskStatus.running,
          createdAt: DateTime.utc(2026, 12, 15),
          sessionId: session.id,
        ),
      );
      final subscriber = CompactionTaskEventSubscriber(
        tasks: tasks,
        eventRecorder: TaskEventRecorder(eventService: taskEvents, eventBus: eventBus),
      );
      subscriber.subscribe(eventBus);
      addTearDown(subscriber.dispose);
    }
    final runner = harnessWiring!.executions.primary!;
    final turn = await runner.reserveTurn(
      session.id,
      taskId: taskId,
      provenance: provenance,
      agentName: workspace?.agentId ?? 'main',
    );
    runner.executeTurn(session.id, turn, [
      {'role': 'user', 'content': active.content, admittedRequestIdKey: active.id},
    ], source: row == null ? 'web' : 'channel');
    final ready = await _pollFor(
      () => processes.lastOrNull?.capturedStdinJson.any((message) => message['type'] == 'user') ?? false,
      (ready) => ready,
    );
    expect(ready, isTrue);
    final process = processes.last;

    String preCompact(String requestId, String trigger) => jsonEncode({
      'type': 'control_request',
      'request_id': requestId,
      'request': {
        'subtype': 'hook_callback',
        'input': {'hook_event_name': 'PreCompact', 'session_id': 'provider-native-session', 'trigger': trigger},
      },
    });
    if (!missingHook) {
      final hook = preCompact('pre-compact-capture', 'manual');
      process.emitStdout(hook);
      process.emitStdout(hook);
      final acknowledged = await _pollFor(
        () => process.capturedStdinJson
            .where((message) => (message['response'] as Map?)?['request_id'] == 'pre-compact-capture')
            .length,
        (count) => count == 2,
      );
      expect(acknowledged, 2);
    }
    final boundary = jsonEncode({
      'type': 'system',
      'subtype': 'compact_boundary',
      'session_id': 'provider-native-session',
      if (!missingHook) 'compact_metadata': {'trigger': 'manual', 'pre_tokens': 3520, 'post_tokens': 394},
      if (missingHook) ...{'trigger': 'auto', 'pre_tokens': 2100},
    });
    final recorded = checkTask
        ? eventBus.on<TaskEventCreatedEvent>().where((event) => event.kind == 'compaction').take(2).toList()
        : null;
    process.emitStdout(boundary);
    process.emitStdout(boundary);
    if (checkTask) {
      final firstSave = await _pollFor(
        () => events.whereType<CompactionCaptureEvent>().firstOrNull,
        (capture) => capture != null,
      );
      expect(firstSave?.status, CompactionCaptureStatus.saved);
      process.emitStdout(preCompact('pre-compact-next-cycle', 'auto'));
      final flat = jsonEncode({
        'type': 'system',
        'subtype': 'compact_boundary',
        'session_id': 'provider-native-session',
        'trigger': 'auto',
        'pre_tokens': 2100,
      });
      process.emitStdout(flat);
      process.emitStdout(flat);
    }
    process.emitStdout(jsonEncode({'type': 'result', 'result': 'done', 'is_error': false}));
    expect((await runner.waitForOutcome(session.id, turn)).status, TurnStatus.completed);
    await recorded?.timeout(const Duration(seconds: 5));
    final corpus = await storage!.memoryCorpus.readCorpus();
    final completions = events.whereType<CompactionCompletedEvent>().toList();
    expect(completions, hasLength(checkTask ? 2 : 1));
    final completion = completions.first;
    expect(completion.sessionId, session.id);
    expect(completion.trigger, missingHook ? 'auto' : 'manual');
    expect(completion.preTokens, missingHook ? 2100 : 3520);
    expect(completion.postTokens, missingHook ? null : 394);
    expect(completion.contextId, isNotNull);
    final starts = events.whereType<CompactionStartingEvent>().toList();
    expect(starts, hasLength(missingHook ? 0 : (checkTask ? 2 : 1)));
    if (starts.isNotEmpty) expect(starts.map((event) => event.contextId).toSet(), {completion.contextId});
    final captures = events.whereType<CompactionCaptureEvent>().toList();
    expect(captures, hasLength(checkTask ? 2 : 1));
    final capture = captures.first;
    expect(capture.contextId, completion.contextId);
    expect(
      capture.status,
      row != null || readOnlyCorpus
          ? CompactionCaptureStatus.skipped
          : missingHook
          ? CompactionCaptureStatus.unavailable
          : CompactionCaptureStatus.saved,
    );
    if (taskId != null) {
      final flat = completions.last;
      expect((flat.sessionId, flat.contextId, flat.taskId), (session.id, completion.contextId, taskId));
      expect((flat.trigger, flat.preTokens, flat.postTokens), ('auto', 2100, null));
      expect(captures.last.status, CompactionCaptureStatus.skipped);
      expect(
        (await taskEvents.listForTask(taskId)).map((item) => item.details),
        unorderedEquals([
          {
            'sessionId': session.id,
            'contextId': completion.contextId,
            'trigger': 'manual',
            'preTokens': 3520,
            'postTokens': 394,
          },
          {'sessionId': session.id, 'contextId': completion.contextId, 'trigger': 'auto', 'preTokens': 2100},
        ]),
      );
    }
    final originalsAfter = await storage!.messages.getMessages(session.id);
    expect(
      originalsAfter.take(originalsBefore.length).map((message) => message.toJson()),
      originalsBefore.map((message) => message.toJson()),
    );
    expect((await storage!.sessions.getConversationState(session.id)).lifetime, stateBefore.lifetime);
    expect((await storage!.sessions.getSession(session.id))!.retention, session.retention);

    if (row != null || missingHook || readOnlyCorpus) {
      expect(corpus.observations.expand((document) => document.observations), isEmpty);
      if (workspace != null) expect((await destination!.corpus.readCorpus()).observations, isEmpty);
      return;
    }
    final observation = corpus.observations.expand((document) => document.observations).single;
    expect(observation.content, startsWith('Pre-compaction conversation context (manual):'));
    expect(observation.content, contains('[user ${request.id}] Keep this decision'));
    expect(observation.content, contains('[assistant ${keptAnswer.id}] Earlier answer'));
    expect(RegExp(r'^\[(user|assistant) ', multiLine: true).allMatches(observation.content), hasLength(12));
    expect(observation.content, isNot(contains(oldPairs.first.id)));
    expect(observation.content, isNot(contains('-MARKER')));
    final bytes = utf8.encode(observation.content);
    expect(bytes.length, inInclusiveRange(32 * 1024 - 3, 32 * 1024));
    expect(observation.content, isNot(contains('\uFFFD')));
    expect(observation.provenance.sourceLocator, 'session:${session.id}');
    expect(observation.provenance.sourceEvent, 'pre-compact:${keptAnswer.id}');
    expect(observation.provenance.sessionRef, session.id);
    expect(observation.provenance.caller, 'context:capture');
  }

  test('routes accepted compaction to its host session', () async {
    await compact(checkTask: true);
    final fixture = ContextReadingsFixture(eventBus);
    final session = await fixture.sessions.createSession();
    final completions = <CompactionCompletedEvent>[];
    final received = eventBus.on<CompactionCompletedEvent>().listen(completions.add);
    addTearDown(received.cancel);
    await fixture.turn(
      session,
      before: (process, thread, turn) {
        emitCompaction(process, 'child', turn, 'child');
        emitCompaction(process, thread, 'previous', 'previous');
        emitCompaction(process, 'unrelated', turn, 'unrelated');
        emitCompaction(process, thread, turn, 'root');
        emitCompaction(process, thread, turn, 'root');
      },
    );
    final accepted = completions.single;
    expect(accepted.sessionId, session.id);
    expect(accepted.taskId, isNull);
    expect(accepted.preTokens, isNull);
    expect(accepted.postTokens, isNull);
  });

  test('Claude completes compaction with no PreCompact callback', () => compact(missingHook: true));

  test('Claude skips capture when the pinned private destination is read-only', () => compact(readOnlyCorpus: true));

  test('Claude acknowledges the hook and completes when the observation writer fails', () async {
    final writing = Completer<void>();
    final failWrite = Completer<void>();
    final (:corpus, :writer) = await createCaptureWriter(
      beforeWrite: () async {
        if (!writing.isCompleted) writing.complete();
        await failWrite.future;
        throw StateError('Storage refused the staged observation');
      },
    );
    final fixture = ContextReadingsFixture(eventBus, writeCapture: writer);
    final wire = ContinuityClaudeWire(fixture.root);
    final harness = wire.harness();
    addTearDown(harness.dispose);
    final runner = fixture.buildRunner(harness, provider: 'claude');
    final session = await fixture.sessions.createSession();
    await wire.drive(fixture.start(runner, session), 'Original prior answer');
    final events = <CompactionLifecycleEvent>[];
    final subscription = eventBus.on<CompactionLifecycleEvent>().listen(events.add);
    addTearDown(subscription.cancel);
    final turn = await wire.drive(
      fixture.start(runner, session),
      'Final answer',
      beforeReply: (process) async {
        process.emitStdout(
          jsonEncode({
            'type': 'control_request',
            'request_id': 'failing-capture',
            'request': {
              'subtype': 'hook_callback',
              'input': {'hook_event_name': 'PreCompact'},
            },
          }),
        );
        try {
          await writing.future.timeout(const Duration(seconds: 5));
          expect(
            process.capturedStdinJson.any((line) => (line['response'] as Map?)?['request_id'] == 'failing-capture'),
            isTrue,
            reason: 'Claude can progress while storage still owns the write',
          );
          process.emitStdout(jsonEncode({'type': 'system', 'subtype': 'compact_boundary', 'pre_tokens': 100000}));
        } finally {
          failWrite.complete();
        }
      },
    );
    expect(turn.outcome.status, TurnStatus.completed);
    expect(events.whereType<CompactionCompletedEvent>(), hasLength(1));
    expect(events.whereType<CompactionCaptureEvent>().single.status, CompactionCaptureStatus.failed);
    expect((await corpus.readCorpus()).observations, isEmpty);
    expect((await fixture.messages.getMessages(session.id)).map((item) => item.content), [
      'Keep this decision',
      'Original prior answer',
      'Keep this decision',
      'Final answer',
    ]);
    expect(wire.requests, hasLength(2));
  });

  test('reserve capture reports unavailable, denied and failed writes without another model turn', () async {
    final outcomes = <CompactionCaptureEvent>[];
    final subscription = eventBus.on<CompactionCaptureEvent>().listen(outcomes.add);
    addTearDown(subscription.cancel);
    final diagnosticRecords = <LogRecord>[];
    final logSubscription = Logger.root.onRecord
        .where((record) => record.loggerName == 'TurnRunner' && record.message.startsWith('Context capture:'))
        .listen(diagnosticRecords.add);
    addTearDown(logSubscription.cancel);
    var narrowed = false;
    var failWrite = false;
    var narrowAtWrite = false;
    var attempts = 0;
    final (:corpus, :writer) = await createCaptureWriter(
      failpoint: (allowed) {
        attempts++;
        if (narrowAtWrite) {
          narrowed = true;
          expect(allowed(), isFalse);
          return CompactionCaptureStatus.skipped;
        }
        if (failWrite) return CompactionCaptureStatus.failed;
        return null;
      },
    );
    final fixture = ContextReadingsFixture(eventBus, writeCapture: writer, policy: () => narrowed);
    final temporary = await fixture.sessions.createSession(retention: ConversationRetention.process);
    await fixture.turn(temporary, used: 95000, window: 100000);
    expect(outcomes.last.status, CompactionCaptureStatus.skipped);
    expect(attempts, 0);

    final unobserved = await fixture.sessions.createSession();
    await fixture.turn(unobserved);
    expect(outcomes.last.status, CompactionCaptureStatus.unavailable);
    expect(attempts, 0);

    final failing = await fixture.sessions.createSession();
    failWrite = true;
    await fixture.turn(failing, used: 95000, window: 100000);
    expect(outcomes.last.status, CompactionCaptureStatus.failed);
    await fixture.turn(failing, used: 95000, window: 100000);
    expect(outcomes.where((event) => event.sessionId == failing.id), hasLength(1));
    expect(attempts, 1);

    final nowNarrow = await fixture.sessions.createSession();
    failWrite = false;
    narrowAtWrite = true;
    await fixture.turn(nowNarrow, used: 95000, window: 100000);
    expect(outcomes.last.status, CompactionCaptureStatus.skipped);
    expect(attempts, 2);
    expect((await corpus.readCorpus()).observations, isEmpty);
    expect(fixture.wire.inputs, hasLength(5));
    expect(diagnosticRecords.map((record) => record.message), [
      for (final outcome in outcomes)
        'Context capture: session=${outcome.sessionId}, context=${outcome.contextId}, '
            'trigger=reserve, status=${outcome.status.name}',
    ]);
  });

  test('Claude PreCompact does not write owner memory for a filtered row', () async {
    await compact(row: 'channel:slack:group:C0ENG');
  });

  test('Claude PreCompact does not write owner memory for an unloaded row', () async {
    await compact(row: 'channel:slack:group:C0GONE');
  });

  test('Claude PreCompact does not write owner memory before the read authority is bound', () async {
    await compact(row: 'channel:slack:group:C0ENG', bindAuthority: false);
  });
}
