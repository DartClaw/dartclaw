@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

import '../storage/postgres_live_support.dart';

void main() {
  test('stores the largest admitted evidence locator', () async {
    await _withVectors((backend, _) async {
      final input = EvidenceDrop.parse(
        '{"source":"s","mode":"append"}\n{"external_id":"${'界' * 226}xxx","body":"Proof","url":"https://example.test","author":"Kim","created_at":"2026-02-01T10:00:00Z"}',
      );
      await EvidenceStore(backend).applyDrop(source: input.source, mode: input.mode, records: input.records);
      final id = EvidenceLocator(input.source, input.records.single.externalId).toString();
      expect(id, hasLength(2048));
      final index = PostgresVectorIndex(backend, table: VectorTable.evidenceChunks);
      final chunk = (await backend.query('SELECT text FROM evidence_chunks')).single['text']! as String;
      await index.upsert([
        VectorRecord(
          documentId: id,
          chunkIndex: 0,
          contentHash: _digest(chunk),
          modelFingerprint: 'b' * 64,
          vector: [1, 0],
        ),
      ], userId: 'shared');
      expect((await index.list(userId: 'shared')).single.documentId, id);
    });
  });

  test('retires more vectors than one statement can bind', () async {
    await _withVectors((backend, _) async {
      final index = PostgresVectorIndex(backend, table: VectorTable.evidenceChunks);
      await _storeVector(backend, 'evidence_vectors', 'old', 32768, hash: 'superseded');
      await _storeVector(backend, 'evidence_vectors', 'kept', 1, hash: 'superseded');
      await _indexChunks(backend, PostgresFtsTable.evidenceChunks, {'new': 1}, userId: 'shared');

      await index.upsert(
        [
          _record('new', 0, const [1, 0]),
        ],
        retire: {
          for (var chunk = 0; chunk <= 32768; chunk++) VectorIdentity(documentId: 'old', chunkIndex: chunk),
          VectorIdentity(documentId: 'kept', chunkIndex: 0),
        },
        userId: 'shared',
      );

      expect([for (final entry in await index.list(userId: 'shared')) entry.documentId], ['kept', 'new']);
    });
  });

  test('evidence vector ranks only current chunks with overlapping labels', () async {
    await _withVectors((backend, _) async {
      final lexical = PostgresFtsIndex(backend, table: PostgresFtsTable.evidenceChunks, language: 'english');
      final index = PostgresVectorIndex(backend, table: VectorTable.evidenceChunks);
      final labels = <String, List<String>>{
        for (var i = 1; i <= 30; i++) 'sales-$i': ['sales'],
        'eng-a': ['eng'],
        'eng-b': ['eng'],
        'eng-c': ['eng'],
        'eng-d': ['eng'],
        'mixed': ['eng', 'sales'],
        'public': ['public'],
        'unlabelled': [],
        'removed': ['eng'],
      };
      await lexical.upsert([
        for (final entry in labels.entries)
          SearchDocument(
            id: entry.key,
            chunks: ['relevant'],
            timestamp: DateTime.utc(2026),
            metadata: const {'url': 'https://example.com/release', 'author': 'Kim'},
            labels: DomainLabels.parse(entry.value, field: 'domains'),
          ),
      ], userId: 'shared');
      await index.upsert([
        for (final id in labels.keys)
          VectorRecord(
            documentId: id,
            chunkIndex: 0,
            contentHash: _digest('relevant'),
            modelFingerprint: 'model',
            vector: id.startsWith('sales-') || id == 'removed' ? [1, 0] : [1, 0.5],
          ),
      ], userId: 'shared');
      await lexical.delete(['removed'], userId: 'shared');

      Future<List<String>> ranked(DomainLabels? domains) async => [
        for (final hit in await index.search(
          [1, 0],
          userId: 'shared',
          modelFingerprint: 'model',
          anyLabelOf: domains,
          limit: 5,
        ))
          hit.documentId,
      ];
      final allowed = DomainLabels.parse(['eng', 'public'], field: 'domains');
      expect(await ranked(allowed), ['eng-a', 'eng-b', 'eng-c', 'eng-d', 'mixed']);
      expect(await ranked(DomainLabels.parse(['public'], field: 'domains')), ['public']);
      expect(await ranked(null), ['sales-1', 'sales-10', 'sales-11', 'sales-12', 'sales-13']);
      final memory = PostgresVectorIndex(backend, table: VectorTable.memoryChunks);
      await expectLater(
        memory.search([1, 0], userId: 'shared', modelFingerprint: 'model', anyLabelOf: allowed),
        throwsArgumentError,
      );
    });
  });

  test('counts the current chunks without an exact vector', () async {
    await _withVectors((backend, _) async {
      final lexical = PostgresFtsIndex(backend, table: PostgresFtsTable.memoryChunks, language: 'english');
      final index = PostgresVectorIndex(backend, table: VectorTable.memoryChunks);
      final texts = {
        'current': ['första', 'second'],
        'edited': ['new text'],
        'other-model': ['text'],
        'absent': ['text'],
      };
      for (final owner in ['owner', 'other']) {
        await lexical.upsert([
          for (final MapEntry(key: id, value: chunks) in texts.entries)
            SearchDocument(
              id: id,
              chunks: chunks,
              timestamp: DateTime.utc(2026),
              metadata: {'source': 'legacy', 'role': id, 'provenance': 'test'},
            ),
        ], userId: owner);
      }
      VectorRecord vector(String id, int chunk, String text, {String model = 'model'}) => VectorRecord(
        documentId: id,
        chunkIndex: chunk,
        contentHash: _digest(text),
        modelFingerprint: model,
        vector: const [1, 0],
      );
      Future<int> missing([Set<String>? roles]) => index.missingCount(
        userId: 'owner',
        modelFingerprint: 'model',
        scope: roles == null ? null : FullTextSearchScope(metadataKey: 'role', acceptedValues: roles),
      );
      expect(await missing(), 5);
      await index.upsert([
        vector('current', 0, 'första'),
        vector('current', 1, 'second'),
        vector('other-model', 0, 'text', model: 'earlier'),
      ], userId: 'owner');
      await _storeVector(backend, 'memory_vectors', 'edited', 0, hash: _digest('old text'), userId: 'owner');
      await _storeVector(backend, 'memory_vectors', 'removed', 0, hash: _digest('text'), userId: 'owner');
      expect(await missing(), 3);
      expect(await missing({'current'}), 0);
      expect(await missing({'edited', 'current'}), 1);
      expect(await missing({}), 0);

      // Only a chunk that still holds the embedded text accepts its vector.
      final stored = await index.list(userId: 'owner');
      for (final stale in [vector('edited', 0, 'old text'), vector('removed', 0, 'text')]) {
        await expectLater(index.upsert([stale], userId: 'owner'), throwsStateError);
      }
      expect(await index.list(userId: 'owner'), hasLength(stored.length));
    });
  });

  test('real pgvector isolates owner, corpus, fingerprint, and dimension', () async {
    await _withVectors((backend, namespace) async {
      final path = (await backend.query(
        "SELECT current_schema() AS app_schema, current_setting('search_path') AS search_path",
      )).single;
      expect(path, {'app_schema': namespace, 'search_path': namespace});

      final postgresMemory = PostgresVectorIndex(backend, table: VectorTable.memoryChunks);
      final postgresConversation = PostgresVectorIndex(backend, table: VectorTable.conversationChunks);
      final records = [
        _record('tie-a', 1, const [1, 0]),
        _record('tie-b', 0, const [1, 0]),
        _record('tie-a', 0, const [1, 0]),
        _record('roundtrip', 0, const [0.1, -0.2]),
        _record('orthogonal', 0, const [0, 1]),
        _record('negative', 0, const [-1, 0]),
        _record('zero', 0, const [0, 0]),
        _record('wrong-fingerprint', 0, const [1, 0], fingerprint: 'other-model'),
        _record('wrong-dimension', 0, const [1, 0, 0]),
      ];
      await _indexChunks(backend, PostgresFtsTable.memoryChunks, {
        for (final record in records) record.documentId: record.documentId == 'tie-a' ? 2 : 1,
      });
      await _indexChunks(backend, PostgresFtsTable.memoryChunks, {'other-owner': 1}, userId: 'other');
      await _indexChunks(backend, PostgresFtsTable.conversationChunks, {'other-corpus': 1});
      await postgresMemory.upsert(records, userId: 'owner');
      await postgresMemory.upsert([
        _record('other-owner', 0, const [1, 0]),
      ], userId: 'other');
      await postgresConversation.upsert([
        _record('other-corpus', 0, const [1, 0]),
      ], userId: 'owner');

      final listed = await postgresMemory.list(userId: 'owner');
      expect(listed, hasLength(records.length));
      final scoped = await postgresMemory.list(userId: 'owner', documentIds: {'tie-a', 'missing'});
      expect(scoped.map((record) => record.contentHash), [_digest('tie-a chunk 0'), _digest('tie-a chunk 1')]);
      expect(await postgresMemory.list(userId: 'owner', documentIds: {}), isEmpty);
      final roundTrip = listed.singleWhere((record) => record.documentId == 'roundtrip');
      _expectVectorClose(roundTrip.vector, Float32List.fromList(const [0.1, -0.2]));
      expect((await postgresMemory.list(userId: 'other')).single.documentId, 'other-owner');
      expect((await postgresConversation.list(userId: 'owner')).single.documentId, 'other-corpus');

      final postgresMatches = await postgresMemory.search(const [1, 0], userId: 'owner', modelFingerprint: 'model');
      expect(_matchIdentities(postgresMatches), [
        'tie-a:0',
        'tie-a:1',
        'tie-b:0',
        'roundtrip:0',
        'orthogonal:0',
        'negative:0',
      ]);
      expect(
        _matchIdentities(
          await postgresMemory.search(const [1, 0], userId: 'owner', modelFingerprint: 'model', limit: 2),
        ),
        ['tie-a:0', 'tie-a:1'],
      );
      expect(await postgresMemory.search(const [0, 0], userId: 'owner', modelFingerprint: 'model'), isEmpty);
    });
  });

  test('real PostgreSQL rolls back failed upsert and complete replacement', () async {
    await _withVectors((backend, _) async {
      final memory = PostgresVectorIndex(backend, table: VectorTable.memoryChunks);
      final conversation = PostgresVectorIndex(backend, table: VectorTable.conversationChunks);
      await _indexChunks(backend, PostgresFtsTable.memoryChunks, {'prior': 1, 'new': 1, 'replacement': 1});
      await _indexChunks(backend, PostgresFtsTable.memoryChunks, {'other-owner': 1}, userId: 'other');
      await _indexChunks(backend, PostgresFtsTable.conversationChunks, {'other-corpus': 1});
      await memory.upsert([
        _record('prior', 0, const [1, 0]),
      ], userId: 'owner');
      await memory.upsert([
        _record('other-owner', 0, const [0, 1]),
      ], userId: 'other');
      await conversation.upsert([
        _record('other-corpus', 0, const [-1, 0]),
      ], userId: 'owner');
      final before = await _storedRows(backend);

      final upsertBackend = FailingVectorMutationBackend(backend, failAt: 2);
      final failingUpsert = PostgresVectorIndex(upsertBackend, table: VectorTable.memoryChunks);
      await expectLater(
        failingUpsert.upsert(
          [
            _record('new', 0, const [0.5, 0.5]),
          ],
          userId: 'owner',
          retire: {VectorIdentity(documentId: 'prior', chunkIndex: 0)},
        ),
        throwsStateError,
      );
      expect(upsertBackend.mutationOutsideTransaction, isFalse);
      expect(await _storedRows(backend), before);

      final replaceBackend = FailingVectorMutationBackend(backend, failAt: 2);
      final failingReplace = PostgresVectorIndex(replaceBackend, table: VectorTable.memoryChunks);
      await expectLater(
        failingReplace.replaceAll([
          _record('replacement', 0, const [0.25, 0.75]),
        ], userId: 'owner'),
        throwsStateError,
      );
      expect(replaceBackend.mutationOutsideTransaction, isFalse);
      expect(await _storedRows(backend), before);
    });
  });
}

