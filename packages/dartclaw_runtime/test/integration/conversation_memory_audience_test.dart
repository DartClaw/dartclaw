import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_runtime/src/turn_runner.dart' as implementation show TurnRunner;
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show AuditLogReader, DartclawRuntime, ResolvedAssets, WorkspaceService;
import 'package:dartclaw_runtime/src/memory/conversation_memory_audience.dart';
import 'package:shelf/shelf.dart' show Request;
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart' show StorageWiring;
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart' show dispatchChannelTurn;
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart'
    show McpCaller, McpCallerIdentity, McpProtocolHandler, mcpStewardPrincipal;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../mcp/mcp_test_support.dart' show callTool, harnessRunning, resultPayload, resultText, toolResult;
import '../runtime/channel_wiring_test_support.dart' show testChannelWorkBindingProof;

void main() {
  final root = Directory.systemTemp.createTempSync('conversation_memory_audience_');
  tearDownAll(() => root.deleteSync(recursive: true));
  test('preserves the audience across channel readers and delegation', () async {
    final agent = _agent(root, 'eng-helper');
    DartclawConfig load({List<String>? engineering = const ['eng']}) => DartclawConfig(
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
      channels: ChannelConfig(
        channelConfigs: {
          'slack': {
            'enabled': true,
            'mode': 'events',
            'bot_token_credential': 'slack-bot',
            'signing_secret_credential': 'slack-signing',
            'dm_allowlist': [
              {'id': 'U0ANA', 'agent': agent.id, 'development': true},
              'U0BOB',
            ],
            'group_access': 'allowlist',
            'group_allowlist': [
              if (engineering != null) {'id': 'C0ENG', 'agent': agent.id, 'domains': engineering},
              {'id': 'C0NONE', 'agent': agent.id, 'domains': <String>[]},
            ],
          },
        },
      ),
    );
    final config = load();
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
    final wiki = Directory(p.join(config.workspaceDir, 'wiki'))..createSync(recursive: true);
    for (final (name, label) in [('released', 'public'), ('drawing', 'eng'), ('quote', null)]) {
      File(p.join(wiki.path, '$name.md'))
          .writeAsStringSync(label == null ? 'plan marker $name' : '---\ndomains: [$label]\n---\nplan marker $name');
    }
    final supplied = <List<Map<String, dynamic>>>[];
    String answer(FakeAgentHarness harness) {
      final prompt = harness.lastMessages!.last['content'] as String;
      final payload = prompt.indexOf('{"query":"');
      if (payload == -1) return 'Reply.';
      final request = jsonDecode(prompt.substring(payload)) as Map<String, dynamic>;
      final candidates = (request['candidates'] as List).cast<Map<String, dynamic>>();
      supplied.add(candidates);
      return jsonEncode({
        'statements': [
          for (final candidate in candidates)
            {
              'text': candidate['text'],
              'sourceRefs': [
                {
                  for (final field in ['layer', 'locator', 'role']) field: (candidate['sourceRef'] as Map)[field],
                },
              ],
            },
        ],
      });
    }

    final runtime = await _openRuntime(config, nextAnswer: answer);
    var closed = false;
    addTearDown(() async {
      if (!closed) await runtime.shutdown();
    });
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
    final ownerLocator = hit['locator'] as String;

    const spawnArgs = {'agent': 'eng-helper', 'message': 'Start a session.'};
    final spawned = resultPayload(toolResult(await callTool(owner, 'sessions_spawn', arguments: spawnArgs)));
    final sendArgs = {'session_id': spawned['session_id'] as String, 'message': 'Follow up.'};

    const eng = 'channel:slack:group:C0ENG';
    const gone = 'channel:slack:group:C0GONE';
    const publicOnly = 'channel:slack:group:C0NONE';
    const ungranted = 'channel:slack:dm:U0BOB';
    final restrictedSessions = [
      (ownerSession, eng),
      (await runtime.sessionService.createSession(type: SessionType.task), eng),
      (await runtime.sessionService.createSession(type: SessionType.task), publicOnly),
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
        for (final row in [eng, eng, publicOnly, gone, ungranted])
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
    final private = toolResult(await callTool(boundAgent, 'memory_search', arguments: {'query': 'ONLY'}));
    expect(private['isError'], isTrue);
    expect(resultText(private), isNot(contains('ENG-HELPER-ONLY')));
    expect(resultText(private), isNot(contains('OWNER-ONLY')));
    final grantedDm = mcp.forCaller(
      harnessRunning(() => channelTurn('channel:slack:dm:U0ANA', delegated: false), sessionId: ownerSession.id),
    );
    final fromDm = toolResult(await callTool(grantedDm, 'memory_read', arguments: {'locator': ownerLocator}));
    expect(fromDm['isError'], isTrue);
    expect(resultText(fromDm), isNot(contains('OWNER-ONLY')));

    Future<void> checkShared(DartclawRuntime target, TurnProvenance turn, List<String> expected) async {
      final session = turn.delegated
          ? agentSession
          : await target.sessionService.getOrCreateByKey(
              turn.sessionKey == 'channel-task'
                  ? SessionKey.dmPerChannelContact(agentId: agent.id, channelType: 'slack', peerId: 'U0ANA')
                  : turn.sessionKey!,
              type: SessionType.channel,
              workspace: agent.workspace,
            );
      final linked = target.server!.mcpHandler.forCaller(harnessRunning(() => turn, sessionId: session.id));
      expect(session.workspace?.storagePrincipal, 'agent:eng-helper');
      final before = supplied.length;
      final result = toolResult(await callTool(linked, 'context_research', arguments: {'query': 'plan marker'}));
      expect(result['isError'], isNull, reason: resultText(result));
      if (expected.isEmpty) {
        expect(supplied, hasLength(before));
        expect(resultPayload(result)['status'], 'no_sources_found');
      } else {
        expect(supplied, hasLength(before + 1));
        expect(
          supplied.last.map((candidate) => (candidate['sourceRef'] as Map)['locator']),
          unorderedEquals(expected.map((name) => 'wiki/$name.md')),
        );
      }
      final private = toolResult(await callTool(linked, 'memory_read', arguments: {'locator': ownerLocator}));
      expect(private['isError'], isTrue);
      expect(resultText(private), isNot(contains('OWNER-ONLY')));
    }

    final perMember = [
      for (final sender in ['U0ANA', 'U0IVY'])
        TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: SessionKey.groupPerMember(
            agentId: agent.id,
            channelType: 'slack',
            groupId: 'C0ENG',
            peerId: sender,
          ),
          senderId: sender,
          recipientId: 'C0ENG',
          admittingRow: AllowlistRowRef.parse(eng),
        ),
    ];
    expect(perMember.map((turn) => turn.sessionKey).toSet(), hasLength(2));
    for (final turn in perMember) {
      await checkShared(runtime, turn, ['drawing', 'released']);
    }
    await checkShared(runtime, channelTurn(publicOnly), ['released']);
    await checkShared(runtime, channelTurn('channel:slack:dm:U0ANA', delegated: false), [
      'drawing',
      'quote',
      'released',
    ]);
    await runtime.shutdown();
    closed = true;

    for (final (domains, expected) in [
      (<String>[], ['released']),
      (null, <String>[]),
    ]) {
      final restarted = await _openRuntime(load(engineering: domains), nextAnswer: answer);
      try {
        await checkShared(restarted, perMember.first, expected);
      } finally {
        await restarted.shutdown();
      }
    }
  });
  test('logical agent sends replay proven exchanges across restart and exclude failed text', () async {
    final base = _channelConfig(root, 'delegated-replay', registerSlack: true);
    final agent = _agent(
      Directory(base.server.dataDir),
      'helper',
      outputSchema: const {
        'type': 'object',
        'properties': {
          'answer': {'type': 'string'},
        },
        'required': ['answer'],
        'additionalProperties': false,
      },
      maxResponseBytes: 32,
    );
    const firstAnswer = '{"answer":"first"}';
    const rejectedAnswer = '{"answer":"The provider returned valid JSON over the caller limit."}';
    const immediateAnswer = '{"answer":"immediate"}';
    const currentAnswer = '{"answer":"current"}';
    final config = base.copyWith(
      agent: AgentConfig(provider: 'claude', definitions: [agent]),
    );
    await _prepare(config);
    final workers = <FakeAgentHarness>[];
    var runtime = await _openRuntime(config, workers: workers, supportsSessionContinuity: true);
    addTearDown(() => runtime.shutdown());

    final channelKey = SessionKey.groupShared(
      agentId: 'main',
      channelType: 'slack',
      groupId: 'C0TEAM',
      threadId: '400',
    ).toString();
    final channel = await runtime.sessionService.getOrCreateByKey(channelKey, type: SessionType.channel);
    final proof = testChannelWorkBindingProof(config);
    McpProtocolHandler caller(String sender) => runtime.server!.mcpHandler.forCaller(
      harnessRunning(
        () => TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: channelKey,
          senderId: sender,
          recipientId: 'C0TEAM',
          threadId: 'C0TEAM:400',
          workBindingProof: proof,
          admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0TEAM'),
        ),
        sessionId: channel.id,
      ),
    );

    Future<({Map<String, dynamic> result, List<String> input})> perform(
      String tool,
      Map<String, dynamic> arguments,
      TurnResult answer,
    ) async {
      final response = callTool(caller('U0ANA'), tool, arguments: arguments);
      final worker = await _waitForSynthesis(workers, runtime.harness! as FakeAgentHarness);
      final input = worker.lastMessages!.map((entry) => entry['content'] as String).toList();
      worker.completeSuccess(answer);
      return (result: toolResult(await response), input: input);
    }

    final spawn = await perform(
      'sessions_spawn',
      {'agent': agent.id, 'message': 'Successful request'},
      const TurnResult(
        finalText: firstAnswer,
        providerInput: ProviderTurnInput.fresh,
        providerSessionId: 'original-coverage',
      ),
    );
    expect(spawn.result['isError'], isNull, reason: resultText(spawn.result));
    final handle = resultPayload(spawn.result)['session_id'] as String;
    final logical = (await runtime.sessionService.getByKey(handle))!;
    final rejected = await perform(
      'sessions_send',
      {'session_id': handle, 'message': 'Oversized request'},
      const TurnResult(
        finalText: rejectedAnswer,
        providerInput: ProviderTurnInput.fresh,
        providerSessionId: 'rejected-coverage',
      ),
    );
    final lifetime = (await runtime.sessionService.getConversationState(logical.id)).lifetime;
    final rejectedCoverage = await runtime.sessionService.takeProviderContext(logical.id, lifetime);
    final immediate = await perform('sessions_send', {
      'session_id': handle,
      'message': 'Immediate request',
    }, const TurnResult(finalText: immediateAnswer, providerInput: ProviderTurnInput.fresh));
    expect(immediate.result['isError'], isNull, reason: resultText(immediate.result));
    final failed = await perform('sessions_send', {
      'session_id': handle,
      'message': 'Failed request',
    }, const TurnResult(stopReason: 'error', error: 'Ordinary provider failure text'));
    expect(failed.result['isError'], isTrue);
    expect(resultText(failed.result), contains('Ordinary provider failure text'));
    expect(failed.input, [
      endsWith('Successful request'),
      firstAnswer,
      endsWith('Immediate request'),
      immediateAnswer,
      endsWith('Failed request'),
    ]);

    await runtime.messageService.insertMessage(sessionId: logical.id, role: 'user', content: 'Legacy request');
    await runtime.messageService.insertMessage(sessionId: logical.id, role: 'assistant', content: 'Legacy answer');
    await runtime.shutdown();
    workers.clear();
    runtime = await _openRuntime(config, workers: workers);

    final sendArgs = {'session_id': handle, 'message': 'Current request'};
    final refused = toolResult(await callTool(caller('U0IVY'), 'sessions_send', arguments: sendArgs));
    expect(refused['isError'], isTrue);
    expect(resultText(refused), contains('belongs to a different work origin'));
    expect(workers.expand((worker) => worker.lastMessages ?? const []), isEmpty);

    final next = await perform('sessions_send', sendArgs, const TurnResult(finalText: currentAnswer));
    expect(next.result['isError'], isNull, reason: resultText(next.result));
    expect(next.input, isNot(contains('Ordinary provider failure text')));
    expect(rejected.result['isError'], isTrue);
    expect(resultText(rejected.result), 'Agent output is 68 bytes, over the 32-byte max_response_bytes cap.');
    expect(immediate.input, [endsWith('Successful request'), firstAnswer, endsWith('Immediate request')]);
    expect(rejectedCoverage, isNull);
    expect(next.input, [
      endsWith('Successful request'),
      firstAnswer,
      endsWith('Immediate request'),
      immediateAnswer,
      endsWith('Current request'),
    ]);
    final originals = await runtime.messageService.getMessages(logical.id);
    final rejectedOriginal = originals.singleWhere((message) => message.content == rejectedAnswer);
    expect(TurnCompletion.decode(rejectedOriginal.metadata)?.status, TurnStatus.failed);
    expect(originals.map((message) => message.content), [
      'Successful request',
      firstAnswer,
      'Oversized request',
      rejectedAnswer,
      'Immediate request',
      immediateAnswer,
      'Failed request',
      'Ordinary provider failure text',
      'Legacy request',
      'Legacy answer',
      'Current request',
      currentAnswer,
    ]);
  });
  test('preserves inspection without restoring ambiguous content on rebuild', () async {
    final config = DartclawConfig(
      server: ServerConfig(dataDir: p.join(root.path, 'legacy')),
      search: const SearchConfig(backend: 'hybrid'),
    );
    final workspace = Directory(config.workspaceDir)..createSync(recursive: true);
    await seedCanonicalMemory(
      workspace.path,
      topics: const {
        'general': ['approved-owner-note'],
      },
    );
    final corpus = MemoryCorpusService(workspaceDir: workspace.path);
    addTearDown(corpus.close);
    const date = '2026-01-03';
    final at = DateTime.utc(2026, 1, 3);
    const original = '9c19b170-0e22-4ccc-aee9-81a2b74358ef';
    const precompact = '69dc8a1e-5bbe-4848-b2c2-934cbbcbc0e2';
    const derived = 'be001da7-d468-49e1-9cbd-0a487dd89520';
    const derivedText = 'legacy-curation-marker';
    final before = await corpus.readCorpus();
    final legacy = CanonicalMemoryCorpus(
      index: MemoryIndexDocument(
        metadata: before.index.metadata,
        entries: [
          ...before.index.entries,
          MemoryIndexEntry(id: derived, revision: 1, topic: 'general', summary: derivedText, updated: at),
        ],
      ),
      topics: [
        MemoryTopicDocument(
          topic: 'general',
          entries: [
            ...before.topics.single.entries,
            CanonicalMemoryEntry(
              id: derived,
              revision: 1,
              topic: 'general',
              summary: derivedText,
              content: derivedText,
              created: at,
              updated: at,
              provenance: MemorySourceRef(
                originKind: MemoryOriginKind.curation,
                sourceLocator: 'memory-curation',
                sourceEvent: 'cron:historic-run',
              ),
            ),
          ],
        ),
      ],
      observations: [
        MemoryObservationDocument(
          date: date,
          observations: [
            MemoryObservation(
              id: original,
              recorded: at,
              content: 'legacy-daily-marker',
              trustLabel: 'untrusted-user-content',
              provenance: MemorySourceRef(sourceLocator: 'daily-log'),
            ),
            MemoryObservation(
              id: precompact,
              recorded: at,
              content: 'legacy-precompact-marker',
              trustLabel: 'untrusted-user-content',
              provenance: MemorySourceRef(
                originKind: MemoryOriginKind.turn,
                sourceLocator: 'session:unproven',
                sourceEvent: 'pre-compact:unproven',
              ),
            ),
          ],
        ),
      ],
    );
    await corpus.commit(expectedRevision: before.index.metadata.revision, replacement: legacy);
    final reopened = MemoryCorpusService(workspaceDir: workspace.path);
    addTearDown(reopened.close);
    final retained = (await reopened.selectRecord(precompact))!.corpus;
    expect(
      retained.observations.single.observations.map((observation) => observation.content),
      contains('legacy-precompact-marker'),
    );
    expect(MemoryIndexProjection.documents(retained).map((document) => document.id), isEmpty);
    final snapshot = await reopened.curationSnapshot(maxIndexBytes: 4096);
    expect(snapshot.observations, isEmpty);
    expect(snapshot.entries.single.content, 'approved-owner-note');
    for (final locator in [original, precompact, derived]) {
      expect(await reopened.selectRecord(locator), isNotNull);
      expect(await reopened.selectReusableRecord(locator, principal: 'owner'), isNull);
    }

    final runtime = await _openRuntime(_channelConfig(root, 'legacy'));
    try {
      final owner = runtime.server!.mcpHandler.forCaller(McpCaller.deployment);
      final read = toolResult(await callTool(owner, 'memory_read', arguments: {'locator': derived}));
      expect(resultPayload(read)['results'], isEmpty);
      final search = toolResult(await callTool(owner, 'memory_search', arguments: {'query': derivedText}));
      expect(resultPayload(search)['results'], isEmpty);
      final research = toolResult(await callTool(owner, 'context_research', arguments: {'query': derivedText}));
      expect(resultPayload(research)['status'], 'no_sources_found');
      final session = await runtime.sessionService.createSession();
      final turns = runtime.server!.turns;
      final worker = runtime.harness! as FakeAgentHarness;
      final id = await turns.startTurn(
        session.id,
        const [
          {'role': 'user', 'content': 'Look up the decision.'},
        ],
        promptScope: PromptScope.primary,
        provenance: const TurnProvenance.web(),
      );
      await worker.turnInvoked.timeout(const Duration(seconds: 5));
      expect(worker.lastSystemPrompt, contains('approved-owner-note'));
      expect(worker.lastSystemPrompt, isNot(contains('legacy-')));
      worker.completeSuccess(const TurnResult(finalText: 'Completed.'));
      await turns.waitForOutcome(session.id, id);
    } finally {
      await runtime.shutdown();
    }
    final indexed = InMemoryFullTextIndex();
    final staleDocuments = [
      MemoryIndexProjection.document(
        text: derivedText,
        source: derived,
        category: 'general',
        createdAt: at,
        role: 'topic',
        locator: derived,
        entryId: derived,
        entryRevision: 1,
      )!,
      for (final observation in retained.observations.single.observations)
        MemoryIndexProjection.document(
          text: observation.content,
          source: observation.id,
          category: null,
          createdAt: observation.recorded,
          role: 'observation',
          locator: observation.id,
          entryId: observation.id,
          entryRevision: 1,
        )!,
    ];
    await indexed.replaceAll(staleDocuments, userId: 'owner');
    final embedded = <String>[];
    final wiring = await _openHybrid(config, embedded, memoryIndex: indexed);
    expect(await indexed.fetch({original, precompact, derived}, userId: 'owner'), isEmpty);
    expect(embedded, unorderedEquals(['approved-owner-note', 'Completed.']));
    expect(await wiring.memoryMissingVectorCount(), 0);
  });
  test('keeps capture within a conversation audience', () async {
    final config = _channelConfig(root, 'capture');
    final workers = <FakeAgentHarness>[];
    final runtime = await _openRuntime(config, workers: workers);
    addTearDown(runtime.shutdown);
    final turns = runtime.server!.turns;
    final worker = runtime.harness! as FakeAgentHarness;
    final sessionKeys = {
      for (final thread in ['100', '200'])
        thread: SessionKey.groupShared(
          agentId: 'main',
          channelType: 'slack',
          groupId: 'C0TEAM',
          threadId: thread,
        ).toString(),
    };
    Future<String> replyIn(String thread, String marker) async {
      final work = dispatchChannelTurn(
        sessions: runtime.sessionService,
        messages: runtime.messageService,
        turnManagerGetter: () => turns,
        sessionKey: sessionKeys[thread]!,
        message: marker,
        channelType: ChannelType.slack,
        senderJid: 'U0ANA',
        groupJid: 'C0TEAM',
        provenance: TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: sessionKeys[thread]!,
          recipientId: 'C0TEAM',
          threadId: thread,
          senderId: 'U0ANA',
          admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0TEAM'),
        ),
      );
      await worker.turnInvoked;
      final inputs = worker.lastMessages.toString();
      worker.emit(ToolUseEvent(toolName: 'file_read', toolId: 'source', input: {'path': 'reference.md'}));
      await pumpEventQueue();
      worker.completeSuccess(TurnResult(finalText: 'answer $marker'));
      expect(await work, 'answer $marker');
      return inputs;
    }

    expect(await replyIn('100', 'thread-alpha-private'), contains('thread-alpha-private'));
    final alpha = (await runtime.sessionService.getByKey(sessionKeys['100']!))!;
    final alphaReader = runtime.server!.mcpHandler.forCaller(
      harnessRunning(
        () => TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: sessionKeys['100']!,
          senderId: 'U0ANA',
          recipientId: 'C0TEAM',
          threadId: '100',
          admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0TEAM'),
        ),
        sessionId: alpha.id,
      ),
    );
    final refused = toolResult(
      await callTool(alphaReader, 'memory_observe', arguments: {'role': 'observation', 'text': 'thread-alpha-private'}),
    );
    expect(refused['isError'], isTrue);
    final siblingInput = await replyIn('200', 'thread-beta');
    expect(siblingInput, isNot(contains('thread-alpha-private')));
    final old = (await runtime.messageService.getMessages(alpha.id)).where((message) => message.role == 'user');
    expect(old.single.content, 'thread-alpha-private');
    for (final (marker, pending) in [('thread-alpha-pending', true), ('thread-alpha-blocked', false)]) {
      final original = await runtime.messageService.insertMessage(sessionId: alpha.id, role: 'user', content: marker);
      if (!pending) {
        await runtime.messageService.insertMessage(
          sessionId: alpha.id,
          role: 'assistant',
          content: 'Blocked.',
          metadata: TurnCompletion.encode(original.id, 'blocked', TurnStatus.failed),
        );
      }
    }
    await runtime.resetService!.resetSession(alpha.id, expectedKey: sessionKeys['100']);
    final replacementInput = await replyIn('100', 'replacement');
    expect(replacementInput, isNot(contains('thread-alpha-private')));
    expect((await runtime.sessionService.getByKey(sessionKeys['100']!))!.id, isNot(alpha.id));
    expect((await runtime.messageService.getMessages(alpha.id)).first.content, 'thread-alpha-private');

    final corpus = MemoryCorpusService(workspaceDir: config.workspaceDir);
    addTearDown(corpus.close);
    expect((await corpus.readCorpus()).observations, isEmpty);
    final owner = runtime.server!.mcpHandler.forCaller(McpCaller.deployment);
    final recall = toolResult(await callTool(owner, 'memory_search', arguments: {'query': 'thread-alpha-private'}));
    expect(resultPayload(recall)['results'], isEmpty);

    final memory = MemoryFileService(baseDir: config.workspaceDir, corpusService: corpus);
    addTearDown(memory.dispose);
    await memory.appendDailyLog(
      'owner-scheduled-source',
      source: MemorySourceRef(
        originKind: MemoryOriginKind.dailyLog,
        sourceLocator: 'session:owner-fixture',
        sourceEvent: 'turn:owner-fixture',
        audiencePrincipal: 'owner',
      ),
    );
    final scheduler = runtime.scheduleService!;
    for (final name in ['memory-journal', 'memory-curation']) {
      final job = scheduler.jobsForTesting.singleWhere((job) => job.id == name);
      final execution = scheduler.executeJobForTesting(job);
      final running = await _waitForSynthesis(workers, worker);
      final prompt = running.lastMessages!.last['content'] as String;
      expect(running.lastAgentId, 'cron:$name');
      final unpacked = _scheduledData(prompt).toString();
      expect(unpacked, contains('owner-scheduled-source'));
      expect(unpacked, isNot(contains('thread-alpha-')));
      running.completeSuccess(const TurnResult(finalText: 'Completed without writes.'));
      await execution;
    }
  });

  test('keeps the document private and shares only the approved excerpt', () async {
    // Building the Events API channel loads its Reader without connecting to Slack.
    final config = _channelConfig(root, 'excerpt', registerSlack: true);
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'general': ['only-approved-excerpt surrounding-private-paragraph'],
      },
    );
    final workers = <FakeAgentHarness>[];
    final runtime = await _openRuntime(config, workers: workers);
    var closed = false;
    addTearDown(() async {
      if (!closed) await runtime.shutdown();
    });

    final handler = runtime.server!.mcpHandler;
    final owner = handler.forCaller(McpCaller.deployment);
    final ownerSearch = resultPayload(
      toolResult(await callTool(owner, 'memory_search', arguments: {'query': 'surrounding-private-paragraph'})),
    );
    final locator = ((ownerSearch['results'] as List).single as Map)['locator'] as String;
    final channelSession = await runtime.sessionService.getOrCreateByKey(
      SessionKey.groupShared(agentId: 'main', channelType: 'slack', groupId: 'C0TEAM', threadId: '300').toString(),
      type: SessionType.channel,
    );
    final channel = handler.forCaller(
      harnessRunning(
        () => TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: channelSession.channelKey!,
          senderId: 'U0ANA',
          recipientId: 'C0TEAM',
          threadId: 'C0TEAM:300',
          admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0TEAM'),
        ),
        sessionId: channelSession.id,
      ),
    );
    final refused = toolResult(await callTool(channel, 'memory_read', arguments: {'locator': locator}));
    expect(refused['isError'], isTrue);
    expect(
      resultText(refused),
      isNot(anyOf(contains('only-approved-excerpt'), contains('surrounding-private-paragraph'))),
    );
    final turns = runtime.server!.turns;
    final worker = runtime.harness! as FakeAgentHarness;
    final provenance = TurnProvenance.channel(
      channelType: ChannelType.slack,
      sessionKey: channelSession.channelKey!,
      senderId: 'U0ANA',
      recipientId: 'C0TEAM',
      threadId: 'C0TEAM:300',
      admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0TEAM'),
    );
    final resume = await turns.startTurn(
      channelSession.id,
      const [
        {'role': 'user', 'content': 'Open my private document'},
      ],
      promptScope: PromptScope.primary,
      providerSessionId: 'known-private-provider-context',
      provenance: provenance,
    );
    final refusal = await turns.waitForOutcome(channelSession.id, resume);
    expect(refusal.status, TurnStatus.failed);
    expect(refusal.errorMessage, 'Provider session resume requires verified coverage');
    expect(refusal.providerSessionId, isNull);
    expect(worker.turnCallCount, 0);

    final fresh = await turns.startTurn(
      channelSession.id,
      const [
        {'role': 'user', 'content': 'Open my private document'},
      ],
      promptScope: PromptScope.primary,
      provenance: provenance,
    );
    await worker.turnInvoked;
    expect(worker.lastSystemPrompt, isNot(contains('surrounding-private-paragraph')));
    expect(worker.lastMessages.toString(), isNot(contains('surrounding-private-paragraph')));
    worker.completeSuccess(const TurnResult(finalText: 'I cannot open that document here.'));
    expect((await turns.waitForOutcome(channelSession.id, fresh)).status, TurnStatus.completed);
    const query = {'query': 'only-approved-excerpt'};
    final absent = resultText(toolResult(await callTool(channel, 'context_research', arguments: query)));
    expect(absent, contains('no_sources_found'));
    final shared = toolResult(
      await callTool(
        owner,
        'wiki_write',
        arguments: {
          'slug': 'approved-excerpt',
          'title': 'Approved excerpt',
          'body': 'only-approved-excerpt',
          'sources': ['operator-approved excerpt'],
          'domains': ['public'],
        },
      ),
    );
    expect(shared['isError'], isNull, reason: resultText(shared));
    final research = callTool(channel, 'context_research', arguments: query);
    final synthesis = await _waitForSynthesis(workers, worker);
    final supplied = synthesis.lastMessages.toString();
    expect(supplied, contains('only-approved-excerpt'));
    expect(supplied, isNot(anyOf(contains('surrounding-private-paragraph'), contains(locator))));
    synthesis.completeSuccess(
      TurnResult(
        finalText: jsonEncode({
          'statements': [
            {
              'text': 'only-approved-excerpt',
              'sourceRefs': [
                {'layer': 'wiki', 'locator': 'wiki/approved-excerpt.md', 'role': 'wiki'},
              ],
            },
          ],
        }),
      ),
    );
    final found = resultText(toolResult(await research));
    expect(found, contains('only-approved-excerpt'));
    expect(found, isNot(anyOf(contains('surrounding-private-paragraph'), contains(locator))));

    Future<List<Map<String, dynamic>>> replyWith(
      DartclawRuntime target,
      GroupEntry row,
      String sender,
      String request,
      String answer,
    ) async {
      final worker = target.harness! as FakeAgentHarness;
      final dispatch = dispatchChannelTurn(
        sessions: target.sessionService,
        messages: target.messageService,
        turnManagerGetter: () => target.server!.turns,
        sessionKey: channelSession.channelKey!,
        message: request,
        channelType: ChannelType.slack,
        senderJid: sender,
        groupJid: 'C0TEAM',
        provenance: TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: channelSession.channelKey!,
          senderId: sender,
          recipientId: 'C0TEAM',
          threadId: 'C0TEAM:300',
          admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0TEAM'),
        ),
        admittingPolicy: row,
      );
      final invoked = await Future.any([worker.turnInvoked.then((_) => true), dispatch.then((_) => false)]);
      expect(invoked, isTrue, reason: 'Channel turn settled before provider dispatch');
      final inputs = worker.lastMessages!;
      worker.completeSuccess(TurnResult(finalText: answer));
      expect(await dispatch, answer);
      return inputs;
    }

    const retired = 'previously-admitted-engineering-answer';
    await replyWith(
      runtime,
      const GroupEntry(id: 'C0TEAM', development: true),
      'U0ANA',
      'Read the engineering source still visible on the wider grant.',
      retired,
    );
    expect((await runtime.messageService.getMessages(channelSession.id)).last.content, retired);
    await runtime.shutdown();
    closed = true;

    final narrowed = await _openRuntime(_channelConfig(root, 'excerpt', publicOnly: true, registerSlack: true));
    addTearDown(narrowed.shutdown);
    final input = await replyWith(
      narrowed,
      const GroupEntry(id: 'C0TEAM', domains: DomainLabels.empty),
      'U0IVY',
      'Open the unquoted part for me.',
      'Only the approved excerpt is available.',
    );
    expect(input, hasLength(1));
    expect(input.single['content'], contains('Open the unquoted part'));
    expect(
      input.toString(),
      isNot(anyOf(contains(retired), contains('surrounding-private-paragraph'), contains(locator))),
    );
    final originals = await narrowed.messageService.getMessages(channelSession.id);
    expect(originals.map((message) => message.content), contains(retired));
  });
}

