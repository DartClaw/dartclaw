@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_cli/src/commands/rebuild_index_command.dart';
import 'package:dartclaw_cli/src/runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show InstallationOpener;
import 'package:dartclaw_runtime/src/knowledge/publication_graph_store.dart';
import 'package:dartclaw_runtime/src/session/session_reset_service.dart' show sessionResetConfirmation;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../../packages/dartclaw_runtime/test/integration/memory_review_fixture.dart';
import 'installation_live_support.dart';

final hybrid = Platform.environment['DARTCLAW_TEST_SEARCH_BACKEND'] == 'hybrid';

Future<void> rebuild(DartclawConfig config) async {
  final runner = DartclawRunner()
    ..addCommand(
      RebuildIndexCommand(
        config: config,
        openInstallation: const InstallationOpener(),
        writeLine: (_) {},
        exitFn: (code) => fail('exit $code'),
        embeddingProviderFactory: () =>
            CallbackEmbeddingProvider(embedDocuments: (texts) async => List.filled(texts.length, const [1, 0])),
      ),
    );
  await runner.run(['rebuild-index']);
}

DartclawConfig settings(TestPostgresInstallation fixture) {
  final base = installationConfig(fixture);
  return DartclawConfig(
    server: base.server,
    database: base.database,
    search: SearchConfig(backend: hybrid ? 'hybrid' : 'lexical'),
  );
}

const proofId = '90000000-0000-4000-8000-000000000003';
Future<Map<String, dynamic>> stage(PostgresAttachments attachments, String session, String id, String marker) async {
  final bytes = utf8.encode(marker);
  final metadata = {
    'id': id,
    'owner': 'draft',
    'filename': 'payload.txt',
    'mediaType': 'text/plain',
    'size': bytes.length,
    'digest': 'sha256:${sha256.convert(bytes)}',
  };
  await attachments.stage(session, metadata, bytes);
  return metadata;
}

Future<int> publish(PostgresBackend db, String source) async {
  final graph = PostgresPublicationGraphStore(db);
  return (await graph.publish(
    entity: 'Public agenda',
    predicate: 'room',
    base: await graph.publicationBase('Public agenda', 'room'),
    witness: 'approved-by-team',
    stillAllowed: () async => true,
    write: () async =>
        (await db.query(
              "INSERT INTO kg_facts(entity,predicate,value,valid_from,source) VALUES ('Public agenda','room','Boardroom','2026-01-01',?) RETURNING id",
              [source],
            )).single['id']
            as int,
  ))!;
}

