@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/execution_coordinator.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/context_engine_profile.dart';
import 'package:dartclaw_runtime/src/mcp/context_research_tool.dart';
import 'package:dartclaw_runtime/src/mcp/kg_tools.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/runtime/channel_turn_attachments.dart';
import 'package:dartclaw_runtime/src/turn_runner.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import '../conversation/provider_continuity_fixture.dart';
import '../mcp/mcp_test_support.dart';

const _engCaller = McpCallerContext(authorityId: 'mcp-client:eng', sourceEvent: 'test:eng');

final _eng = DomainLabels.parse(['eng'], field: 'domains');
final _hidden = DomainLabels.parse(['sales'], field: 'domains');

void main() {
  test('restored correction keeps original intervals and proposal attribution', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final owner = await fixture.open(initialize: true);
    final graph = TemporalKnowledgeGraphService(owner);
    const entity = 'Bridge';
    final previous = await _add(graph, entity, 'Monday', domains: _eng, validFrom: '2000-01-01');
    await graph.invalidate(id: previous, invalidatedAt: '2001-01-01', reason: 'superseded');
    final active = await _add(graph, entity, 'Thursday', domains: _eng, validFrom: '2002-01-01');
    final proposed = DateTime.utc(2010);
    await EvidenceStore(owner).applyDrop(
      source: 'git:dates',
      mode: EvidenceDropMode.append,
      records: [
        EvidenceRecordInput(
          externalId: 'proposal',
          body: 'Bridge Friday proposal',
          url: 'https://example.test/plan',
          author: 'Jo',
          createdAt: proposed,
          domains: _eng,
        ),
      ],
    );
    Future<void> check(PostgresBackend backend) async {
      final kg = TemporalKnowledgeGraphService(backend);
      final authority = KnowledgeReadAuthority(
        kg: kg,
        mcpClients: [McpClientConfig(name: 'eng', tokenReference: 'ENG', token: 'fixture-eng', domains: _eng)],
        evidence: EvidenceStore(backend),
        evidenceSearch: EvidenceProjection.bindLexicalSearch(
          PostgresFtsIndex(backend, table: PostgresFtsTable.evidenceChunks, language: 'english'),
        ),
      );
      final research = ContextResearchTool(
        scopeResolver: (_) async => const ContextResearchScope.sharedOnly(),
        authority: authority,
        synthesisToolless: true,
        synthesizer: ContextResearchSynthesizer.fromText((request) async {
          final first = request.candidates.first;
          return jsonEncode({
            'statements': [
              {
                'text': first.text,
                'sourceRefs': [
                  for (final candidate in [first, request.candidates.last])
                    {
                      'layer': candidate.sourceRef.layer.wireName,
                      'locator': candidate.sourceRef.locator,
                      'role': candidate.sourceRef.role,
                    },
                ],
              },
            ],
          });
        }),
      );
      Future<Map<String, dynamic>> packet([String? instant]) async {
        final response = await research.callWithContext({'query': entity, 'as_of': ?instant}, _engCaller);
        expect(response, isA<ToolResultText>());
        return (jsonDecode((response as ToolResultText).content) as Map)['packet'] as Map<String, dynamic>;
      }

      final current = await packet();
      expect((current['statements'] as List).single, containsPair('text', endsWith('Thursday')));
      final sources = current['sourceList'] as List;
      expect(sources.first, containsPair('locator', '$active'));
      expect(sources.last, containsPair('author', 'Jo'));
      expect(sources.last, containsPair('sourceTime', proposed.toIso8601String()));
      expect(sources.last, containsPair('provenance', 'third-party'));
      final prior = ((await packet('2000-06-01'))['sourceList'] as List).first;
      expect(prior, containsPair('locator', '$previous'));
      expect(prior, containsPair('invalidated_at', '2001-01-01T00:00:00.000Z'));
      expect((await packet('2001-01-01'))['statements'], isEmpty);
      expect((await kg.query(entity: entity, anyLabelOf: _eng)).single.id, active);
      expect((await kg.query(entity: entity, asOf: '2000-06-01', anyLabelOf: _eng)).single.id, previous);
      expect((await kg.timeline(entity: entity, anyLabelOf: _eng)).map((row) => row.id), [previous, active]);
    }

    await check(owner);
    await owner.close();
    final restored = await fixture.database('restored', source: fixture.dsn);
    await check(await fixture.open(dsn: restored));
  });

  test('queries effective facts now when as_of is omitted', () async {
    await withPostgresBackend((backend, _) async {
      final kg = TemporalKnowledgeGraphService(backend);
      final authority = KnowledgeReadAuthority(
        kg: kg,
        mcpClients: [McpClientConfig(name: 'eng', tokenReference: 'ENG', token: 'fixture-eng', domains: _eng)],
      );
      final query = KgQueryTool(authority: authority);
      final timeline = KgTimelineTool(authority: authority);
      const entity = 'Launch schedule';
      final expired = await _add(kg, entity, 'expired', domains: _eng, validFrom: '2000-01-01', validTo: '2001-01-01');
      final effective = await _add(kg, entity, 'effective', domains: _eng, validFrom: '2002-01-01');
      const revokeAt = '2199-01-01';
      await kg.invalidate(id: effective, invalidatedAt: revokeAt, reason: 'scheduled retirement');
      final future = await _add(kg, entity, 'future', domains: _eng, validFrom: '2200-01-01');
      await _add(kg, entity, 'hidden', domains: _hidden, validFrom: '2002-01-01');

      List<Object?> factIds(ToolResult result) {
        expect(result, isA<ToolResultText>());
        final payload = jsonDecode((result as ToolResultText).content) as Map<String, dynamic>;
        return (payload['facts'] as List<dynamic>).map((fact) => (fact as Map<String, dynamic>)['id']).toList();
      }

      Future<List<Object?>> queryIds({String? asOf, bool includeInvalidated = false}) async => factIds(
        await query.callWithContext({
          'entity': entity,
          'as_of': ?asOf,
          if (includeInvalidated) 'include_invalidated': true,
        }, _engCaller),
      );

      final now = DateTime.timestamp().toIso8601String();
      expect(await queryIds(asOf: now), [effective]);
      expect(await queryIds(), [effective]);
      expect(await queryIds(asOf: '2000-06-01'), [expired]);
      expect(await queryIds(asOf: revokeAt), isEmpty);
      expect(await queryIds(asOf: revokeAt, includeInvalidated: true), [effective]);
      expect(factIds(await timeline.callWithContext({'entity': entity}, _engCaller)), [expired, effective, future]);
    });
  });

  // ADR-042 admits only scoped published facts to synthesis.
  test('bounds graph reads before synthesis and finds admitted entities', () async {
    await withPostgresBackend((backend, _) async {
      final reads = _GraphReads(backend);
      final kg = TemporalKnowledgeGraphService(reads);
      final authority = KnowledgeReadAuthority(
        kg: kg,
        mcpClients: [McpClientConfig(name: 'eng', tokenReference: 'ENG', token: 'fixture-eng', domains: _eng)],
      );
      final research = ContextResearchTool(
        scopeResolver: (_) async => const ContextResearchScope.sharedOnly(),
        authority: authority,
        synthesisToolless: true,
        sourceLinker: (_, locator, _) => 'https://fixture.test/facts/$locator',
        synthesizer: ContextResearchSynthesizer.fromText((request) async {
          expect(reads.returned, hasLength(1), reason: 'measure retrieval before citation reopen');
          expect(reads.returned.single.length, lessThanOrEqualTo(8));
          expect(reads.returned.single.map((row) => row['value']), everyElement(isNot(contains('sales-secret'))));
          return _citedFact(request.candidates.first);
        }),
      );

      for (final (entity, question, hiddenEntity) in [
        ('Öresund', 'Vad gäller för Öresund?', 'för Öresund'),
        ('Northern Platform', 'What did Northern Platform decide?', 'Northern Platform decide'),
        ('Operations [v2.1]+', 'What did Operations [v2.1]+ decide?', 'Operations [v2.1]+ decide'),
      ]) {
        final fact = await _add(kg, entity, 'Thursday', domains: _eng, validFrom: '2026-02-01');
        await kg.invalidate(id: fact, invalidatedAt: '2099-01-01', reason: 'scheduled policy expiration');
        await _add(kg, entity, 'Expired plan', domains: _eng, validFrom: '2026-11-01', validTo: '2026-11-30');
        final hidden = await _add(kg, hiddenEntity, 'sales-secret-longer', domains: _hidden, validFrom: '2026-03-01');
        for (var i = 1; i <= 16; i++) {
          final old = await _add(kg, entity, 'older version $i', domains: _eng, validFrom: '2026-04-01');
          await kg.invalidate(id: old, invalidatedAt: '2026-04-02', reason: 'withdrawn earlier experiment');
          await _add(kg, hiddenEntity, 'sales-secret-$i', domains: _hidden, validFrom: '2026-05-01');
        }

        reads.returned.clear();
        final result = await research.callWithContext({'query': question}, _engCaller);
        expect(result, isA<ToolResultText>(), reason: result is ToolResultError ? result.message : null);
        final packet = (result as ToolResultText).content;
        expect(packet, contains('Thursday'));
        expect(packet, contains('https://fixture.test/facts/$fact'));
        expect(packet, isNot(contains('sales-secret')));
        expect(packet, isNot(contains('"locator":"$hidden"')));
        expect(reads.returned.first, hasLength(8));
        expect(reads.returned.first.map((row) => row['id']).toSet(), hasLength(8));
        expect(reads.returned.first.first['id'], fact);
      }

      for (final query in [
        'none',
        List.filled(125, 'abc').join(' '),
        List.generate(125, (i) => (100 + i).toString()).join(' '),
      ]) {
        reads.returned.clear();
        final result = await research.callWithContext({'query': query}, _engCaller);
        expect((result as ToolResultText).content, contains('"status":"no_sources_found"'));
        expect(reads.returned, [isEmpty], reason: 'same graph statement count for short and long queries');
      }
    });
  });

  test('reads and cites the published decision at both points in time', () async {
    await withPostgresBackend((backend, _) async {
      final kg = TemporalKnowledgeGraphService(backend);
      final directory = await Directory.systemTemp.createTemp('temporal-research-');
      addTearDown(() => directory.delete(recursive: true));
      final sessions = SessionService(baseDir: directory.path);
      final messages = MessageService(baseDir: directory.path, retentionForSession: sessions.retentionFor);
      addTearDown(messages.dispose);
      final index = PostgresFtsIndex(backend, table: PostgresFtsTable.conversationChunks, language: 'english');
      final indexer = ConversationIndexer(index: index, sessions: sessions, messages: messages);
      messages.registerObserver(indexer);
      final source = await sessions.createSession(type: SessionType.channel, channelKey: 'slack:C0SOURCE');
      final destination = await sessions.createSession(type: SessionType.channel, channelKey: 'slack:C0DESTINATION');
      final dm = await sessions.createSession(type: SessionType.channel, channelKey: 'slack:UPRIVATE');
      final original = await messages.insertMessage(
        sessionId: source.id,
        role: 'user',
        content: 'Öresund unpublished discussion on a launch site',
      );
      await _recoverPrivateThread(directory, sessions, messages, source, original);
      await messages.insertMessage(sessionId: dm.id, role: 'user', content: 'Öresund private DM about the launch');
      await indexer.idle;
      expect(
        (await index.search('launch', userId: 'owner')).map((hit) => hit.chunk),
        unorderedEquals(['Öresund unpublished discussion on a launch site', 'Öresund private DM about the launch']),
      );
      final state = await sessions.getConversationState(source.id);
      final reopened = SessionService(baseDir: directory.path);
      final retained = await reopened.readConversationArtifact(
        source.id,
        state.lifetime,
        ConversationArtifact.conversationRecovery,
      );
      expect(retained?['summary'], containsPair('statements', isNotEmpty));
      expect(jsonEncode(retained), contains('Öresund private recovery summary'));
      expect(await index.search('private recovery summary', userId: 'owner'), isEmpty);

      final authority = KnowledgeReadAuthority(
        kg: kg,
        mcpClients: [
          McpClientConfig(name: 'eng', tokenReference: 'ENG', token: 'fixture-eng', domains: _eng),
          McpClientConfig(name: 'sales', tokenReference: 'SALES', token: 'fixture-sales', domains: _hidden),
        ],
        allowlistRows: GroupConfigResolver.fromChannelEntries({
          ChannelType.slack: [GroupEntry(id: 'C0DESTINATION', domains: _eng)],
        }),
      );
      final requests = <ContextResearchSynthesisRequest>[];
      final research = ContextResearchTool(
        scopeResolver: (_) async => const ContextResearchScope.sharedOnly(),
        authority: authority,
        synthesisToolless: true,
        synthesizer: ContextResearchSynthesizer.fromText((request) async {
          requests.add(request);
          final fact = request.query.contains('2026-07-07')
              ? request.candidates.singleWhere((candidate) => candidate.toJson()['valid_to'] != null)
              : request.candidates.first;
          return _citedFact(fact);
        }),
      );
      final handler = McpProtocolHandler();
      handler.registerTool(research);
      handler.registerTool(KgAddTool(kg: kg, authority: authority));
      handler.registerTool(KgInvalidateTool(kg: kg, authority: authority));
      handler.registerTool(KgQueryTool(authority: authority));
      handler.registerTool(KgTimelineTool(authority: authority));
      McpProtocolHandler named(String name) => handler.forCaller(
        McpCaller(
          identity: () =>
              McpCallerIdentity(authorityId: mcpClientPrincipal(name), knowledgeScope: McpKnowledgeScope.sharedOnly),
          policy: ContextEngineCallerPolicy(principal: mcpClientPrincipal(name)),
        ),
      );
      final channel = handler.forCaller(
        harnessRunning(
          () => TurnProvenance.channel(
            channelType: ChannelType.slack,
            sessionKey: 'slack:C0DESTINATION:thread2',
            admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0DESTINATION'),
          ),
          sessionId: destination.id,
        ),
      );
      Future<Map<String, dynamic>> call(McpProtocolHandler caller, String tool, Map<String, dynamic> args) async {
        final result = toolResult(await callTool(caller, tool, arguments: args));
        expect(result['isError'], isNot(true), reason: resultText(result));
        return resultPayload(result);
      }

      Future<int> publish(String value, String from, {String? through}) async {
        final result = await call(handler, 'kg_add', {
          'entity': 'Öresund',
          'predicate': 'launch',
          'value': value,
          'valid_from': from,
          'valid_to': ?through,
          'source': 'private-source-marker',
          'domains': ['eng'],
        });
        expect(result['status'], 'added');
        return result['id'] as int;
      }

      const current = {'query': 'When does Öresund launch?'};
      const old = {'query': 'What held for Öresund on 2026-07-07?', 'as_of': '2026-07-07'};
      final eng = named('eng');
      expect((await call(eng, 'context_research', current))['status'], 'no_sources_found');
      expect(requests, isEmpty);
      final monday = await publish('Monday', '2026-07-06', through: '2026-07-08T09:00:00Z');
      for (final entry in [channel, eng]) {
        final before = await call(entry, 'context_research', {...current, 'as_of': '2026-07-07'});
        _expectDecision(before, monday, 'Monday');
        expect(
          requests.last.candidates.single.toJson(),
          allOf(
            containsPair('valid_from', '2026-07-06T00:00:00.000Z'),
            containsPair('valid_to', '2026-07-08T09:00:00.000Z'),
            containsPair('invalidated_at', null),
          ),
        );
      }
      final retired = await call(handler, 'kg_invalidate', {
        'id': monday,
        'invalidated_at': '2026-07-08T10:00:00Z',
        'reason': 'superseded',
      });
      expect(retired['status'], 'invalidated');
      final thursday = await publish('Thursday, pending Wednesday sign-off', '2026-07-09');
      for (final entry in [channel, eng]) {
        _expectDecision(
          await call(entry, 'context_research', current),
          thursday,
          'Thursday, pending Wednesday sign-off',
        );
        expect(requests.last.candidates.map((c) => c.sourceRef.locator), ['$thursday', '$monday']);
        final historical = await call(entry, 'context_research', old);
        _expectDecision(historical, monday, 'Monday');
        final citation = ((historical['packet'] as Map)['sourceList'] as List).single;
        expect(citation, containsPair('valid_from', '2026-07-06T00:00:00.000Z'));
        expect(citation, containsPair('valid_to', '2026-07-08T09:00:00.000Z'));
        expect(citation, containsPair('invalidated_at', '2026-07-08T10:00:00.000Z'));
        final older = requests.last.candidates.first.toJson();
        expect(older, containsPair('valid_from', '2026-07-06T00:00:00.000Z'));
        expect(older, containsPair('valid_to', '2026-07-08T09:00:00.000Z'));
        expect(older, containsPair('invalidated_at', '2026-07-08T10:00:00.000Z'));
      }
      expect(requests, hasLength(6));
      final gap = await call(eng, 'context_research', {...current, 'as_of': '2026-07-08T09:30:00Z'});
      expect(gap['status'], 'no_relevant_sources');
      expect(jsonEncode(gap), isNot(contains('Monday')));
      expect(jsonEncode(gap), isNot(contains('Thursday')));
      final input = jsonEncode(requests.map((request) => request.toJson()).toList());
      for (final excluded in [
        'private-source-marker',
        'private recovery summary',
        'unpublished discussion',
        'private DM',
        original.id,
      ]) {
        expect(input, isNot(contains(excluded)));
      }
      for (final (tool, args, expectedIds) in [
        ('kg_query', {'entity': 'Öresund'}, [thursday]),
        ('kg_query', {'entity': 'Öresund', 'as_of': '2026-07-07'}, [monday]),
        ('kg_query', {'entity': 'Öresund', 'as_of': '2026-07-08T09:30:00Z'}, <int>[]),
        ('kg_timeline', {'entity': 'Öresund'}, [monday, thursday]),
      ]) {
        final admitted = await call(eng, tool, args);
        expect((admitted['facts'] as List).map((Object? fact) => (fact as Map)['id']), expectedIds);
        expect(jsonEncode(admitted), isNot(contains('private-source-marker')));
        expect((await call(named('sales'), tool, args))['facts'], isEmpty);
      }
      final denied = await call(named('sales'), 'context_research', current);
      expect(denied['status'], 'no_sources_found');
      expect(denied['metrics'], containsPair('sourcesCount', 0));
      expect(requests, hasLength(7));
    });
  });
}

