import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'atomic_write.dart';
import 'schema_identity.dart';
import 'uuid_validation.dart';

/// Protected input that must travel with a restored server database.
final class PostgresInstallation {
  new(Directory root, {this.hybrid = false}) : marker = File(p.join(root.path, '.dartclaw-installation'));

  /// Requires the administrator-installed extension and all vector projections on every open.
  final bool hybrid;

  /// The installation identity lives outside disposable session directories.
  final File marker;

  /// Bytes and the matching volume identity travel separately from session files.
  Directory get attachments => Directory(p.join(marker.parent.path, 'attachments'));

  /// A manual setup can already have a configuration and credential references.
  Future<void> checkFreshRoot() async {
    final root = marker.parent;
    if (await FileSystemEntity.type(root.path) == FileSystemEntityType.notFound) return;
    await for (final entry in root.list(followLinks: false)) {
      if (entry is File && p.basename(entry.path) == 'dartclaw.yaml') continue;
      if (entry is Directory && p.basename(entry.path) == 'credentials') continue;
      throw SchemaIncompatibleException(
        storeName: 'instance root',
        foundEpoch: 'unverified',
        expectedEpoch: SchemaIdentity.currentEpoch,
        differences: ['existing instance files in the selected root'],
        action: PostgresSchemaGate._restoreGuidance,
      );
    }
  }

  /// A copied volume must have the same protected, regular identity file.
  Future<String?> readIdentity() async {
    if (await FileSystemEntity.type(marker.path, followLinks: false) != FileSystemEntityType.file) return null;
    final stat = await marker.stat();
    if (stat.size != 36 || !Platform.isWindows && (stat.mode & 0x1ff) != 0x180) return null;
    try {
      final identity = await marker.readAsString();
      return isValidUuid(identity) ? identity : null;
    } on FileSystemException {
      return null;
    }
  }
}

/// Classifies and prepares the current PostgreSQL schema.
abstract final class PostgresSchemaGate {
  static const _restoreGuidance =
      'Preserve both stores and restore matching protected files and database, '
      'or initialize a separate installation with fresh stores using init or doctor --fix.';
  static final _vectorTables = SchemaIdentity.vectors.tables.map(_postgresVectorTable).toList(growable: false);
  static final _vectorIndexes = SchemaIdentity.vectors.indexes;

  /// Verifies that pgvector is installed in public and usable by the runtime role.
  static Future<void> preflightVectorExtension(DatabaseBackend backend, {required String databaseIdentity}) async {
    List<Map<String, Object?>> catalog;
    try {
      catalog = await backend.query('''
        SELECT
          EXISTS (
            SELECT 1
            FROM pg_catalog.pg_extension extension
            JOIN pg_catalog.pg_namespace namespace ON namespace.oid = extension.extnamespace
            WHERE extension.extname = 'vector' AND namespace.nspname = 'public'
          )::integer AS extension_available,
          EXISTS (
            SELECT 1
            FROM pg_catalog.pg_type type
            JOIN pg_catalog.pg_namespace namespace ON namespace.oid = type.typnamespace
            WHERE type.typname = 'vector' AND namespace.nspname = 'public'
          )::integer AS type_available
      ''');
    } on StorageException {
      throw _vectorExtensionRefusal(databaseIdentity, ['public vector extension catalog is inaccessible']);
    }
    late final Map<String, Object?> catalogProof;
    try {
      catalogProof = _singleResult(catalog, 'vector extension catalog');
      _resultFlag(catalogProof, 'extension_available');
      _resultFlag(catalogProof, 'type_available');
    } on FormatException {
      throw _vectorExtensionRefusal(databaseIdentity, ['public vector extension catalog returned an invalid result']);
    }
    if (catalogProof['extension_available'] != 1 || catalogProof['type_available'] != 1) {
      throw _vectorExtensionRefusal(databaseIdentity, [
        if (catalogProof['extension_available'] != 1) 'missing extension vector in public',
        if (catalogProof['type_available'] != 1) 'missing type public.vector',
      ]);
    }

    try {
      final capability = await backend.query(
        '''
          SELECT CAST(CAST(? AS public.vector) AS text) AS cast_value,
                 public.vector_dims(CAST(? AS public.vector)) AS dimensions,
                 CAST(? AS public.vector) OPERATOR(public.<=>) CAST(? AS public.vector) AS distance,
                 public.vector_norm(CAST(? AS public.vector)) AS norm
        ''',
        const ['[1,0]', '[1,0]', '[1,0]', '[1,0]', '[1,0]'],
      );
      final proof = _singleResult(capability, 'vector capability');
      if (_resultString(proof, 'cast_value') != '[1,0]' ||
          _resultInt(proof, 'dimensions') != 2 ||
          _resultFiniteNumber(proof, 'distance') != 0 ||
          _resultFiniteNumber(proof, 'norm') != 1) {
        throw const FormatException('unexpected vector capability result');
      }
    } on StorageException {
      throw _vectorExtensionRefusal(databaseIdentity, [
        'public.vector cast, public.vector_dims, public.vector_norm or public.<=> is unavailable to the runtime role',
      ]);
    } on FormatException {
      throw _vectorExtensionRefusal(databaseIdentity, ['public.vector capability checks returned an invalid result']);
    }
  }

