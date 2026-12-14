@Tags(['integration'])
library;

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

import '../storage/failing_database_backend.dart';
import '../storage/postgres_live_support.dart';

void main() {
  test('drops change the lexical projection atomically and report only changed identities after commit', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      const source = 'git:dartclaw';
      const a = 'evidence:git%3Adartclaw:a';
      const b = 'evidence:git%3Adartclaw:b';
      final calls = <List<String>>[];
      final projectedAtCallback = <List<String>>[];
      final index = PostgresFtsIndex(backend, table: PostgresFtsTable.evidenceChunks, language: 'english');
      final store = EvidenceStore(
        backend,
        afterCommit: (ids) async {
          calls.add(ids.toList());
          projectedAtCallback.add((await index.fetch(ids, userId: 'shared')).map((doc) => doc.id).toList());
        },
      );
      final eng = DomainLabels.parse(['eng'], field: 'domains');
      final sales = DomainLabels.parse(['sales'], field: 'domains');
      final first = _record('a', body: 'release schedule', domains: eng);
      final steady = _record('b', body: 'steady record');
      await store.applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: [first, steady]);
      final bIdentity = await backend.query('SELECT id FROM evidence_chunks WHERE locator = ?', [b]);
      expect((await index.search('release', userId: 'shared')).map((hit) => hit.id), [a]);

      await store.applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: [steady]);
      expect(await index.search('release', userId: 'shared'), isEmpty);
      expect(await store.recordByLocator(a), isNull);

      final newText = _record('a', body: 'rollout schedule', domains: eng);
      await store.applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: [newText, steady]);
      expect((await index.search('rollout', userId: 'shared')).map((hit) => hit.id), [a]);
      expect(await index.search('release', userId: 'shared'), isEmpty);

      final relabelled = _record('a', body: newText.body, domains: sales);
      await store.applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: [relabelled, steady]);
      expect((await index.fetch([a], userId: 'shared')).single.labels, sales);
      expect(await index.searchScoped('rollout', userId: 'shared', anyLabelOf: eng), isEmpty);
      expect(await store.recordByLocator(a, anyLabelOf: eng), isNull);
      expect((await store.recordByLocator(a))!.body, 'rollout schedule');
      expect(await backend.query('SELECT id FROM evidence_chunks WHERE locator = ?', [b]), bIdentity);
      expect(calls, [
        [a, b],
        [a],
        [a],
        [a],
      ]);
      expect(projectedAtCallback, [
        [a, b],
        [],
        [a],
        [a],
      ]);

      final failing = FailingDatabaseBackend(backend, failAt: 2);
      final failedStore = EvidenceStore(failing, afterCommit: (ids) async => calls.add(ids.toList()));
      await expectLater(
        failedStore.applyDrop(
          source: source,
          mode: EvidenceDropMode.append,
          records: [_record('a', body: 'failed')],
        ),
        throwsStateError,
      );
      expect(failing.executeCount, 2);
      expect(calls, hasLength(4));
      expect((await store.recordByLocator(a))!.body, 'rollout schedule');
      expect((await index.fetch([a], userId: 'shared')).single.chunks, ['rollout schedule']);
    });
  });

  test('evidence locator reads require both liveness and allowed labels', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      const source = 'git:dartclaw';
      final store = EvidenceStore(backend);
      final inputs = [
        for (final label in ['eng', 'public', 'sales', 'tombstoned'])
          _record(label, domains: DomainLabels.parse([label == 'tombstoned' ? 'eng' : label], field: 'domains')),
        _record('unlabelled'),
      ];
      await store.applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: inputs);
      await store.applyDrop(
        source: source,
        mode: EvidenceDropMode.snapshot,
        records: [
          for (final input in inputs)
            if (input.externalId != 'tombstoned') input,
        ],
      );
      final allowed = DomainLabels.parse(['eng', 'public'], field: 'domains');
      Future<EvidenceRecord?> read(String id) =>
          store.recordByLocator(EvidenceLocator(source, id).toString(), anyLabelOf: allowed);
      expect((await read('eng'))?.author, 'Kim');
      expect((await read('public'))?.url, 'https://example.test/public');
      for (final id in ['sales', 'unlabelled', 'tombstoned', 'unknown']) {
        expect(await read(id), isNull, reason: id);
      }
      expect(await store.recordByLocator('evidence:invalid:extra:part'), isNull);
    });
  });

  test('snapshots insert, update, preserve, restore and tombstone only their own source', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final store = EvidenceStore(backend);
      await store.applyDrop(source: 'other', mode: EvidenceDropMode.snapshot, records: [_record('other')]);
      final first = await store.applyDrop(
        source: 'git:dartclaw',
        mode: EvidenceDropMode.snapshot,
        records: [_record('a'), _record('b'), _record('c'), _record('d')],
      );
      expect(_counts(first), [4, 0, 0, 0, 0]);
      await store.applyDrop(
        source: 'git:dartclaw',
        mode: EvidenceDropMode.snapshot,
        records: [_record('a'), _record('b'), _record('c')],
      );
      final previous = await _rows(backend, 'git:dartclaw');
      expect(previous['d']!['tombstoned_at'], isA<String>());

      final result = await store.applyDrop(
        source: 'git:dartclaw',
        mode: EvidenceDropMode.snapshot,
        records: [
          _record('a'),
          _record('b', body: 'new body'),
          _record('d'),
        ],
      );

      expect(_counts(result), [0, 1, 1, 1, 1]);
      final rows = await _rows(backend, 'git:dartclaw');
      expect(rows['a'], previous['a']);
      expect(rows['b']!['body'], 'new body');
      expect(rows['c']!['tombstoned_at'], isA<String>());
      expect(rows['d']!['tombstoned_at'], isNull);
      expect(rows['d']!['content_hash'], previous['d']!['content_hash']);

      final relabel = await store.applyDrop(
        source: 'git:dartclaw',
        mode: EvidenceDropMode.append,
        records: [
          _record('a', domains: DomainLabels.parse(['null'], field: 'domains')),
        ],
      );
      expect(_counts(relabel), [0, 1, 0, 0, 0]);
      final relabelled = (await _rows(backend, 'git:dartclaw'))['a']!;
      expect(relabelled['domains'], 'null');
      expect(relabelled['content_hash'], isNot(previous['a']!['content_hash']));

      final wipe = await store.applyDrop(source: 'git:dartclaw', mode: EvidenceDropMode.snapshot, records: []);
      expect(_counts(wipe), [0, 0, 0, 0, 3]);
      final wiped = await _rows(backend, 'git:dartclaw');
      expect(wiped.values.map((row) => row['tombstoned_at']), everyElement(isA<String>()));
      expect(wiped['c']!['tombstoned_at'], rows['c']!['tombstoned_at']);
      expect((await _rows(backend, 'other'))['other']!['tombstoned_at'], isNull);
    });
  });

  test('append inserts and restores without tombstoning other rows', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final store = EvidenceStore(backend);
      await store.applyDrop(
        source: 'slack:eng',
        mode: EvidenceDropMode.snapshot,
        records: [_record('a'), _record('b')],
      );
      await store.applyDrop(source: 'slack:eng', mode: EvidenceDropMode.snapshot, records: [_record('a')]);
      final before = await _rows(backend, 'slack:eng');
      expect(before['b']!['tombstoned_at'], isA<String>());

      final append = await store.applyDrop(
        source: 'slack:eng',
        mode: EvidenceDropMode.append,
        records: [_record('c'), _record('b')],
      );

      expect(_counts(append), [1, 0, 0, 1, 0]);
      final after = await _rows(backend, 'slack:eng');
      expect(after.keys, unorderedEquals(['a', 'b', 'c']));
      expect(after['a'], before['a']);
      expect(after.values.map((row) => row['tombstoned_at']), everyElement(isNull));
    });
  });

  test('a statement failure rolls back an earlier change in the same drop', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final store = EvidenceStore(backend);
      await store.applyDrop(source: 'source', mode: EvidenceDropMode.snapshot, records: [_record('a'), _record('b')]);
      final before = await _rows(backend, 'source');
      final failing = FailingDatabaseBackend(backend, failAt: 2);

      await expectLater(
        EvidenceStore(failing).applyDrop(
          source: 'source',
          mode: EvidenceDropMode.snapshot,
          records: [
            _record('a', body: 'changed'),
            _record('c'),
          ],
        ),
        throwsA(isA<StateError>()),
      );

      expect(failing.executeCount, 2);
      expect(await _rows(backend, 'source'), before);
    });
  });
}

EvidenceRecordInput _record(String id, {String body = 'original body', DomainLabels domains = DomainLabels.empty}) =>
    EvidenceRecordInput(
      externalId: id,
      body: body,
      url: 'https://example.test/$id',
      author: 'Kim',
      createdAt: DateTime.utc(2026, 11, 1),
      domains: domains,
    );

List<int> _counts(EvidenceDropResult result) => [
  result.inserted,
  result.updated,
  result.unchanged,
  result.restored,
  result.tombstoned,
];

Future<Map<String, Map<String, Object?>>> _rows(DatabaseBackend backend, String source) async {
  final rows = await backend.query(
    """
    SELECT external_id, body, array_to_string(domains, ',') AS domains, content_hash, tombstoned_at, xmin::text AS version
    FROM evidence_records WHERE source = ?
    """,
    [source],
  );
  return {for (final row in rows) row['external_id']! as String: row};
}
