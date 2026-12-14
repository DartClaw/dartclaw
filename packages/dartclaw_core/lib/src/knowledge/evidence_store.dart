import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

import '../search/evidence_projection.dart';
import '../search/postgres_fts_index.dart';
import '../storage/postgres_domain_labels.dart';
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

  /// Applies validated records atomically. An empty snapshot tombstones the
  /// source's live records, so callers must authorize that case before applying.
  Future<EvidenceDropResult> applyDrop({
    required String source,
    required EvidenceDropMode mode,
    required List<EvidenceRecordInput> records,
  }) async {
    final (result, changed) = await _backend.transaction((tx) async {
      final documents = <SearchDocument>[];
      final retired = <String>{};
      final rows = await tx.query(
        'SELECT external_id, content_hash, tombstoned_at FROM evidence_records WHERE source = ?',
        [source],
      );
      final existing = {for (final row in rows) row['external_id']! as String: row};
      var inserted = 0;
      var updated = 0;
      var unchanged = 0;
      var restored = 0;
      var tombstoned = 0;
      for (final record in records) {
        final previous = existing.remove(record.externalId);
        final createdAt = record.createdAt.toUtc().toIso8601String();
        final metadata = jsonEncode(record.metadata);
        final contentHash = sha256
            .convert(
              utf8.encode(
                jsonEncode([
                  record.title,
                  record.body,
                  record.url,
                  record.author,
                  createdAt,
                  record.domains.values,
                  record.metadata,
                ]),
              ),
            )
            .toString();

        if (previous == null) {
          inserted++;
        } else if (previous['tombstoned_at'] != null) {
          restored++;
        } else if (previous['content_hash'] != contentHash) {
          updated++;
        } else {
          unchanged++;
          continue;
        }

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
        documents.add(EvidenceProjection.toDocument(EvidenceLocator(source, record.externalId), record));
      }
      if (mode == EvidenceDropMode.snapshot) {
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