  /// Manual setup must refuse a populated namespace before writing even the configuration.
  static Future<void> checkEmptyNamespace(DatabaseBackend backend, {required String databaseIdentity}) async {
    final existing = await backend.query(
      'SELECT 1 FROM pg_class WHERE relnamespace = current_schema()::regnamespace LIMIT 1',
    );
    if (existing.isNotEmpty) {
      throw SchemaIncompatibleException(
        storeName: databaseIdentity,
        foundEpoch: 'absent',
        expectedEpoch: SchemaIdentity.currentEpoch,
        differences: const ['application namespace contains existing objects'],
        action: _restoreGuidance,
      );
    }
  }

  /// Opens the [installation] pair, publishing a new one only on explicit [initialize] over two fresh stores.
  static Future<void> prepare(
    DatabaseBackend backend, {
    required String databaseIdentity,
    required PostgresInstallation installation,
    bool initialize = false,
  }) async {
    if (initialize &&
        (await _relations(backend)).isEmpty &&
        await FileSystemEntity.type(installation.marker.path, followLinks: false) == FileSystemEntityType.notFound) {
      await installation.checkFreshRoot();
      await checkEmptyNamespace(backend, databaseIdentity: databaseIdentity);
      final identity = const Uuid().v4();
      if (installation.hybrid) await preflightVectorExtension(backend, databaseIdentity: databaseIdentity);
      await _bootstrap(backend, identity, hybrid: installation.hybrid);
      await installation.marker.parent.create(recursive: true);
      await installation.checkFreshRoot();
      final directory = installation.attachments;
      await directory.create();
      chmodOwnerOnlyDirSync(directory.path);
      await secureWriteFile(PostgresInstallation(directory).marker, identity);
      await secureWriteFile(installation.marker, identity);
    }
    await validateCurrent(backend, databaseIdentity: databaseIdentity, installation: installation);
  }

  /// Checks the installation pair without mutation, including after writer handover.
  static Future<void> validateCurrent(
    DatabaseBackend backend, {
    required String databaseIdentity,
    required PostgresInstallation installation,
  }) async => _validate(
    backend,
    databaseIdentity: databaseIdentity,
    identity: await installation.readIdentity(),
    hybrid: installation.hybrid,
  );

  static Future<void> _validate(
    DatabaseBackend backend, {
    required String databaseIdentity,
    required String? identity,
    required bool hybrid,
  }) async {
    final catalog = await _catalog(backend);
    final differences = await _differences(backend, catalog);
    final epoch = await _epoch(backend, catalog.tables, identity);
    if (differences.isNotEmpty || epoch.differences.isNotEmpty) {
      throw SchemaIncompatibleException(
        storeName: databaseIdentity,
        foundEpoch: epoch.found,
        differences: [...differences, ...epoch.differences],
        expectedEpoch: SchemaIdentity.currentEpoch,
        action: _restoreGuidance,
      );
    }
    if (hybrid) {
      await preflightVectorExtension(backend, databaseIdentity: databaseIdentity);
      final vectors = _vectorDifferences(catalog);
      if (vectors.isNotEmpty) {
        throw SchemaIncompatibleException(
          storeName: databaseIdentity,
          foundEpoch: epoch.found,
          expectedEpoch: SchemaIdentity.currentEpoch,
          differences: vectors,
          action: 'Reset and rebuild only memory_vectors, conversation_vectors and evidence_vectors.',
        );
      }
    }
  }

  static Future<Set<String>> _relations(DatabaseBackend backend) async {
    final relations = await backend.query('''
      SELECT table_name
      FROM information_schema.tables
      WHERE table_schema = current_schema()
    ''');
    return relations.map((row) => row['table_name']).whereType<String>().toSet();
  }

