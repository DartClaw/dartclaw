import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

import '../search/evidence_projection.dart';
import '../search/vector_index.dart';
import '../search/postgres_fts_index.dart';
import '../storage/postgres_domain_labels.dart';
import '../storage/kv_service.dart';
import 'evidence_locator.dart';
import 'evidence_record.dart';

/// How a drop changes the records absent from it.
enum EvidenceDropMode {
  /// Tombstone live records of the source that the drop omits.
  snapshot,

  /// Leave records absent from the drop untouched.
  append,
}

/// The mutually exclusive changes made by a single drop.
typedef EvidenceDropResult = ({int inserted, int updated, int unchanged, int restored, int tombstoned});

/// Transaction owner for applying one source's evidence drop.
final class EvidenceStore {
  static final _log = Logger('EvidenceStore');

  /// Uses the prepared task-store backend and its evidence text-search language.
  const new(this._backend, {String ftsLanguage = 'english', this.afterCommit}) : _ftsLanguage = ftsLanguage;

  final DatabaseBackend _backend;
  final String _ftsLanguage;

  /// Called with changed projection locators after the transaction commits.
  final Future<void> Function(Set<String> locators)? afterCommit;

  Future<void> archived(String id) => KvService.postgres(_backend).delete('evidence-claim:$id');

  /// Applies validated records atomically. An empty snapshot tombstones the
  /// source's live records, so callers must authorize that case before applying.
  /// A durable file [claim] stays bound to its exact digest until [archived].
  Future<EvidenceDropResult> applyDrop({
    required String source,
    required EvidenceDropMode mode,
    required List<EvidenceRecordInput> records,
    ({String id, String digest, String name})? claim,
  }) async {
    final (result, changed) = await _backend.transaction((tx) async {
      final documents = <SearchDocument>[];
      final retired = <String>{};
      final kv = KvService.postgres(tx);
      if (claim != null) {
        final key = 'evidence-claim:${claim.id}';
        final receipt = await kv.get(key);
        if (receipt != null) {
          if (receipt != claim.digest) throw StateError('Claimed evidence changed');
          return ((inserted: 0, updated: 0, unchanged: records.length, restored: 0, tombstoned: 0), <String>{});
        }
        await kv.set(key, claim.digest);
      }
      final slack = EvidenceLocator.hostedSlack(source);
      if (slack && claim != null) {
        final key = 'slack_history_cursor:${source.substring(6)}';
        final pendingKey = 'pending:$key';
        final pending = await kv.get(pendingKey);
        if (pending != null) {
          final range = jsonDecode(pending) as List;
          if (range[2] == claim.digest && range[3] == claim.name) {
            if (mode != EvidenceDropMode.append ||
                await kv.get(key) != range[0] ||
                await tx.execute('DELETE FROM server_kv WHERE key=? AND value=?', [pendingKey, pending]) != 1) {
              throw StateError('Slack range changed');
            }
            await kv.set(key, range[1] as String);
          }
        }
      }
      final selective = mode == EvidenceDropMode.append || slack;
      final rows = await tx.query(
        'SELECT external_id, content_hash, tombstoned_at FROM evidence_records WHERE source = ?'
        "${selective ? ' AND external_id IN (SELECT json_array_elements_text(?::json))' : ''}",
        [
          source,
          if (selective) jsonEncode([for (final record in records) record.externalId]),
        ],
      );
      final existing = {for (final row in rows) row['external_id']! as String: row};
      var inserted = 0;
      var updated = 0;
      var unchanged = 0;
      var restored = 0;
      var tombstoned = 0;
      for (final record in records) {
        final previous = existing.remove(record.externalId);
        final locator = EvidenceLocator(source, record.externalId)..validateSize();
        // Historical Slack rows (including tombstones) are editable only offline.
        if (slack && previous != null) {
          unchanged++;
          continue;
        }

        final createdAt = record.createdAt.toUtc().toIso8601String();
        final metadata = jsonEncode(record.metadata);
        final contentHash = _hash(record);

        if (previous == null) {
          inserted++;
        } else if (previous['tombstoned_at'] != null) {
          restored++;
        } else if (previous['content_hash'] != contentHash) {
          updated++;
        } else {
          unchanged++;
          if (selective) documents.add(EvidenceProjection.toDocument(locator, record));
          continue;
        }

        documents.add(EvidenceProjection.toDocument(locator, record));
        await tx.execute(
          '''
          INSERT INTO evidence_records
            (source, external_id, title, body, url, author, created_at, domains, metadata, content_hash)
          VALUES (?, ?, ?, ?, ?, ?, ?, ${PostgresDomainLabels.placeholder}, ?, ?)
          ON CONFLICT (source, external_id) DO UPDATE SET
            title = EXCLUDED.title, body = EXCLUDED.body, url = EXCLUDED.url, author = EXCLUDED.author,
            created_at = EXCLUDED.created_at, domains = EXCLUDED.domains, metadata = EXCLUDED.metadata,
            content_hash = EXCLUDED.content_hash, tombstoned_at = NULL
          ''',
          [
            source,
            record.externalId,
            record.title,
            record.body,
            record.url,
            record.author,
            createdAt,
            PostgresDomainLabels.parameter(record.domains),
            metadata,
            contentHash,
          ],
        );
      }
      if (!selective) {
        final now = DateTime.now().toUtc().toIso8601String();
        for (final entry in existing.entries) {
          if (entry.value['tombstoned_at'] != null) continue;
          await tx.execute('UPDATE evidence_records SET tombstoned_at = ? WHERE source = ? AND external_id = ?', [
            now,
            source,
            entry.key,
          ]);
          retired.add(EvidenceLocator(source, entry.key).toString());
          tombstoned++;
        }
      }
      final projection = PostgresFtsIndex.withinTransaction(
        tx,
        table: PostgresFtsTable.evidenceChunks,
        language: _ftsLanguage,
      );
      await projection.upsert(documents, userId: EvidenceProjection.userId, retire: retired);
      return (
        (inserted: inserted, updated: updated, unchanged: unchanged, restored: restored, tombstoned: tombstoned),
        Set<String>.unmodifiable({...documents.map((document) => document.id), ...retired}),
      );
    });
    if (changed.isNotEmpty) {
      try {
        await afterCommit?.call(changed);
      } catch (error, stackTrace) {
        _log.warning('Evidence vector synchronization failed after commit', error, stackTrace);
      }
    }
    return result;
  }

