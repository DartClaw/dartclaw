import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

void main() {
  group('PostgreSQL vector extension preflight', () {
    test('requires the public extension and type without mutating the database', () async {
      for (final availability in [
        (extension: false, type: false),
        (extension: false, type: true),
        (extension: true, type: false),
      ]) {
        final backend = PostgresVectorSchemaTestBackend(
          extensionAvailable: availability.extension,
          typeAvailable: availability.type,
        );
        await expectLater(
          PostgresSchemaGate.preflightVectorExtension(backend, databaseIdentity: 'db.example:5432/app'),
          throwsA(
            isA<SchemaIncompatibleException>()
                .having((error) => error.action, 'action', contains('CREATE EXTENSION vector WITH SCHEMA public'))
                .having((error) => error.toString(), 'safe identity', isNot(contains('credential'))),
          ),
        );
        expect(backend.executed, isEmpty);
        expect(backend.transactions, 0);
      }
    });

    test('proves qualified cast, dimension, norm, and cosine capabilities', () async {
      final backend = PostgresVectorSchemaTestBackend();
      await PostgresSchemaGate.preflightVectorExtension(backend, databaseIdentity: 'db.example:5432/app');

      final capability = backend.queries.singleWhere((call) => call.sql.contains('CAST(CAST'));
      expect(
        capability.sql,
        allOf(contains('public.vector'), contains('public.vector_dims'), contains('public.vector_norm')),
      );
      expect(capability.sql, contains('OPERATOR(public.<=>)'));
      expect(capability.parameters, everyElement(anyOf('[1,0]', '[1.0,0.0]')));
      expect(backend.executed, isEmpty);
    });

    test('turns inaccessible capabilities into content-free administrator guidance', () async {
      final backend = PostgresVectorSchemaTestBackend(failCapability: true);
      await expectLater(
        PostgresSchemaGate.preflightVectorExtension(backend, databaseIdentity: 'db.example:5432/app'),
        throwsA(
          isA<SchemaIncompatibleException>()
              .having((error) => error.action, 'action', contains('database administrator'))
              .having((error) => error.toString(), 'content', isNot(contains('driver-secret'))),
        ),
      );
    });

    test('does not translate programming errors into extension guidance', () async {
      final backend = PostgresVectorSchemaTestBackend(programmingFailure: true);
      await expectLater(
        PostgresSchemaGate.preflightVectorExtension(backend, databaseIdentity: 'db.example:5432/app'),
        throwsA(isA<StateError>().having((error) => error.message, 'message', 'programming sentinel')),
      );
    });
  });

  test('hybrid setup refuses a database without pgvector before writing either store', () async {
    final root = await Directory.systemTemp.createTemp('vector-refusal-');
    addTearDown(() => root.delete(recursive: true));
    final backend = PostgresVectorSchemaTestBackend(extensionAvailable: false);
    await expectLater(
      PostgresSchemaGate.prepare(
        backend,
        databaseIdentity: 'db.example:5432/app',
        installation: PostgresInstallation(root, hybrid: true),
        initialize: true,
      ),
      throwsA(
        isA<SchemaIncompatibleException>().having((error) => error.action, 'action', contains('CREATE EXTENSION')),
      ),
    );
    expect(backend.executed, isEmpty);
    expect(backend.transactions, 0);
    expect(await root.list().toList(), isEmpty);
  });
}
