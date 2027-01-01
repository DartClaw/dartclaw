import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show AuditLogReader, DartclawRuntime, ResolvedAssets, WorkspaceService;
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/execution_policy_resolver.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCaller, McpCallerIdentity, mcpStewardPrincipal;
import 'package:dartclaw_runtime/src/runtime/channel_agent_binding.dart';
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart' show dispatchChannelTurn;
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../mcp/mcp_test_support.dart' show callTool, harnessRunning, resultPayload, resultText, toolResult;
import 'channel_wiring_test_support.dart' show RecordingChannelTurnManager;

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('workspace_memory_wiring_'));
  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  test('owner and configured workspace corpora publish under their pinned principals', () async {
    final config = _config(root, [_agent(root, 'a'), _agent(root, 'b')]);
    await _prepare(config);
    final agentA = Directory(config.agent.definitions[0].workspace!.directory);
    final agentB = Directory(config.agent.definitions[1].workspace!.directory);
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'general': ['owner-only-marker'],
      },
    );
    await seedCanonicalMemory(
      agentA.path,
      topics: const {
        'general': ['agent-a-only-marker'],
      },
    );
    await seedCanonicalMemory(
      agentB.path,
      topics: const {
        'general': ['agent-b-only-marker'],
      },
    );

    final wiring = await _wire(config);
    try {
      expect(wiring.memoryContexts.map((context) => context.principal).toSet(), {'owner', 'agent:a', 'agent:b'});
      expect((await wiring.memoryIndex.search('marker', userId: 'owner')).single.chunk, contains('owner-only-marker'));
      expect(
        (await wiring.memoryIndex.search('marker', userId: 'agent:a')).single.chunk,
        contains('agent-a-only-marker'),
      );
      expect(
        (await wiring.memoryIndex.search('marker', userId: 'agent:b')).single.chunk,
        contains('agent-b-only-marker'),
      );

      final workspaceA = config.agent.definitions[0].workspace!;
      final contextA = wiring.memoryContextForWorkspace(workspaceA)!;
      final sessionA = await wiring.sessions.createSession(workspace: workspaceA);
      expect(await wiring.memoryContextForCaller(sessionId: sessionA.id, agentId: 'a'), same(contextA));
      await expectLater(
        wiring.memoryContextForCaller(sessionId: sessionA.id, agentId: null),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('does not match'))),
      );
      await expectLater(
        wiring.memoryContextForCaller(sessionId: sessionA.id, agentId: 'cron:forged'),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('does not match'))),
      );
      expect(
        await wiring.memoryContextForCaller(
          sessionId: sessionA.id,
          agentId: 'cron:memory-journal:a',
          callerKind: MemoryCallerKind.scheduled,
        ),
        same(contextA),
      );
      final ownerSession = await wiring.sessions.createSession();
      await expectLater(
        wiring.memoryContextForCaller(sessionId: ownerSession.id, agentId: 'cron:forged'),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('no pinned'))),
      );
      expect(
        await wiring.memoryContextForCaller(
          sessionId: ownerSession.id,
          agentId: 'cron:memory-journal',
          callerKind: MemoryCallerKind.scheduled,
        ),
        same(wiring.ownerMemoryContext),
      );
      await contextA.file.appendDailyLog(
        'agent-a-incremental-marker',
        source: MemorySourceRef(
          originKind: MemoryOriginKind.dailyLog,
          sourceLocator: 'test/agent-a-incremental-marker',
          sourceEvent: 'turn:fixture',
          audiencePrincipal: contextA.principal,
        ),
      );
      expect(
        (await wiring.memoryIndex.search('incremental', userId: 'agent:a')).single.chunk,
        contains('agent-a-incremental-marker'),
      );
      expect(await wiring.memoryIndex.search('incremental', userId: 'owner'), isEmpty);
      expect(await wiring.memoryIndex.search('incremental', userId: 'agent:b'), isEmpty);
    } finally {
      await wiring.messages.dispose();
      await wiring.dispose();
    }
  });

  test('pins the workspace of a filtered route independently of its reader', () async {
    final agent = _agent(root, 'eng-helper');
    final config = _config(root, [agent]);
    await _prepare(config);
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'general': ['OWNER-ONLY'],
      },
    );
    await seedCanonicalMemory(
      agent.workspace!.directory,
      topics: const {
        'general': ['ENG-HELPER-ONLY'],
      },
    );
    final wiring = await _wire(config);
    final turns = RecordingChannelTurnManager();
    addTearDown(turns.executions.dispose);
    final row = GroupEntry(
      id: 'C0ENG',
      agent: agent.id,
      domains: DomainLabels.parse(['eng'], field: 'domains'),
    );
    final binder = ChannelAgentBinder(
      agents: {agent.id: agent},
      policyResolver: ExecutionPolicyResolver(config: config, availableContainerProfiles: const {}),
      defaultProviderId: 'claude',
      behavior: BehaviorFileService(workspaceDir: config.workspaceDir),
    );

    try {
      const sender = 'U0ANA';
      final key = SessionKey.groupShared(agentId: agent.id, channelType: 'slack', groupId: row.id);
      await dispatchChannelTurn(
        sessions: wiring.sessions,
        messages: wiring.messages,
        turnManagerGetter: () => turns,
        sessionKey: key,
        message: 'Recall the notes',
        channelType: ChannelType.slack,
        senderJid: sender,
        groupJid: row.id,
        binding: binder.bind(row),
        provenance: TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: key,
          senderId: sender,
          admittingRow: AllowlistRowRef(ChannelType.slack, AllowlistKind.group, row.id),
        ),
      );

      final turn = turns.reserved.single;
      final memory = await wiring.memoryContextForCaller(sessionId: turn.sessionId, agentId: turn.agentName);
      expect(memory.principal, 'agent:eng-helper');
      expect((await wiring.memoryIndex.search('ONLY', userId: memory.principal)).map((item) => item.chunk), [
        'ENG-HELPER-ONLY',
      ]);
      expect((await wiring.memoryIndex.search('OWNER', userId: 'owner')).map((item) => item.chunk), ['OWNER-ONLY']);
      for (final wrongAgent in ['main', null]) {
        await expectLater(
          wiring.memoryContextForCaller(sessionId: turn.sessionId, agentId: wrongAgent),
          throwsA(isA<StateError>().having((error) => error.message, 'message', contains('does not match'))),
        );
      }
    } finally {
      await wiring.messages.dispose();
      await wiring.dispose();
    }
  });

  test('one invalid configured corpus stays unavailable without replacing owner memory', () async {
    final config = _config(root, [_agent(root, 'broken')]);
    await _prepare(config);
    final invalid = Directory(config.agent.definitions.single.workspace!.directory);
    File('${invalid.path}/MEMORY.md').writeAsStringSync('## preview\n- invalid dialect\n');
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'general': ['healthy-owner-marker'],
      },
    );

    final wiring = await _wire(config);
    try {
      expect(wiring.memoryContexts.map((context) => context.principal), ['owner']);
      expect((await wiring.memoryIndex.search('healthy owner', userId: 'owner')).single.chunk, contains('marker'));
      await expectLater(
        wiring.memoryContextForCaller(sessionId: null, agentId: 'broken'),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('pinned session'))),
      );
    } finally {
      await wiring.messages.dispose();
      await wiring.dispose();
    }
  });

  test('delegated readers refuse owner memory once per call and keep shared-only research', () async {
    final agent = _agent(root, 'eng-helper');
    final config = DartclawConfig(
      server: ServerConfig(dataDir: root.path),
      agent: AgentConfig(provider: 'claude', definitions: [agent]),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      credentials: const CredentialsConfig(
        entries: {
          'anthropic': CredentialEntry(apiKey: 'fixture-key'),
          'slack-bot': CredentialEntry(apiKey: 'fixture-bot'),
          'slack-signing': CredentialEntry(apiKey: 'fixture-signing'),
        },
      ),
      gateway: const GatewayConfig(token: 'fixture-gateway-token'),
      // Content classification would invoke the host CLI independently of the fake harness.
      security: const SecurityConfig(contentGuardEnabled: false),
      channels: const ChannelConfig(
        channelConfigs: {
          'slack': {
            'enabled': true,
            'mode': 'events',
            'bot_token_credential': 'slack-bot',
            'signing_secret_credential': 'slack-signing',
            'group_access': 'allowlist',
            'dm_allowlist': [
              {'id': 'U0ANA', 'development': true},
              'U0BOB',
            ],
            'group_allowlist': [
              {
                'id': 'C0ENG',
                'agent': 'eng-helper',
                'domains': ['eng'],
              },
            ],
          },
        },
      ),
    );
    await _prepare(config);
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'general': ['OWNER-ONLY'],
      },
    );
    await seedCanonicalMemory(
      agent.workspace!.directory,
      topics: const {
        'general': ['ENG-HELPER-ONLY'],
      },
    );
    var ownerLocator = '';
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    final runtime = await DartclawRuntime.build(
      config,
      dataDir: root.path,
      runtimeCwd: root.path,
      port: 0,
      harnessFactory: HarnessFactory()
        ..register('claude', (_) {
          final harness = FakeAgentHarness(supportsNoWorkTools: true);
          unawaited(
            harness.turnInvoked.then((_) {
              harness.completeSuccess(
                TurnResult(
                  finalText: jsonEncode({
                    'statements': [
                      {
                        'text': 'OWNER-ONLY',
                        'sourceRefs': [
                          {'layer': 'memory', 'locator': ownerLocator, 'role': 'topic'},
                        ],
                      },
                    ],
                  }),
                ),
              );
            }),
          );
          return harness;
        }),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          indices.putIfAbsent(table, InMemoryFullTextIndex.new),
      resolvedAssets: const ResolvedAssets.embedded(),
      resolvedConfigPath: p.join(root.path, 'dartclaw.yaml'),
      messageRedactor: MessageRedactor(),
      stderrLine: (_) {},
      exitFn: (code) => fail('unexpected exit $code'),
    );
    addTearDown(runtime.shutdown);
    final mcp = runtime.server!.mcpHandler;
    final ownerSession = await runtime.sessionService.createSession(type: SessionType.task);
    TurnProvenance channelTurn(String row, {bool delegated = true}) => TurnProvenance.channel(
      channelType: ChannelType.slack,
      sessionKey: 'channel-task',
      admittingRow: AllowlistRowRef.parse(row),
      delegated: delegated,
    );
    final owner = mcp.forCaller(harnessRunning(() => const TurnProvenance.web(), sessionId: ownerSession.id));
    final search = toolResult(await callTool(owner, 'memory_search', arguments: {'query': 'OWNER-ONLY'}));
    final hit = (resultPayload(search)['results'] as List).cast<Map<String, dynamic>>().single;
    expect(hit.toString(), contains('OWNER-ONLY'));
    ownerLocator = hit['locator'] as String;

    const spawnArgs = {'agent': 'eng-helper', 'message': 'Start a session.'};
    final spawned = resultPayload(toolResult(await callTool(owner, 'sessions_spawn', arguments: spawnArgs)));
    final sendArgs = {'session_id': spawned['session_id'] as String, 'message': 'Follow up.'};

    const eng = 'channel:slack:group:C0ENG';
    const gone = 'channel:slack:group:C0GONE';
    const ungranted = 'channel:slack:dm:U0BOB';
    final restrictedSessions = [
      (ownerSession, eng),
      (await runtime.sessionService.createSession(type: SessionType.task), eng),
      (await runtime.sessionService.createSession(type: SessionType.task), gone),
      (ownerSession, ungranted),
    ];
    final sessionsBefore = (await runtime.sessionService.listSessions()).map((session) => session.id).toSet();
    for (final (session, row) in restrictedSessions) {
      final caller = mcp.forCaller(harnessRunning(() => channelTurn(row), sessionId: session.id));
      for (final (tool, args) in [
        ('memory_search', {'query': 'OWNER-ONLY'}),
        ('memory_read', {'locator': ownerLocator}),
      ]) {
        final result = toolResult(await callTool(caller, tool, arguments: args));
        expect(result['isError'], isTrue, reason: '$tool for $row');
        expect(resultText(result), contains(row));
        expect(resultText(result), isNot(contains('OWNER-ONLY')));
      }
      final research = toolResult(await callTool(caller, 'context_research', arguments: {'query': 'OWNER-ONLY'}));
      expect(research['isError'], isNull, reason: resultText(research));
      expect(resultPayload(research)['status'], 'no_sources_found');
      expect(resultText(research), isNot(contains('OWNER-ONLY')));
      for (final (tool, arguments) in [('sessions_spawn', spawnArgs), ('sessions_send', sendArgs)]) {
        final result = toolResult(await callTool(caller, tool, arguments: arguments));
        expect(result['isError'], isTrue, reason: '$tool for $row');
        final reason = switch ((row, tool)) {
          (ungranted, 'sessions_spawn') => 'development: true',
          (ungranted, 'sessions_send') => 'belongs to a different work origin',
          _ => row,
        };
        expect(resultText(result), contains(reason));
      }
    }
    expect((await runtime.sessionService.listSessions()).map((session) => session.id).toSet(), sessionsBefore);
    final audit = await AuditLogReader(dataDir: root.path).read(pageSize: 100);
    final denied = audit.entries.where((entry) => entry.guard == 'KnowledgeReadAuthority');
    expect(
      denied.map((entry) => (entry.decision, entry.reader, entry.principal, entry.tool)),
      unorderedEquals([
        for (final row in [eng, eng, gone, ungranted])
          for (final tool in ['memory_search', 'memory_read']) ('deny', row, mcpStewardPrincipal, tool),
        ('deny', gone, mcpStewardPrincipal, 'context_research'),
      ]),
    );

    for (final turn in [const TurnProvenance.web(), const TurnProvenance.cron(jobId: 'job')]) {
      final caller = mcp.forCaller(harnessRunning(() => turn, sessionId: ownerSession.id));
      for (final (tool, args) in [
        ('memory_search', {'query': 'OWNER-ONLY'}),
        ('memory_read', {'locator': ownerLocator}),
        ('context_research', {'query': 'OWNER-ONLY'}),
      ]) {
        final result = toolResult(await callTool(caller, tool, arguments: args));
        expect(result['isError'], isNull, reason: resultText(result));
        expect(resultText(result), contains('OWNER-ONLY'), reason: '${turn.surface} $tool');
      }
    }

    final agentSession = await runtime.sessionService.createSession(workspace: agent.workspace);
    final boundAgent = mcp.forCaller(
      McpCaller(
        identity: () =>
            McpCallerIdentity(authorityId: 'agent:eng-helper', sessionId: agentSession.id, agentId: agent.id),
        turn: () => channelTurn(eng, delegated: false),
      ),
    );
    final privateRefusal = toolResult(await callTool(boundAgent, 'memory_search', arguments: {'query': 'ONLY'}));
    expect(privateRefusal['isError'], isTrue);
    expect(resultText(privateRefusal), isNot(anyOf(contains('ENG-HELPER-ONLY'), contains('OWNER-ONLY'))));
    final ownerAgent = mcp.forCaller(
      McpCaller(
        identity: () =>
            McpCallerIdentity(authorityId: 'agent:eng-helper', sessionId: agentSession.id, agentId: agent.id),
        turn: () => const TurnProvenance.web(),
      ),
    );
    final private = toolResult(await callTool(ownerAgent, 'memory_search', arguments: {'query': 'ONLY'}));
    expect(private['isError'], isNull);
    expect(resultText(private), contains('ENG-HELPER-ONLY'));
    expect(resultText(private), isNot(contains('OWNER-ONLY')));
  });

  test('an unmarked managed home refuses before owner corpus or index activity', () async {
    final definition = _agent(root, 'blocked');
    final config = _config(root, [definition]);
    final home = Directory(p.dirname(definition.workspace!.directory))..createSync(recursive: true);
    File(p.join(home.path, 'retained.txt')).writeAsStringSync('do not adopt');
    final failures = <String>[];
    final logs = Logger.root.onRecord.listen((record) => failures.add('${record.error}'));
    addTearDown(logs.cancel);

    await expectLater(
      _wire(config),
      throwsA(isA<StateError>().having((error) => error.message, 'message', 'unexpected exit 1')),
    );

    expect(failures, contains(contains('no identity.json')));
    expect(File(p.join(config.server.dataDir, 'turn_state.json')).existsSync(), isFalse);
    expect(File(p.join(config.workspaceDir, 'MEMORY.md')).existsSync(), isFalse);
    expect(File(p.join(home.path, 'retained.txt')).readAsStringSync(), 'do not adopt');
  });

  test('a managed directory without a memory grant is admin-visible but unavailable to its agent', () async {
    final noGrant = _agent(root, 'helper', tools: const {'web_search'});
    final config = _config(root, [noGrant]);
    await _prepare(config);
    await seedCanonicalMemory(
      noGrant.workspace!.directory,
      topics: const {
        'general': ['must-not-index'],
      },
    );

    final wiring = await _wire(config);
    try {
      expect(wiring.memoryContexts.map((context) => context.principal), ['owner']);
      expect(wiring.adminMemoryContexts.map((context) => context.principal), contains('agent:helper'));
      expect(
        (await wiring.memoryIndex.search('must-not-index', userId: 'agent:helper')).single.chunk,
        'must-not-index',
      );
      final session = await wiring.sessions.createSession(workspace: noGrant.workspace);
      await expectLater(
        wiring.memoryContextForCaller(sessionId: session.id, agentId: 'helper'),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('unavailable'))),
      );
    } finally {
      await wiring.messages.dispose();
      await wiring.dispose();
    }
  });

  test('an empty allowlist retains the cascade default memory grant', () async {
    final defaultPolicy = _agent(root, 'generalist', tools: const {});
    final config = _config(root, [defaultPolicy]);
    await _prepare(config);

    final wiring = await _wire(config);
    try {
      final context = wiring.memoryContextForWorkspace(defaultPolicy.workspace);
      expect(context, isNotNull);
      expect(context!.allowsRead, isTrue);
      expect(context.allowsWrite, isTrue);
    } finally {
      await wiring.messages.dispose();
      await wiring.dispose();
    }
  });

  test('hybrid startup reconciles memory and conversation vectors for every persisted principal', () async {
    final agent = _agent(root, 'a');
    final config = DartclawConfig(
      server: ServerConfig(dataDir: root.path),
      agent: AgentConfig(definitions: [agent]),
      search: const SearchConfig(backend: 'hybrid'),
    );
    await _prepare(config);
    final agentA = Directory(agent.workspace!.directory);
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'general': ['owner-vector-marker'],
      },
    );
    await seedCanonicalMemory(
      agentA.path,
      topics: const {
        'general': ['agent-vector-marker'],
      },
    );
    final sessions = SessionService(baseDir: config.sessionsDir);
    final messages = MessageService(baseDir: config.sessionsDir);
    final ownerSession = await sessions.createSession();
    final agentSession = await sessions.createSession(workspace: agent.workspace);
    await messages.insertMessage(sessionId: ownerSession.id, role: 'user', content: 'owner-conversation-vector');
    await messages.insertMessage(sessionId: agentSession.id, role: 'user', content: 'agent-conversation-vector');
    await messages.dispose();

    final vectorBackend = PostgresVectorTestBackend();
    final wiring = await _wire(
      config,
      backend: vectorBackend,
      embeddingProvider: CallbackEmbeddingProvider(
        embedDocuments: (documents) async => [
          for (var index = 0; index < documents.length; index++) [1.0, index.toDouble()],
        ],
      ),
    );
    try {
      for (final principal in ['owner', 'agent:a']) {
        expect(
          await PostgresVectorIndex(vectorBackend, table: VectorTable.memoryChunks).list(userId: principal),
          isNotEmpty,
        );
        expect(
          await PostgresVectorIndex(vectorBackend, table: VectorTable.conversationChunks).list(userId: principal),
          isNotEmpty,
        );
      }
    } finally {
      await wiring.messages.dispose();
      await wiring.dispose();
    }
  });
}