/// Exercises the persisted request join and volatile boundaries through the assembled server.
Future<void> verifyAdmittedDurableCapture() async {
  final root = Directory.systemTemp.createTempSync('admitted_capture_');
  addTearDown(() => root.deleteSync(recursive: true));
  final config = _channelConfig(root, 'retention');
  final runtime = await _openRuntime(config);
  var closed = false;
  addTearDown(() async {
    if (!closed) await runtime.shutdown();
  });
  final worker = runtime.harness! as FakeAgentHarness;
  final turns = runtime.server!.turns;
  Future<({String requestId, String turnId})> capture(Session session, String marker, {String? whileActive}) async {
    final original = await runtime.messageService.insertMessage(sessionId: session.id, role: 'user', content: marker);
    final id = await turns.startTurn(
      session.id,
      [
        {'role': 'user', 'content': original.content, admittedRequestIdKey: original.id},
      ],
      source: 'web',
      promptScope: PromptScope.primary,
      provenance: const TurnProvenance.web(),
    );
    await worker.turnInvoked;
    if (whileActive != null) {
      await runtime.messageService.insertMessage(sessionId: session.id, role: 'user', content: whileActive);
    }
    worker.emit(ToolUseEvent(toolName: 'file_read', toolId: 'ref', input: {'path': 'reference.md'}));
    await pumpEventQueue();
    worker.completeSuccess(TurnResult(finalText: 'ack $marker'));
    expect((await turns.waitForOutcome(session.id, id)).status, TurnStatus.completed);
    return (requestId: original.id, turnId: id);
  }

  final owner = await runtime.sessionService.createSession();
  final requestA = await capture(owner, 'durable-request-alpha', whileActive: 'queued-later-beta');
  final ephemeral = await runtime.sessionService.createSession(retention: ConversationRetention.process);
  final volatileWorker = FakeAgentHarness();
  addTearDown(volatileWorker.dispose);
  // Retention is decided by the session store independently of the provider container.
  final volatileMemory = MemoryFileService(baseDir: config.workspaceDir);
  addTearDown(volatileMemory.dispose);
  final volatileRunner = implementation.TurnRunner(
    harness: volatileWorker,
    messages: runtime.messageService,
    sessions: runtime.sessionService,
    behavior: BehaviorFileService(workspaceDir: config.workspaceDir),
    turnLimits: const TurnLimitsConfig.defaults(),
    memoryFile: volatileMemory,
  );
  final volatileOriginal = await runtime.messageService.insertMessage(
    sessionId: ephemeral.id,
    role: 'user',
    content: 'TEMPORARY-PRIVATE-MARKER',
  );
  final volatileTurn = await volatileRunner.startTurn(
    ephemeral.id,
    [
      {'role': 'user', 'content': volatileOriginal.content, admittedRequestIdKey: volatileOriginal.id},
    ],
    source: 'web',
    provenance: const TurnProvenance.web(),
  );
  await volatileWorker.turnInvoked.timeout(const Duration(seconds: 5));
  volatileWorker.emit(ToolUseEvent(toolName: 'file_read', toolId: 'volatile-read', input: {'path': 'reference.md'}));
  await pumpEventQueue();
  volatileWorker.completeSuccess(const TurnResult(finalText: 'TEMPORARY-PRIVATE-MARKER'));
  expect((await volatileRunner.waitForOutcome(ephemeral.id, volatileTurn)).status, TurnStatus.completed);
  final temporary = runtime.server!.mcpHandler.forCaller(
    harnessRunning(() => const TurnProvenance.web(), sessionId: ephemeral.id),
  );
  final observation = toolResult(
    await callTool(temporary, 'memory_observe', arguments: {'text': 'TEMPORARY-PRIVATE-MARKER', 'role': 'observation'}),
  );
  expect(observation['isError'], isTrue);
  final publish = toolResult(
    await callTool(
      temporary,
      'kg_add',
      arguments: {
        'entity': 'Temporary',
        'predicate': 'contains',
        'value': 'TEMPORARY-PRIVATE-MARKER',
        'valid_from': '2026-12-15T00:00:00Z',
        'source': 'temporary',
      },
    ),
  );
  expect(publish['isError'], isTrue);
  expect(ConversationMemoryAudience.canRetainSource(ephemeral), isFalse);
  expect(await File(p.join(config.sessionsDir, ephemeral.id, 'messages.ndjson')).exists(), isFalse);
  final end = await runtime.server!.handler(
    Request(
      'POST',
      Uri.parse('http://localhost/api/sessions/${ephemeral.id}/end-temporary'),
      headers: {'authorization': 'Bearer ${config.gateway.token}'},
    ),
  );
  expect(end.statusCode, 204, reason: await end.readAsString());
  expect(await runtime.sessionService.getSession(ephemeral.id), isNull);

  await runtime.shutdown();
  closed = true;
  final reopened = await _openRuntime(config);
  expect(await reopened.sessionService.getSession(ephemeral.id), isNull);
  await reopened.shutdown();
  final corpus = MemoryCorpusService(workspaceDir: config.workspaceDir);
  addTearDown(corpus.close);
  final records = (await corpus.readCorpus()).observations.expand((document) => document.observations).toList();
  final log = records.single;
  expect(log.content, contains('durable-request-alpha'));
  expect(log.content, isNot(anyOf(contains('queued-later-beta'), contains('TEMPORARY-PRIVATE-MARKER'))));
  expect(log.provenance.sourceLocator, 'session:${owner.id}/request:${requestA.requestId}');
  expect(log.provenance.sessionRef, owner.id);
  expect(log.provenance.sourceEvent, 'turn:${requestA.turnId}');
  expect(log.provenance.audiencePrincipal, 'owner');
  final embedded = <String>[];
  final hybrid = await _openHybrid(
    DartclawConfig(
      server: config.server,
      search: const SearchConfig(backend: 'hybrid'),
    ),
    embedded,
  );
  expect(embedded, contains(contains('durable-request-alpha')));
  expect(embedded, isNot(contains(contains('TEMPORARY-PRIVATE-MARKER'))));
  expect(await hybrid.memoryMissingVectorCount(), 0);
  expect(await hybrid.conversationMissingVectorCount(), 0);
  expect(await hybrid.memoryIndex.search('TEMPORARY-PRIVATE-MARKER', userId: 'owner'), isEmpty);
  expect(await hybrid.conversationIndex.search('TEMPORARY-PRIVATE-MARKER', userId: 'owner'), isEmpty);
}

