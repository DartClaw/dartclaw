@Tags(['integration'])
library;

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

import '../storage/postgres_live_support.dart';

void main() {
  test('fact reads select overlapping domain labels without changing fact JSON', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final graph = TemporalKnowledgeGraphService(backend);
      const date = '2026-01-01T00:00:00.000Z';
      final ids = <String, int>{};
      for (final (value, labels) in [
        ('engineering', ['eng']),
        ('sales', ['sales']),
        ('unlabelled', <String>[]),
      ]) {
        ids[value] = await graph.addFact(
          entity: 'release',
          predicate: 'status',
          value: value,
          validFrom: date,
          source: 'test',
          domains: DomainLabels.parse(labels, field: 'domains'),
        );
      }
      for (final (labels, newestFirst, oldestFirst) in <(List<String>?, List<String>, List<String>)>[
        (['eng', 'public'], ['engineering'], ['engineering']),
        (null, ['unlabelled', 'sales', 'engineering'], ['engineering', 'sales', 'unlabelled']),
        (['public'], [], []),
        ([], [], []),
      ]) {
        final scope = labels == null ? null : DomainLabels.parse(labels, field: 'domains');
        final query = await graph.query(entity: 'release', anyLabelOf: scope);
        final timeline = await graph.timeline(entity: 'release', anyLabelOf: scope);
        final conflicts = await graph.contradictions(
          entity: 'release',
          predicate: 'status',
          value: 'unknown',
          anyLabelOf: scope,
        );
        expect(query.map((fact) => fact.value), newestFirst);
        expect(timeline.map((fact) => fact.value), oldestFirst);
        expect(conflicts.map((conflict) => conflict.existing.value), newestFirst);
        for (final fact in [...query, ...timeline, ...conflicts.map((conflict) => conflict.existing)]) {
          expect(fact.toJson(), {
            'id': ids[fact.value],
            'entity': 'release',
            'predicate': 'status',
            'value': fact.value,
            'valid_from': date,
            'source': 'test',
          });
        }
      }
      final engineering = DomainLabels.parse(['eng', 'public'], field: 'domains');
      expect((await graph.factById(ids['engineering']!, anyLabelOf: engineering))?.value, 'engineering');
      expect(await graph.factById(ids['sales']!, anyLabelOf: engineering), isNull);
      expect(await graph.factById(ids['unlabelled']!, anyLabelOf: engineering), isNull);
      expect((await graph.factById(ids['engineering']!))!.domains.values, ['eng']);
      expect((await graph.factById(ids['sales']!))!.domains.values, ['sales']);
      expect((await graph.factById(ids['unlabelled']!))!.domains.values, isEmpty);
    });
  });

  test('fact existence reveals only facts that overlap the selected label set', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final graph = TemporalKnowledgeGraphService(backend);
      final scope = DomainLabels.parse(['eng', 'public'], field: 'domains');
      for (final (value, labels, visible) in [
        ('eng', ['eng'], true),
        ('public', ['public'], true),
        ('sales', ['sales'], false),
        ('unlabelled', <String>[], false),
      ]) {
        final id = await graph.addFact(
          entity: 'release',
          predicate: 'status',
          value: value,
          validFrom: '2026-01-01',
          source: 'test',
          domains: DomainLabels.parse(labels, field: 'domains'),
        );
        expect(await graph.factExists(id, anyLabelOf: scope), visible, reason: value);
        expect(await graph.factExists(id), isTrue, reason: value);
      }
      expect(await graph.factExists(99999, anyLabelOf: scope), isFalse);
    });
  });

  test('the valid null label stays a string in stored facts and overlap queries', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final graph = TemporalKnowledgeGraphService(backend);
      final labels = DomainLabels.parse(['null'], field: 'domains');
      final id = await graph.addFact(
        entity: 'release',
        predicate: 'status',
        value: 'active',
        validFrom: '2026-01-01',
        source: 'test',
        domains: labels,
      );

      expect((await graph.factById(id))!.domains.values, ['null']);
      expect((await graph.query(entity: 'release', anyLabelOf: labels)).map((fact) => fact.id), [id]);
    });
  });

  test('Swedish fact search returns regular inflections in fact order', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final kg = TemporalKnowledgeGraphService(backend, factSearch: const PostgresFactSearch('swedish'));
      final ids = <int>[];
      for (final fixture in [
        ('b dog', 'hunden springer snabbt'),
        ('a child', 'springande barn'),
        ('c dog', 'hunden sprang hem'),
        ('d cat', 'katten sover'),
      ]) {
        ids.add(await _add(kg, fixture.$1, fixture.$2));
      }
      final facts = await kg.allFacts(search: 'springa');
      expect(facts.map((fact) => fact.id), [ids[1], ids[0]]);
      expect(facts.map((fact) => fact.value), ['springande barn', 'hunden springer snabbt']);
      expect((await kg.allFacts(search: 'springa', limit: 1)).map((fact) => fact.id), [ids[1]]);
      expect(await kg.allFacts(search: 'springa', limit: 0), isEmpty);
    });
  });

  test('language change applies to the first fact query without stored vectors', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final english = TemporalKnowledgeGraphService(backend, factSearch: const PostgresFactSearch('english'));
      final id = await _add(english, 'dog', 'hunden springer snabbt');
      expect(await english.allFacts(search: 'springa'), isEmpty);

      final swedish = TemporalKnowledgeGraphService(backend, factSearch: const PostgresFactSearch('swedish'));
      expect((await swedish.allFacts(search: 'springa')).map((fact) => fact.id), [id]);
      expect(await swedish.factById(id), isA<KnowledgeFact>());
      final vectors = await backend.query('''
        SELECT column_name FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = 'kg_facts' AND udt_name = 'tsvector'
      ''');
      expect(vectors, isEmpty);
      final indexes = await backend.query('''
        SELECT indexname FROM pg_indexes
        WHERE schemaname = current_schema() AND tablename = 'kg_facts' ORDER BY indexname
      ''');
      expect(indexes.map((row) => row['indexname']), ['kg_facts_lookup', 'kg_facts_pkey']);
    });
  });

  test('fact search preserves blank queries, temporal limits and invalidated history', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final kg = TemporalKnowledgeGraphService(backend, factSearch: const PostgresFactSearch('swedish'));
      final future = await _add(kg, 'a future', 'springande barn', from: '2026-03-01');
      final current = await _add(kg, 'b current', 'hunden springer snabbt');
      final old = await _add(kg, 'c old', 'hunden springer hem');
      await kg.invalidate(id: old, invalidatedAt: '2026-02-01', reason: 'superseded');

      for (final search in <String?>[null, '', ' \t\n ']) {
        expect((await kg.allFacts(search: search)).map((fact) => fact.id), [future, current, old]);
      }
      expect((await kg.allFacts(search: 'springa')).map((fact) => fact.id), [future, current, old]);
      expect((await kg.allFacts(search: 'springa', asOf: '2026-01-20')).map((fact) => fact.id), [current, old]);
      expect((await kg.allFacts(search: 'springa', asOf: '2026-02-20', limit: 1)).map((fact) => fact.id), [current]);
      expect((await kg.allFacts(search: 'springa', asOf: '2026-03-20')).map((fact) => fact.id), [future, current]);
      expect((await kg.factById(old))!.invalidationReason, 'superseded');
    });
  });
}

Future<int> _add(TemporalKnowledgeGraphService kg, String entity, String value, {String from = '2026-01-01'}) =>
    kg.addFact(entity: entity, predicate: 'activity', value: value, validFrom: from, source: 'wiki/activities.md');