Future<void> _withVectors(Future<void> Function(PostgresBackend backend, String namespace) body) =>
    withPostgresBackend(body, hybrid: true);

String _digest(String text) => sha256.convert(utf8.encode(text)).toString();

/// Stores the current chunks that [_record] embeds, by document and chunk count.
Future<void> _indexChunks(
  PostgresBackend backend,
  PostgresFtsTable table,
  Map<String, int> chunks, {
  String userId = 'owner',
}) => PostgresFtsIndex(backend, table: table, language: 'english').upsert([
  for (final MapEntry(key: id, value: count) in chunks.entries)
    SearchDocument(
      id: id,
      chunks: [for (var chunk = 0; chunk < count; chunk++) '$id chunk $chunk'],
      timestamp: DateTime.utc(2026),
      metadata: {
        PostgresFtsTable.memoryChunks: const {'source': 'fixture', 'role': 'topic', 'provenance': 'test'},
        PostgresFtsTable.conversationChunks: const {'session_id': 'session', 'role': 'user'},
        PostgresFtsTable.evidenceChunks: const {'url': 'https://example.com/release', 'author': 'Kim'},
      }[table]!,
    ),
], userId: userId);

/// Leaves a row behind the current chunks, as an interrupted synchronization does.
Future<void> _storeVector(
  PostgresBackend backend,
  String table,
  String documentId,
  int chunkIndex, {
  required String hash,
  String userId = 'shared',
}) => backend.execute(
  '''INSERT INTO $table (user_id, document_id, chunk_index, content_hash, model_fingerprint, dimension, embedding)
     VALUES (?, ?, ?, ?, 'model', 2, '[1,0]'::public.vector)''',
  [userId, documentId, chunkIndex, hash],
);

