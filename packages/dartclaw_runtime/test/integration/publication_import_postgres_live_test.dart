@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:dartclaw_runtime/dartclaw_runtime.dart' show createMemoryHandlers, KnowledgeInboxService, WikiPageStore;
import 'package:dartclaw_runtime/src/mcp/wiki_write_tool.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';

import '../helpers/search_index_test_support.dart';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/knowledge/publication_graph_store.dart';
import 'package:dartclaw_runtime/src/mcp/context_engine_profile.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show TestPostgresInstallation, FakeTurnManager, seedCanonicalMemory;
import 'package:test/test.dart';

import 'thread_publication_fixture.dart';
import 'thread_publication_postgres_cases.dart';

void main() {
  test('restores authorized publication and correction', () async {
    const confirm = ThreadPublicationAction.confirm;
    final db = await TestPostgresInstallation.create(addTearDown);
    final owner = await db.open(initialize: true);
    final cut = PublicationCommitFault(owner);
    final app = ThreadPublicationFixture(
      ChannelType.googlechat,
      TemporalKnowledgeGraphService(cut),
      transactions: PostgresPublicationGraphStore(cut),
      preparedBackend: owner,
    );
    final readers = [
      for (final domain in ['eng', 'sales'])
        McpClientConfig(
          name: domain,
          tokenReference: domain,
          token: 'reader-$domain',
          domains: DomainLabels.parse([domain], field: 'domains'),
        ),
    ];
    await app.start(clients: readers);
    await app.exchange('$sourceDecision $privateDiscussion');
    final preview = await app.preview();
    expect(await owner.query('SELECT id FROM kg_facts'), isEmpty);
    expect((await app.action(preview, confirm, actor: app.anotherAdmin)).text, isNot(contains(sourceDecision)));
    expect((await app.action(preview, confirm, clickedPost: (await app.summary()).id)).text, contains('unavailable'));
    await app.click(preview, confirm, thread: app.sibling);
    expect(await owner.query('SELECT id FROM kg_facts'), isEmpty);
    final first = (await app.storage.messages.getMessages(app.session.id)).first;
    await app.storage.messages.replaceMessageWithIdentity(
      sessionId: app.session.id,
      messageId: first.id,
      content: correctedDecision,
      metadata: first.metadata,
    );
    expect((await app.action(preview, confirm)).text, contains('could not proceed'));
    expect(await owner.query('SELECT id FROM kg_facts'), isEmpty);
    await app.storage.messages.replaceMessageWithIdentity(
      sessionId: app.session.id,
      messageId: first.id,
      content: first.content,
      metadata: first.metadata,
    );
    cut.before = true;
    expect((await app.action(preview, confirm)).text, contains('outcome unavailable'));
    expect(await owner.query('SELECT id FROM kg_facts'), isEmpty);
    cut.before = false;
    cut.after = true;
    expect((await app.action(preview, confirm)).text, contains('outcome unavailable'));
    final receipt = (await owner.query('SELECT id,publication_witness FROM kg_facts')).single;
    expect(receipt['publication_witness'], matches(RegExp(r'^[a-f0-9]{64}$')));
    final id = app.session.id;
    await app.close();
    final restored = await db.database('replacement', source: db.dsn);
    final fresh = await db.root.createTemp('replacement-');
    await secureWriteFile(
      PostgresInstallation(fresh).marker,
      await PostgresInstallation(db.root).marker.readAsString(),
    );
    final replacement = await db.open(dsn: restored, dataDir: fresh);
    final graph = TemporalKnowledgeGraphService(replacement);
    final copy = ThreadPublicationFixture(
      ChannelType.googlechat,
      graph,
      transactions: PostgresPublicationGraphStore(replacement),
      preparedBackend: replacement,
    );
    expect(Directory('${copy.directory.path}/sessions').existsSync(), isFalse);
    await copy.start(clients: readers);
    expect(copy.session.id, id);
    final ack = await copy.action(preview, confirm);
    expect(
      (ack.viewer, ack.thread, ack.text),
      (copy.sender, copy.thread, 'Published graph fact #${receipt["id"]} to eng.'),
    );
    expect(await replacement.query('SELECT id,publication_witness FROM kg_facts'), [receipt]);
    Future<List<KnowledgeFact>> read(String reader, {String? at}) => copy.authority.query(
      caller: McpCallerContext(authorityId: mcpClientPrincipal(reader), sourceEvent: 'client'),
      tool: 'kg_query',
      entity: publicationEntity,
      asOf: at,
    );
    expect((await read('eng')).single.value, sourceDecision);
    expect(await read('sales'), isEmpty);
    expect((await read('eng')).single.toJson().toString(), isNot(contains(privateDiscussion)));
    final stale = await copy.preview();
    expect(await graph.invalidate(id: receipt['id']! as int, invalidatedAt: '2026-04-08', reason: 'Corrected'), isTrue);
    expect((await copy.action(stale, confirm)).text, contains('could not proceed'));
    copy.harness
      ..fact = correctedDecision
      ..kind = 'correction'
      ..validFrom = '2026-04-09';
    await copy.exchange(correctedDecision);
    final second = await copy.preview();
    expect((await copy.action(second, confirm)).text, contains('Published graph fact'));
    expect((await read('eng', at: '2026-04-07')).single.value, sourceDecision);
    expect((await read('eng')).single.value, correctedDecision);
    expect(await read('sales'), isEmpty);
    final timeline = await graph.timeline(entity: publicationEntity);
    expect(timeline, hasLength(2));
    expect(timeline.first.invalidatedAt, '2026-04-08T00:00:00.000Z');
    expect(
      (await replacement.query(
        'SELECT DISTINCT publication_witness FROM kg_facts WHERE publication_witness IS NOT NULL',
      )),
      hasLength(2),
    );
    final prior = copy.posts.length;
    copy.manager.revokeGroup(copy.type, copy.group);
    await copy.click(second, confirm, thread: copy.thread);
    expect(copy.posts, hasLength(prior));
  });
  test('recovers each accepted destination once', () async {
    final fixture = await ImportFixture.create();
    fixture.drop();
    fixture.afterObserve = () async => throw StateError('lost observation acknowledgement');
    expect((await fixture.inbox().scheduledJob().onExecute!()), contains('skipped=1'));
    final held = (await fixture.imports.pending()).single;
    expect(held.phase, 'observing');
    expect(await fixture.graph.allFacts(), isEmpty);
    await fixture.backend.close();
    fixture.backend = await fixture.db.open();
    expect(await fixture.imports.resolve((id: held.id, phase: held.phase, revision: 0, digest: held.digest)), isFalse);
    expect(await fixture.imports.resolve(held), isTrue);
    expect(await fixture.imports.resolve(held), isFalse);
    expect(await fixture.graph.allFacts(), isEmpty);
    expect(fixture.page.existsSync(), isFalse);
    fixture.audience = 'ops';
    final monitor = await fixture.db.observe();
    await monitor.execute("ALTER TABLE kg_facts ADD CONSTRAINT graph_cut CHECK (predicate!='reviewer')");
    expect(await fixture.inbox().scheduledJob().onExecute!(), contains('skipped=1'));
    expect(await monitor.query('SELECT id FROM kg_facts'), isEmpty);
    expect((await fixture.imports.pending()).single.phase, 'ready');
    await monitor.execute('ALTER TABLE kg_facts DROP CONSTRAINT graph_cut');
    await monitor.execute("ALTER TABLE knowledge_imports ADD CONSTRAINT ack_cut CHECK (phase!='archive')");
    expect(await fixture.inbox().scheduledJob().onExecute!(), contains('skipped=1'));
    final receipt = (await fixture.imports.pending()).single;
    expect(receipt.phase, 'writing');
    final facts = await monitor.query('SELECT id FROM kg_facts ORDER BY id');
    expect(facts, hasLength(2));
    final written = fixture.page.readAsStringSync();
    fixture.page.writeAsStringSync('Later operator revision');
    await fixture.backend.close();
    fixture.backend = await fixture.db.open();
    await monitor.execute('ALTER TABLE knowledge_imports DROP CONSTRAINT ack_cut');
    expect(await fixture.imports.resolve(receipt), isFalse);
    expect(await fixture.inbox().scheduledJob().onExecute!(), contains('skipped=1'));
    expect(fixture.page.readAsStringSync(), 'Later operator revision');
    fixture.page.writeAsStringSync(written);
    await fixture.imports.reconcile();
    expect((await fixture.imports.pending()).single.phase, 'archive');
    fixture.page.writeAsStringSync('Another later revision');
    expect(await fixture.inbox().scheduledJob().onExecute!(), contains('processed=1'));
    expect(fixture.page.readAsStringSync(), 'Another later revision');
    expect(await monitor.query('SELECT id FROM kg_facts ORDER BY id'), facts);
    expect((await fixture.graph.allFacts()).map((fact) => fact.domains.values), everyElement(['eng']));
    expect(fixture.observations, hasLength(1));
    expect(fixture.extracts, 1);
    expect(written, contains('The next launch'));
    expect(await fixture.imports.pending(), isEmpty);

    final deferred = await ImportFixture.create();
    deferred.drop();
    final arrived = Completer<void>();
    final proceed = Completer<void>();
    deferred.beforeObserve = () async {
      arrived.complete();
      await proceed.future;
    };
    final old = deferred.backend;
    final retired = old.writer!.admit(() => deferred.inbox().scheduledJob().onExecute!());
    await arrived.future;
    final uncertain = (await deferred.imports.pending()).single;
    await old.close();
    deferred.backend = await deferred.db.open();
    expect(await deferred.imports.resolve(uncertain, offlineNoEffect: true), isFalse);
    deferred.drop('Only the same topic should wait.');
    final blocked = await deferred.inbox().runOnce(requireStable: false);
    expect(blocked.skipped, hasLength(2));
    deferred.slug = 'other';
    expect(await deferred.inbox().scheduledJob().onExecute!(), contains('processed=1'));
    expect(deferred.wiki.pageFile('other').existsSync(), isTrue);
    proceed.complete();
    await expectLater(retired, completes);
    expect((await deferred.imports.pending()).single, uncertain);
    expect(await deferred.imports.resolve(uncertain, offlineNoEffect: true, excludedLateCompletion: true), isTrue);
    expect(deferred.page.existsSync(), isFalse);
    deferred.slug = 'release';
    expect(await deferred.inbox().scheduledJob().onExecute!(), contains('processed=1'));
    expect(deferred.page.existsSync(), isTrue);
  });

  test('refuses a complete invalid merge before effects', () async {
    final fixture = await ImportFixture.create();
    final store = fixture.inbox();
    for (final domains in ['[sales]', '[eng,sales]', '[public]', '[invalid']) {
      final old = fixture.seed(domains);
      final report = await store.runOnce(requireStable: false);
      expect(report.quarantined.single.error, contains(domains == '[invalid' ? 'cannot be read' : 'audience'));
      expect(fixture.page.readAsStringSync(), old);
      expect(fixture.merges, 0);
    }
    final original = fixture.seed('[eng]');
    fixture.body = 'Tiny.';
    final refused = await store.runOnce(requireStable: false);
    expect(refused.quarantined.single.error, contains('shrink'));
    expect(fixture.page.readAsStringSync(), original);
    expect(fixture.observations, isEmpty);
    expect(await fixture.graph.allFacts(), isEmpty);
    fixture.body = 'A longer synthesis that includes the original release and all updates.' * 7;
    fixture.seed('[eng]');
    fixture.edit = () async {
      final result =
          await WikiWriteTool(
            wiki: fixture.wiki,
            authority: KnowledgeReadAuthority(kg: fixture.graph, mcpClients: const []),
          ).callWithContext({
            'slug': 'release',
            'title': 'Parallel edit',
            'body': 'Intervening revision ' * 26,
            'sources': ['manual'],
          }, const McpCallerContext(authorityId: 'owner', sourceEvent: 'operator'));
      expect(result, isA<ToolResultText>());
    };
    expect((await store.runOnce(requireStable: false)).quarantined.single.error, contains('changed'));
    expect(fixture.observations, isEmpty);
    expect(await fixture.graph.allFacts(), isEmpty);
    expect(fixture.page.readAsStringSync(), contains('Intervening revision'));
    for (final domains in ['[eng]', '[]']) {
      fixture.seed(domains);
      final report = await store.runOnce(requireStable: false);
      expect(report.quarantined, isEmpty);
      expect(WikiSearchSource.pageDomains(fixture.page.readAsStringSync()).values, domains == '[]' ? [] : ['eng']);
    }
    expect(fixture.observations, hasLength(2));
    expect((await fixture.graph.allFacts()).map((f) => f.domains.values), everyElement(['eng']));
  });
}