  // Read once per validation. Every reopen must see DDL changes, including after writer handover.
  static Future<_SchemaCatalog> _catalog(DatabaseBackend backend) async {
    final catalog = _SchemaCatalog(await _relations(backend));
    final rows = await backend.query('''
      SELECT table_name, column_name, data_type, is_nullable, column_default, is_identity, udt_schema, udt_name
      FROM information_schema.columns
      WHERE table_schema = current_schema()
    ''');
    for (final row in rows) {
      catalog.columns[(row['table_name'] as String, row['column_name'] as String)] = row;
    }
    final keys = await backend.query('''
      SELECT tc.table_name, kcu.column_name
      FROM information_schema.table_constraints tc
      JOIN information_schema.key_column_usage kcu
        ON tc.constraint_name = kcu.constraint_name AND tc.constraint_schema = kcu.constraint_schema
          AND tc.table_name = kcu.table_name AND tc.table_schema = kcu.table_schema
      WHERE tc.constraint_schema = current_schema() AND tc.constraint_type = 'PRIMARY KEY'
      ORDER BY tc.table_name, kcu.ordinal_position
    ''');
    for (final row in keys) {
      (catalog.primaryKeys[row['table_name'] as String] ??= []).add(row['column_name'] as String);
    }
    final indexes = await backend.query('''
      SELECT idx.relname AS indexname, tbl.relname AS tablename, pg_get_indexdef(i.indexrelid) AS indexdef
      FROM pg_catalog.pg_index i
      JOIN pg_catalog.pg_class idx ON idx.oid = i.indexrelid
      JOIN pg_catalog.pg_class tbl ON tbl.oid = i.indrelid
      WHERE tbl.relnamespace = current_schema()::regnamespace
        AND i.indisvalid AND i.indisready AND i.indimmediate
        AND i.indpred IS NULL AND i.indexprs IS NULL AND i.indnatts = i.indnkeyatts
        AND pg_get_indexdef(i.indexrelid) NOT LIKE '% NULLS NOT DISTINCT%'
    ''');
    for (final row in indexes) {
      catalog.indexes[row['indexname'] as String] = row;
    }
    return catalog;
  }

  static const _stores = [
    SchemaIdentity.tasks,
    SchemaIdentity.search,
    SchemaIdentity.conversations,
    SchemaIdentity.operations,
    SchemaIdentity.taskEffects,
    SchemaIdentity.workflows,
    SchemaIdentity.channels,
    SchemaIdentity.imports,
    SchemaIdentity.installation,
  ];

  static Future<void> _bootstrap(DatabaseBackend backend, String identity, {required bool hybrid}) {
    return backend.transaction((tx) async {
      for (final store in [..._stores, if (hybrid) SchemaIdentity.vectors]) {
        for (final sql in store.bootstrapStatements) {
          await tx.execute(sql);
        }
      }
      await tx.execute('INSERT INTO dartclaw_schema (id, epoch, installation_id) VALUES (1, ?, ?)', [
        SchemaIdentity.currentEpoch,
        identity,
      ]);
      await _validate(tx, databaseIdentity: 'new PostgreSQL database', identity: identity, hybrid: hybrid);
    });
  }

  static List<String> _vectorDifferences(_SchemaCatalog catalog) {
    final differences = <String>[];
    for (final table in _vectorTables) {
      if (!catalog.tables.contains(table.name)) {
        differences.add('missing table ${table.name}');
        continue;
      }
      final primaryNames = catalog.primaryKeys[table.name] ?? const <String>[];
      final expectedPrimary = table.columns.where((column) => column.primaryKey).map((column) => column.name).toList();
      if (!_sameList(primaryNames, expectedPrimary)) {
        differences.add('mismatched primary key ${table.name}');
      }
      for (final column in table.columns) {
        final actual = catalog.columns[(table.name, column.name)];
        if (actual == null) {
          differences.add('missing column ${table.name}.${column.name}');
          continue;
        }
        if (!_matchesPostgresType(column.type, actual) ||
            (actual['is_nullable'] == 'NO') != column.notNull ||
            primaryNames.contains(column.name) != column.primaryKey ||
            actual['is_identity'] == 'YES' ||
            actual['column_default'] != null) {
          differences.add('mismatched column ${table.name}.${column.name}');
        }
      }
    }

    for (final index in _vectorIndexes) {
      final actual = catalog.indexes[index.name];
      if (actual == null) {
        differences.add('missing index ${index.name}');
        continue;
      }
      final definition = actual['indexdef'] as String;
      if (actual['tablename'] != index.table ||
          definition.toUpperCase().contains(' UNIQUE ') != index.unique ||
          !_sameList(_indexColumns(definition), index.columns) ||
          !definition.contains(' USING btree (')) {
        differences.add('missing or mismatched index ${index.name}');
      }
    }
    return differences;
  }

