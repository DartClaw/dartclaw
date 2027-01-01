import 'package:dartclaw_kernel/dartclaw_kernel.dart' show FullTextIndex, SearchDocument;

import 'canonical_memory.dart';
import 'memory_corpus.dart';
import 'memory_corpus_service.dart';
import 'memory_documents.dart';
import 'memory_index_projection.dart';

/// Result of a pruning operation.
typedef PruneResult = ({int entriesArchived, int duplicatesRemoved, int entriesRemaining, int finalSizeBytes});

/// Archives aged topic entries and removes exact replays from the canonical corpus.
class MemoryPruner {
  /// Full-text memory index synchronized after corpus commits.
  final FullTextIndex memoryIndex;

  /// Age threshold in days after which entries are archived.
  final int archiveAfterDays;
  final MemoryCorpusService _corpusService;

  /// Creates a pruner for the corpus owned by [corpusService].
  new({required MemoryCorpusService corpusService, required this.memoryIndex, this.archiveAfterDays = 90})
    : _corpusService = corpusService {
    if (archiveAfterDays <= 0) {
      throw ArgumentError.value(archiveAfterDays, 'memory.pruning.archive_after_days', 'must be a positive integer');
    }
  }

  /// Archives parsed entries and removes canonical exact replay duplicates.
  Future<PruneResult> prune() async {
    while (true) {
      final manifest = await _corpusService.manifest();
      var priorIds = <String>{};
      final changed = await _corpusService.changeSelected<({PruneResult result, List<SearchDocument> rows})>(
        expectedRevision: manifest.collectionRevision,
        include: (role, _) => const {MemoryRole.topic, MemoryRole.archive, MemoryRole.audit}.contains(role),
        paths: const ['MEMORY.archive.md', 'MEMORY.audit.md'],
        prepare: (corpus) {
          priorIds = {
            for (final topic in corpus.topics) ...topic.entries.map((entry) => entry.id),
            ...?corpus.archive?.entries.map((entry) => entry.id),
          };
          return _preparePrune(corpus);
        },
        afterCommit: (prepared, _) async {
          if (!_corpusService.hasPostCommitProjection) {
            await memoryIndex.upsert(prepared.rows, userId: 'owner', retire: priorIds);
          }
        },
      );
      if (changed.wasStale) continue;
      return changed.value!.result;
    }
  }

  MemoryCorpusChange<({PruneResult result, List<SearchDocument> rows})> _preparePrune(CanonicalMemoryCorpus corpus) {
    final all = corpus.topics.expand((document) => document.entries).toList();
    final (:survivors, :duplicates) = _deduplicate(all);
    final cutoff = DateTime.now().toUtc().subtract(Duration(days: archiveAfterDays));
    final retained = survivors.where((entry) => !entry.updated.isBefore(cutoff)).toList();
    final archived = survivors.where((entry) => entry.updated.isBefore(cutoff)).toList();
    final topics = <String, List<CanonicalMemoryEntry>>{};
    for (final entry in retained) {
      (topics[entry.topic] ??= []).add(entry);
    }
    final topicDocuments = topics.entries.map((entry) => MemoryTopicDocument(topic: entry.key, entries: entry.value));
    final priorityById = {for (final entry in corpus.index.entries) entry.id: entry.priority};
    final indexEntries = retained.map(
      (entry) => MemoryIndexEntry(
        id: entry.id,
        revision: entry.revision,
        topic: entry.topic,
        summary: entry.summary,
        updated: entry.updated,
        priority: priorityById[entry.id] ?? 0,
      ),
    );
    final archiveEntries = {...corpus.archive?.entries ?? const <CanonicalMemoryEntry>[], ...archived}.toList();
    final deletedAt = DateTime.now().toUtc();
    final audits = [
      ...corpus.audit?.records ?? const <MemoryDeletionAudit>[],
      for (final duplicate in duplicates)
        MemoryDeletionAudit(
          entryId: duplicate.id,
          deletedAt: deletedAt,
          reason: 'exact replay duplicate',
          provenance: duplicate.provenance,
        ),
    ];
    final replacement = CanonicalMemoryCorpus(
      index: MemoryIndexDocument(metadata: corpus.index.metadata, entries: indexEntries),
      topics: topicDocuments,
      archive: archiveEntries.isEmpty ? null : MemoryArchiveDocument(entries: archiveEntries),
      observations: corpus.observations,
      learnings: corpus.learnings,
      errors: corpus.errors,
      audit: audits.isEmpty ? null : MemoryAuditDocument(records: audits),
      verbatimMembers: corpus.verbatimMembers,
    );
    final rows = MemoryIndexProjection.documents(replacement);
    final result = (
      entriesArchived: archived.length,
      duplicatesRemoved: duplicates.length,
      entriesRemaining: retained.length,
      finalSizeBytes: replacement.byteInventory()['MEMORY.md']!.length,
    );
    return MemoryCorpusChange(value: (result: result, rows: rows), replacement: replacement);
  }

  ({List<CanonicalMemoryEntry> survivors, List<CanonicalMemoryEntry> duplicates}) _deduplicate(
    List<CanonicalMemoryEntry> entries,
  ) {
    final ordered = [...entries]
      ..sort((left, right) {
        final byCreated = left.created.compareTo(right.created);
        return byCreated != 0 ? byCreated : left.id.compareTo(right.id);
      });
    final survivors = <CanonicalMemoryEntry>[];
    final duplicates = <CanonicalMemoryEntry>[];
    final replayKeys = <({String topic, String content, MemorySourceRef source})>{};
    for (final candidate in ordered) {
      final source = candidate.provenance;
      final key = source.isExactReplayOf(source)
          ? (topic: candidate.topic, content: _normalizeContent(candidate.content), source: source)
          : null;
      if (key != null && !replayKeys.add(key)) {
        duplicates.add(candidate);
      } else {
        survivors.add(candidate);
      }
    }
    return (survivors: survivors, duplicates: duplicates);
  }

  String _normalizeContent(String value) => value.trim().replaceAll(RegExp(r'\s+'), ' ');
}
