import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:uuid/uuid.dart';

import '../memory/memory_corpus_service.dart';
import '../storage/postgres_backend.dart';
import 'temporal_knowledge_graph_service.dart';
import 'wiki_page_store.dart';

typedef ImportStatus = ({String id, String phase, int revision, String digest});
typedef ImportObservation = Future<void> Function(
  String text,
  String source,
  String event,
  String job,
  String witness,
  Future<void> Function() check,
);

/// SQL owns the selected plan, graph and receipt. External destinations supply
/// their own proof before the next write is admitted.
final class KnowledgeImports(final DatabaseBackend db, final MemoryCorpusService corpus, final WikiPageStore wiki) {
  /// Startup recovery only reads protected stores and binds positive receipts.
  Future<void> reconcile() async {
    for (final item in await pending()) {
      try {
        await resolve(item);
      } on MemoryCorpusRecoveryRequired {
        // A missing destination leaves its conflict open without starving others.
      } on FileSystemException {
        continue;
      }
    }
  }

  Future<bool> holds(String target) async =>
      (await db.query('SELECT id FROM knowledge_imports WHERE target=?', [target])).isNotEmpty;

  /// Payload-free operation identity and the compare-and-set evidence.
  Future<List<ImportStatus>> pending() async => [
    for (final row in await db.query('SELECT id,phase,revision,digest FROM knowledge_imports ORDER BY id'))
      (
        id: row['id'] as String,
        phase: row['phase'] as String,
        revision: row['revision'] as int,
        digest: row['digest'] as String,
      ),
  ];

  Future<void> accept(String id, String digest, String target, Map<String, Object?> proposal) async {
    await db.execute(
      "INSERT INTO knowledge_imports(id,target,digest,proposal,phase,revision,evidence) VALUES (?,?,?,?,'ready',0,'{}')",
      [id, target, digest, jsonEncode(proposal)],
    );
  }

  /// Positive corpus markers and exact page postimages settle without dispatch.
  /// Only an offline holder can rule out a late page write on negative evidence.
  /// [acceptRecorded] permits an operator to recover a lost acknowledgement
  /// until the next transition. A delayed worker must still lose admission.
  Future<bool> resolve(
    ImportStatus expected, {
    bool offlineNoEffect = false,
    bool excludedLateCompletion = false,
    bool acceptRecorded = false,
  }) async {
    if (offlineNoEffect &&
        (!excludedLateCompletion ||
            db is! PostgresBackend ||
            (db as PostgresBackend).writer?.isReady != true ||
            PostgresInterlock.current != null)) {
      return false;
    }
    final row = await _read(expected.id);
    if (row == null || !['observing', 'writing'].contains(expected.phase)) return false;
    final disposition = '${expected.phase}:${offlineNoEffect ? 'no-effect' : 'verify'}';
    if (row.status != expected) {
      return acceptRecorded &&
          row.status.digest == expected.digest &&
          row.status.revision == expected.revision + 1 &&
          row.proof['disposition'] == disposition;
    }
    bool? committed;
    if (expected.phase == 'observing') {
      if (corpus.reviewInFlight) return false;
      final collection = row.proof['collection'] as String;
      final revision = row.proof['revision'] as int;
      committed = await corpus.reviewOutcome(collection, row.proof['witness'] as String, revision);
      if (committed == null &&
          offlineNoEffect &&
          corpus.matchesReviewCollection(collection) &&
          (await corpus.manifest()).collectionRevision >= revision) {
        committed = false;
      }
    } else {
      final page = _page(row.plan);
      final current = page.current;
      if (current == page.markdown) {
        committed = true;
      } else if (offlineNoEffect && current == page.reviewed) {
        committed = false;
      }
    }
    if (committed == null || committed == offlineNoEffect) return false;
    if (committed && expected.phase == 'observing') row.proof['next'] = (row.proof['next'] as int? ?? 0) + 1;
    // Both an observed commit and an excluded observation advance to ready.
    row.proof['disposition'] = disposition;
    await _advance(expected, committed && expected.phase == 'writing' ? 'archive' : 'ready', row.proof);
    return true;
  }

