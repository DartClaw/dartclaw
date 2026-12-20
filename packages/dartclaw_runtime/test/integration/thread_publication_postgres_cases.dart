import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/knowledge/publication_graph_store.dart';
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import 'thread_publication_fixture.dart';

void publicationPostgresCases() {
  const confirm = ThreadPublicationAction.confirm;

  test('recovers the exact thread publication after commit and repeat delivery', () async {
    await withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final fault = _CommitFault(backend)..after = true;
      final fixture = _fixture(fault);
      await fixture.start();
      await fixture.exchange('$sourceDecision $privateDiscussion');
      final preview = await fixture.preview();
      expect((await fixture.action(preview, confirm)).text, contains('outcome unavailable'));
      final facts = await backend.query('SELECT id, value, source, publication_witness FROM kg_facts');
      expect(facts, hasLength(1));
      final fact = facts.single;
      final factId = fact['id'];
      expect(fact['value'], sourceDecision);
      expect(fact['source'], 'Confirmed in the originating thread');
      expect(fact['publication_witness'], matches(RegExp(r'^[a-f0-9]{64}$')));
      expect(fact.values.join(' '), isNot(contains(privateDiscussion)));
      await fixture.close();

      final reopened = await _reopen(namespace);
      try {
        await PostgresSchemaGate.validateCurrent(reopened, databaseIdentity: reopened.databaseIdentity);
        fixture.graph = TemporalKnowledgeGraphService(reopened);
        fixture.transactions = PostgresPublicationGraphStore(reopened);
        await fixture.start();
        await fixture.exchange(correctedDecision);
        final unrelated = await fixture.graph.addFact(
          entity: publicationEntity,
          predicate: publicationPredicate,
          value: 'Unrelated later edit',
          validFrom: '2026-04-08',
          source: 'fixture',
        );
        final prior = fixture.posts.length;
        await Future.wait([
          fixture.click(preview, confirm, thread: fixture.thread),
          fixture.click(preview, confirm, thread: fixture.thread),
        ]);
        expect(
          fixture.posts.skip(prior).map((post) => post.text),
          List.filled(2, 'Published graph fact #$factId to eng.'),
        );
        expect(fixture.posts.skip(prior).map((post) => post.thread), everyElement(fixture.thread));
        final rows = await reopened.query('SELECT id, publication_witness FROM kg_facts ORDER BY id');
        expect(rows, [
          {'id': factId, 'publication_witness': fact['publication_witness']},
          {'id': unrelated, 'publication_witness': null},
        ]);
        final receipts = fixture.posts.length;
        fixture.manager.revokeGroup(fixture.type, fixture.group);
        await fixture.click(preview, confirm, thread: fixture.thread);
        expect(fixture.posts, hasLength(receipts));
        await fixture.close();
      } finally {
        await reopened.close();
      }
    });
  });

  test('rolls back a thread publication interrupted before the canonical commit', () async {
    await withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final fault = _CommitFault(backend)..before = true;
      final fixture = _fixture(fault);
      await fixture.start();
      await fixture.exchange(sourceDecision);
      final preview = await fixture.preview();
      expect((await fixture.action(preview, confirm)).text, contains('outcome unavailable'));
      expect(await backend.query('SELECT id FROM kg_facts'), isEmpty);
      await fixture.close();

      final reopened = await _reopen(namespace);
      try {
        fixture.graph = TemporalKnowledgeGraphService(reopened);
        fixture.transactions = PostgresPublicationGraphStore(reopened);
        await fixture.start();
        await fixture.exchange('Withdraw without a replacement');
        expect((await fixture.action(preview, confirm)).text, contains('could not proceed'));
        expect(await reopened.query('SELECT id FROM kg_facts'), isEmpty);
        fixture.harness.fact = correctedDecision;
        await fixture.exchange(correctedDecision);
        final current = await fixture.preview();
        await Future.wait([
          fixture.click(current, confirm, thread: fixture.thread),
          fixture.click(current, confirm, thread: fixture.thread),
        ]);
        final rows = await reopened.query('SELECT value, publication_witness FROM kg_facts');
        expect(
          rows.single,
          allOf(containsPair('value', correctedDecision), containsPair('publication_witness', isNotNull)),
        );
        await fixture.close();
      } finally {
        await reopened.close();
      }
    });
  });

  test('fences a thread publication when evidence or authority changes before commit', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final fault = _CommitFault(backend);
      final fixture = _fixture(fault);
      await fixture.start();
      await fixture.exchange(sourceDecision);
      final stale = await fixture.preview();
      final admission = fault.lookup = _Pause();
      final waiting = fixture.click(stale, confirm, thread: fixture.thread);
      await admission.entered.future.timeout(const Duration(seconds: 3));
      try {
        await fixture.exchange(correctedDecision);
      } finally {
        admission.release.complete();
      }
      await waiting;
      expect(fixture.posts.last.text, contains('could not proceed'));
      expect(await backend.query('SELECT id FROM kg_facts'), isEmpty);

      fixture.harness.fact = correctedDecision;
      final preview = await fixture.preview();
      final boundary = fault.seal = _Pause();
      final before = fixture.posts.length;
      final settling = fixture.click(preview, confirm, thread: fixture.thread);
      await boundary.entered.future.timeout(const Duration(seconds: 3));
      fixture.manager.revokeGroup(fixture.type, fixture.group);
      boundary.release.complete();
      await settling;
      expect(fixture.posts, hasLength(before));
      expect(await backend.query('SELECT id FROM kg_facts'), isEmpty);
      await fixture.close();
    });
  });
}

ThreadPublicationFixture _fixture(DatabaseBackend backend) => ThreadPublicationFixture(
  ChannelType.googlechat,
  TemporalKnowledgeGraphService(backend),
  transactions: PostgresPublicationGraphStore(backend),
);

Future<PostgresBackend> _reopen(String namespace) => PostgresBackend.open(
  dsn: Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!,
  poolSize: 2,
  namespace: namespace,
  credentialRef: 'DARTCLAW_TEST_POSTGRES_URL',
);

final class _CommitFault implements DatabaseBackend {
  new(this._backend);
  final DatabaseBackend _backend;
  bool before = false;
  bool after = false;
  _Pause? lookup;
  _Pause? seal;

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) async {
    final result = await _backend.transaction((tx) async {
      final value = await body(_CommitFault(tx)..seal = seal);
      if (before) throw StateError('interrupted before commit');
      return value;
    });
    if (after) throw StateError('interrupted after commit');
    return result;
  }

  @override
  Future<int> execute(String sql, [List<Object?> args = const []]) async {
    if (sql.startsWith('UPDATE kg_facts SET publication_witness')) await seal?.wait();
    return _backend.execute(sql, args);
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> args = const []]) async {
    if (sql.startsWith('SELECT id FROM kg_facts WHERE publication_witness')) {
      final pause = lookup;
      lookup = null;
      await pause?.wait();
    }
    return _backend.query(sql, args);
  }

  @override
  Future<DatabaseStatement> prepare(String sql) => _backend.prepare(sql);

  @override
  Future<void> close() => _backend.close();
}

final class _Pause {
  final entered = Completer<void>();
  final release = Completer<void>();

  Future<void> wait() async {
    entered.complete();
    await release.future;
  }
}