final class ImportFixture {
  new(this.db, this.backend);
  final TestPostgresInstallation db;
  PostgresBackend backend;
  late final wiki = WikiPageStore(workspaceDir: db.root.path);
  File get page => wiki.pageFile('release');
  TemporalKnowledgeGraphService get graph => TemporalKnowledgeGraphService(backend);
  final observations = <String>[];
  DateTime? clock;
  String audience = 'eng';
  Future<void> Function()? beforeObserve;
  Future<void> Function()? afterObserve;
  String slug = 'release';
  late final corpus = MemoryCorpusService(workspaceDir: db.root.path);
  KnowledgeImports get imports => KnowledgeImports(backend, corpus, wiki);
  int merges = 0;
  int extracts = 0;
  String body = 'A complete and integrated release note covering the published amendments.' * 6;
  Future<void> Function()? edit;
  static Future<ImportFixture> create() async {
    final db = await TestPostgresInstallation.create(addTearDown);
    final inbox = ImportFixture(db, await db.open(initialize: true));
    await seedCanonicalMemory(db.root.path);
    Directory('${db.root.path}/inbox').createSync();
    return inbox;
  }

  File drop([String text = 'Different and unpublished input to be synthesized.']) =>
      File('${db.root.path}/inbox/decision.md')..writeAsStringSync(text);
  String seed(String labels) {
    drop();
    wiki.bootstrap();
    final markdown =
        '---\ndomains: $labels\nsources: [earlier]\n---\n# Stored\n\n${'Existing complete sentence. ' * 10}\n';
    page.writeAsStringSync(markdown);
    return markdown;
  }