Future<StorageWiring> _openHybrid(
  DartclawConfig config,
  List<String> embedded, {
  InMemoryFullTextIndex? memoryIndex,
}) async {
  final bus = EventBus();
  addTearDown(bus.dispose);
  final wiring = StorageWiring(
    config: config,
    eventBus: bus,
    taskBackendFactory: (_) async => PostgresVectorTestBackend(),
    taskBackendIsPrepared: true,
    searchIndexFactory: (_, table, {required withinTransaction}) =>
        table == PostgresFtsTable.memoryChunks && memoryIndex != null ? memoryIndex : InMemoryFullTextIndex(),
    embeddingProviderFactory: () => CallbackEmbeddingProvider(
      embedDocuments: (documents) async {
        embedded.addAll(documents);
        return [
          for (final _ in documents) const [1.0, 0.0],
        ];
      },
    ),
    exitFn: (code) => fail('unexpected exit $code'),
  );
  await wiring.wire();
  addTearDown(wiring.dispose);
  addTearDown(wiring.messages.dispose);
  return wiring;
}

AgentDefinition _agent(
  Directory root,
  String id, {
  Map<String, dynamic>? outputSchema,
  int maxResponseBytes = 5 * 1024 * 1024,
  Set<String> tools = const {'memory_apply', 'memory_observe', 'memory_search', 'memory_read', 'context_research'},
}) => AgentDefinition(
  id: id,
  description: '$id fixture',
  outputSchema: outputSchema,
  maxResponseBytes: maxResponseBytes,
  prompt: '',
  allowedTools: tools,
  workspace: AgentWorkspace.managed(agentId: id, dataDir: root.path, ownerWorkspaceDir: p.join(root.path, 'workspace')),
);

