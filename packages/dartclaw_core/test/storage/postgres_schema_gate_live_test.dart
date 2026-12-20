@Tags(['integration'])
library;

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

import 'failing_database_backend.dart';
import 'postgres_live_support.dart';

void main() {
  test('fresh bootstrap is exact and current reopen is read-only', () async {
    await withPostgresBackend((backend, _) async {
      final recording = FailingDatabaseBackend(backend, failAt: 1000);
      await PostgresSchemaGate.prepare(recording, databaseIdentity: backend.databaseIdentity);
      expect(recording.executeCount, greaterThan(20));

      final tables = await backend.query('''
        SELECT table_name FROM information_schema.tables
        WHERE table_schema = current_schema()
      ''');
      final names = tables.map((row) => row['table_name']).toSet();
      for (final table in [...SchemaIdentity.tasks.tables, ...SchemaIdentity.search.tables]) {
        expect(names, contains(table.name));
      }
      expect((await backend.query('SELECT id, epoch FROM dartclaw_schema')).single, {'id': 1, 'epoch': 1});
      expect(await backend.query('SELECT source, external_id FROM evidence_records'), isEmpty);
      expect(await backend.query('SELECT id FROM evidence_chunks'), isEmpty);
      final evidenceIndexes = await backend.query("""
        SELECT indexname, indexdef FROM pg_indexes
        WHERE schemaname = current_schema() AND tablename = 'evidence_records'
      """);
      expect(evidenceIndexes.single['indexname'], 'evidence_records_pkey');
      expect(evidenceIndexes.single['indexdef'], contains('(source, external_id)'));
      final origin = await backend.query('''
        SELECT data_type, is_nullable FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = 'workflow_runs' AND column_name = 'origin_json'
      ''');
      expect(origin.single, {'data_type': 'text', 'is_nullable': 'YES'});
      final domains = await backend.query('''
        SELECT data_type, udt_name, is_nullable, column_default FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = 'kg_facts' AND column_name = 'domains'
      ''');
      expect(domains.single, {
        'data_type': 'ARRAY',
        'udt_name': '_text',
        'is_nullable': 'NO',
        'column_default': "'{}'::text[]",
      });
      for (final table in ['memory_chunks', 'conversation_chunks']) {
        final vector = await backend.query('''
        SELECT column_name, data_type, is_nullable FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = '$table' AND column_name = 'content_tsv'
      ''');
        expect(vector.single, {'column_name': 'content_tsv', 'data_type': 'tsvector', 'is_nullable': 'NO'});
        final gin = await backend.query('''
        SELECT indexdef FROM pg_indexes
        WHERE schemaname = current_schema() AND indexname = '${table}_content_tsv_idx'
      ''');
        expect(gin.single['indexdef'], contains('USING gin (content_tsv)'));
      }
      expect(
        await backend.query('''
        SELECT column_name FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = 'kg_facts' AND data_type = 'tsvector'
      '''),
        isEmpty,
      );
      final kgIndexes = await backend.query('''
        SELECT indexname FROM pg_indexes
        WHERE schemaname = current_schema() AND tablename = 'kg_facts' ORDER BY indexname
      ''');
      expect(kgIndexes.map((row) => row['indexname']), ['kg_facts_lookup', 'kg_facts_pkey']);

      final refusingWrites = FailingDatabaseBackend(backend, failAt: 1);
      await PostgresSchemaGate.prepare(refusingWrites, databaseIdentity: backend.databaseIdentity);
      expect(refusingWrites.executeCount, 0);
    });
  });

  for (final (defect, replacement) in [
    ('missing', null),
    ('unvalidated', 'tasks(id) ON DELETE CASCADE NOT VALID'),
    ('misdirected', 'agent_executions(id) ON DELETE CASCADE'),
    ('wrong delete rule', 'tasks(id) ON DELETE RESTRICT'),
  ]) {
    test('prepare and reopen reject a $defect task artifact foreign key', () async {
      await withPostgresBackend((backend, _) async {
        final identity = backend.databaseIdentity;
        await PostgresSchemaGate.prepare(backend, databaseIdentity: identity);
        const constraint = 'task_artifacts_task_id_fkey';
        await backend.execute('ALTER TABLE task_artifacts DROP CONSTRAINT $constraint');
        if (replacement != null) {
          await backend.execute(
            'ALTER TABLE task_artifacts ADD CONSTRAINT $constraint FOREIGN KEY (task_id) REFERENCES $replacement',
          );
        }
        for (final check in [PostgresSchemaGate.prepare, PostgresSchemaGate.validateCurrent]) {
          await expectLater(
            check(backend, databaseIdentity: identity),
            throwsA(
              isA<SchemaIncompatibleException>().having(
                (e) => e.differences,
                'differences',
                contains('missing or mismatched foreign key task_artifacts.task_id'),
              ),
            ),
          );
        }
      });
    });
  }

  test('every bootstrap prefix rolls back to an object-free catalog', () async {
    var statementCount = 0;
    await withPostgresBackend((backend, _) async {
      final recording = FailingDatabaseBackend(backend, failAt: 1000);
      await PostgresSchemaGate.prepare(recording, databaseIdentity: backend.databaseIdentity);
      statementCount = recording.executeCount;
    });
    for (var failAt = 1; failAt <= statementCount; failAt++) {
      await withPostgresBackend((backend, _) async {
        final failing = FailingDatabaseBackend(backend, failAt: failAt);
        await expectLater(
          () => PostgresSchemaGate.prepare(failing, databaseIdentity: backend.databaseIdentity),
          throwsA(isA<StateError>()),
        );
        expect(await _fullCatalog(backend), isEmpty, reason: 'failure at statement $failAt');
        failing.disableFailure();
        await PostgresSchemaGate.prepare(failing, databaseIdentity: backend.databaseIdentity);
      });
    }
  });

  test('missing or incompatible memory vector objects refuse without repair', () async {
    for (final statements in [
      ['ALTER TABLE memory_chunks DROP COLUMN content_tsv CASCADE'],
      ['ALTER TABLE memory_chunks ALTER COLUMN content_tsv DROP NOT NULL'],
      ['DROP INDEX memory_chunks_content_tsv_idx'],
      [
        'DROP INDEX memory_chunks_content_tsv_idx',
        'CREATE INDEX memory_chunks_content_tsv_idx ON memory_chunks (content_tsv)',
      ],
      [
        'DROP INDEX memory_chunks_content_tsv_idx',
        "CREATE INDEX memory_chunks_content_tsv_idx ON memory_chunks USING gin (content_tsv) WHERE user_id = 'owner'",
      ],
    ]) {
      await withPostgresBackend((backend, _) async {
        await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
        for (final sql in statements) {
          await backend.execute(sql);
        }
        final before = await _searchCatalog(backend);
        expect(await _refusal(backend), isA<SchemaIncompatibleException>());
        expect(await _searchCatalog(backend), before);
      });
    }
  });

  test('missing conversation GIN index refuses without repair', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      await backend.execute('DROP INDEX conversation_chunks_content_tsv_idx');
      final before = await _searchCatalog(backend);
      final error = await _refusal(backend);
      expect(error.differences, contains('missing or mismatched index conversation_chunks_content_tsv_idx'));
      expect(await _searchCatalog(backend), before);
    });
  });

  test('incompatible marker and structure refuse without mutation', () async {
    await withPostgresBackend((backend, _) async {
      await backend.execute('CREATE TABLE tasks (id text PRIMARY KEY)');
      final before = await _catalog(backend);
      final error = await _refusal(backend);
      expect(error.foundEpoch, 'absent');
      expect(error.differences, contains('missing table agent_executions'));
      expect('$error', contains(backend.databaseIdentity));
      expect(await _catalog(backend), before);
    });

    for (final marker in <String>[
      'CREATE TABLE dartclaw_schema (id bigint PRIMARY KEY, epoch bigint NOT NULL)',
      'CREATE TABLE dartclaw_schema (id bigint PRIMARY KEY, epoch text NOT NULL)',
    ]) {
      await withPostgresBackend((backend, _) async {
        await backend.execute(marker);
        await backend.execute("INSERT INTO dartclaw_schema (id, epoch) VALUES (1, '0')");
        expect(await _refusal(backend), isA<SchemaIncompatibleException>());
      });
    }
  });

  test('unrelated non-empty namespace refuses without mutation', () async {
    await withPostgresBackend((backend, _) async {
      await backend.execute('CREATE TABLE unrelated_table (id bigint PRIMARY KEY)');
      final before = await _catalog(backend);
      final error = await _refusal(backend);
      expect(error.foundEpoch, 'absent');
      expect(error.differences, contains('missing table tasks'));
      expect(await _catalog(backend), before);
    });
  });

  test('a current database missing an evidence record column refuses without changing the catalog', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      await backend.execute('ALTER TABLE evidence_records DROP COLUMN author');
      final before = await _fullCatalog(backend);

      final error = await _refusal(backend);

      expect(error.differences, ['missing column evidence_records.author']);
      expect(await _fullCatalog(backend), before);
    });
  });

  group('released 0.30 schema transition', () {
    test('adds audited fire details once and preserves existing tasks, facts and scheduled runs', () async {
      await withPostgresBackend((backend, _) async {
        await _prepareReleasedStore(backend);
        final rowsBefore = await _unlabelledFactRows(backend);
        expect(rowsBefore, hasLength(2));
        final tasksBefore = await backend.query('SELECT * FROM tasks ORDER BY id');
        final factoryRowsBefore = await _factoryRows(backend);
        final evidenceBefore = await backend.query('SELECT * FROM evidence_records');
        expect(factoryRowsBefore.values.map((rows) => rows.length), everyElement(1));
        final memoryBefore = await backend.query('SELECT id, text, content_tsv::text FROM memory_chunks ORDER BY id');
        final conversationBefore = await backend.query(
          'SELECT id, text, content_tsv::text FROM conversation_chunks ORDER BY id',
        );
        expect(memoryBefore, hasLength(1));
        expect(conversationBefore, hasLength(1));
        expect(tasksBefore, hasLength(1));
        final marker = await backend.query('SELECT id, epoch FROM dartclaw_schema');

        await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);

        expect(await backend.query('SELECT id, epoch FROM dartclaw_schema'), marker);
        expect(await _unlabelledFactRows(backend), rowsBefore);
        expect(await backend.query('SELECT * FROM tasks ORDER BY id'), tasksBefore);
        final factoryAfter = await _factoryRows(backend);
        expect(factoryAfter, factoryRowsBefore);
        expect(await backend.query('SELECT details FROM prompt_job_runs'), [
          {'details': null},
        ]);
        expect(await backend.query('SELECT publication_witness FROM kg_facts ORDER BY id'), [
          {'publication_witness': null},
          {'publication_witness': null},
        ]);
        expect(await backend.query('SELECT * FROM evidence_records'), evidenceBefore);
        expect(await backend.query('SELECT id, text, content_tsv::text FROM memory_chunks ORDER BY id'), memoryBefore);
        expect(
          await backend.query('SELECT id, text, content_tsv::text FROM conversation_chunks ORDER BY id'),
          conversationBefore,
        );
        expect(await backend.query('SELECT source, external_id FROM evidence_records'), isEmpty);
        expect(await backend.query('SELECT id FROM evidence_chunks'), isEmpty);
        expect(await backend.query("SELECT id FROM kg_facts WHERE domains <> '{}'::text[]"), isEmpty);

        final repeat = FailingDatabaseBackend(backend, failAt: 1);
        await PostgresSchemaGate.prepare(repeat, databaseIdentity: backend.databaseIdentity);
        expect(repeat.executeCount, 0);
        await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: backend.databaseIdentity);
      });
    });

    test('every other shape refuses and leaves the catalog unchanged', () async {
      const invalidMarkers = {'absent marker', 'empty marker', 'non-1 marker', 'duplicated marker', 'malformed marker'};
      final refusedShapes = <String, List<String>>{
        'released 0.28.1': _dropFactoryTables,
        'released 0.29': [
          'DROP TABLE evidence_chunks',
          'DROP TABLE evidence_records',
          'ALTER TABLE kg_facts DROP COLUMN domains',
        ],
        'released 0.27': [..._dropFactoryTables, 'ALTER TABLE workflow_runs DROP COLUMN origin_json'],
        'legacy plus another missing column': ['ALTER TABLE workflow_runs DROP COLUMN workflow_worktree_json'],
        'legacy plus another missing table': ['DROP TABLE kg_facts'],
        'legacy with a missing 0.29 index': ['DROP INDEX idx_improvement_held_patterns_pattern'],
        'legacy plus a mismatched column': [
          'ALTER TABLE workflow_runs ALTER COLUMN error_message TYPE bigint USING NULL',
        ],
        'details of a different type': ['ALTER TABLE prompt_job_runs ADD COLUMN details bigint'],
        'required details': ["ALTER TABLE prompt_job_runs ADD COLUMN details TEXT NOT NULL DEFAULT '{}'"],
        'details with a default': ["ALTER TABLE prompt_job_runs ADD COLUMN details TEXT DEFAULT '{}'"],
        'absent marker': ['DROP TABLE dartclaw_schema'],
        'empty marker': ['DELETE FROM dartclaw_schema'],
        'non-1 marker': ['UPDATE dartclaw_schema SET epoch = 2'],
        'duplicated marker': [
          'ALTER TABLE dartclaw_schema DROP CONSTRAINT dartclaw_schema_pkey',
          'ALTER TABLE dartclaw_schema DROP CONSTRAINT dartclaw_schema_id_check',
          'INSERT INTO dartclaw_schema (id, epoch) VALUES (1, 1)',
        ],
        'malformed marker': ['ALTER TABLE dartclaw_schema ALTER COLUMN epoch TYPE text'],
      };
      for (final entry in refusedShapes.entries) {
        await withPostgresBackend((backend, _) async {
          await _prepareReleasedStore(backend);
          for (final sql in entry.value) {
            await backend.execute(sql);
          }
          final before = await _fullCatalog(backend);
          final error = await _refusal(backend);
          expect(error.action, contains('reset/recreate'), reason: entry.key);
          expect(
            error.action,
            invalidMarkers.contains(entry.key) ? isNot(contains(_upgradeGuidance)) : endsWith(_upgradeGuidance),
            reason: entry.key,
          );
          expect(await _fullCatalog(backend), before, reason: entry.key);
        });
      }
    });

    test('a legacy store with a conflicting evidence index refuses before applying any DDL', () async {
      await withPostgresBackend((backend, _) async {
        await _prepareReleasedStore(backend);
        await backend.execute('DROP INDEX evidence_chunks_content_tsv_idx');
        await backend.execute(
          'CREATE INDEX evidence_chunks_content_tsv_idx ON conversation_chunks USING gin (content_tsv)',
        );
        final before = await _fullCatalog(backend);
        final recording = FailingDatabaseBackend(backend, failAt: 1);

        await expectLater(
          () => PostgresSchemaGate.prepare(recording, databaseIdentity: backend.databaseIdentity),
          throwsA(
            isA<SchemaIncompatibleException>()
                .having(
                  (error) => error.differences,
                  'differences',
                  contains('mismatched index evidence_chunks_content_tsv_idx'),
                )
                .having((error) => error.action, 'action', contains('reset/recreate')),
          ),
        );
        expect(recording.executeCount, 0);
        expect(await _fullCatalog(backend), before);
      });
    });

    test('validateCurrent refuses the exact 0.30 shape without writing and names dartclaw serve', () async {
      await withPostgresBackend((backend, _) async {
        await _prepareReleasedStore(backend);
        final before = await _fullCatalog(backend);
        final recording = FailingDatabaseBackend(backend, failAt: 1);

        final error = await _validateRefusal(recording);

        expect(
          error.differences,
          unorderedEquals(['missing column prompt_job_runs.details', 'missing column kg_facts.publication_witness']),
        );
        expect(error.action, contains('dartclaw serve'));
        expect(error.action, contains('released 0.30 shape'));
        expect(error.action, isNot(contains(_upgradeGuidance)));
        expect(error.action, isNot(contains('reset')));
        expect(error.action, isNot(contains('recreate')));
        expect(recording.executeCount, 0);
        expect(await _fullCatalog(backend), before);
      });
    });

    test('a failed statement at any position rolls the transition back and a retry converges', () async {
      var statementCount = 0;
      await withPostgresBackend((backend, _) async {
        await _prepareReleasedStore(backend);
        final recording = FailingDatabaseBackend(backend, failAt: 1000);
        await PostgresSchemaGate.prepare(recording, databaseIdentity: backend.databaseIdentity);
        statementCount = recording.executeCount;
      });
      expect(statementCount, 2);

      for (var failAt = 1; failAt <= statementCount; failAt++) {
        await withPostgresBackend((backend, _) async {
          await _prepareReleasedStore(backend);
          final before = await _fullCatalog(backend);
          final factoryRowsBefore = await _factoryRows(backend);
          final failing = FailingDatabaseBackend(backend, failAt: failAt);

          await expectLater(
            () => PostgresSchemaGate.prepare(failing, databaseIdentity: backend.databaseIdentity),
            throwsA(isA<StateError>()),
            reason: 'failure at statement $failAt',
          );

          expect(await _fullCatalog(backend), before, reason: 'failure at statement $failAt');
          expect(await _factoryRows(backend), factoryRowsBefore, reason: 'failure at statement $failAt');
          expect(await backend.query('SELECT epoch FROM dartclaw_schema'), [
            {'epoch': 1},
          ]);
          failing.disableFailure();
          await PostgresSchemaGate.prepare(failing, databaseIdentity: backend.databaseIdentity);
          await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: backend.databaseIdentity);
        });
      }
    });

    test('a failure while re-validating rolls the audited fire column back', () async {
      await withPostgresBackend((backend, _) async {
        await _prepareReleasedStore(backend);
        final before = await _fullCatalog(backend);
        final failing = FailingDatabaseBackend(backend, failAt: 1000, failQueryAfterExecutes: 1);

        await expectLater(
          () => PostgresSchemaGate.prepare(failing, databaseIdentity: backend.databaseIdentity),
          throwsA(isA<StateError>()),
        );

        expect(await _fullCatalog(backend), before);
        failing.disableFailure();
        await PostgresSchemaGate.prepare(failing, databaseIdentity: backend.databaseIdentity);
        await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: backend.databaseIdentity);
      });
    });
  });
}

