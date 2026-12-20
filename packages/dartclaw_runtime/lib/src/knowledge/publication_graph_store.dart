import 'package:dartclaw_kernel/dartclaw_kernel.dart';

abstract interface class PublicationGraphStore {
  Future<String> publicationBase(String entity, String predicate);
  Future<int?> publishedFact(String witness);
  Future<int?> publish({
    required String entity,
    required String predicate,
    required String base,
    required String witness,
    required Future<int?> Function() write,
    required Future<bool> Function() stillAllowed,
  });
}

/// Serializes an exact publication and its receipt against the canonical graph backend.
final class PostgresPublicationGraphStore implements PublicationGraphStore {
  const new(this._backend);
  final DatabaseBackend _backend;

  /// Fingerprint of the destination's timeline, including edits that preserve a fact ID.
  @override
  Future<String> publicationBase(String entity, String predicate) async =>
      (await _backend.query(
            "SELECT encode(sha256(convert_to(COALESCE(jsonb_agg(to_jsonb(f) ORDER BY id)::text, '[]'), 'UTF8')), 'hex') AS fingerprint "
            'FROM kg_facts f WHERE entity = ? AND predicate = ?',
            [entity, predicate],
          )).single['fingerprint']
          as String;

  /// Resolves an opaque decision witness to the canonical fact it committed.
  @override
  Future<int?> publishedFact(String witness) async =>
      (await _backend.query('SELECT id FROM kg_facts WHERE publication_witness = ?', [witness])).singleOrNull?['id']
          as int?;

  /// Commits the normal fact write and its private witness in one transaction.
  @override
  Future<int?> publish({
    required String entity,
    required String predicate,
    required String base,
    required String witness,
    required Future<int?> Function() write,
    required Future<bool> Function() stillAllowed,
  }) => _backend.transaction((tx) async {
    // Serialize the base check with ordinary inserts and invalidations, including other connections.
    await tx.execute('LOCK TABLE kg_facts IN SHARE ROW EXCLUSIVE MODE');
    final saved = await publishedFact(witness);
    if (saved != null) return saved;
    if (base != await publicationBase(entity, predicate) || !await stillAllowed()) return null;
    final id = await write();
    if (id == null) return null;
    final sealed = await tx.execute('UPDATE kg_facts SET publication_witness = ? WHERE id = ?', [witness, id]);
    if (sealed != 1 || !await stillAllowed()) throw StateError('Publication lost authorization before commit');
    return id;
  });
}
