import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/src/conversation/conversation_service.dart' show ConversationMutationException;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show FakeChannel, FakeThreadedNotifications, InMemoryTaskRepository, openPreparedTaskBackend;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../conversation/provider_continuity_fixture.dart' show ContinuityClaudeWire;
import '../mcp/mcp_test_support.dart' show callTool, harnessRunning, resultPayload, resultText, toolResult;
import 'channel_wiring_test_support.dart' show testChannelWorkBindingProof;
import 'harness_wiring_fixture.dart' show TurnContextHarness;

Future<String> _resolvePackageDir(String packageRelativeAnchor) async {
  final uri = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/$packageRelativeAnchor'));
  if (uri == null || !uri.isScheme('file')) {
    throw StateError('Could not resolve dartclaw_runtime $packageRelativeAnchor via package URI');
  }
  return p.dirname(uri.toFilePath());
}

enum _CancelAt { waiting, sessionCreation, revision, delivery }

void main() {
  late String staticDirPath;
  late String templatesDirPath;
  late Directory tempDir;
  late Directory dataDir;
  late TurnContextHarness harness;

  setUpAll(() async {
    staticDirPath = await _resolvePackageDir('src/static/app.js');
    templatesDirPath = await _resolvePackageDir('src/templates/audit_table.dart');
  });

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_push_back_delivery_');
    dataDir = Directory(p.join(tempDir.path, 'data'))..createSync(recursive: true);
    harness = TurnContextHarness();
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<void> pushBack({
    bool bound = false,
    DmScope? dmScope,
    bool mixedRoute = false,
    bool existingSession = false,
    String? formerAgent,
    bool development = true,
    bool legacy = false,
    bool threaded = false,
    bool revokeDuringStartup = false,
    bool revokeBeforeReply = false,
    bool activeOriginTurn = false,
    bool failDelivery = false,
    bool failTurn = false,
    _CancelAt? cancelAt,
  }) async {
    final dm = dmScope != null;
    final channelType = threaded || dm ? ChannelType.googlechat : ChannelType.whatsapp;
    final recipientId = dm ? 'spaces/DM' : (threaded ? 'spaces/TEAM' : '120363123456789012@g.us');
    final threadId = threaded ? '$recipientId/threads/REVIEW' : null;
    final requestId = threaded ? '$recipientId/messages/ORIGINAL' : null;
    const sender = 'member-sender';
    final row = AllowlistRowRef(channelType, dm ? AllowlistKind.dm : AllowlistKind.group, dm ? sender : recipientId);
    final admittingRow = legacy ? null : row;
    const agentId = 'reviewer';
    final workspace = bound
        ? AgentWorkspace.managed(
            agentId: agentId,
            dataDir: dataDir.path,
            ownerWorkspaceDir: p.join(dataDir.path, 'workspace'),
          )
        : null;
    if (workspace != null) {
      await WorkspaceService(dataDir: dataDir.path).prepareManagedAgents([workspace]);
      File(p.join(workspace.directory, 'SOUL.md')).writeAsStringSync('Review workspace persona');
      File(p.join(dataDir.path, 'workspace', 'SOUL.md'))
        ..createSync(recursive: true)
        ..writeAsStringSync('Owner workspace persona');
    }
    final config = DartclawConfig(
      sessions: dmScope == null
          ? const SessionConfig()
          : SessionConfig(
              scopeConfig: SessionScopeConfig(dmScope: dmScope, groupScope: GroupScope.shared),
            ),
      agent: AgentConfig(
        provider: 'claude',
        definitions: [
          if (workspace != null)
            AgentDefinition(
              id: agentId,
              description: 'Review feedback',
              prompt: 'Review agent prompt',
              provider: 'claude',
              execution: ExecutionMode.host,
              workspace: workspace,
            ),
        ],
      ),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      providers: ProvidersConfig(entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable)}),
      gateway: const GatewayConfig(authMode: 'none'),
      governance: const GovernanceConfig(adminSenders: ['admin-sender']),
      // Left at its default: off. The delivery must not depend on it.
      channels: ChannelConfig(
        channelConfigs: {
          (threaded || dm ? 'google_chat' : 'whatsapp'): {
            'enabled': true,
            (dm ? 'dm_access' : 'group_access'): 'allowlist',
            (dm ? 'dm_allowlist' : 'group_allowlist'): [
              {
                'id': row.rowId,
                'development': development,
                if (bound) 'agent': agentId,
                if (bound) 'model': 'review-model',
              },
            ],
          },
        },
      ),
      server: ServerConfig(
        dataDir: dataDir.path,
        staticDir: staticDirPath,
        templatesDir: templatesDirPath,
        claudeExecutable: Platform.resolvedExecutable,
      ),
    );

    final factory = HarnessFactory();
    final wire = revokeDuringStartup ? ContinuityClaudeWire(tempDir) : null;
    void Function()? revokeReader;
    var revoked = false;
    factory.register(
      'claude',
      (_) =>
          wire?.harness(
            beforeSpawn: (_) async {
              if (revokeReader case final revoke?) {
                revoke();
                revoked = true;
              }
            },
          ) ??
          harness,
    );

    final backend = _KnowledgeQueryRecorder(await openPreparedTaskBackend());
    final repository = InMemoryTaskRepository();
    final runtime = await DartclawRuntime.build(
      config,
      dataDir: dataDir.path,
      port: 0,
      harnessFactory: factory,
      taskBackendFactory: (_) async => backend,
      taskRepositoryFactory: (_) => repository,
      resolvedConfigPath: p.join(tempDir.path, 'dartclaw.yaml'),
      messageRedactor: MessageRedactor(),
      resolvedAssets: ResolvedAssets.fromSourceTree(
        templatesDir: config.server.templatesDir,
        staticDir: config.server.staticDir,
        source: AssetSource.sourceTreeDefault,
      ),
      stderrLine: (_) {},
      exitFn: (code) => fail('wiring exited with $code'),
      environment: {'HOME': tempDir.path},
    );
    addTearDown(runtime.shutdown);
    final threads = threaded ? _ReplyTransport() : null;
    if (threaded || dm) {
      runtime.channelManager!.registerChannel(
        FakeChannel(type: ChannelType.googlechat, ownsAllJids: true, threadedNotifications: threads),
      );
    }
    final mcp = runtime.server!.mcpHandler;

    final sessionKey = dm
        ? runtime.channelManager!.deriveSessionKey(
            ChannelMessage(channelType: channelType, senderJid: sender, text: '', metadata: {'spaceName': recipientId}),
          )
        : SessionKey.groupShared(
            agentId: formerAgent ?? (bound ? agentId : 'main'),
            channelType: channelType.name,
            groupId: recipientId,
            threadId: threadId,
          );
    if (mixedRoute) {
      await runtime.sessionService.getOrCreateCollapsedDm(
        sessionKey,
        route: (row: row, recipientId: 'spaces/FIRST'),
        provider: 'claude',
        executionMode: ExecutionMode.host,
        workspace: workspace,
      );
    }
    final pinned = existingSession
        ? await runtime.sessionService.getOrCreateByKey(
            sessionKey,
            type: SessionType.channel,
            provider: 'claude',
            executionMode: ExecutionMode.host,
            workspace: workspace,
          )
        : null;
    final postFailures = <String>[];
    final deliveryFailure = Completer<LogRecord>();
    final logs = Logger.root.onRecord.listen((record) {
      if (record.loggerName == 'ChannelNotificationDelivery' && record.message.contains('push-back for task')) {
        postFailures.add(record.message);
      }
      if (record.loggerName == 'TaskReviewService' &&
          record.message.startsWith('Failed to deliver push-back feedback')) {
        deliveryFailure.complete(record);
      }
    });
    addTearDown(logs.cancel);
    final proof = legacy ? null : testChannelWorkBindingProof(config, agent: bound ? agentId : null);
    final stale = formerAgent != null || !development || legacy;
    final taskService = stale ? TaskService(repository) : runtime.taskService;
    final task = await taskService.create(
      id: 'pushback-1',
      title: 'Task under review',
      description: 'A task pushed back through the tool',
      configJson: const {'needsWorktree': false},
      origin: RunOrigin(
        surface: channelType.name,
        channelType: channelType.name,
        recipientId: recipientId,
        sessionKey: sessionKey,
        senderId: sender,
        admittingRow: admittingRow,
        workBindingProof: proof,
        requestId: requestId,
        threadId: threadId,
      ),
    );
    await taskService.transition(task.id, TaskStatus.queued);
    await taskService.transition(task.id, TaskStatus.running);
    await taskService.transition(task.id, TaskStatus.review);
    final before = await runtime.sessionService.getByKey(sessionKey);

    var reviewer = mcp;
    if (activeOriginTurn) {
      final session = await runtime.sessionService.getOrCreateByKey(sessionKey, type: SessionType.channel);
      final provenance = TurnProvenance.channel(
        channelType: channelType,
        sessionKey: sessionKey,
        recipientId: recipientId,
        threadId: threadId,
        senderId: 'admin-sender',
        admittingRow: admittingRow,
        workBindingProof: proof,
      );
      await runtime.server!.turns.startTurn(session.id, [
        {'role': 'user', 'content': 'Request changes'},
      ], provenance: provenance);
      await harness.turnInvoked;
      reviewer = mcp.forCaller(harnessRunning(() => harness.activeTurnContext?.provenance, sessionId: session.id));
    }
    revokeReader = () => runtime.channelManager!.revokeGroup(channelType, recipientId);
    final settled = Completer<TaskStatus>();
    final transitions = runtime.eventBus.on<TaskStatusChangedEvent>().listen((event) {
      if (event.taskId == task.id && event.oldStatus == TaskStatus.running && !settled.isCompleted) {
        settled.complete(event.newStatus);
      }
    });
    addTearDown(transitions.cancel);
    Future<void> cancelTask() async {
      await runtime.taskService.transition(task.id, TaskStatus.cancelled, trigger: 'user');
      expect(await settled.future, TaskStatus.cancelled);
    }

    if (cancelAt == _CancelAt.sessionCreation) {
      final subscription = runtime.eventBus.on<SessionCreatedEvent>().listen((event) async {
        if (event.sessionKey == sessionKey) {
          await cancelTask();
        }
      });
      addTearDown(subscription.cancel);
    }
    final call = callTool(
      reviewer,
      'task_review',
      arguments: {'task_id': task.id, 'action': 'push_back', 'feedback': 'tighten the assertions'},
    );

    if (cancelAt == _CancelAt.sessionCreation) {
      await call;
      await Future.any([harness.turnInvoked, deliveryFailure.future]);
      if (harness.turnCallCount > 0) harness.completeSuccess();
      expect(await settled.future, TaskStatus.cancelled);
      expect(harness.turnCallCount, 0);
      final session = (await runtime.sessionService.getByKey(sessionKey))!;
      expect(runtime.server!.turns.activeTurnId(session.id), isNull);
      return;
    }
    if (wire != null) {
      final finished = await Future.any([
        settled.future.then((_) => true),
        wire.waitForNextRequest().then((_) => false),
      ]);
      if (!finished) await wire.replyNext('Unexpected feedback');
      await call;
      expect(await settled.future, TaskStatus.interrupted);
      expect(revoked, isTrue);
      expect(
        wire.requests,
        isEmpty,
        reason: 'Feedback must not reach the provider after the originating row is revoked',
      );
      return;
    }

    if (stale) {
      final result = toolResult(await call);
      expect(result['isError'], isTrue);
      expect(resultText(result), contains('development: true'));
      expect((await runtime.taskService.get(task.id))!.status, TaskStatus.review);
      expect(deliveryFailure.isCompleted, isFalse);
      expect(harness.turnCallCount, 0);
      expect((await runtime.sessionService.getByKey(sessionKey))?.id, before?.id);
      return;
    }

    if (activeOriginTurn) {
      final review = toolResult(await call.timeout(const Duration(seconds: 5)));
      expect(review['isError'], isNull, reason: resultText(review));
      expect(harness.turnCallCount, 1);
      expect(deliveryFailure.isCompleted, isFalse);
      if (cancelAt == _CancelAt.waiting) {
        await cancelTask();
        expect(harness.cancelCalled, isFalse);
        harness.completeSuccess();
        await deliveryFailure.future.timeout(const Duration(seconds: 5));
        expect(harness.turnCallCount, 1);
        return;
      }
      harness.completeSuccess();
    }

    await Future.any([
      harness.turnInvoked,
      deliveryFailure.future.then((record) => fail('${record.message}: ${record.error}')),
    ]).timeout(const Duration(seconds: 10));

    final session = (await runtime.sessionService.getByKey(sessionKey))!;
    if (pinned != null) expect(session.id, pinned.id);
    if (workspace != null) {
      expect(session.workspace, workspace);
      expect(session.provider, 'claude');
      expect(session.executionMode, ExecutionMode.host);
      expect(harness.activeTurnContext?.agentName, agentId);
      expect(
        harness.lastSystemPrompt,
        allOf(
          contains('Review workspace persona'),
          contains('Review agent prompt'),
          isNot(contains('Owner workspace persona')),
        ),
      );
      expect(harness.lastModel, 'review-model');
    }
    expect(harness.lastSessionId, session.id);
    expect(harness.turnCallCount, activeOriginTurn ? 2 : 1);
    expect(
      harness.lastMessages!.map((message) => message['content']),
      contains(allOf(contains('tighten the assertions'), contains(task.id))),
    );
    // The turn names its channel but no sender, so a shared-knowledge write called during it reaches the
    // write gate as a channel turn and is refused, never as an unattributed bypass. It is delegated work, so run
    // control refuses it too.
    expect(
      harness.activeTurnContext?.provenance,
      TurnProvenance.channel(
        channelType: channelType,
        recipientId: recipientId,
        sessionKey: sessionKey,
        initiatingSenderId: sender,
        admittingRow: admittingRow,
        workBindingProof: proof,
        requestId: requestId,
        threadId: threadId,
        delegated: true,
      ),
    );
    final inTurn = mcp.forCaller(harnessRunning(() => harness.activeTurnContext?.provenance, sessionId: session.id));
    backend.queries.clear();
    final query = resultPayload(toolResult(await callTool(inTurn, 'kg_query', arguments: {'entity': 'release'})));
    expect(query['status'], 'no_result');
    expect(backend.queries, isNotEmpty);
    final refused = toolResult(
      await callTool(
        inTurn,
        'kg_add',
        arguments: {
          'entity': 'push back marker',
          'predicate': 'status',
          'value': 'must not persist',
          'valid_from': '2026-10-06T00:00:00Z',
          'source': 'push-back',
        },
      ),
    );
    expect(resultText(refused), contains('admin sender'));
    final stored = resultPayload(
      toolResult(await callTool(mcp, 'kg_query', arguments: {'entity': 'push back marker'})),
    );
    expect(stored['status'], 'no_result');
    final gateEntries = (await AuditLogReader(dataDir: dataDir.path).read(pageSize: 100)).entries
        .where((entry) => entry.guard == 'KnowledgeWriteGate');
    expect(gateEntries.single.decision, 'deny');
    expect(gateEntries.single.channel, channelType.name);
    expect(gateEntries.single.peerId, isNull);
    final childCreated = resultPayload(
      toolResult(
        await callTool(
          inTurn,
          'task_create',
          arguments: {'title': 'Child work', 'description': 'Carry original channel authority'},
        ),
      ),
    );
    final child = (await runtime.taskService.get(childCreated['task_id'] as String))!;
    expect(child.origin, task.origin);
    const reply = _ReplyTransport.reply;
    if (threads != null) {
      harness.emit(DeltaEvent(reply));
      await pumpEventQueue();
      if (revokeBeforeReply) runtime.channelManager!.revokeGroup(channelType, recipientId);
    }
    final turns = runtime.server!.turns;
    final feedbackTurnId = turns.activeTurnId(session.id)!;
    final following = Completer<TurnStatus>();
    if (cancelAt == _CancelAt.delivery) {
      final provenance = harness.activeTurnContext!.provenance;
      threads!.beforeReply = () async {
        final next = await turns.startTurn(session.id, [
          {'role': 'user', 'content': 'Another request'},
        ], provenance: provenance);
        await harness.turnInvoked;
        await cancelTask();
        harness.completeSuccess();
        following.complete((await turns.waitForOutcome(session.id, next)).status);
      };
    }
    if (cancelAt == _CancelAt.revision) {
      await cancelTask();
      await pumpEventQueue();
    }
    if (failDelivery) threads!.existingThreadReturnsNull = true;
    if (failTurn) {
      harness.completeError(StateError('Provider failed'));
    } else {
      harness.completeSuccess();
    }
    final outcome = await turns.waitForOutcome(session.id, feedbackTurnId);
    if (revokeBeforeReply) {
      expect(outcome.status, TurnStatus.failed);
      expect(outcome.responseRefused, isTrue);
      expect(outcome.responseText, isNull);
      final history = await runtime.messageService.getMessages(session.id);
      expect(history.map((message) => message.content), isNot(contains(reply)));
    }
    if (cancelAt == _CancelAt.delivery) {
      expect(await following.future.timeout(const Duration(seconds: 5)), TurnStatus.completed);
    }
    await pumpEventQueue();

    final result = toolResult(await call);
    if (threads != null) {
      final deliveries = threads.sends.where((send) => send.response.text == reply);
      expect(
        deliveries.map((send) => (send.recipientId, send.threadId)),
        revokeBeforeReply || failTurn || cancelAt != null ? [] : [(recipientId, threadId)],
      );
    }
    expect(result['isError'], isNull);
    if (cancelAt != null) {
      expect(harness.cancelCalled, cancelAt == _CancelAt.revision);
      expect(await settled.future, TaskStatus.cancelled);
      expect((await runtime.taskService.get(task.id))!.status, TaskStatus.cancelled);
      return;
    }
    final expected = failTurn ? TaskStatus.interrupted : TaskStatus.review;
    expect(await settled.future.timeout(const Duration(seconds: 5)), expected);
    final revised = (await runtime.taskService.get(task.id))!;
    expect(revised.status, expected);
    expect(revised.configJson['pushBackCount'], 1);
    if (!failTurn) expect(revised.configJson, isNot(contains('pushBackComment')));
    if (failDelivery || revokeBeforeReply) {
      expect(postFailures, hasLength(1));
      expect(postFailures.single, isNot(contains(reply)));
    }
    if (mixedRoute) {
      await expectLater(
        runtime.resetService!.resetSession(session.id),
        throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'RESET_BINDING_CHANGED')),
      );
      expect((await runtime.sessionService.getByKey(sessionKey))!.id, session.id);
    } else if (dm) {
      await runtime.resetService!.resetSession(session.id);
      expect((await runtime.sessionService.getSession(session.id))!.type, SessionType.archive);
      final replacement = (await runtime.sessionService.getByKey(sessionKey))!;
      expect(replacement.id, isNot(session.id));
      expect(replacement.workspace, workspace);
    }
  }

  test('cancelling while a revision waits leaves the original channel turn alone', () async {
    await pushBack(threaded: true, activeOriginTurn: true, cancelAt: _CancelAt.waiting);
  });

  test('cancelling a queued revision reply stops delivery at the transport', () async {
    await pushBack(threaded: true, cancelAt: _CancelAt.delivery);
  });

  test('cancellation during session creation withholds feedback from the provider', () async {
    await pushBack(bound: true, threaded: true, cancelAt: _CancelAt.sessionCreation);
  });

  test('cancelling an active channel revision stops its turn and suppresses its reply', () async {
    await pushBack(threaded: true, cancelAt: _CancelAt.revision);
  });

  test('cancelling a deferred channel revision stops its turn and suppresses its reply', () async {
    await pushBack(threaded: true, activeOriginTurn: true, cancelAt: _CancelAt.revision);
  });

  test('task_review push-back starts one turn with the stored admitting row', pushBack);

  test('task_review push-back returns the reply to its original Google Chat thread', () async {
    await pushBack(threaded: true);
  });

  // ADR-071 requires the original row and binding at dispatch, including push-back.
  test('task_review push-back sends no provider input when the Google Chat Reader is revoked during startup', () async {
    await pushBack(bound: true, threaded: true, revokeDuringStartup: true);
  });

  test('task_review push-back withholds the reply when the Google Chat Reader is revoked during the turn', () async {
    await pushBack(threaded: true, revokeBeforeReply: true);
  });

  test('task_review push-back from the original live thread waits for that turn before delivering', () async {
    await pushBack(threaded: true, activeOriginTurn: true);
  });

  test('a failed post is diagnosed separately from a completed push-back', () async {
    await pushBack(threaded: true, failDelivery: true);
  });

  test('a failed deferred push-back turn interrupts the task and posts no reply', () async {
    await pushBack(threaded: true, activeOriginTurn: true, failTurn: true);
  });

  test('task_review push-back uses the granted row on an existing agent session', () async {
    await pushBack(bound: true, existingSession: true);
  });

  test('task_review push-back creates a pinned agent session for a granted origin without a session', () async {
    await pushBack(bound: true);
  });

  for (final scope in DmScope.values) {
    test('task_review push-back as first contact leaves a resettable ${scope.name} DM', () async {
      await pushBack(bound: true, dmScope: scope);
    });
  }

  test('task_review push-back to another recipient retires a shared DM reset route', () async {
    await pushBack(bound: true, dmScope: DmScope.shared, mixedRoute: true);
  });

  test('task_review push-back leaves a missing origin session unmapped when its row binds a different agent', () async {
    await pushBack(bound: true, formerAgent: 'former-reviewer');
  });

  test('task_review push-back leaves a missing origin session unmapped when the grant is revoked', () async {
    await pushBack(development: false);
  });

  test('task_review push-back does not infer a grant for a legacy origin without an admitting row', () async {
    await pushBack(legacy: true);
  });
}

final class _ReplyTransport extends FakeThreadedNotifications {
  new() : super(threadMetadataKey: threadIdMetadataKey);

  static const reply = 'The revision is ready.';
  Future<void> Function()? beforeReply;

  @override
  Future<ThreadedPost?> sendToThread(String recipientId, ChannelResponse response, {required String threadId}) async {
    if (response.text == reply && beforeReply != null) {
      await beforeReply!();
      if (!response.mayDeliver) return null;
    }
    return super.sendToThread(recipientId, response, threadId: threadId);
  }
}

final class _KnowledgeQueryRecorder(final DatabaseBackend _delegate) implements DatabaseBackend {
  final queries = <List<Object?>>[];

  @override
  Future<void> close() => _delegate.close();

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) => _delegate.execute(sql, parameters);

  @override
  Future<DatabaseStatement> prepare(String sql) => _delegate.prepare(sql);

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) {
    if (sql.contains('FROM kg_facts')) queries.add(parameters);
    return _delegate.query(sql, parameters);
  }

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) => _delegate.transaction(body);
}