  /// Restores live labels and chunks even when ingestion recorded an unchanged digest.
  Future<void> rebuildIndex() => _backend.transaction((tx) async {
    final projection = PostgresFtsIndex.withinTransaction(
      tx,
      table: PostgresFtsTable.evidenceChunks,
      language: _ftsLanguage,
    );
    await projection.replaceAll(const [], userId: EvidenceProjection.userId);
    EvidenceLocator? cursor;
    while (true) {
      final rows = await tx.query(
        """SELECT source, external_id, title, body, url, author, created_at, ${PostgresDomainLabels.projection('domains')} AS labels
           FROM evidence_records WHERE tombstoned_at IS NULL
           ${cursor == null ? '' : 'AND (source,external_id) > (?,?)'}
           ORDER BY source, external_id LIMIT 128""",
        [
          if (cursor != null) ...[cursor.source, cursor.externalId],
        ],
      );
      if (rows.isEmpty) return;
      final documents = <SearchDocument>[];
      for (final row in rows) {
        final locator = EvidenceLocator(row['source'] as String, row['external_id'] as String);
        documents.add(EvidenceProjection.toDocument(locator, _record(locator.externalId, row)));
        cursor = locator;
      }
      await projection.upsert(documents, userId: EvidenceProjection.userId);
    }
  });

  static EvidenceRecordInput _record(String externalId, Map<String, Object?> row, {String? replacement}) =>
      EvidenceRecordInput(
        externalId: externalId,
        title: row['title'] as String?,
        body: replacement ?? row['body'] as String,
        url: row['url'] as String,
        author: row['author'] as String,
        createdAt: DateTime.parse(row['created_at'] as String),
        domains: PostgresDomainLabels.decode(row['labels'] as String),
        metadata: row['metadata'] == null ? const {} : jsonDecode(row['metadata'] as String) as Map<String, dynamic>,
      );

