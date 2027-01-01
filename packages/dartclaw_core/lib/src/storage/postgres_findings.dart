part of 'postgres_conversations.dart';

// The session owner already holds its lifetime lock. Sections sharing an extraction
// settle here in one transaction. List readers never open protected bodies.
final class _FindingsRows(final DatabaseBackend tx, final String id, final int lifetime, final String principal) {
  Future<Map<String, dynamic>> load({String? detail}) async {
    final rows = await tx.query(
      '''SELECT id,kind,audience,header,CASE WHEN kind='cursors' OR id=? OR id=(
        SELECT header::jsonb->>'summary_id' FROM conversation_findings WHERE id=? AND session_id=? AND lifetime=?
      ) THEN body END AS detail
      FROM conversation_findings WHERE session_id=? AND lifetime=? ORDER BY created_at,id''',
      [detail, detail, id, lifetime, id, lifetime],
    );
    final store = <String, dynamic>{};
    for (final row in rows) {
      final kind = row['kind'] as String;
      final section = store.putIfAbsent(kind, () => <String, dynamic>{}) as Map<String, dynamic>;
      final data = jsonDecode((row['detail'] ?? row['header']) as String);
      section[kind == 'cursors' ? row['audience']! as String : row['id']! as String] = data;
    }
    final reviews = store['reviews'] as Map?;
    if (reviews != null) {
      final operations = await tx.query(
        """SELECT review_id,kind,CASE WHEN review_id=? THEN protected END AS seal
           FROM review_operations WHERE session_id=? AND lifetime=? AND status<>'rolled_back' ORDER BY kind""",
        [detail, id, lifetime],
      );
      for (final operation in operations) {
        final review = reviews[operation['review_id']] as Map?;
        if (review == null) continue;
        final seal = operation['seal'] as String?;
        review[operation['kind']] = seal == null ? true : jsonDecode(seal);
      }
    }
    return store;
  }

  Future<void> save(Map<String, dynamic> prior, Map<String, dynamic> next) async {
    for (final kind in ['reviews', 'summaries', 'cursors']) {
      final before = prior[kind] as Map? ?? const {};
      final values = next.remove(kind) as Map? ?? const {};
      for (final key in before.keys.where((key) => !values.containsKey(key))) {
        await tx.execute('DELETE FROM conversation_findings WHERE id=? AND session_id=? AND lifetime=? AND kind=?', [
          key,
          id,
          lifetime,
          kind,
        ]);
      }
      for (final entry in values.entries) {
        final key = entry.key as String;
        final row = entry.value;
        if (row == before[key]) continue;
        // A projected header carried forward by the caller has no body to replace.
        if (kind != 'cursors' && !(row as Map).containsKey('versions')) continue;
        final header = switch (kind) {
          'summaries' => {
            'scope': row['scope'],
            'base_collection': row['base_collection'],
            'created_at': row['created_at'],
            'summary': {
              for (final field in ['first', 'last', 'review_id']) field: row['summary'][field],
              'findings': (row['summary']['findings'] as List).isEmpty ? [] : [true],
            },
          },
          'reviews' => {
            for (final field in [
              'id',
              'source_session',
              'principal',
              'created_at',
              'summary_id',
              'reviewed_position',
              'evidence',
              'member_digests',
              'base_collection',
              'base_revision',
              'position',
            ])
              if ((row as Map).containsKey(field)) field: row[field],
            'count': (row['changes'] as List).length,
          },
          _ => row,
        };
        final audience = switch (kind) {
          'summaries' when row['scope'] != 'personal' => row['scope'],
          'cursors' => key,
          _ => principal,
        };
        final body = kind == 'reviews'
            ? await _prepareOperations(
                key,
                Map<String, dynamic>.of(row as Map<String, dynamic>),
                before[key] as Map<String, dynamic>?,
              )
            : row;
        final record = kind == 'cursors' ? jsonEncode([id, lifetime, key]) : key;
        await tx.execute(
          '''INSERT INTO conversation_findings(id,session_id,lifetime,kind,audience,created_at,header,body)
          VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET header=EXCLUDED.header,body=EXCLUDED.body
          WHERE conversation_findings.session_id=excluded.session_id AND conversation_findings.lifetime=excluded.lifetime AND conversation_findings.kind=excluded.kind''',
          [
            record,
            id,
            lifetime,
            kind,
            audience,
            kind == 'cursors' ? DateTime.now().toUtc().toIso8601String() : row['created_at'],
            jsonEncode(header),
            jsonEncode(body),
          ],
        );
      }
    }
  }

  // A reversal reads the existing approval but stages only its own operation.
  Future<Map<String, dynamic>> _prepareOperations(
    String key,
    Map<String, dynamic> row,
    Map<String, dynamic>? before,
  ) async {
    for (final operation in ['approval', 'reversal']) {
      final seal = row.remove(operation);
      if (seal == null || before?[operation] != null) continue;
      if (seal is! Map<String, dynamic>) throw StateError('Review receipt missing');
      final revision = seal['visible']['committed_revision'] as int;
      final witness = PostgresConversations.reviewWitness(seal);
      final inserted = await tx.execute(
        """INSERT INTO review_operations(id,review_id,session_id,lifetime,principal,collection_id,kind,expected_revision,witness,protected,status,pending_principal)
              VALUES(?,?,?,?,?,?,?,?,?,?,'pending',?) ON CONFLICT(review_id,kind) DO UPDATE SET
                id=excluded.id,expected_revision=excluded.expected_revision,witness=excluded.witness,protected=excluded.protected,
                status='pending',pending_principal=excluded.principal WHERE review_operations.status='rolled_back'""",
        [
          seal['witness_nonce'],
          key,
          id,
          lifetime,
          principal,
          row['base_collection'],
          operation,
          revision - 1,
          witness,
          jsonEncode(seal),
          principal,
        ],
      );

      if (inserted != 1) throw StateError('Review decision changed');
    }
    return row;
  }
}