Future<void> _recoverPrivateThread(
  Directory root,
  SessionService sessions,
  MessageService messages,
  Session source,
  Message original,
) async {
  const row = AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0SOURCE');
  final group = GroupEntry(id: row.rowId, domains: _eng);
  String? replayScope(TurnProvenance? turn) => channelReplayScope(turn?.admittingRow, group, mode: null, profile: null);
  final turn = TurnProvenance.channel(channelType: ChannelType.slack, sessionKey: 'slack:C0SOURCE', admittingRow: row);
  final scope = replayScope(turn)!;
  await TurnCompletion.persistSuccess(
    messages,
    sessionId: source.id,
    requestId: original.id,
    turnId: 'private-original',
    answer: 'x' * 1700,
    channelReplayScope: scope,
  );
  final wire = ContinuityClaudeWire(root);
  final behavior = BehaviorFileService(workspaceDir: root.path, personalMemoryEnabled: false);
  final coordinator = ExecutionCoordinator(
    providerCapacities: const {'claude': 1},
    admitExecution: (request) async => expect(request.allowedTools, isEmpty),
    releaseAdmission: (_) {},
    createWorker: (request) async {
      final filter = TaskToolFilterGuard(denyEmptyAllowlist: true)..allowedTools = request.allowedTools;
      return TurnRunner(
        harness: wire.harness(
          allowedTools: request.allowedTools,
          environment: request.spawnEnvironment ?? const {},
          guards: GuardChain(guards: [filter]),
        ),
        messages: messages,
        sessions: sessions,
        behavior: behavior,
        taskToolFilterGuard: filter,
        turnLimits: const TurnLimitsConfig.defaults(),
      );
    },
  );
  final harness = wire.harness();
  addTearDown(harness.dispose);
  addTearDown(coordinator.dispose);
  final runner = TurnRunner(
    harness: harness,
    messages: messages,
    sessions: sessions,
    behavior: behavior,
    currentChannelReplayScope: replayScope,
    recoveryExecutions: () => coordinator,
    historyConfig: const HistoryConfig(maxTotalChars: 1024),
    turnLimits: const TurnLimitsConfig.defaults(),
  );
  final id = await runner.reserveTurn(source.id, provenance: turn, systemPromptOverride: 'Continue this discussion.');
  final request = await TurnCompletion.admit(
    messages,
    sessionId: source.id,
    turnId: id,
    content: 'Continue the discussion',
    replayScope: scope,
  );
  final entry = await channelTurnEntry(messages, active: request, staged: const [], replayScope: scope);
  runner.executeTurn(source.id, id, [entry], source: 'slack');
  final synthesis = await wire.replyNext(
    '',
    structured: {
      'statements': [
        {
          'kind': 'goal',
          'text': 'Öresund private recovery summary',
          'source_ids': [original.id],
        },
      ],
    },
  );
  expect(synthesis.text, contains(original.id), reason: 'the recovery turn received the admitted original');
  final reply = await wire.drive(runner.waitForOutcome(source.id, id), 'Acknowledged');
  expect(reply.outcome.status, TurnStatus.completed);
  expect(reply.text, contains('Öresund private recovery summary'));
  await runner.waitForExecutionSettled(source.id, id);
}

