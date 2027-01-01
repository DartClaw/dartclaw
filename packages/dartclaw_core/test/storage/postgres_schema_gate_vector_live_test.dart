@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show RecordingDatabaseBackend;
import 'package:test/test.dart';

import 'failing_database_backend.dart';
import 'postgres_live_support.dart';

void main() {
  test('explicit setup validates the selected epoch 2 hybrid structure', () async {
    final root = await Directory.systemTemp.createTemp('vector-installation-');
    addTearDown(() => root.delete(recursive: true));
    await withPostgresBackend(
      (backend, _) async {
        final installation = PostgresInstallation(root, hybrid: true);
        final recording = RecordingDatabaseBackend(backend);
        Future<void> open({bool initialize = false}) => PostgresSchemaGate.prepare(
          recording,
          databaseIdentity: backend.databaseIdentity,
          installation: installation,
          initialize: initialize,
        );
        await open(initialize: true);
        final before = await _vectorCatalog(backend);
        final identity = await installation.marker.readAsString();
        expect(before.where((row) => row['kind'] == 'table'), hasLength(3));
        expect(
          before.where((row) => row['kind'] == 'embedding').map((row) => row['definition']),
          everyElement('public.vector'),
        );
        recording.reset();
        await open();
        expect(recording.queryCount, lessThanOrEqualTo(10), reason: 'Hybrid reopen shares the base catalog reads.');
        await open(initialize: true);
        expect(await _vectorCatalog(backend), before);
        expect(await installation.marker.readAsString(), identity);
        for (final (damage, difference) in [
          ('DROP INDEX memory_vectors_lookup_idx', 'missing index memory_vectors_lookup_idx'),
          (
            'ALTER TABLE memory_vectors ALTER COLUMN embedding DROP NOT NULL',
            'mismatched column memory_vectors.embedding',
          ),
          ('DROP TABLE conversation_vectors', 'missing table conversation_vectors'),
          ('DROP TABLE evidence_vectors', 'missing table evidence_vectors'),
        ]) {
          await backend.execute(damage);
          final damaged = await _vectorCatalog(backend);
          for (final initialize in [false, true]) {
            await expectLater(
              open(initialize: initialize),
              throwsA(
                isA<SchemaIncompatibleException>()
                    .having((error) => error.differences, 'structure', contains(difference))
                    .having(
                      (error) => error.action,
                      'derived-only recovery',
                      contains('only memory_vectors, conversation_vectors and evidence_vectors'),
                    ),
              ),
            );
            expect(await _vectorCatalog(backend), damaged);
            expect(await installation.marker.readAsString(), identity);
          }
        }
      },
      restrictedRole: true,
      installed: false,
    );
  });

  test('restricted runtime role preflights admin-provisioned public pgvector', () async {
    await withPostgresBackend(
      (backend, namespace) async {
        final role = (await backend.query('''
        SELECT rolsuper, rolcreatedb, rolcreaterole
        FROM pg_catalog.pg_roles
        WHERE rolname = current_user
      ''')).single;
        expect(role, {'rolsuper': 0, 'rolcreatedb': 0, 'rolcreaterole': 0});
        await PostgresSchemaGate.preflightVectorExtension(backend, databaseIdentity: backend.databaseIdentity);
        final extension = (await backend.query('''
        SELECT namespace.nspname AS extension_schema,
               owner.rolname = current_user AS runtime_owns_extension
        FROM pg_catalog.pg_extension extension
        JOIN pg_catalog.pg_namespace namespace
          ON namespace.oid = extension.extnamespace
        JOIN pg_catalog.pg_roles owner ON owner.oid = extension.extowner
        WHERE extension.extname = 'vector'
      ''')).single;
        expect(extension, {'extension_schema': 'public', 'runtime_owns_extension': 0});
        expect(
          (await backend.query("SELECT current_schema() AS app_schema, current_setting('search_path') AS search_path"))
              .single,
          {'app_schema': namespace, 'search_path': namespace},
        );
      },
      restrictedRole: true,
      installed: false,
    );
  });

  test('failed hybrid setup leaves both stores fresh', () async {
    final root = await Directory.systemTemp.createTemp('vector-installation-');
    addTearDown(() => root.delete(recursive: true));
    final installation = PostgresInstallation(root, hybrid: true);
    Future<int> setup(PostgresBackend backend, {int failAt = 1000}) async {
      final counting = FailingDatabaseBackend(backend, failAt: failAt);
      await PostgresSchemaGate.prepare(
        counting,
        databaseIdentity: backend.databaseIdentity,
        installation: installation,
        initialize: true,
      );
      return counting.executeCount;
    }

    final statements = await withPostgresBackend((backend, _) => setup(backend), installed: false);
    await installation.marker.delete();
    await installation.attachments.delete(recursive: true);
    await withPostgresBackend((backend, _) async {
      // The marker row follows the last vector statement.
      await expectLater(setup(backend, failAt: statements - 1), throwsStateError);
      expect(
        await backend.query('SELECT relname FROM pg_class WHERE relnamespace = current_schema()::regnamespace'),
        isEmpty,
      );
      expect(await root.list().toList(), isEmpty);
    }, installed: false);
  });
}

Future<List<Map<String, Object?>>> _vectorCatalog(PostgresBackend backend) => backend.query('''
      SELECT 'table' AS kind, table_name AS name, '' AS definition
      FROM information_schema.tables
      WHERE table_schema = current_schema()
        AND table_name IN ('memory_vectors', 'conversation_vectors', 'evidence_vectors')
      UNION ALL
      SELECT 'embedding', table_name,
             udt_schema || '.' || udt_name
      FROM information_schema.columns
      WHERE table_schema = current_schema()
        AND table_name IN ('memory_vectors', 'conversation_vectors', 'evidence_vectors')
        AND column_name = 'embedding'
      UNION ALL
      SELECT 'index', indexname, indexdef
      FROM pg_indexes
      WHERE schemaname = current_schema()
        AND tablename IN ('memory_vectors', 'conversation_vectors', 'evidence_vectors')
        AND indexname IN (
          'memory_vectors_lookup_idx',
          'conversation_vectors_lookup_idx',
          'evidence_vectors_lookup_idx'
        )
      ORDER BY kind, name
    ''');