  KnowledgeInboxService inbox() {
    final turns = FakeTurnManager(
      onWaitForOutcome: (sid, tid) async {
        final merge = turnsForMerge;
        if (merge) {
          merges++;
          await edit?.call();
          edit = null;
        } else {
          extracts++;
        }
        turnsForMerge =
            !merge &&
            page.existsSync() &&
            (page.readAsStringSync().contains('[eng]') ||
                page.readAsStringSync().contains('domains: []') ||
                page.readAsStringSync().contains('"eng"'));
        final reply = merge
            ? {'merge': 'integrated', 'integrated_from': 'release', 'removed_content': [], 'body': body}
            : {
                'memory_findings': [
                  {'text': 'Approved synthesis $extracts.'},
                ],
                'wiki_page': {'title': 'Release', 'slug': slug, 'body': 'The next launch follows the review.'},
                'facts': [
                  for (final field in ['writer', 'reviewer'])
                    {'entity': 'Release', 'predicate': field, 'value': 'Sam', 'valid_from': '2026-02-01'},
                ],
              };
        return TurnOutcome(
          turnId: tid,
          sessionId: sid,
          status: TurnStatus.completed,
          responseText: '<workflow-context>${jsonEncode(reply)}</workflow-context>',
          completedAt: DateTime.utc(2026, 1),
        );
      },
    );
    final messages = PostgresConversations(backend, language: 'simple');
    return KnowledgeInboxService(
      workspaceDir: db.root.path,
      wiki: wiki,
      turns: turns,
      now: () => clock ?? DateTime.now(),
      stabilityWindow: Duration.zero,
      sessions: SessionService(baseDir: '${db.root.path}/sessions', conversations: messages),
      kg: graph,
      evidence: EvidenceStore(backend),
      imports: imports,
      defaultDomains: DomainLabels.parse([audience], field: 'domains'),
      retryAttempts: 0,
      onMemoryObserve: (params, ctx) async {
        final gate = beforeObserve;
        beforeObserve = null;
        await gate?.call();
        observations.add(params['text'] as String);
        final index = await prepareMemoryIndex();
        final result = await createMemoryHandlers(
          memoryIndex: index,
          memoryFile: MemoryFileService(corpusService: corpus),
          searchBackend: LexicalSearchBackend(index: index),
        ).observe(params, ctx);
        final cut = afterObserve;
        afterObserve = null;
        await cut?.call();
        return result;
      },
    );
  }

  bool turnsForMerge = false;
}