void main() {
  test('reconciles purge and reapplies later decisions before reopen', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: hybrid);
    final config = settings(fixture);
    final initial = await fixture.open(initialize: true, hybrid: hybrid);
    await seedCanonicalMemory(config.workspaceDir);
    final store = PostgresAttachments(initial);
    final originals = PostgresConversations(initial, language: 'english', attachments: store);
    final sessions = SessionService(baseDir: config.sessionsDir, conversations: originals);
    final messages = MessageService(baseDir: config.sessionsDir, conversations: originals);
    final source = await sessions.createSession();
    final live = await sessions.createSession();
    final revoked = await sessions.createSession();
    const shared = '90000000-0000-4000-8000-000000000002';
    Future<void> put(String session, String id, String content) async {
      final entry = await stage(store, session, id, content);
      await messages.insertMessage(
        sessionId: session,
        role: 'user',
        content: content,
        metadata: jsonEncode({
          'attachments': [entry],
        }),
      );
    }

    await put(source.id, proofId, 'eraseonlymarker');
    await put(live.id, shared, 'preservedcontrol');
    await store.share(live.id, revoked.id, [shared]);
    expect((await store.open(revoked.id, shared)).bytes, utf8.encode('preservedcontrol'));
    final expected = (await sessions.getConversationState(source.id)).revision;
    final before = await initial.query('SELECT id,manifest FROM attachment_files ORDER BY id');
    await messages.dispose();
    await initial.close();
    final copy = await fixture.database('restored', source: fixture.dsn);
    final root = await fixture.root.createTemp('other-');
    final replacement = PostgresInstallation(root);
    final identity = await PostgresInstallation(fixture.root).readIdentity();
    await secureWriteFile(replacement.marker, identity!);
    await replacement.attachments.create();
    chmodOwnerOnlyDirSync(replacement.attachments.path);
    await secureWriteFile(PostgresInstallation(replacement.attachments).marker, identity);
    for (final id in [proofId, shared]) {
      await File(p.join(fixture.root.path, 'attachments', id)).copy(p.join(replacement.attachments.path, id));
    }
    final owner = await fixture.open(hybrid: hybrid);
    final reads = await fixture.observe();
    final previous = SessionService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(owner, language: 'english'),
    );
    expect((await previous.getConversationState(source.id)).revision, expected);
    await previous.deleteSession(source.id);
    await previous.deleteSession(revoked.id);
    final receipt = (await reads.query('SELECT removal_id FROM attachment_files WHERE id=?', [proofId])).single;
    final old = (await owner.query('SELECT pg_backend_pid() AS pid')).single['pid'];
    await expectLater(
      PostgresAttachments(owner).collect(
        proofId,
        afterRemoval: (action) async {
          expect(action, receipt['removal_id']);
          expect(await File(p.join(fixture.root.path, 'attachments', proofId)).exists(), isFalse);
          await reads.query('SELECT pg_terminate_backend(?)', [old]);
          for (var i = 0; i < 200; i++) {
            if (owner.writer!.isReady && !owner.writer!.canDispatch) break;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(owner.writer!.canDispatch, false);
          expect(owner.writer!.isReady, true);
        },
      ),
      throwsA(isA<StorageException>()),
    );
    Future<Map<String, Object?>> operation() async =>
        (await reads.query('SELECT removal_id,stage FROM attachment_files WHERE id=?', [proofId])).single;
    expect(await operation(), {...receipt, 'stage': 'removing'});
    await owner.close();
    final admitted = await fixture.open(hybrid: hybrid);
    await PostgresAttachments(admitted).reconcile();
    await PostgresAttachments(admitted).reconcile();
    expect(await operation(), {...receipt, 'stage': 'removed'});
    expect((await PostgresAttachments(admitted).open(live.id, shared)).bytes, utf8.encode('preservedcontrol'));
    await expectLater(PostgresAttachments(admitted).open(revoked.id, shared), throwsStateError);
    await admitted.close();
    final replica = DartclawConfig(
      server: ServerConfig(dataDir: root.path),
      database: DatabaseConfig(url: copy),
      search: config.search,
    );
    final observer = await fixture.observe(dsn: copy);
    expect(await observer.query('SELECT id,manifest FROM attachment_files ORDER BY id'), before);
    final baseline = await databaseSnapshot(observer);
    final files = await snapshot(replacement.attachments);
    await secureWriteFile(replacement.marker, proofId);
    expect(await offline(replica, 'cleanup --enforce'), contains('exit=1'));
    expect(await databaseSnapshot(observer), baseline);
    expect(await snapshot(replacement.attachments), files);
    await secureWriteFile(replacement.marker, identity);
    final replay = await fixture.open(dsn: copy, dataDir: root, hybrid: hybrid);
    final local = PostgresAttachments(replay);
    final service = SessionService(
      baseDir: replica.sessionsDir,
      conversations: PostgresConversations(replay, language: 'english', attachments: local),
    );
    expect((await local.open(source.id, proofId)).bytes, utf8.encode('eraseonlymarker'));
    expect((await service.getConversationState(source.id)).revision, expected);
    await service.deleteSession(source.id);
    await service.deleteSession(revoked.id);
    await replay.close();
    expect(await offline(replica, 'cleanup --enforce'), contains('removed=1'));
    await seedCanonicalMemory(replica.workspaceDir);
    await rebuild(replica);
    final next = await fixture.open(dsn: copy, dataDir: root, hybrid: hybrid);
    final restored = PostgresAttachments(next);
    await expectLater(restored.open(source.id, proofId), throwsStateError);
    await expectLater(restored.open(revoked.id, shared), throwsStateError);
    expect((await restored.open(live.id, shared)).bytes, utf8.encode('preservedcontrol'));
    expect(await observer.query("SELECT id FROM messages WHERE content='eraseonlymarker'"), isEmpty);
    expect(await observer.query("SELECT id FROM conversation_chunks WHERE text LIKE '%eraseonlymarker%'"), isEmpty);
    if (hybrid) expect(await observer.query('SELECT DISTINCT document_id FROM conversation_vectors'), hasLength(1));
    expect(await File(p.join(replacement.attachments.path, proofId)).exists(), false);
    expect(files[proofId], utf8.encode('eraseonlymarker'));
  });

  // ADR-073: erasure is scoped to the lifetime. Copies with another authority keep their own policy.
  test('retires one lifetime without losing protected copies', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: hybrid);
    final config = settings(fixture);
    final db = await fixture.open(initialize: true, hybrid: hybrid);
    final attachments = PostgresAttachments(db);
    final reads = <Map<String, Object?>>[];
    final history = PostgresConversations(
      RecordingDatabaseBackend(db, onRows: reads.addAll),
      language: 'english',
      attachments: attachments,
    );
    final review = await ReviewFixture.open(conversations: history, dataDir: fixture.root);
    final sessions = review.sessions;
    final id = review.sessionId;
    final proposal = await review.prepare();
    expect((await review.decide(proposal)).json['status'], 'saved');
    final values = await review.values;
    final separate = await sessions.createSession();
    await review.exchange('Keep this other original', inSession: separate.id);
    review.sessionId = separate.id;
    final second = await review.prepare();
    final receipt = (await review.decide(second)).json['receipt'];
    final fact = await publish(db, separate.id);
    expect(receipt, isNotNull);
    final artifact = await stage(attachments, id, proofId, 'shared payload');
    final original = await review.messages.insertMessage(
      sessionId: id,
      role: 'user',
      content: 'forkedneedle',
      metadata: jsonEncode({
        'attachments': [artifact],
      }),
    );
    final branch = await sessions.createSession();
    await attachments.share(id, branch.id, [proofId]);
    await review.messages.insertMessageWithIdentity(
      sessionId: branch.id,
      messageId: original.id,
      createdAt: original.createdAt,
      role: 'user',
      content: original.content,
      metadata: original.metadata,
    );
    Future<List<String>> owners() async => [
      for (final row in await db.query('SELECT session_id FROM messages WHERE id=?', [original.id]))
        row['session_id'] as String,
    ];
    expect(await owners(), unorderedEquals([id, branch.id]));
    final index = PostgresFtsIndex(db, table: PostgresFtsTable.conversationChunks, language: 'english');
    expect(await index.search('forkedneedle', userId: 'owner'), hasLength(2));
    expect(sessionResetConfirmation(archives: true), contains('only reverse'));
    await sessions.updateSessionType(id, SessionType.archive);
    expect(await owners(), hasLength(2));
    expect((await attachments.open(id, proofId)).bytes, utf8.encode('shared payload'));
    expect(await review.service.openReview(id, proposal['id'] as String), isNull);
    expect(await review.values, containsAll(values));
    await sessions.updateSessionType(id, SessionType.user);
    reads.clear();
    expect(sessionResetConfirmation(archives: false), contains('no longer reverse'));
    await sessions.clearCurrentLifetime(id, await sessions.getConversationState(id), DateTime.now());
    expect(reads.where((r) => r.containsKey('content') || r.containsKey('body')), isEmpty);
    expect(await owners(), [branch.id]);
    expect((await attachments.open(branch.id, proofId)).bytes, utf8.encode('shared payload'));
    expect((await review.decide(second)).json['receipt'], receipt);
    expect(await db.query('SELECT id FROM review_operations WHERE session_id=?', [id]), isEmpty);
    await db.close();
    expect(await offline(config, 'cleanup --enforce'), contains('protected=1'));
    await rebuild(config);
    final reopened = await fixture.open(hybrid: hybrid);
    final store = PostgresAttachments(reopened);
    final restored = SessionService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(reopened, language: 'english', attachments: store),
    );
    final observer = await fixture.observe();
    Future<List<String>> rows(String table, String field) async => [
      for (final row in await observer.query('SELECT $field FROM $table WHERE $field LIKE ?', ['%${original.id}%']))
        row[field] as String,
    ];
    final fork = ConversationIndexProjection.documentId(branch.id, original.id);
    expect(await rows('conversation_chunks', 'message_id'), [fork]);
    if (hybrid) expect(await rows('conversation_vectors', 'document_id'), [fork]);
    expect((await store.open(branch.id, proofId)).bytes, utf8.encode('shared payload'));
    await restored.deleteSession(branch.id);
    await reopened.close();
    expect(await offline(config, 'cleanup --enforce'), contains('removed=1'));
    await rebuild(config);
    expect(await rows('conversation_chunks', 'message_id'), isEmpty);
    if (hybrid) expect(await rows('conversation_vectors', 'document_id'), isEmpty);
    expect(await observer.query('SELECT id FROM messages WHERE id=?', [original.id]), isEmpty);
    expect(await File(p.join(fixture.root.path, 'attachments', proofId)).exists(), false);
    expect(await review.values, containsAll(values));
    expect(await PostgresPublicationGraphStore(observer).publishedFact('approved-by-team'), fact);
  });

  test('withdraws then explicitly purges eligible evidence', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: hybrid);
    final config = settings(fixture);
    final db = await fixture.open(initialize: true, hybrid: hybrid);
    await seedCanonicalMemory(config.workspaceDir);
    final store = EvidenceStore(db);
    const source = 'slack:C0ENG';
    const target = EvidenceLocator(source, 'retention');
    const sibling = EvidenceLocator(source, 'sibling');
    final records = [
      for (final key in ['retention', 'sibling'])
        EvidenceRecordInput(
          externalId: key,
          body: 'needle$key',
          url: 'https://test.invalid/$key',
          author: 'Owner',
          createdAt: DateTime.utc(2026),
          domains: DomainLabels.parse(['eng'], field: 'domains'),
        ),
    ];
    await store.applyDrop(source: source, mode: EvidenceDropMode.append, records: records);
    final digest = await store.currentDigest(target);
    final fact = await publish(db, sibling.toString());
    final file = File(p.join(fixture.root.path, 'independent-copy'))..writeAsStringSync('needleretention');
    await db.close();
    final observer = await fixture.observe();
    Future<List<Object?>> bodies() async => [
      for (final row in await observer.query('SELECT body FROM evidence_records ORDER BY external_id')) row['body'],
    ];
    Future<void> check(List<String> ids) async {
      expect(
        (await observer.query('SELECT locator FROM evidence_chunks')).map((r) => r['locator']),
        unorderedEquals(ids),
      );
      if (hybrid) {
        expect(
          (await observer.query('SELECT document_id FROM evidence_vectors')).map((r) => r['document_id']),
          unorderedEquals(ids),
        );
      }
      expect((await EvidenceStore(observer).recordByLocator(sibling.toString()))!.body, 'needlesibling');
    }

    await rebuild(config);
    await check([target.toString(), sibling.toString()]);
    final command = 'evidence $target --expect $digest';
    expect(await offline(config, '$command --purge'), contains('exit=1'));
    expect(await offline(config, '$command --withdraw'), contains('Withdrawn'));
    expect(await EvidenceStore(observer).recordByLocator(target.toString()), isNull);
    await check([sibling.toString()]);
    await rebuild(config);
    expect(await offline(config, 'cleanup --enforce'), contains('withdrawn bodies=1'));
    expect(await bodies(), ['needleretention', 'needlesibling']);
    await check([sibling.toString()]);
    expect(await offline(config, 'evidence $target --expect stale --purge'), contains('exit=1'));
    expect(await offline(config, '$command --purge'), contains('Purged'));
    expect(await bodies(), ['', 'needlesibling']);
    expect(await offline(config, 'cleanup --enforce'), contains('purged=1'));
    await rebuild(config);
    await check([sibling.toString()]);
    expect(await file.readAsString(), 'needleretention');
    expect(await PostgresPublicationGraphStore(observer).publishedFact('approved-by-team'), fact);
    final writer = await fixture.open(hybrid: hybrid);
    final reads = <Map<String, Object?>>[];
    await EvidenceStore(RecordingDatabaseBackend(writer, onRows: reads.addAll)).purgeWithdrawn(target, digest!);
    expect(reads.where((row) => row.containsKey('body')), isEmpty);
    await writer.close();
  });
}