VectorRecord _record(String documentId, int chunkIndex, List<double> vector, {String fingerprint = 'model'}) =>
    VectorRecord(
      documentId: documentId,
      chunkIndex: chunkIndex,
      contentHash: _digest('$documentId chunk $chunkIndex'),
      modelFingerprint: fingerprint,
      vector: vector,
    );

List<String> _matchIdentities(List<VectorMatch> matches) => [
  for (final match in matches) '${match.documentId}:${match.chunkIndex}',
];

void _expectVectorClose(List<double> actual, List<double> expected) {
  expect(actual, hasLength(expected.length));
  for (var index = 0; index < expected.length; index++) {
    expect(actual[index], closeTo(expected[index], 1e-6));
  }
}

Future<List<Map<String, Object?>>> _storedRows(PostgresBackend backend) => backend.query('''
      SELECT 'memory' AS corpus, user_id, document_id, chunk_index,
             content_hash, model_fingerprint, dimension,
             CAST(embedding AS text) AS embedding
      FROM memory_vectors
      UNION ALL
      SELECT 'conversation', user_id, document_id, chunk_index,
             content_hash, model_fingerprint, dimension,
             CAST(embedding AS text)
      FROM conversation_vectors
      ORDER BY corpus, user_id, document_id, chunk_index
    ''');