Future<SchemaIncompatibleException> _refusal(PostgresBackend backend) async {
  try {
    await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
    throw StateError('Expected incompatible schema');
  } on SchemaIncompatibleException catch (error) {
    return error;
  }
}

Future<List<Map<String, Object?>>> _catalog(PostgresBackend backend) => backend.query('''
  SELECT table_name FROM information_schema.tables
  WHERE table_schema = current_schema()
  ORDER BY table_name
''');

Future<List<Map<String, Object?>>> _searchCatalog(PostgresBackend backend) => backend.query('''
  SELECT 'column' AS kind, table_name || '.' || column_name AS name, data_type || ':' || is_nullable AS definition
  FROM information_schema.columns WHERE table_schema = current_schema() AND table_name IN ('memory_chunks', 'conversation_chunks')
  UNION ALL
  SELECT 'index', indexname, indexdef FROM pg_indexes
  WHERE schemaname = current_schema() AND tablename IN ('memory_chunks', 'conversation_chunks')
  ORDER BY kind, name
''');

Future<SchemaIncompatibleException> _validateRefusal(DatabaseBackend backend) async {
  try {
    await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: 'test database');
    throw StateError('Expected incompatible schema');
  } on SchemaIncompatibleException catch (error) {
    return error;
  }
}

Future<void> _prepareReleasedStore(PostgresBackend backend) async {
  await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
  await backend.execute('ALTER TABLE prompt_job_runs DROP COLUMN details');
  await backend.execute('ALTER TABLE kg_facts DROP COLUMN publication_witness');
  await backend.execute('''
    INSERT INTO memory_chunks (text, source, chunk_index, content_tsv)
    VALUES ('memory row', 'fixture', 0, to_tsvector('simple', 'memory row'))
  ''');
  await backend.execute('''
    INSERT INTO conversation_chunks (message_id, user_id, text, chunk_index, session_id, role, created_at, content_tsv)
    VALUES ('message', 'owner', 'conversation row', 0, 'session', 'user', '2026-01-01', to_tsvector('simple', 'conversation row'))
  ''');
  await _seedFactoryRows(backend);
  await backend.execute("""
    INSERT INTO tasks (id, title, description, type, created_at)
    VALUES ('existing', 'Existing task', 'Preserve this record.', 'prompt', '2026-01-01T00:00:00.000Z')
  """);
  await backend.execute('''
    INSERT INTO kg_facts (entity, predicate, value, valid_from, source)
    VALUES ('release', 'status', 'first', '2026-01-01T00:00:00.000Z', 'test'),
           ('release', 'status', 'second', '2026-01-02T00:00:00.000Z', 'test')
  ''');
}

