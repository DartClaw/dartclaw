@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart'
    show ChannelType, DartclawConfig, DomainLabels, McpClientConfig, SessionType, ThreadPublicationAction;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show KnowledgeInboxService, WikiPageStore;
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/knowledge/publication_graph_store.dart';
import 'package:dartclaw_runtime/src/mcp/citation_packet.dart';
import 'package:dartclaw_runtime/src/mcp/context_research_tool.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeTurnManager, TestPostgresInstallation;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import 'thread_publication_fixture.dart';

const _parent = '1732190400.000100';
const _replyOne = '1732190401.000200';
const _replyTwo = '1732190402.000300';
const _replyThree = '1732190403.000400';
const _key = 'slack_history_cursor:C0ENG';

void main() {
  test('only admitted Slack batches advance their range and preserve replay audiences', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    var db = await fixture.open(initialize: true);
    final monitor = await fixture.observe();
    final cursor = KvService.postgres(monitor);
    const seed = '1732190390.000000';
    await cursor.set(_key, seed);
    final workspace = fixture.root.path;
    final inbox = Directory(p.join(workspace, 'inbox'));
    var fail = true;
    var limit = _replyTwo;
    var labels = 'eng';
    var empty = false;
    final api = SlackWebApiClient(
      botToken: 'synthetic-fixture',
      httpClient: MockClient((request) async {
        final method = request.url.path.split('/').last;
        final data = switch (method) {
          'auth.test' => {'user_id': 'UBOT', 'url': 'https://example.slack.com/'},
          'conversations.history' => {
            'messages': [
              _message(_parent, 'Historical launch', 'UANA', {'latest_reply': limit}),
              if (empty) _message('1732190404.000500', 'Ignored', 'UBOT'),
            ],
          },
          'conversations.replies' => {
            'messages': [
              _message(_parent, 'Historical launch', 'UANA'),
              _message(_replyOne, 'Protected replies', 'UBOB'),
              if (limit == _replyThree) _message(_replyThree, 'Current operations', 'UBOB'),
            ],
            if (fail) 'response_metadata': {'next_cursor': 'stuck'},
          },
          'users.info' => {
            'user': {'real_name': 'Ana'},
          },
          _ => throw StateError(method),
        };
        return http.Response(
          jsonEncode({'ok': true, ...data}),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    addTearDown(api.close);
    Future<String> fire() => SlackHistoryFeed(
      api: api,
      kv: KvService.postgres(db),
      inbox: inbox,
      config: _engFeedConfig(labels),
      now: () => DateTime.utc(2024, 11, 21, 13),
    ).runOnce();
    Future<String> sweep([EvidenceStore? store]) => KnowledgeInboxService(
      workspaceDir: workspace,
      wiki: WikiPageStore(workspaceDir: workspace),
      turns: FakeTurnManager(),
      sessions: SessionService(baseDir: p.join(workspace, 'sessions')),
      kg: TemporalKnowledgeGraphService(db),
      evidence: store ?? EvidenceStore(db),
      stabilityWindow: Duration.zero,
      onMemoryObserve: (_, _) async => throw StateError('unexpected turn'),
    ).scheduledJob().onExecute!();
    expect(await fire(), contains('cursor'));
    expect(await cursor.get(_key), seed);
    fail = false;
    expect(await fire(), contains('records=2'));
    expect(await cursor.get(_key), seed);
    final actual = inbox.listSync().whereType<File>().single;
    final source = actual.readAsStringSync();
    actual.writeAsStringSync('invalid');
    expect(await sweep(), contains('quarantined=1'));
    expect(await cursor.get(_key), seed);
    expect(await fire(), contains('records=2'));
    await monitor.execute('ALTER TABLE evidence_chunks ADD CONSTRAINT range_cut CHECK (false) NOT VALID');
    expect(await sweep(), contains('skipped=1'));
    expect(await cursor.get(_key), seed);
    expect(await monitor.query('SELECT external_id FROM evidence_records'), isEmpty);
    await monitor.execute('ALTER TABLE evidence_chunks DROP CONSTRAINT range_cut');
    final writer = db;
    final lost = EvidenceStore(db, afterCommit: (_) async => writer.close());
    await writer.writer!.admit(() => sweep(lost));
    expect(await cursor.get(_key), _replyTwo);
    db = await fixture.open();
    await sweep();
    expect(await monitor.query('SELECT external_id FROM evidence_records'), hasLength(2));
    const privateId = '1732190401.001200';
    await EvidenceStore(db).applyDrop(
      source: 'slack:C0ENG',
      mode: EvidenceDropMode.append,
      records: [
        EvidenceRecordInput(
          externalId: privateId,
          body: 'Personnel',
          url: 'https://example.test/older',
          author: 'Bob',
          createdAt: DateTime.utc(2024, 11, 21),
        ),
      ],
    );
    await cursor.delete(_key);
    labels = 'ops';
    limit = _replyThree;
    expect(await fire(), contains('records=3'));
    expect(await cursor.get(_key), isNull);
    await sweep();
    expect(await cursor.get(_key), _replyThree);
    final store = EvidenceStore(db);
    final locator = EvidenceLocator('slack:C0ENG', _parent).toString();
    final eng = DomainLabels.parse(['eng'], field: 'domains');
    final ops = DomainLabels.parse(['ops'], field: 'domains');
    expect((await store.recordByLocator(locator, anyLabelOf: eng))!.body, 'Historical launch');
    expect(await store.recordByLocator(locator, anyLabelOf: ops), isNull);
    final index = PostgresFtsIndex(db, table: PostgresFtsTable.evidenceChunks, language: 'english');
    expect(await index.searchScoped('launch', userId: 'shared', anyLabelOf: ops), isEmpty);
    expect((await index.searchScoped('launch', userId: 'shared', anyLabelOf: eng)).single.id, locator);
    expect(
      (await index.searchScoped('operations', userId: 'shared', anyLabelOf: ops)).single.id,
      contains(_replyThree),
    );
    File(p.join(inbox.path, 'forged.evidence.jsonl'))
        .writeAsStringSync(source.replaceAll('eng', 'ops').replaceFirst('append', 'snapshot'));
    await sweep();
    expect(await cursor.get(_key), _replyThree);
    expect((await store.recordByLocator(locator))!.domains, eng);
    await store.applyDrop(
      source: 'slack:C0ENG',
      mode: EvidenceDropMode.append,
      records: [
        EvidenceRecordInput(
          externalId: privateId,
          body: 'Widened',
          url: 'https://example.test/spoof',
          author: 'Eve',
          createdAt: DateTime.utc(2024, 11, 21),
          domains: ops,
        ),
      ],
    );
    final unlabelled = EvidenceLocator('slack:C0ENG', privateId).toString();
    expect((await store.recordByLocator(unlabelled))!.body, 'Personnel');
    expect(await store.recordByLocator(unlabelled, anyLabelOf: ops), isNull);
    expect(await index.searchScoped('Personnel', userId: 'shared', anyLabelOf: ops), isEmpty);
    empty = true;
    await fire();
    expect(await cursor.get(_key), '1732190404.000500');
    expect(await monitor.query('SELECT external_id FROM evidence_records'), hasLength(4));
  });

  test('Slack history and replies survive inbox ingestion, restart and cursor replay', () async {
    await withPostgresBackend((backend, _) async {
      final data = await Directory.systemTemp.createTemp('slack_history_postgres_');
      final kvFile = File(p.join(data.path, 'kv.json'));
      final workspace = DartclawConfig.workspaceDirFor(data.path);
      final inboxDir = Directory(p.join(workspace, 'inbox'));
      final turns = FakeTurnManager();
      var latest = _replyTwo;
      addTearDown(() => data.delete(recursive: true));

      final inbox = KnowledgeInboxService(
        workspaceDir: workspace,
        wiki: WikiPageStore(workspaceDir: workspace),
        turns: turns,
        sessions: SessionService(baseDir: p.join(workspace, 'sessions')),
        kg: TemporalKnowledgeGraphService(backend),
        evidence: EvidenceStore(backend),
        onMemoryObserve: (_, _) async => throw StateError('Evidence must not start memory observation'),
        stabilityWindow: Duration.zero,
      );
      final config = _engFeedConfig();

      Future<String> fire({String? seed}) async {
        final kv = KvService(filePath: kvFile.path);
        final api = SlackWebApiClient(
          botToken: 'fixture-token',
          httpClient: MockClient((request) async {
            final method = request.url.path.split('/').last;
            final data = switch (method) {
              'auth.test' => {'user_id': 'UBOT', 'url': 'https://acme.slack.com/'},
              'conversations.history' => {
                'messages': [
                  _message(_parent, 'Launch thread', 'UANA', {'latest_reply': latest}),
                  _message(_replyTwo, 'Second reply', 'UBOB', {'subtype': 'thread_broadcast', 'thread_ts': _parent}),
                ],
              },
              'conversations.replies' => {
                'messages': [
                  _message(_parent, 'Launch thread', 'UANA'),
                  _message(_replyOne, 'First reply', 'UBOB'),
                  _message(_replyTwo, 'Second reply', 'UBOB'),
                  if (latest == _replyThree) _message(_replyThree, 'Third reply', 'UBOB'),
                ],
              },
              'users.info' => {
                'user': {'real_name': request.bodyFields['user'] == 'UANA' ? 'Ana' : 'Bob'},
              },
              _ => throw StateError('Unexpected Slack method $method'),
            };
            return http.Response(
              jsonEncode({'ok': true, ...data}),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }),
        );
        try {
          if (seed != null) await kv.set(_key, seed);
          return await SlackHistoryFeed(
            api: api,
            kv: kv,
            inbox: inboxDir,
            config: config,
            now: () => DateTime.utc(2024, 11, 21, 13),
          ).runOnce();
        } finally {
          api.close();
          await kv.dispose();
        }
      }

      const firstDrop = 'slack-C0ENG-1732190402000300.evidence.jsonl';
      expect(await fire(seed: '1732190390.000000'), 'slack history feed: C0ENG records=3 drop=$firstDrop');
      final drop = EvidenceDrop.parse(await File(p.join(inboxDir.path, firstDrop)).readAsString());
      expect(drop.source, 'slack:C0ENG');
      expect(drop.mode, EvidenceDropMode.append);
      expect(drop.records.map((record) => record.externalId), [_parent, _replyOne, _replyTwo]);

      final first = await inbox.runOnce(requireStable: false);
      expect(first.processed, [firstDrop]);
      expect(first.summary, contains('inserted=3 updated=0 unchanged=0 restored=0 tombstoned=0'));
      expect(await File(p.join(workspace, 'processed', firstDrop)).exists(), isTrue);

      Future<List<Map<String, Object?>>> rows() => backend.query("""
        SELECT external_id, source, body, url, author, created_at,
               array_to_string(domains, ',') AS domains, tombstoned_at
        FROM evidence_records ORDER BY external_id
        """);
      expect(await rows(), [
        _row(_parent, 'Launch thread', 'Ana', '2024-11-21T12:00:00.000100Z'),
        _row(_replyOne, 'First reply', 'Bob', '2024-11-21T12:00:01.000200Z', isReply: true),
        _row(_replyTwo, 'Second reply', 'Bob', '2024-11-21T12:00:02.000300Z', isReply: true),
      ]);

      expect(await fire(), 'slack history feed: C0ENG records=0');
      expect((await inboxDir.list().toList()).whereType<File>(), isEmpty);

      final savedCursor = await kvFile.readAsString();
      latest = _replyThree;
      const nextDrop = 'slack-C0ENG-1732190403000400.evidence.jsonl';
      expect(await fire(), 'slack history feed: C0ENG records=1 drop=$nextDrop');
      final second = await inbox.runOnce(requireStable: false);
      expect(second.processed, [nextDrop]);
      expect(second.summary, contains('inserted=1 updated=0 unchanged=0 restored=0 tombstoned=0'));

      // Recover the pre-publication cursor while retaining the evidence that made it to PostgreSQL.
      await secureWriteFile(kvFile, savedCursor);
      expect(await fire(), 'slack history feed: C0ENG records=1 drop=$nextDrop');
      final replay = await inbox.runOnce(requireStable: false);
      expect(replay.processed, [nextDrop]);
      expect(replay.summary, contains('inserted=0 updated=0 unchanged=1 restored=0 tombstoned=0'));
      final finalRows = await rows();
      expect(finalRows.map((row) => row['external_id']), [_parent, _replyOne, _replyTwo, _replyThree]);
      expect(finalRows.last, _row(_replyThree, 'Third reply', 'Bob', '2024-11-21T12:00:03.000400Z', isReply: true));
      expect(finalRows.map((row) => row['tombstoned_at']), everyElement(isNull));
      expect(turns.startedTurns, isEmpty);
      expect(await backend.query('SELECT * FROM kg_facts'), isEmpty);
    });
  });

  // ADR-042 keeps imported third-party evidence separate from published facts.
  test('research preserves dated Slack evidence separately from published facts', () async {
    await withPostgresBackend((backend, _) async {
      final data = await Directory.systemTemp.createTemp('slack-research-');
      addTearDown(() => data.delete(recursive: true));
      final workspace = DartclawConfig.workspaceDirFor(data.path);
      final inboxDir = Directory(p.join(workspace, 'inbox'))..createSync(recursive: true);
      final kg = TemporalKnowledgeGraphService(backend);
      final sessions = SessionService(baseDir: p.join(workspace, 'sessions'));
      final messages = MessageService(baseDir: sessions.baseDir, retentionForSession: sessions.retentionFor);
      addTearDown(messages.dispose);
      final conversations = PostgresFtsIndex(backend, table: PostgresFtsTable.conversationChunks, language: 'english');
      final indexer = ConversationIndexer(index: conversations, sessions: sessions, messages: messages);
      messages.registerObserver(indexer);
      final thread = await sessions.createSession(type: SessionType.channel, channelKey: 'slack:C0ENG:$_parent');
      const proposal = 'Northern Platform could launch on Friday instead.';
      await messages.insertMessage(sessionId: thread.id, role: 'user', content: proposal);
      await indexer.idle;
      expect((await conversations.search('Northern Platform', userId: 'owner')).single.chunk, proposal);

      final evidence = EvidenceStore(backend);
      final wiki = WikiPageStore(workspaceDir: workspace);
      final turns = FakeTurnManager();
      final inbox = KnowledgeInboxService(
        workspaceDir: workspace,
        wiki: wiki,
        turns: turns,
        sessions: sessions,
        kg: kg,
        evidence: evidence,
        onMemoryObserve: (_, _) async => throw StateError('Evidence must not start memory observation'),
        stabilityWindow: Duration.zero,
      );
      final eng = DomainLabels.parse(['eng'], field: 'domains');
      final authority = KnowledgeReadAuthority(
        kg: kg,
        wiki: WikiSearchSource(workspaceDir: workspace),
        mcpClients: [
          McpClientConfig(name: 'eng', tokenReference: 'ENG', token: 'fixture-eng', domains: eng),
          const McpClientConfig(
            name: 'visitor',
            tokenReference: 'VISITOR',
            token: 'fixture-visitor',
            domains: DomainLabels.empty,
          ),
        ],
        evidence: evidence,
        evidenceSearch: EvidenceProjection.bindLexicalSearch(
          PostgresFtsIndex(backend, table: PostgresFtsTable.evidenceChunks, language: 'english'),
        ),
      );
      final requests = <ContextResearchSynthesisRequest>[];
      final tool = ContextResearchTool(
        scopeResolver: (_) async => const ContextResearchScope.sharedOnly(),
        authority: authority,
        synthesisToolless: true,
        synthesizer: ContextResearchSynthesizer.fromText((request) async {
          requests.add(request);
          final refs = {for (final candidate in request.candidates) candidate.sourceRef.layer: candidate.sourceRef};
          Map<String, String> cite(SourceRef ref) => {
            'layer': ref.layer.wireName,
            'locator': ref.locator,
            'role': ref.role!,
          };
          return jsonEncode({
            'statements': [
              {
                'text': 'Thursday holds from 2024-11-18. The 2024-11-12 wiki lists Monday.',
                'sourceRefs': [cite(refs[CitationLayer.kg]!), cite(refs[CitationLayer.wiki]!)],
              },
              if (refs[CitationLayer.evidence] case final slack?)
                {
                  'text': 'Bob proposed Friday on 2024-11-21.',
                  'sourceRefs': [cite(slack)],
                },
            ],
          });
        }),
      );
      Future<Map<String, dynamic>> research(String name) async {
        final result = await tool.callWithContext({
          'query': 'Northern Platform',
        }, McpCallerContext(authorityId: 'mcp-client:$name', sourceEvent: 'test:$name'));
        expect(result, isA<ToolResultText>(), reason: result is ToolResultError ? result.message : null);
        return jsonDecode((result as ToolResultText).content) as Map<String, dynamic>;
      }

      expect((await research('eng'))['status'], 'no_sources_found');
      expect(requests, isEmpty);

      final publication = ThreadPublicationFixture(
        ChannelType.slack,
        kg,
        transactions: PostgresPublicationGraphStore(backend),
      );
      publication.harness
        ..entity = 'Northern Platform'
        ..fact = 'Thursday'
        ..validFrom = '2024-11-18';
      await publication.start();
      await publication.exchange('Northern Platform confirmed Thursday. $privateDiscussion');
      final preview = await publication.preview();
      final receipt = await publication.action(preview, ThreadPublicationAction.confirm);
      final fact = (await kg.timeline(entity: 'Northern Platform')).single.id;
      expect(receipt.text, 'Published graph fact #$fact to eng.');
      await publication.close();
      File(p.join(workspace, 'wiki', 'launch.md'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('---\ndomains: [eng]\n---\n2024-11-12: Northern Platform launch was Monday.');

      expect((await research('eng'))['status'], 'ok');
      expect(requests.single.candidates.map((c) => c.sourceRef.layer), [CitationLayer.kg, CitationLayer.wiki]);
      expect(requests.single.candidates.last.text, contains('2024-11-12'));

      final api = SlackWebApiClient(
        botToken: 'fixture-token',
        httpClient: MockClient((request) async {
          final data = switch (request.url.path.split('/').last) {
            'auth.test' => {'user_id': 'UBOT', 'url': 'https://acme.slack.com/'},
            'conversations.history' => {
              'messages': [
                _message(_parent, 'Schedule discussion', 'UANA', {'latest_reply': _replyOne}),
              ],
            },
            'conversations.replies' => {
              'messages': [_message(_parent, 'Schedule discussion', 'UANA'), _message(_replyOne, proposal, 'UBOB')],
            },
            'users.info' => {
              'user': {'real_name': request.bodyFields['user'] == 'UBOB' ? 'Bob' : 'Ana'},
            },
            final unknown => throw StateError('Unexpected Slack method $unknown'),
          };
          return http.Response(
            jsonEncode({'ok': true, ...data}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      addTearDown(api.close);
      final kv = KvService(filePath: p.join(data.path, 'kv.json'));
      addTearDown(kv.dispose);
      await kv.set(_key, '1732190390.000000');
      await SlackHistoryFeed(
        api: api,
        kv: kv,
        inbox: inboxDir,
        config: _engFeedConfig(),
        now: () => DateTime.utc(2024, 11, 21, 13),
      ).runOnce();
      final ingested = await inbox.runOnce(requireStable: false);
      expect(ingested.summary, contains('inserted=2'));
      expect(turns.startedTurns, isEmpty);

      final result = await research('eng');
      final packet = result['packet'] as Map<String, dynamic>;
      expect(result['status'], 'ok');
      expect(requests, hasLength(2));
      final submitted = requests.last.candidates;
      expect(submitted.map((c) => c.sourceRef.layer), [CitationLayer.kg, CitationLayer.wiki, CitationLayer.evidence]);
      expect(submitted.first.sourceRef.locator, '$fact');
      expect(jsonEncode(submitted.map((candidate) => candidate.toJson()).toList()), isNot(contains(privateDiscussion)));
      expect(submitted.first.toJson(), containsPair('valid_from', '2024-11-18T00:00:00.000Z'));
      expect(submitted.last.text, proposal);
      expect(submitted.last.toJson(), containsPair('sourceTime', '2024-11-21T12:00:01.000200Z'));
      const url = 'https://acme.slack.com/archives/C0ENG/p1732190401000200?thread_ts=$_parent&cid=C0ENG';
      expect(
        submitted.last.sourceRef.toJson(),
        allOf(containsPair('url', url), containsPair('author', 'Bob'), containsPair('provenance', 'third-party')),
      );
      final statements = (packet['statements'] as List).cast<Map<String, dynamic>>();
      expect(statements.first['text'], contains('Thursday holds'));
      expect((statements.first['sourceRefs'] as List).map((Object? ref) => (ref as Map)['layer']), ['kg', 'wiki']);
      expect(statements.last['text'], 'Bob proposed Friday on 2024-11-21.');
      expect(
        (statements.last['sourceRefs'] as List).single,
        allOf(containsPair('url', url), containsPair('role', 'evidence')),
      );

      final denied = await research('visitor');
      expect(denied['status'], 'no_sources_found');
      expect((denied['packet'] as Map)['sourceList'], isEmpty);
      expect(jsonEncode(denied), isNot(contains(proposal)));
      expect(requests, hasLength(2));
    });
  });
}

SlackConfig _engFeedConfig([String domain = 'eng']) => SlackConfig.fromYaml({
  'enabled': true,
  'group_allowlist': [
    {
      'id': 'C0ENG',
      'domains': [domain],
    },
  ],
  'history_feed': {
    'enabled': true,
    'channels': ['C0ENG'],
  },
}, []);

Map<String, Object?> _message(String ts, String text, String user, [Map<String, Object?> extra = const {}]) => {
  'ts': ts,
  'text': text,
  'user': user,
  ...extra,
};

Map<String, Object?> _row(String ts, String body, String author, String instant, {bool isReply = false}) => {
  'external_id': ts,
  'source': 'slack:C0ENG',
  'body': body,
  'url':
      'https://acme.slack.com/archives/C0ENG/p${ts.replaceFirst('.', '')}'
      '${isReply ? '?thread_ts=$_parent&cid=C0ENG' : ''}',
  'author': author,
  'created_at': instant,
  'domains': 'eng',
  'tombstoned_at': null,
};