  static Future<List<String>> _differences(DatabaseBackend backend, _SchemaCatalog catalog) async {
    final differences = <String>[];
    for (final table in _stores.expand((store) => store.tables)) {
      if (!catalog.tables.contains(table.name)) {
        differences.add('missing table ${table.name}');
        continue;
      }
      final primaryNames = catalog.primaryKeys[table.name] ?? const <String>[];
      if (!_sameList(primaryNames, [
        for (final column in table.columns)
          if (column.primaryKey) column.name,
      ])) {
        differences.add('mismatched primary key ${table.name}');
      }
      for (final column in table.columns) {
        final actual = catalog.columns[(table.name, column.name)];
        if (actual == null) {
          differences.add('missing column ${table.name}.${column.name}');
          continue;
        }
        final identityDefault = column.type == 'INTEGER' && column.primaryKey;
        if (!_matchesPostgresType(column.type, actual) ||
            (actual['is_nullable'] == 'NO') != column.notNull && !column.primaryKey ||
            primaryNames.contains(column.name) != column.primaryKey ||
            (actual['is_identity'] == 'YES') != identityDefault ||
            !_sameDefault(actual['column_default'] as String?, column.defaultValue, identityDefault)) {
          differences.add('mismatched column ${table.name}.${column.name}');
        }
      }
    }

    final references = await backend.query('''
      SELECT src.relname AS table_name,
             (SELECT string_agg(a.attname, ',' ORDER BY k.ordinality)
              FROM unnest(fk.conkey) WITH ORDINALITY AS k(num, ordinality)
              JOIN pg_attribute a ON a.attrelid = src.oid AND a.attnum = k.num) AS column_name,
             dst.relname AS target, fk.confdeltype::text AS on_delete
      FROM pg_catalog.pg_constraint fk
      JOIN pg_catalog.pg_class src ON src.oid = fk.conrelid
      JOIN pg_catalog.pg_class dst ON dst.oid = fk.confrelid
      WHERE fk.contype = 'f' AND fk.convalidated
        AND fk.confkey = (SELECT pk.conkey FROM pg_catalog.pg_constraint pk
                          WHERE pk.conrelid = fk.confrelid AND pk.contype = 'p')
        AND src.relnamespace = current_schema()::regnamespace AND dst.relnamespace = src.relnamespace
    ''');
    for (final key in [
      ...SchemaIdentity.taskForeignKeys,
      ...SchemaIdentity.conversationForeignKeys,
      (table: 'workflow_effects', column: 'run_id', target: 'workflow_runs', onDelete: 'a'),
    ]) {
      if (!references.any(
        (row) =>
            row['table_name'] == key.table &&
            row['column_name'] == key.column &&
            row['target'] == key.target &&
            row['on_delete'] == key.onDelete,
      )) {
        differences.add('missing or mismatched foreign key ${key.table}.${key.column}');
      }
    }

    if (catalog.tables.contains('dartclaw_schema')) {
      final checks = await backend.query('''
        SELECT 1 FROM pg_catalog.pg_constraint
        WHERE conrelid = 'dartclaw_schema'::regclass AND contype = 'c' AND convalidated
          AND pg_get_expr(conbin, conrelid) = '(id = 1)'
      ''');
      if (checks.isEmpty) differences.add('missing or mismatched check dartclaw_schema.id');
    }

    for (final index in _stores.expand((store) => store.indexes)) {
      final actual = catalog.indexes[index.name];
      if (actual == null) {
        differences.add('missing or mismatched index ${index.name}');
        continue;
      }
      final definition = actual['indexdef'] as String;
      if (actual['tablename'] != index.table ||
          definition.toUpperCase().contains(' UNIQUE ') != index.unique ||
          !_sameList(_indexColumns(definition), index.columns) ||
          !definition.contains(SchemaIdentity.search.indexes.contains(index) ? ' USING gin (' : ' USING btree (')) {
        differences.add('mismatched index ${index.name}');
      }
    }
    return differences;
  }