Future<List<Map<String, Object?>>> _unlabelledFactRows(PostgresBackend backend) => backend.query('''
  SELECT id, entity, predicate, value, valid_from, valid_to, source, owner, invalidated_at, invalidation_reason,
         created_at
  FROM kg_facts ORDER BY id
  ''');

Future<List<Map<String, Object?>>> _fullCatalog(PostgresBackend backend) => backend.query('''
  SELECT 'column' AS kind, table_name || '.' || column_name AS name,
         data_type || ':' || is_nullable || ':' || coalesce(column_default, '') AS definition
  FROM information_schema.columns WHERE table_schema = current_schema()
  UNION ALL
  SELECT 'index', indexname, indexdef FROM pg_indexes WHERE schemaname = current_schema()
  ORDER BY kind, name
''');

const _upgradeGuidance = 'If this database was last opened before DartClaw 0.30, upgrade it with a 0.30.x build first.';

// Removing the prior milestone's Factory Loop tables also makes a store incompatible.
const _factoryTables = [
  'review_feedback',
  'prompt_job_runs',
  'improvement_proposals',
  'improvement_held_patterns',
  'improvement_signal_reads',
];

final _dropFactoryTables = [for (final table in _factoryTables) 'DROP TABLE $table'];

Future<Map<String, List<Map<String, Object?>>>> _factoryRows(PostgresBackend backend) async => {
  for (final table in _factoryTables)
    table: await backend.query(
      table == 'prompt_job_runs'
          ? 'SELECT id, job_id, status, input_tokens FROM prompt_job_runs'
          : 'SELECT * FROM $table',
    ),
};