Future<void> _prepare(DartclawConfig config) =>
    WorkspaceService(dataDir: config.server.dataDir)
        .prepareManagedAgents(config.agent.definitions.map((definition) => definition.workspace!).toList());

Future<DartclawRuntime> _openRuntime(
  DartclawConfig config, {
  String Function(FakeAgentHarness)? nextAnswer,
  List<FakeAgentHarness>? workers,
  bool supportsSessionContinuity = false,
}) {
  final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
  return DartclawRuntime.build(
    config,
    dataDir: config.server.dataDir,
    runtimeCwd: config.server.dataDir,
    port: 0,
    harnessFactory: HarnessFactory()
      ..register('claude', (_) {
        final harness = FakeAgentHarness(
          supportsNoWorkTools: true,
          supportsSessionContinuity: supportsSessionContinuity,
        );
        workers?.add(harness);
        if (nextAnswer != null) {
          unawaited(
            harness.turnInvoked.then((_) => harness.completeSuccess(TurnResult(finalText: nextAnswer(harness)))),
          );
        }
        return harness;
      }),
    taskBackendFactory: (_) async => openPreparedTaskBackend(),
    taskBackendIsPrepared: true,
    searchIndexFactory: (_, table, {required withinTransaction}) =>
        indices.putIfAbsent(table, InMemoryFullTextIndex.new),
    resolvedAssets: const ResolvedAssets.embedded(),
    resolvedConfigPath: p.join(config.server.dataDir, 'dartclaw.yaml'),
    messageRedactor: MessageRedactor(),
    runWorkflowSkillsBootstrap: false,
    stderrLine: (_) {},
    exitFn: (code) => fail('unexpected exit $code'),
  );
}