String _citedFact(ContextResearchCandidate fact) => jsonEncode({
  'statements': [
    {
      'text': fact.text,
      'sourceRefs': [
        {'layer': 'kg', 'locator': fact.sourceRef.locator, 'role': 'kg'},
      ],
    },
  ],
});

void _expectDecision(Map<String, dynamic> result, int factId, String decision) {
  expect(result['status'], 'ok');
  final packet = result['packet'] as Map<String, dynamic>;
  final statement = (packet['statements'] as List).single as Map<String, dynamic>;
  expect(statement['text'], endsWith(decision));
  expect((statement['sourceRefs'] as List).single, containsPair('locator', '$factId'));
  expect(packet['sourceList'], statement['sourceRefs']);
}

Future<int> _add(
  TemporalKnowledgeGraphService kg,
  String entity,
  String value, {
  required DomainLabels domains,
  required String validFrom,
  String? validTo,
}) => kg.addFact(
  entity: entity,
  predicate: 'launch',
  value: value,
  validFrom: validFrom,
  validTo: validTo,
  source: 'private-source-marker',
  domains: domains,
);

final class _GraphReads(final DatabaseBackend delegate) implements DatabaseBackend {
  final returned = <List<Map<String, Object?>>>[];

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) async {
    final rows = await delegate.query(sql, parameters);
    if (sql.trimLeft().startsWith('SELECT') && sql.contains('kg_facts')) returned.add(rows);
    return rows;
  }

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) => delegate.execute(sql, parameters);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