Future<void> _seedFactoryRows(PostgresBackend backend) async {
  await backend.execute('''
    INSERT INTO review_feedback (id, task_id, project_id, resolution, text, resolver_kind, surface, created_at)
    VALUES ('feedback', 'existing', 'project', 'push_back', 'Keep this feedback.', 'unknown', 'unknown', '2026-01-03')
  ''');
  await backend.execute('''
    INSERT INTO prompt_job_runs (id, job_id, started_at, ended_at, status, input_tokens)
    VALUES ('prompt-run', 'report', '2026-01-03', '2026-01-04', 'completed', 12)
  ''');
  await backend.execute('''
    INSERT INTO improvement_proposals
      (id, project_id, run_id, pattern, problem, fix, target_kind, target, cited_runs_json, evidence_count, created_at)
    VALUES ('proposal', 'project', 'run', 'setup', 'Repeated setup miss', 'Document setup', 'skill', 'setup',
            '[]', 3, '2026-01-03')
  ''');
  await backend.execute('''
    INSERT INTO improvement_held_patterns (id, project_id, pattern, target_kind, target, problem, updated_at)
    VALUES ('held', 'project', 'checks', 'skill', 'checks', 'Skipped checks', '2026-01-04')
  ''');
  await backend.execute('''
    INSERT INTO improvement_signal_reads (run_id, project_id, read_until, supplied_json, read_at, completed_at)
    VALUES ('run', 'project', '2026-01-03', '{}', '2026-01-04', '2026-01-05')
  ''');
}