AgentDefinition _agent(
  Directory root,
  String id, {
  Set<String> tools = const {'memory_apply', 'memory_observe', 'memory_search', 'memory_read', 'context_research'},
}) => AgentDefinition(
  id: id,
  description: '$id fixture',
  prompt: '',
  allowedTools: tools,
  workspace: AgentWorkspace.managed(agentId: id, dataDir: root.path, ownerWorkspaceDir: p.join(root.path, 'workspace')),
);

DartclawConfig _config(Directory root, List<AgentDefinition> agents) => DartclawConfig(
  server: ServerConfig(dataDir: root.path),
  agent: AgentConfig(definitions: agents),
);

Future<StorageWiring> _wire(
  DartclawConfig config, {
  DatabaseBackend? backend,
  EmbeddingProvider? embeddingProvider,
}) async {
  final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
  final wiring = StorageWiring(
    config: config,
    eventBus: EventBus(),
    taskBackendFactory: (_) async => backend ?? openPreparedTaskBackend(),
    searchIndexFactory: (_, table, {required withinTransaction}) =>
        indices.putIfAbsent(table, InMemoryFullTextIndex.new),
    embeddingProviderFactory: embeddingProvider == null ? null : () => embeddingProvider,
    exitFn: (code) => throw StateError('unexpected exit $code'),
  );
  await wiring.wire();
  return wiring;
}

Future<void> _prepare(DartclawConfig config) =>
    WorkspaceService(dataDir: config.server.dataDir)
        .prepareManagedAgents(config.agent.definitions.map((definition) => definition.workspace!).toList());
