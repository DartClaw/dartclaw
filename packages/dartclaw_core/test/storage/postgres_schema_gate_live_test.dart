@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show RecordingDatabaseBackend, TestPostgresInstallation;
import 'package:test/test.dart';

import 'failing_database_backend.dart';
import 'postgres_live_support.dart';

void main() {
  test('reopens only a matching epoch 2 installation pair', () async {
    final first = await TestPostgresInstallation.create(addTearDown);
    final second = await TestPostgresInstallation.create(addTearDown);
    final empty = await first.database('empty');
    final marker = PostgresInstallation(first.root).marker;
    final otherMarker = PostgresInstallation(second.root).marker;
    await (await first.open(initialize: true)).close();
    await (await second.open(initialize: true)).close();
    final original = await marker.readAsString();
    final other = await otherMarker.readAsString();
    expect(original, isNot(other));
    final replacement = await first.database('restore', source: first.dsn);
    final recovery = await first.root.createTemp('replacement-');
    await secureWriteFile(PostgresInstallation(recovery).marker, original);
    final restored = await first.open(dsn: replacement, dataDir: recovery);
    expect((await restored.query('SELECT installation_id FROM dartclaw_schema')).single['installation_id'], original);
    await restored.close();
    final observer = await first.observe();
    final before = await _fullCatalog(observer);
    final beforeRows = await observer.query('SELECT * FROM dartclaw_schema');
    final rejected = throwsA(
      isA<SchemaIncompatibleException>()
          .having((error) => error.action, 'guidance', contains('restore matching'))
          .having(
            (error) => error.message,
            'privacy',
            isNot(anyOf(contains('SyntheticInstallX9'), contains(original), contains(other))),
          ),
    );
    for (final initialize in [false, true]) {
      await expectLater(first.open(dataDir: second.root, initialize: initialize), rejected);
      await expectLater(second.open(dataDir: first.root, initialize: initialize), rejected);
      await expectLater(first.open(dsn: empty, initialize: initialize), rejected);
      expect(await marker.readAsString(), original);
      expect(await otherMarker.readAsString(), other);
    }
    final uninitialized = await first.root.createTemp('empty-');
    await expectLater(first.open(dsn: empty, dataDir: uninitialized), rejected);
    expect(await uninitialized.list().toList(), isEmpty);
    expect(await _fullCatalog(await first.observe(dsn: empty)), isEmpty);
    if (!Platform.isWindows) {
      await Process.run('chmod', ['644', marker.path]);
      await expectLater(first.open(), rejected);
      expect((await marker.stat()).mode & 0x1ff, 0x1a4);
      await chmodOwnerOnly(marker.path);
    }
    await secureWriteFile(marker, 'broken');
    await observer.execute("UPDATE dartclaw_schema SET installation_id='broken'");
    await expectLater(first.open(), rejected);
    await observer.execute('UPDATE dartclaw_schema SET installation_id=?', [original]);
    await marker.writeAsBytes([0xff]);
    await expectLater(first.open(), rejected);
    expect(await marker.readAsBytes(), [0xff]);
    await marker.delete();
    await expectLater(first.open(initialize: true), rejected);
    expect(await marker.exists(), isFalse);
    expect(await _fullCatalog(observer), before);
    expect(await observer.query('SELECT * FROM dartclaw_schema'), beforeRows);
  });

  test('leaves interrupted epoch 2 setup unusable', () async {
    await _withPair((backend, installation) async {
      await backend.execute('CREATE SEQUENCE partial_setup');
      await expectLater(_setup(backend, installation), throwsA(isA<SchemaIncompatibleException>()));
      expect(await installation.marker.exists(), isFalse);
      await backend.execute('DROP SEQUENCE partial_setup');
      final failing = FailingDatabaseBackend(backend, failAt: 6);
      await expectLater(_setup(failing, installation), throwsStateError);
      expect(await _fullCatalog(backend), isEmpty);
      expect(await installation.marker.exists(), isFalse);
      await expectLater(
        PostgresSchemaGate.validateCurrent(
          backend,
          databaseIdentity: backend.databaseIdentity,
          installation: installation,
        ),
        throwsA(isA<SchemaIncompatibleException>()),
      );
      final check = FailingDatabaseBackend(backend, failAt: 1000, failQueryAfterExecutes: 5);
      await expectLater(_setup(check, installation), throwsStateError);
      expect(await _fullCatalog(backend), isEmpty);
      expect(await installation.marker.exists(), isFalse);
      await _setup(backend, installation);
      final original = await installation.marker.readAsString();
      expect(await backend.query('SELECT id, epoch, installation_id FROM dartclaw_schema'), [
        {'id': 1, 'epoch': SchemaIdentity.currentEpoch, 'installation_id': original},
      ]);
      // These are the durable stores after COMMIT and before marker publication.
      await installation.marker.delete();
      final before = await _fullCatalog(backend);
      for (final initialize in [false, true]) {
        await expectLater(
          PostgresSchemaGate.prepare(
            backend,
            databaseIdentity: backend.databaseIdentity,
            installation: installation,
            initialize: initialize,
          ),
          throwsA(
            isA<SchemaIncompatibleException>().having((e) => e.message, 'refusal', contains('installation marker')),
          ),
        );
        expect(await _fullCatalog(backend), before);
        expect(await installation.marker.exists(), isFalse);
      }
    });
  });

  test('rejects epoch 2 structural damage without repair', () async {
    for (final (fault, detail) in [
      ('ALTER TABLE messages DROP CONSTRAINT messages_session_id_fkey', 'foreign key messages.session_id'),
      ('ALTER TABLE task_artifacts DROP CONSTRAINT task_artifacts_task_id_fkey', 'foreign key task_artifacts.task_id'),
      (
        '''ALTER TABLE task_artifacts DROP CONSTRAINT task_artifacts_task_id_fkey,
          ADD FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE NOT VALID''',
        'foreign key task_artifacts.task_id',
      ),
      (
        '''ALTER TABLE task_artifacts DROP CONSTRAINT task_artifacts_task_id_fkey,
          ADD FOREIGN KEY (task_id) REFERENCES agent_executions(id) ON DELETE CASCADE''',
        'foreign key task_artifacts.task_id',
      ),
      (
        '''ALTER TABLE task_artifacts DROP CONSTRAINT task_artifacts_task_id_fkey,
          ADD FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE RESTRICT''',
        'foreign key task_artifacts.task_id',
      ),
      ('DROP INDEX idx_tasks_status', 'index idx_tasks_status'),
      ('DROP INDEX messages_position_idx', 'index messages_position_idx'),
      ('ALTER TABLE messages DROP COLUMN metadata', 'column messages.metadata'),
      ('ALTER TABLE dartclaw_schema DROP CONSTRAINT dartclaw_schema_id_check', 'check dartclaw_schema.id'),
      ('DROP TABLE conversation_attempts', 'table conversation_attempts'),
      ('UPDATE dartclaw_schema SET epoch = 1', 'unsupported schema epoch 1'),
      ('ALTER TABLE evidence_records DROP COLUMN author', 'column evidence_records.author'),
      ('ALTER TABLE memory_chunks DROP COLUMN content_tsv CASCADE', 'column memory_chunks.content_tsv'),
      ('ALTER TABLE memory_chunks ALTER COLUMN content_tsv DROP NOT NULL', 'column memory_chunks.content_tsv'),
      ('DROP INDEX memory_chunks_content_tsv_idx', 'index memory_chunks_content_tsv_idx'),
      ('DROP INDEX conversation_chunks_content_tsv_idx', 'index conversation_chunks_content_tsv_idx'),
      (
        'ALTER TABLE evidence_records DROP CONSTRAINT evidence_records_pkey, ADD PRIMARY KEY (external_id, source)',
        'primary key evidence_records',
      ),
    ]) {
      await _withPair((backend, installation) async {
        await _setup(backend, installation);
        await backend.execute(fault);
        await _refuseDamage(backend, installation, detail);
      });
    }
    for (final definition in ['(content_tsv)', "USING gin (content_tsv) WHERE user_id = 'owner'"]) {
      await _withPair((backend, installation) async {
        await _setup(backend, installation);
        await backend.execute('DROP INDEX memory_chunks_content_tsv_idx');
        await backend.execute('CREATE INDEX memory_chunks_content_tsv_idx ON memory_chunks $definition');
        await _refuseDamage(backend, installation, 'index memory_chunks_content_tsv_idx');
      });
    }
    for (final definition in ['(route_key) WHERE last_cursor > 0', '(id) INCLUDE (route_key)']) {
      await _withPair((backend, installation) async {
        await _setup(backend, installation);
        await backend.execute('DROP INDEX sessions_route_idx');
        await backend.execute('CREATE UNIQUE INDEX sessions_route_idx ON sessions$definition');
        await _refuseDamage(backend, installation, 'index sessions_route_idx');
      });
    }
    await _withPair((backend, installation) async {
      final version = (await backend.query("SELECT current_setting('server_version_num')::integer AS version")).single;
      if ((version['version'] as int) < 150000) return;
      await _setup(backend, installation);
      await backend.execute('DROP INDEX schedule_once_idx');
      await backend.execute('CREATE UNIQUE INDEX schedule_once_idx ON schedule_fires(one_shot) NULLS NOT DISTINCT');
      await _refuseDamage(backend, installation, 'index schedule_once_idx');
    });
  });

  test('fresh bootstrap is exact and current reopen is read-only', () async {
    await _withPair((backend, installation) async {
      final recording = FailingDatabaseBackend(backend, failAt: 1000);
      await _setup(recording, installation);
      expect(recording.executeCount, greaterThan(20));

      final tables = await backend.query('''
        SELECT table_name FROM information_schema.tables
        WHERE table_schema = current_schema()
      ''');
      final names = tables.map((row) => row['table_name']).toSet();
      for (final table in [...SchemaIdentity.tasks.tables, ...SchemaIdentity.search.tables]) {
        expect(names, contains(table.name));
      }
      expect((await backend.query('SELECT id, epoch FROM dartclaw_schema')).single, {
        'id': 1,
        'epoch': SchemaIdentity.currentEpoch,
      });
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
      final reopen = RecordingDatabaseBackend(refusingWrites);
      await _setup(reopen, installation);
      expect(refusingWrites.executeCount, 0);
      expect(
        reopen.queryCount,
        lessThanOrEqualTo(8),
        reason: 'Opening a database must not query each table separately.',
      );
    });
  });

  test('older, foreign and malformed databases refuse without mutation', () async {
    const marker = 'CREATE TABLE dartclaw_schema (id bigint PRIMARY KEY, epoch';
    for (final (statements, foundEpoch, difference) in [
      // The marker released before the installation pair carries no identity.
      (
        [
          'CREATE TABLE tasks (id text PRIMARY KEY)',
          '$marker bigint NOT NULL)',
          'INSERT INTO dartclaw_schema VALUES (1, 1)',
        ],
        '1',
        'unsupported schema epoch 1',
      ),
      (['CREATE TABLE tasks (id text PRIMARY KEY)'], 'absent', 'missing table agent_executions'),
      (['CREATE TABLE unrelated_table (id bigint PRIMARY KEY)'], 'absent', 'missing table tasks'),
      (['$marker bigint NOT NULL)', 'INSERT INTO dartclaw_schema VALUES (1, 0)'], '0', 'missing table tasks'),
      (['$marker bigint NOT NULL)'], 'empty', 'schema marker row is absent'),
      (
        ['$marker text NOT NULL)', "INSERT INTO dartclaw_schema VALUES (1, '1')"],
        'non-integer',
        'schema marker row is malformed',
      ),
    ]) {
      await _withPair((backend, installation) async {
        for (final sql in statements) {
          await backend.execute(sql);
        }
        final before = await _fullCatalog(backend);
        for (final initialize in [false, true]) {
          await expectLater(
            PostgresSchemaGate.prepare(
              backend,
              databaseIdentity: backend.databaseIdentity,
              installation: installation,
              initialize: initialize,
            ),
            throwsA(
              isA<SchemaIncompatibleException>()
                  .having((error) => error.foundEpoch, 'epoch', foundEpoch)
                  .having((error) => error.differences, 'differences', contains(contains(difference)))
                  .having((error) => error.action, 'guidance', contains('initialize a separate installation'))
                  .having((error) => '$error', 'database', contains(backend.databaseIdentity)),
            ),
            reason: '$statements',
          );
          expect(await _fullCatalog(backend), before);
          expect(await installation.marker.exists(), isFalse);
        }
      });
    }
  });
}