  static String _hash(EvidenceRecordInput record) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            record.title,
            record.body,
            record.url,
            record.author,
            record.createdAt.toUtc().toIso8601String(),
            record.domains.values,
            record.metadata,
          ]),
        ),
      )
      .toString();

  /// Returns only the digest required by the offline maintenance command.
  Future<String?> currentDigest(EvidenceLocator locator) async =>
      (await _backend.query(
            'SELECT content_hash FROM evidence_records WHERE source=? AND external_id=? AND tombstoned_at IS NULL',
            [locator.source, locator.externalId],
          )).firstOrNull?['content_hash']
          as String?;

  /// Counts tombstones by whether their original payload is still retained.
  Future<({int withdrawn, int purged})> retentionCounts() async {
    final row = (await _backend.query("""
      SELECT count(*) FILTER (WHERE url <> '') AS withdrawn, count(*) FILTER (WHERE url = '') AS purged
      FROM evidence_records WHERE tombstoned_at IS NOT NULL
      """)).single;
    return (withdrawn: row['withdrawn'] as int, purged: row['purged'] as int);
  }

  /// Keep the tombstone and digest to refuse a replay through the Slack importer.
  Future<void> purgeWithdrawn(EvidenceLocator locator, String expected) async {
    if (!EvidenceLocator.hostedSlack(locator.source)) throw ArgumentError('Expected Slack evidence');
    await _backend.transaction((tx) async {
      final count = await tx.execute(
        """UPDATE evidence_records SET body='',title=NULL,url='',author='',metadata='{}',domains='{}'
        WHERE source=? AND external_id=? AND content_hash=? AND tombstoned_at IS NOT NULL""",
        [locator.source, locator.externalId, expected],
      );
      if (count != 1) throw StateError('Expected withdrawn evidence with matching digest');
      await _removeCopies(tx, locator);
    });
  }

  Future<void> _removeCopies(DatabaseBackend tx, EvidenceLocator locator) async {
    final index = PostgresFtsIndex.withinTransaction(
      tx,
      table: PostgresFtsTable.evidenceChunks,
      language: _ftsLanguage,
    );
    await index.delete([locator.toString()], userId: EvidenceProjection.userId);
    if (await PostgresVectorIndex(tx, table: VectorTable.evidenceChunks).isInstalled()) {
      await tx.execute('DELETE FROM evidence_vectors WHERE user_id=? AND document_id=?', [
        EvidenceProjection.userId,
        locator.toString(),
      ]);
    }
  }

  /// Edits require the original, live identity and digest under the offline writer.
  Future<void> editSlack(EvidenceLocator locator, String expected, {String? replacement}) async {
    if (!EvidenceLocator.hostedSlack(locator.source) || replacement?.trim().isEmpty == true) {
      throw ArgumentError('Expected Slack evidence and a non-empty correction');
    }
    final args = [locator.source, locator.externalId, expected];
    await _backend.transaction((tx) async {
      final rows = await tx.query(
        """SELECT title,url,author,created_at,${PostgresDomainLabels.projection('domains')} AS labels,metadata
           FROM evidence_records WHERE source=? AND external_id=? AND content_hash=? AND tombstoned_at IS NULL FOR UPDATE""",
        args,
      );
      if (rows.isEmpty) throw StateError('Slack evidence missing or changed');
      if (replacement == null) {
        await tx.execute(
          'UPDATE evidence_records SET tombstoned_at=? WHERE source=? AND external_id=? AND content_hash=?',
          [DateTime.timestamp().toIso8601String(), ...args],
        );
        await _removeCopies(tx, locator);
      } else {
        final record = _record(locator.externalId, rows.single, replacement: replacement);
        await tx.execute(
          'UPDATE evidence_records SET body=?,content_hash=? WHERE source=? AND external_id=? AND content_hash=?',
          [replacement, _hash(record), ...args],
        );
        await PostgresFtsIndex.withinTransaction(
          tx,
          table: PostgresFtsTable.evidenceChunks,
          language: _ftsLanguage,
        ).upsert([EvidenceProjection.toDocument(locator, record)], userId: EvidenceProjection.userId);
      }
    });
  }

  /// Returns a live record whose labels overlap [anyLabelOf], or null.
  Future<EvidenceRecord?> recordByLocator(String locator, {DomainLabels? anyLabelOf}) async {
    final id = EvidenceLocator.tryParse(locator);
    if (id == null) return null;
    final rows = await _backend.query(
      '''
      SELECT title, body, url, author, created_at, ${PostgresDomainLabels.projection('domains')} AS domains
      FROM evidence_records
      WHERE source = ? AND external_id = ? AND tombstoned_at IS NULL
      ${anyLabelOf == null ? '' : 'AND ${PostgresDomainLabels.overlap('domains')}'}
      ''',
      [id.source, id.externalId, if (anyLabelOf != null) PostgresDomainLabels.parameter(anyLabelOf)],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return (
      locator: id,
      title: row['title'] as String?,
      body: row['body'] as String,
      url: row['url'] as String,
      author: row['author'] as String,
      createdAt: DateTime.parse(row['created_at'] as String),
      domains: PostgresDomainLabels.decode(row['domains'] as String),
    );
  }
}