  static Future<({String found, List<String> differences})> _epoch(
    DatabaseBackend backend,
    Set<String> found,
    String? marker,
  ) async {
    if (!found.contains('dartclaw_schema')) {
      return (found: 'absent', differences: const ['schema marker table is absent']);
    }
    try {
      // An older marker table has no installation_id column.
      final rows = await backend.query(
        "SELECT id, epoch, to_jsonb(dartclaw_schema)->>'installation_id' AS installation_id FROM dartclaw_schema",
      );
      if (rows.isEmpty) return (found: 'empty', differences: const ['schema marker row is absent']);
      if (rows.length != 1) return (found: 'duplicated', differences: ['schema marker has ${rows.length} rows']);
      final row = rows.single;
      final epoch = row['epoch'];
      if (row['id'] != 1 || epoch is! int) {
        return (found: 'non-integer', differences: const ['schema marker row is malformed']);
      }
      return (
        found: '$epoch',
        differences: [
          if (epoch != SchemaIdentity.currentEpoch) 'unsupported schema epoch $epoch',
          if (marker == null || row['installation_id'] != marker) 'missing or mismatched installation marker',
        ],
      );
    } on StorageException {
      return (found: 'malformed', differences: const ['schema marker is unreadable']);
    }
  }

  static SchemaIncompatibleException _vectorExtensionRefusal(String databaseIdentity, List<String> differences) {
    return SchemaIncompatibleException(
      storeName: databaseIdentity,
      foundEpoch: 'vector extension unavailable',
      expectedEpoch: SchemaIdentity.currentEpoch,
      differences: differences,
      action: 'Ask a database administrator to run CREATE EXTENSION vector WITH SCHEMA public.',
    );
  }
}

final class _SchemaCatalog(final Set<String> tables) {
  final columns = <(String, String), Map<String, Object?>>{};
  final primaryKeys = <String, List<String>>{};
  final indexes = <String, Map<String, Object?>>{};
}

SchemaTable _postgresVectorTable(SchemaTable table) => SchemaTable(table.name, [
  for (final column in table.columns)
    SchemaColumn(
      column.name,
      column.name == 'embedding' ? 'PUBLIC.VECTOR' : column.type,
      notNull: column.notNull,
      defaultValue: column.defaultValue,
      primaryKey: column.primaryKey,
    ),
]);

bool _matchesPostgresType(String declared, Map<String, Object?> actual) => switch (declared) {
  'TEXT[]' => actual['data_type'] == 'ARRAY' && actual['udt_schema'] == 'pg_catalog' && actual['udt_name'] == '_text',
  'PUBLIC.VECTOR' =>
    actual['data_type'] == 'USER-DEFINED' && actual['udt_schema'] == 'public' && actual['udt_name'] == 'vector',
  _ => actual['data_type'] == _postgresType(declared),
};

String _postgresType(String declaredType) => switch (declaredType) {
  'TEXT' => 'text',
  'INTEGER' => 'bigint',
  'REAL' => 'double precision',
  'BLOB' => 'bytea',
  _ => declaredType.toLowerCase(),
};

bool _sameDefault(String? actual, String? expected, bool identity) {
  if (identity) return actual == null;
  if (expected == null) return actual == null;
  final normalized = actual?.toLowerCase().replaceAll(RegExp(r'[()\s]'), '').replaceAll('::text', '');
  final wanted = expected.toLowerCase().replaceAll(RegExp(r'[()\s]'), '').replaceAll('::text', '');
  return normalized == wanted;
}

List<String> _indexColumns(String definition) {
  final start = definition.lastIndexOf('(');
  final end = definition.lastIndexOf(')');
  if (start < 0 || end <= start) return const [];
  return definition
      .substring(start + 1, end)
      .split(',')
      .map((column) => column.trim().replaceAll('"', ''))
      .toList(growable: false);
}

bool _sameList(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

Map<String, Object?> _singleResult(List<Map<String, Object?>> rows, String name) {
  if (rows.length != 1) throw FormatException('$name must return one row');
  return rows.single;
}

int _resultFlag(Map<String, Object?> row, String name) {
  final value = row[name];
  if (value is! int || value != 0 && value != 1) throw FormatException('$name must be 0 or 1');
  return value;
}

String _resultString(Map<String, Object?> row, String name) {
  final value = row[name];
  if (value is! String) throw FormatException('$name must be text');
  return value;
}

int _resultInt(Map<String, Object?> row, String name) {
  final value = row[name];
  if (value is! int) throw FormatException('$name must be an integer');
  return value;
}

double _resultFiniteNumber(Map<String, Object?> row, String name) {
  final value = row[name];
  if (value is! num || !value.toDouble().isFinite) throw FormatException('$name must be finite numeric data');
  return value.toDouble();
}