  Future<void> resume(String id, String digest, ImportObservation observe) async {
    var row = (await _read(id))!;
    if (row.status.digest != digest) throw StateError('Claimed input changed');
    if (row.status.phase == 'observing' || row.status.phase == 'writing') {
      if (!await resolve(row.status)) throw StateError('Awaiting proof for import $id');
      row = (await _read(id))!;
    }
    final plan = row.plan;
    var proof = row.proof;
    var status = row.status;
    final findings = plan['findings'] as List;
    final source = plan['source'] as String;
    while (status.phase == 'ready') {
      proof.remove('disposition');
      final index = proof['next'] as int? ?? 0;
      if (index == findings.length) {
        status = await db.transaction((tx) async {
          final graph = TemporalKnowledgeGraphService(tx);
          final labels = DomainLabels.parse(plan['domains'], field: 'domains');
          proof['facts'] = [
            for (final fact in (plan['facts'] as List).cast<Map<String, dynamic>>())
              await graph.addFact(
                entity: fact['entity'] as String,
                predicate: fact['predicate'] as String,
                value: fact['value'] as String,
                validFrom: fact['valid_from'] as String,
                validTo: fact['valid_to'] as String?,
                source: source,
                domains: labels,
              ),
          ];
          return _advance(status, 'page', proof, tx);
        });
        break;
      }
      final base = await corpus.selectPaths([]);
      final witness = 'inbox:${const Uuid().v4()}';
      proof.addAll({
        'witness': witness,
        'collection': base.corpus.index.metadata.collectionId,
        'revision': base.collectionRevision,
      });
      final admitted = await _advance(status, 'observing', proof);
      Future<void> check() async {
        if ((await _read(id))?.status != admitted) throw StateError('Stale import');
        PostgresInterlock.current?.checkAdmission();
      }

      // Corpus writes run on the workspace queue. Bind the caller's admission
      // here so a new writer does not inherit the queue creator's expired lease.
      await observe(
        findings[index] as String,
        source,
        plan['event'] as String,
        plan['job'] as String,
        witness,
        Zone.current.bindCallback(check),
      );
      if (!await resolve(admitted)) throw StateError('Unconfirmed observation for $id');
      final updated = (await _read(id))!;
      if (updated.proof['next'] != index + 1) throw StateError('Observation not committed: $index');
      status = updated.status;
      proof = updated.proof;
    }
    if (status.phase == 'page') {
      final page = _page(plan);
      if (page.current != page.reviewed) {
        throw StateError('Reviewed page changed');
      }
      status = await _advance(status, 'writing', proof);
      PostgresInterlock.current?.checkAdmission();
      page.commit();
      if (!await resolve(status)) throw StateError('Unconfirmed wiki write for $id');
    }
  }

  WikiPageWrite _page(Map<String, dynamic> plan) => WikiPageWrite(
    file: wiki.pageFile(plan['slug'] as String),
    outcome: WikiPageOutcome.values.byName(plan['outcome'] as String),
    reviewed: plan['reviewed'] as String?,
    markdown: plan['markdown'] as String,
  );

  Future<({ImportStatus status, Map<String, dynamic> plan, Map<String, dynamic> proof})?> _read(String id) async {
    final row = (await db.query('SELECT * FROM knowledge_imports WHERE id=?', [id])).firstOrNull;
    if (row == null) return null;
    return (
      status: (
        id: id,
        phase: row['phase'] as String,
        revision: row['revision'] as int,
        digest: row['digest'] as String,
      ),
      plan: jsonDecode(row['proposal'] as String) as Map<String, dynamic>,
      proof: jsonDecode(row['evidence'] as String) as Map<String, dynamic>,
    );
  }

  Future<ImportStatus> _advance(
    ImportStatus from,
    String phase,
    Map<String, dynamic> proof, [
    DatabaseBackend? tx,
  ]) async {
    final count = await (tx ?? db).execute(
      "UPDATE knowledge_imports SET phase=?,revision=revision+1,evidence=?,target=CASE WHEN ?='archive' THEN NULL ELSE target END WHERE id=? AND revision=? AND phase=? AND digest=?",
      [phase, jsonEncode(proof), phase, from.id, from.revision, from.phase, from.digest],
    );
    if (count != 1) throw StateError('Stale knowledge import receipt');
    return (id: from.id, phase: phase, revision: from.revision + 1, digest: from.digest);
  }

  Future<void> archived(String id, String digest) async {
    await db.execute("DELETE FROM knowledge_imports WHERE id=? AND digest=? AND phase='archive'", [id, digest]);
  }
}