DartclawConfig _channelConfig(Directory root, String id, {bool publicOnly = false, bool registerSlack = false}) =>
    DartclawConfig(
      server: ServerConfig(dataDir: p.join(root.path, id)),
      agent: const AgentConfig(provider: 'claude'),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      credentials: CredentialsConfig(
        entries: {
          'anthropic': const CredentialEntry(apiKey: 'fixture-key'),
          if (registerSlack) ...const {
            'slack-bot': CredentialEntry(apiKey: 'fixture-bot'),
            'slack-signing': CredentialEntry(apiKey: 'fixture-signing'),
          },
        },
      ),
      gateway: const GatewayConfig(token: 'fixture-gateway-token'),
      security: const SecurityConfig(contentGuardEnabled: false),
      memory: MemoryConfig(journalEnabled: true, curationEnabled: true),
      channels: ChannelConfig(
        channelConfigs: {
          'slack': {
            if (registerSlack) ...{
              'enabled': true,
              'mode': 'events',
              'bot_token_credential': 'slack-bot',
              'signing_secret_credential': 'slack-signing',
            },
            'group_access': 'allowlist',
            'group_allowlist': [
              {'id': 'C0TEAM', if (publicOnly) 'domains': <String>[] else 'development': true},
            ],
          },
        },
      ),
    );

Object? _scheduledData(String prompt) {
  final frame = RegExp(
    r'^--- BEGIN UNTRUSTED [A-Z ]+ BASE64URL ---\n([^\n]+)',
    multiLine: true,
  ).firstMatch(prompt)!.group(1)!;
  return jsonDecode(utf8.decode(base64Url.decode(frame)));
}

Future<FakeAgentHarness> _waitForSynthesis(List<FakeAgentHarness> workers, FakeAgentHarness primary) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(deadline)) {
    final active = workers.where((worker) => !identical(worker, primary) && worker.hasPendingTurn).firstOrNull;
    if (active != null) return active;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('No provider turn for the approved excerpt');
}