Future<void> _withPair(Future<void> Function(PostgresBackend backend, PostgresInstallation installation) body) async {
  final root = await Directory.systemTemp.createTemp('installation-');
  try {
    await withPostgresBackend(
      (backend, _) => body(backend, PostgresInstallation(root)),
      restrictedRole: true,
      installed: false,
    );
  } finally {
    await root.delete(recursive: true);
  }
}

Future<void> _setup(DatabaseBackend backend, PostgresInstallation installation) => PostgresSchemaGate.prepare(
  backend,
  databaseIdentity: 'test database',
  installation: installation,
  initialize: true,
);

Future<void> _refuseDamage(PostgresBackend backend, PostgresInstallation installation, String detail) async {
  final marker = await installation.marker.readAsBytes();
  final catalog = await _fullCatalog(backend);
  final identity = await backend.query('SELECT * FROM dartclaw_schema');
  for (final check in [PostgresSchemaGate.prepare, PostgresSchemaGate.validateCurrent]) {
    await expectLater(
      check(backend, databaseIdentity: backend.databaseIdentity, installation: installation),
      throwsA(isA<SchemaIncompatibleException>().having((e) => e.message, 'reason', contains(detail))),
      reason: detail,
    );
    expect(await _fullCatalog(backend), catalog);
    expect(await backend.query('SELECT * FROM dartclaw_schema'), identity);
    expect(await installation.marker.readAsBytes(), marker);
  }
}

Future<List<Map<String, Object?>>> _fullCatalog(PostgresBackend backend) => backend.query('''
  SELECT 'column' AS kind, table_name || '.' || column_name AS name,
         data_type || ':' || is_nullable || ':' || coalesce(column_default, '') AS definition
  FROM information_schema.columns WHERE table_schema = current_schema()
  UNION ALL
  SELECT 'index', indexname, indexdef FROM pg_indexes WHERE schemaname = current_schema()
  UNION ALL
  SELECT 'constraint', conrelid::regclass::text || '.' || conname, pg_get_constraintdef(oid)
    FROM pg_constraint WHERE connamespace = current_schema()::regnamespace
  ORDER BY kind, name
''');
