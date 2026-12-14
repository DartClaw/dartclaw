import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show KnowledgeInboxReadService, MemoryJournal, memoryCurationJobId;
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show ContextualMcpTool, McpCallerContext, mcpStewardPrincipal;
import 'package:dartclaw_runtime/src/mcp/memory_tools.dart' show MemoryApplyTool, MemoryObserveTool, MemoryReadTool;
import 'package:dartclaw_runtime/src/runtime/harness_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/security_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

import 'harness_wiring_fixture.dart';

Never _unexpectedExit(int code) => throw StateError('Unexpected exit($code)');

void main() {
  late Directory tempDir;
  late DartclawConfig config;
  late EventBus eventBus;
  late StorageWiring storage;
  late SecurityWiring security;
  late HarnessWiring harnessWiring;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_memory_provenance_');
    config = DartclawConfig(
      server: ServerConfig(dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      agent: const AgentConfig(provider: 'claude'),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      gateway: const GatewayConfig(authMode: 'none'),
    );
    await writeWorkspacePromptFiles(config.workspaceDir);
    eventBus = EventBus();
    storage = await wireTestStorage(config: config, eventBus: eventBus, exitFn: _unexpectedExit);
    security = await wireTestSecurity(
      config: config,
      dataDir: tempDir.path,
      eventBus: eventBus,
      exitFn: _unexpectedExit,
    );
    final factory = HarnessFactory()
      ..register('claude', (_) => FakeAgentHarness(promptStrategy: PromptStrategy.append));
    harnessWiring = await wireTestHarness(
      config: config,
      dataDir: tempDir.path,
      harnessFactory: factory,
      exitFn: _unexpectedExit,
      storage: storage,
      security: security,
      eventBus: eventBus,
      serverRefGetter: () => throw UnimplementedError(),
    );
  });

  tearDown(() async {
    await harnessWiring.executions.dispose();
    await security.dispose();
    await storage.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('a row-bearing turn cannot open owner memory before the read authority is bound', () async {
    final session = await storage.sessions.createSession(type: SessionType.task);
    final caller = McpCallerContext(
      authorityId: mcpStewardPrincipal,
      sourceEvent: 'test:unbound-authority',
      sessionId: session.id,
      turn: TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: 'task',
        admittingRow: AllowlistRowRef.parse('channel:slack:group:C0ENG'),
        delegated: true,
      ),
    );
    for (final (name, args) in [
      ('memory_search', {'query': 'owner'}),
      ('memory_read', {'locator': 'memory/topic/general'}),
    ]) {
      final tool = harnessWiring.semanticMcpTools.singleWhere((tool) => tool.name == name) as ContextualMcpTool;
      await expectLater(
        tool.callWithContext(args, caller),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('channel:slack:group:C0ENG'))),
      );
    }
    expect(File(security.auditLogger.auditFilePath).existsSync(), isFalse);
  });

  test('unbound memory reads answer an error before reaching the store', () async {
    const caller = McpCallerContext(
      authorityId: mcpStewardPrincipal,
      sourceEvent: 'test:unbound-authority',
      deployment: true,
    );
    for (final (name, args) in [
      ('memory_search', {'query': 'owner'}),
      ('memory_read', {'locator': 'wiki/missing.md'}),
    ]) {
      final tool = harnessWiring.semanticMcpTools.singleWhere((tool) => tool.name == name) as ContextualMcpTool;
      await expectLater(
        tool.callWithContext(args, caller),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('Knowledge read authority'))),
      );
    }
  });

  test('memory tools persist host turn, journal, and curation provenance', () async {
    final primarySession = await storage.sessions.createSession();
    final journalSession = await storage.sessions.createSession();
    final curationSession = await storage.sessions.createSession();
    final revision = (await storage.memoryCorpus.readCorpus()).index.metadata.revision;
    final apply = harnessWiring.semanticMcpTools.whereType<MemoryApplyTool>().single;
    final observe = harnessWiring.semanticMcpTools.whereType<MemoryObserveTool>().single;
    McpCallerContext callerIn(String sessionId, String turnId, {TurnProvenance? turn}) => McpCallerContext(
      authorityId: mcpStewardPrincipal,
      sourceEvent: 'turn:$turnId',
      sessionId: sessionId,
      turn: turn,
    );

    await apply.callWithContext({
      'expectedRevision': revision,
      'operations': [
        {
          'kind': 'add',
          'correlationId': 'preference',
          'topic': 'preferences',
          'content': 'Primary remembered preference',
        },
      ],
    }, callerIn(primarySession.id, 'turn-1', turn: TurnProvenance.web(sessionKey: 'agent:main:web:abc')));
    await observe.callWithContext({
      'text': 'Journal learning',
      'role': 'learning',
    }, callerIn(journalSession.id, 'journal-turn', turn: const TurnProvenance.cron(jobId: MemoryJournal.jobId)));

    // Without its own branch a curation write inherits the generic turn origin, and
    // the corpus silently loses the distinction it records today.
    await apply.callWithContext({
      'expectedRevision': (await storage.memoryCorpus.readCorpus()).index.metadata.revision,
      'operations': [
        {'kind': 'add', 'correlationId': 'curated', 'topic': 'preferences', 'content': 'Curated remembered preference'},
      ],
    }, callerIn(curationSession.id, 'curation-turn', turn: const TurnProvenance.cron(jobId: memoryCurationJobId)));

    final corpus = await storage.memoryCorpus.readCorpus();
    final topicEntries = corpus.topics.expand((topic) => topic.entries).toList();
    final primary = topicEntries.singleWhere((entry) => entry.content == 'Primary remembered preference').provenance;
    final curated = topicEntries.singleWhere((entry) => entry.content == 'Curated remembered preference').provenance;
    final journal = corpus.learnings!.entries.singleWhere((entry) => entry.content == 'Journal learning').provenance;
    expect(primary.originKind, MemoryOriginKind.turn);
    expect(primary.sourceLocator, 'session:${primarySession.id}');
    expect(primary.sourceEvent, 'turn:turn-1');
    expect(primary.sessionRef, primarySession.id);
    expect(journal.originKind, MemoryOriginKind.journal);
    expect(journal.sourceLocator, 'memory-journal');
    expect(journal.sourceEvent, 'turn:journal-turn');
    expect(journal.caller, 'cron:memory-journal');
    expect(journal.sessionRef, journalSession.id);
    expect(curated.originKind, MemoryOriginKind.curation);
    expect(curated.sourceLocator, 'memory-curation');
    expect(curated.sourceEvent, 'turn:curation-turn');
    expect(curated.caller, 'cron:memory-curation');
    expect(curated.sessionRef, curationSession.id);
  });

  test('production memory handlers reopen native KG and inbox locators', () async {
    final factId = await storage.kg.addFact(
      entity: 'Falcon',
      predicate: 'status',
      value: 'green',
      validFrom: '2026-08-12T00:00:00Z',
      source: 'wiki/falcon.md',
    );
    Directory('${config.workspaceDir}/inbox').createSync();
    File('${config.workspaceDir}/inbox/note.md').writeAsStringSync('Native inbox detail');

    harnessWiring.knowledgeReadAuthority = KnowledgeReadAuthority(
      kg: storage.kg,
      mcpClients: const [],
      wiki: WikiSearchSource(workspaceDir: config.workspaceDir),
      inbox: KnowledgeInboxReadService(workspaceDir: config.workspaceDir),
    );
    final read = harnessWiring.semanticMcpTools.whereType<MemoryReadTool>().single;
    const caller = McpCallerContext(
      authorityId: mcpStewardPrincipal,
      sourceEvent: 'test:native-locators',
      deployment: true,
    );
    final fact = _decode(await read.callWithContext({'locator': '$factId'}, caller));
    final inbox = _decode(await read.callWithContext({'locator': 'inbox/note.md'}, caller));

    expect(((fact['results'] as List).single as Map)['role'], 'kg');
    expect(((inbox['results'] as List).single as Map)['content'], 'Native inbox detail');
  });
}

Map<String, dynamic> _decode(ToolResult response) =>
    jsonDecode((response as ToolResultText).content) as Map<String, dynamic>;
