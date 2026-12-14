import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository, openPreparedTaskBackend;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../mcp/mcp_test_support.dart' show callTool, harnessRunning, resultPayload, resultText, toolResult;
import 'harness_wiring_fixture.dart' show TurnContextHarness;

Future<String> _resolvePackageDir(String packageRelativeAnchor) async {
  final uri = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/$packageRelativeAnchor'));
  if (uri == null || !uri.isScheme('file')) {
    throw StateError('Could not resolve dartclaw_runtime $packageRelativeAnchor via package URI');
  }
  return p.dirname(uri.toFilePath());
}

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
    AllowlistRowRef? admittingRow,
    bool filtered = false,
    bool existingSession = false,
    String? formerAgent,
  }) async {
    final channelType = admittingRow?.channelType ?? ChannelType.whatsapp;
    final recipientId = admittingRow?.rowId ?? 'recipient-1';
    const agentId = 'reviewer';
    final workspace = filtered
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
      gateway: filtered
          ? const GatewayConfig(authMode: 'token', token: 'test-token')
          : const GatewayConfig(authMode: 'none'),
      governance: const GovernanceConfig(adminSenders: ['admin-sender']),
      // Left at its default: off. The delivery must not depend on it.
      channels: ChannelConfig(
        channelConfigs: {
          'whatsapp': const {'enabled': true},
          if (filtered)
            (channelType == ChannelType.googlechat ? 'google_chat' : channelType.name): {
              'group_allowlist': [
                {
                  'id': recipientId,
                  'agent': agentId,
                  'domains': ['eng'],
                  'model': 'review-model',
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
    expect(config.features.threadBinding.enabled, isFalse);

    final factory = HarnessFactory();
    factory.register('claude', (_) => harness);

    final backend = _KnowledgeQueryRecorder(await openPreparedTaskBackend());
    final runtime = await DartclawRuntime.build(
      config,
      dataDir: dataDir.path,
      port: 3000,
      harnessFactory: factory,
      taskBackendFactory: (_) async => backend,
      taskBackendIsPrepared: true,
      taskRepositoryFactory: (_) => InMemoryTaskRepository(),
      resolvedConfigPath: p.join(tempDir.path, 'dartclaw.yaml'),
      messageRedactor: MessageRedactor(),
      resolvedAssets: ResolvedAssets.fromSourceTree(
        templatesDir: config.server.templatesDir,
        staticDir: config.server.staticDir,
        source: AssetSource.sourceTreeDefault,
      ),
      runWorkflowSkillsBootstrap: false,
      stderrLine: (_) {},
      exitFn: (code) => fail('wiring exited with $code'),
      environment: {'HOME': tempDir.path},
    );
    addTearDown(runtime.shutdownExtras);
    final mcp = runtime.server!.mcpHandler;

    final sessionKey = admittingRow != null
        ? SessionKey.groupShared(
            agentId: formerAgent ?? (filtered ? agentId : 'main'),
            channelType: channelType.name,
            groupId: recipientId,
          )
        : 'agent:main:per-peer:push-back-origin';
    final pinned = existingSession
        ? await runtime.sessionService.getOrCreateByKey(
            sessionKey,
            type: SessionType.channel,
            provider: 'claude',
            executionMode: ExecutionMode.host,
            workspace: workspace,
          )
        : null;
    final deliveryFailure = Completer<LogRecord>();
    final logs = Logger.root.onRecord.listen((record) {
      if (record.loggerName == 'TaskReviewService' &&
          record.message.startsWith('Failed to deliver push-back feedback')) {
        deliveryFailure.complete(record);
      }
    });
    addTearDown(logs.cancel);
    final task = await runtime.taskService.create(
      id: 'pushback-1',
      title: 'Task under review',
      description: 'A task pushed back through the tool',
      configJson: const {'needsWorktree': false},
      origin: RunOrigin(
        surface: channelType.name,
        channelType: channelType.name,
        recipientId: recipientId,
        sessionKey: sessionKey,
        senderId: 'member-sender',
        admittingRow: admittingRow,
      ),
    );
    await runtime.taskService.transition(task.id, TaskStatus.queued);
    await runtime.taskService.transition(task.id, TaskStatus.running);
    await runtime.taskService.transition(task.id, TaskStatus.review);

    final call = callTool(
      mcp,
      'task_review',
      arguments: {'task_id': task.id, 'action': 'push_back', 'feedback': 'tighten the assertions'},
    );

    if (formerAgent != null) {
      await call;
      expect(deliveryFailure.isCompleted, isTrue);
      expect((await deliveryFailure.future).error, isA<StateError>());
      expect(harness.turnCallCount, 0);
      expect(await runtime.sessionService.getByKey(sessionKey), isNull);
      return;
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
    expect(harness.turnCallCount, 1);
    expect(harness.lastMessages!.map((message) => message['content']), contains(contains('tighten the assertions')));
    // The turn names its channel but no sender, so a shared-knowledge write called during it reaches the
    // write gate as a channel turn and is refused, never as an unattributed bypass. It is delegated work, so run
    // control refuses it too.
    expect(
      harness.activeTurnContext?.provenance,
      TurnProvenance.channel(
        channelType: channelType,
        recipientId: recipientId,
        sessionKey: sessionKey,
        admittingRow: admittingRow,
        delegated: true,
      ),
    );
    final inTurn = mcp.forCaller(harnessRunning(() => harness.activeTurnContext?.provenance, sessionId: session.id));
    if (admittingRow != null) {
      backend.queries.clear();
      final query = resultPayload(toolResult(await callTool(inTurn, 'kg_query', arguments: {'entity': 'release'})));
      expect(query['status'], 'no_result');
      if (filtered) {
        expect(backend.queries.single, ['release', '{"eng","public"}']);
      } else {
        expect(backend.queries, isEmpty);
        final memory = toolResult(await callTool(inTurn, 'memory_search', arguments: {'query': 'notes'}));
        expect(memory['isError'], isTrue);
        expect(resultText(memory), contains(admittingRow.id));
      }
    }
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
    harness.completeSuccess();

    final result = toolResult(await call);
    expect(result['isError'], isNull);
    expect((await runtime.taskService.get(task.id))!.status, TaskStatus.running);
  }

  test('task_review push-back starts one turn on the task session', pushBack);

  test('task_review push-back carries the stored admitting row', () async {
    await pushBack(admittingRow: AllowlistRowRef.parse('channel:slack:group:C0ENG'));
  });

  test('task_review push-back uses the filtered row on an existing agent session', () async {
    await pushBack(
      admittingRow: AllowlistRowRef.parse('channel:slack:group:C0ENG'),
      filtered: true,
      existingSession: true,
    );
  });

  test('task_review push-back creates a pinned agent session for a filtered origin without a session', () async {
    await pushBack(admittingRow: AllowlistRowRef.parse('channel:googlechat:group:spaces/ENG'), filtered: true);
  });

  test('task_review push-back leaves a missing origin session unmapped when its row binds a different agent', () async {
    await pushBack(
      admittingRow: AllowlistRowRef.parse('channel:slack:group:C0ENG'),
      filtered: true,
      formerAgent: 'former-reviewer',
    );
  });

  test('task_review push-back leaves a missing named session unmapped when its origin row is unloaded', () async {
    await pushBack(admittingRow: AllowlistRowRef.parse('channel:slack:group:C0ENG'), formerAgent: 'former-reviewer');
  });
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
