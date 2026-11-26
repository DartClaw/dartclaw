@Tags(['integration'])
library;

import 'dart:convert';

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
      final origin = await backend.query('''
        SELECT data_type, is_nullable FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = 'workflow_runs' AND column_name = 'origin_json'
      ''');
      expect(origin.single, {'data_type': 'text', 'is_nullable': 'YES'});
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
        final owned = await backend.query('''
          SELECT table_name FROM information_schema.tables
          WHERE table_schema = current_schema() AND table_name LIKE ANY (
            ARRAY['tasks', 'goals', 'agent_executions', 'workflow_%', 'task_%', 'turns', 'kg_facts',
                  'memory_chunks', 'conversation_chunks', 'dartclaw_schema'])
        ''');
        expect(owned, isEmpty, reason: 'failure at statement $failAt');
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

  group('released 0.28.x transition', () {
    test('creates the 0.29 tables once, backfills every task push-back, and a second prepare writes nothing', () async {
      await withPostgresBackend((backend, _) async {
        await _prepareReleasedStore(backend);
        final rowsBefore = await _releasedRows(backend);
        final marker = await backend.query('SELECT id, epoch FROM dartclaw_schema');

        await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);

        final rows = await ReviewFeedbackRepository(backend).list(const ReviewFeedbackFilter());
        expect(
          [for (final row in rows) (row.id, row.taskId, row.projectId, row.text, row.resolver.surface)],
          unorderedEquals([
            ('push-back-event-a1', 'task-a', 'acme', 'Read the skills first', 'unknown'),
            ('push-back-event-a2', 'task-a', 'acme', 'Add a test', 'unknown'),
            ('push-back-event-gone', 'task-gone', null, 'Wrong module', 'unknown'),
            ('push-back-event-bad', 'task-a', 'acme', '', 'unknown'),
          ]),
        );
        expect(
          {for (final row in rows) row.id: row.createdAt},
          {
            'push-back-event-a1': DateTime.parse(_eventTimes['event-a1']!).toUtc(),
            'push-back-event-a2': DateTime.parse(_eventTimes['event-a2']!).toUtc(),
            'push-back-event-gone': DateTime.parse(_eventTimes['event-gone']!).toUtc(),
            'push-back-event-bad': DateTime.parse(_eventTimes['event-bad']!).toUtc(),
          },
        );
        expect(rows.map((row) => row.createdAt.isUtc), everyElement(isTrue));
        expect(rows.map((row) => row.resolution), everyElement(ReviewFeedbackResolution.pushBack));
        expect(rows.map((row) => row.resolver.kind), everyElement(ReviewResolverKind.unknown));
        expect(await backend.query('SELECT id, epoch FROM dartclaw_schema'), marker);
        expect(await _releasedRows(backend), rowsBefore);
        final promptJobRunIndexes = await backend.query('''
          SELECT indexname FROM pg_indexes
          WHERE schemaname = current_schema() AND tablename = 'prompt_job_runs' ORDER BY indexname
        ''');
        expect(promptJobRunIndexes.map((row) => row['indexname']), [
          'idx_prompt_job_runs_job',
          'idx_prompt_job_runs_started',
          'idx_prompt_job_runs_status',
          'prompt_job_runs_pkey',
        ]);
        expect(await backend.query('SELECT id FROM prompt_job_runs'), isEmpty);
        final improvementIndexes = await backend.query('''
          SELECT indexname FROM pg_indexes
          WHERE schemaname = current_schema() AND tablename LIKE 'improvement_%' ORDER BY indexname
        ''');
        expect(improvementIndexes.map((row) => row['indexname']), [
          'idx_improvement_held_patterns_pattern',
          'idx_improvement_proposals_pattern',
          'idx_improvement_proposals_project_state',
          'idx_improvement_proposals_run',
          'idx_improvement_signal_reads_project',
          'improvement_held_patterns_pkey',
          'improvement_proposals_pkey',
          'improvement_signal_reads_pkey',
        ]);
        await _expectNoImprovementRows(backend);

        final repeat = FailingDatabaseBackend(backend, failAt: 1);
        await PostgresSchemaGate.prepare(repeat, databaseIdentity: backend.databaseIdentity);
        expect(repeat.executeCount, 0);
        expect(await ReviewFeedbackRepository(backend).list(const ReviewFeedbackFilter()), hasLength(4));
        await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: backend.databaseIdentity);
      });
    });

    test('every other shape refuses and leaves the catalog unchanged', () async {
      final refusedShapes = <String, List<String>>{
        'the released 0.27 shape': ['ALTER TABLE workflow_runs DROP COLUMN origin_json'],
        '0.28.x plus another missing column': ['ALTER TABLE workflow_runs DROP COLUMN workflow_worktree_json'],
        '0.28.x plus another missing table': ['DROP TABLE kg_facts'],
        '0.28.x plus a mismatched column': [
          'ALTER TABLE workflow_runs ALTER COLUMN error_message TYPE bigint USING NULL',
        ],
        'review_feedback missing one of its indexes': [
          ..._additionDdl('review_feedback'),
          'DROP INDEX idx_review_feedback_created',
        ],
        'review_feedback present but no prompt_job_runs': _additionDdl('review_feedback'),
        'prompt_job_runs missing one of its indexes': [
          ..._additionDdl('prompt_job_runs'),
          'DROP INDEX idx_prompt_job_runs_started',
        ],
        'improvement_proposals missing one of its indexes': [
          ..._additionDdl('improvement_proposals'),
          'DROP INDEX idx_improvement_proposals_pattern',
        ],
        'improvement_held_patterns missing its unique index': [
          ..._additionDdl('improvement_held_patterns'),
          'DROP INDEX idx_improvement_held_patterns_pattern',
        ],
        'improvement_signal_reads missing its index': [
          ..._additionDdl('improvement_signal_reads'),
          'DROP INDEX idx_improvement_signal_reads_project',
        ],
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
          expect(error.action, isNot(contains('0.28.x')), reason: entry.key);
          expect(await _fullCatalog(backend), before, reason: entry.key);
        });
      }
    });

    test('validateCurrent refuses the exact 0.28.x shape without writing and names dartclaw serve', () async {
      await withPostgresBackend((backend, _) async {
        await _prepareReleasedStore(backend);
        final before = await _fullCatalog(backend);
        final recording = FailingDatabaseBackend(backend, failAt: 1);

        final error = await _validateRefusal(recording);

        expect(
          error.differences,
          unorderedEquals([
            'missing table review_feedback',
            'missing or mismatched index idx_review_feedback_task',
            'missing or mismatched index idx_review_feedback_run',
            'missing or mismatched index idx_review_feedback_project',
            'missing or mismatched index idx_review_feedback_created',
            'missing table prompt_job_runs',
            'missing or mismatched index idx_prompt_job_runs_job',
            'missing or mismatched index idx_prompt_job_runs_status',
            'missing or mismatched index idx_prompt_job_runs_started',
            'missing table improvement_proposals',
            'missing or mismatched index idx_improvement_proposals_project_state',
            'missing or mismatched index idx_improvement_proposals_run',
            'missing or mismatched index idx_improvement_proposals_pattern',
            'missing table improvement_held_patterns',
            'missing or mismatched index idx_improvement_held_patterns_pattern',
            'missing table improvement_signal_reads',
            'missing or mismatched index idx_improvement_signal_reads_project',
          ]),
        );
        expect(error.action, contains('dartclaw serve'));
        expect(error.action, contains('released 0.28.x shape'));
        expect(error.action, isNot(contains('reset')));
        expect(error.action, isNot(contains('recreate')));
        expect(recording.executeCount, 0);
        expect(await _fullCatalog(backend), before);
      });
    });

    test('a failed statement at any position, backfill inserts included, rolls back and a retry converges', () async {
      var statementCount = 0;
      await withPostgresBackend((backend, _) async {
        await _prepareReleasedStore(backend);
        final recording = FailingDatabaseBackend(backend, failAt: 1000);
        await PostgresSchemaGate.prepare(recording, databaseIdentity: backend.databaseIdentity);
        statementCount = recording.executeCount;
      });
      // review_feedback and its four indexes, prompt_job_runs and its three, improvement_proposals and its three,
      // improvement_held_patterns and improvement_signal_reads with one each, then four backfilled push-backs.
      expect(statementCount, 21);

      for (var failAt = 1; failAt <= statementCount; failAt++) {
        await withPostgresBackend((backend, _) async {
          await _prepareReleasedStore(backend);
          final before = await _fullCatalog(backend);
          final rowsBefore = await _releasedRows(backend);
          final failing = FailingDatabaseBackend(backend, failAt: failAt);

          await expectLater(
            () => PostgresSchemaGate.prepare(failing, databaseIdentity: backend.databaseIdentity),
            throwsA(isA<StateError>()),
            reason: 'failure at statement $failAt',
          );

          expect(await _fullCatalog(backend), before, reason: 'failure at statement $failAt');
          expect(await _releasedRows(backend), rowsBefore, reason: 'failure at statement $failAt');
          failing.disableFailure();
          await PostgresSchemaGate.prepare(failing, databaseIdentity: backend.databaseIdentity);
          await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: backend.databaseIdentity);
          expect(await ReviewFeedbackRepository(backend).list(const ReviewFeedbackFilter()), hasLength(4));
          expect(await backend.query('SELECT id FROM prompt_job_runs'), isEmpty);
          await _expectNoImprovementRows(backend);
        });
      }
    });

    for (final (label, executes) in [('reading the push-backs', 17), ('re-validating', 21)]) {
      test('a failure while $label rolls the transition back', () async {
        await withPostgresBackend((backend, _) async {
          await _prepareReleasedStore(backend);
          final before = await _fullCatalog(backend);
          final failing = FailingDatabaseBackend(backend, failAt: 1000, failQueryAfterExecutes: executes);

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
    }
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

/// Local, offset-less event times as `TaskEventService` writes them.
const _eventTimes = {
  'event-a1': '2026-05-01T09:00:00.000',
  'event-a2': '2026-05-02T09:30:00.250',
  'event-gone': '2026-05-03T10:00:00.000',
  'event-bad': '2026-05-04T11:00:00.000',
};

/// Builds the released 0.28.x shape: the current schema without the 0.29 tables, holding task A (project `acme`)
/// with two push-backs, a push-back of a deleted task, one with malformed details, and a status event.
Future<void> _prepareReleasedStore(PostgresBackend backend) async {
  await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
  await backend.execute('DROP TABLE review_feedback');
  await backend.execute('DROP TABLE prompt_job_runs');
  await backend.execute('DROP TABLE improvement_proposals');
  await backend.execute('DROP TABLE improvement_held_patterns');
  await backend.execute('DROP TABLE improvement_signal_reads');
  await backend.execute(
    '''
    INSERT INTO tasks (id, title, description, type, status, created_at, project_id)
    VALUES ('task-a', 'Add retry to sync', 'Retry failed syncs.', 'coding', 'review', ?, 'acme')
    ''',
    ['2026-05-01T08:00:00.000'],
  );
  await backend.execute('''
    INSERT INTO workflow_runs (id, definition_name, status, started_at, updated_at)
    VALUES ('run-a', 'released-workflow', 'completed', '2026-01-01T00:00:00.000Z', '2026-01-01T00:05:00.000Z')
    ''');
  for (final (id, taskId, kind, details) in [
    ('event-a1', 'task-a', 'pushBack', jsonEncode({'comment': 'Read the skills first'})),
    ('event-a2', 'task-a', 'pushBack', jsonEncode({'comment': 'Add a test'})),
    ('event-gone', 'task-gone', 'pushBack', jsonEncode({'comment': 'Wrong module'})),
    ('event-bad', 'task-a', 'pushBack', '{not json'),
    ('event-status', 'task-a', 'statusChanged', jsonEncode({'oldStatus': 'running', 'newStatus': 'review'})),
  ]) {
    await backend.execute('INSERT INTO task_events (id, task_id, timestamp, kind, details) VALUES (?, ?, ?, ?, ?)', [
      id,
      taskId,
      _eventTimes[id] ?? '2026-05-01T08:30:00.000',
      kind,
      details,
    ]);
  }
}

Future<List<List<Map<String, Object?>>>> _releasedRows(PostgresBackend backend) async => [
  await backend.query('SELECT * FROM tasks ORDER BY id'),
  await backend.query('SELECT * FROM task_events ORDER BY id'),
  await backend.query('SELECT * FROM workflow_runs ORDER BY id'),
];

List<String> _additionDdl(String table) => SchemaIdentity.tasks.bootstrapStatements
    .where((sql) => sql.contains(RegExp('^CREATE (TABLE|(UNIQUE )?INDEX \\w+\\s+ON) $table\\b')))
    .toList(growable: false);

Future<void> _expectNoImprovementRows(PostgresBackend backend) async {
  for (final table in ['improvement_proposals', 'improvement_held_patterns', 'improvement_signal_reads']) {
    expect(await backend.query('SELECT * FROM $table'), isEmpty, reason: table);
  }
}

Future<List<Map<String, Object?>>> _fullCatalog(PostgresBackend backend) => backend.query('''
  SELECT 'column' AS kind, table_name || '.' || column_name AS name,
         data_type || ':' || is_nullable || ':' || coalesce(column_default, '') AS definition
  FROM information_schema.columns WHERE table_schema = current_schema()
  UNION ALL
  SELECT 'index', indexname, indexdef FROM pg_indexes WHERE schemaname = current_schema()
  ORDER BY kind, name
''');
