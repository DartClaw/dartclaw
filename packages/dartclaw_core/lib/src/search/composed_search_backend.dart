import 'package:dartclaw_core/dartclaw_core.dart' show MemoryResourceLimits;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../knowledge/evidence_locator.dart';
import '../storage/index_reconciler.dart';
import 'evidence_projection.dart';
import 'wiki_search_source.dart';

/// Reads persisted index health relative to one current canonical identity.
typedef SearchIndexHealthProbe = Future<IndexHealthEvidence> Function();

/// Request-level composition and current-index guard for personal memory, with
/// optional wiki and evidence retrieval.
final class ComposedSearchBackend implements SearchBackend {
  /// Hard output ceiling shared by retrieval surfaces.
  static const maxResults = MemoryResourceLimits.searchResults;

  final SearchBackend _personal;
  final WikiSearchSource? _wiki;
  final EvidenceSearch? _evidence;
  final SearchIndexHealthProbe? _indexHealthProbe;

  /// Creates the single composition owner for one configured search backend.
  new({
    required SearchBackend personal,
    WikiSearchSource? wiki,
    EvidenceSearch? evidence,
    SearchIndexHealthProbe? indexHealthProbe,
  }) : _personal = personal,
       _wiki = wiki,
       _evidence = evidence,
       _indexHealthProbe = indexHealthProbe;

  /// Runs one query only while the derived index remains current.
  static Future<({T? result, int? canonicalRevision, String? reason})> queryCurrentIndex<T>({
    required Future<T> Function() query,
    SearchIndexHealthProbe? indexHealthProbe,
  }) async {
    if (indexHealthProbe == null) {
      try {
        return (result: await query(), canonicalRevision: null, reason: null);
      } on Object {
        return (result: null, canonicalRevision: null, reason: 'searchFailure');
      }
    }

    late final IndexHealthEvidence before;
    try {
      before = await indexHealthProbe();
    } on Object {
      return (result: null, canonicalRevision: null, reason: 'indexHealthUnavailable');
    }
    if (!before.isCurrent(before.canonicalRevision, before.canonicalFingerprint)) {
      return (result: null, canonicalRevision: before.canonicalRevision, reason: 'indexNotCurrent');
    }

    T? result;
    Object? queryFailure;
    try {
      result = await query();
    } on Object catch (error) {
      queryFailure = error;
    }

    late final IndexHealthEvidence after;
    try {
      after = await indexHealthProbe();
    } on Object {
      return (result: null, canonicalRevision: before.canonicalRevision, reason: 'indexHealthUnavailable');
    }
    if (!after.isCurrent(after.canonicalRevision, after.canonicalFingerprint)) {
      return (result: null, canonicalRevision: after.canonicalRevision, reason: 'indexNotCurrent');
    }
    final unchanged =
        before.canonicalRevision == after.canonicalRevision &&
        before.canonicalFingerprint == after.canonicalFingerprint &&
        before.indexRevision == after.indexRevision &&
        before.indexFingerprint == after.indexFingerprint;
    if (!unchanged) {
      return (result: null, canonicalRevision: after.canonicalRevision, reason: 'indexChangedDuringSearch');
    }
    return queryFailure == null
        ? (result: result, canonicalRevision: after.canonicalRevision, reason: null)
        : (result: null, canonicalRevision: after.canonicalRevision, reason: 'searchFailure');
  }

  @override
  Future<MemorySearchOutcome> search(
    String query, {
    int limit = 10,
    String userId = 'owner',
    Set<SearchResultLayer>? layers,
    DomainLabels? anyLabelOf,
  }) async {
    if (query.trim().isEmpty) return const MemorySearchOutcome(results: []);
    final outputLimit = limit.clamp(1, maxResults);

    var personal = const MemorySearchOutcome(results: <MemorySearchResult>[]);
    List<MemorySearchResult> wiki;
    var wikiDegradations = const <MemorySearchDegradation>[];
    int? canonicalRevision;
    final includesPersonal = layers == null || layers.contains(SearchResultLayer.memory);
    if (includesPersonal) {
      MemorySearchOutcome? queried;
      final guarded = await queryCurrentIndex(
        query: () async => queried = await _personal.search(query, limit: outputLimit, userId: userId, layers: layers),
        indexHealthProbe: _indexHealthProbe,
      );
      canonicalRevision = guarded.canonicalRevision ?? guarded.result?.canonicalRevision;
      if (guarded.result case final result?) {
        personal = result;
      } else {
        final attempted = queried;
        personal = _degradedPersonal(
          MemorySearchOutcome(
            results: const [],
            degradedLayers: attempted?.degradedLayers ?? const [],
            degradations: attempted?.degradations ?? const [],
            canonicalRevision: canonicalRevision,
          ),
          guarded.reason!,
        );
      }
    }
    final evidence = _evidence;
    final pendingEvidence = evidence != null && (layers == null || layers.contains(SearchResultLayer.evidence))
        ? _searchEvidence(evidence, query, outputLimit, anyLabelOf)
        : null;
    final wikiSource = _wiki;
    if (wikiSource == null || layers != null && !layers.contains(SearchResultLayer.wiki)) {
      wiki = const [];
    } else {
      try {
        final scan = await wikiSource.searchScan(query, anyLabelOf: anyLabelOf);
        wiki = scan.results;
        wikiDegradations = scan.degradations;
        if (scan.degraded) {
          personal = MemorySearchOutcome(
            results: personal.results,
            degradedLayers: [
              ...{...personal.degradedLayers, 'wiki'},
            ],
            degradations: personal.degradations,
            canonicalRevision: personal.canonicalRevision,
          );
        }
      } on Object {
        wiki = const [];
        personal = MemorySearchOutcome(
          results: personal.results,
          degradedLayers: [
            ...{...personal.degradedLayers, 'wiki'},
          ],
          degradations: [
            ...personal.degradations,
            const MemorySearchDegradation(layer: 'wiki', reason: 'searchFailure'),
          ],
          canonicalRevision: personal.canonicalRevision,
        );
      }
    }

    final wikiPaths = {for (final result in wiki) _normalizedNativePath(result.locator)};
    final candidates = <MemorySearchResult>[
      for (final result in wiki)
        if (layers == null || layers.contains(SearchResultLayer.wiki)) result,
    ];
    for (final result in personal.results) {
      final nativePath = _normalizedNativePath(result.locator);
      if (nativePath.startsWith('wiki/') && wikiPaths.contains(nativePath)) {
        continue;
      }
      if (layers == null || layers.contains(_layerFor(result))) candidates.add(result);
    }
    final evidenceResult = pendingEvidence == null ? null : await pendingEvidence;
    if (evidenceResult != null) candidates.addAll(evidenceResult.results);
    final evidenceDegradations = evidenceResult?.degradations ?? const <MemorySearchDegradation>[];

    candidates.sort(_compareResults);
    final seen = <String>{};
    return MemorySearchOutcome(
      results: candidates
          .where((result) => seen.add('${result.role}:${result.locator}'))
          .take(outputLimit)
          .toList(growable: false),
      degradedLayers: {
        ...personal.degradedLayers,
        for (final degradation in evidenceDegradations) degradation.layer,
      }.toList(),
      degradations: [...personal.degradations, ...wikiDegradations, ...evidenceDegradations],
      canonicalRevision: canonicalRevision,
    );
  }

  @override
  Future<MemorySearchResult?> resolve(String locator, {String userId = 'owner'}) async {
    if (EvidenceLocator.tryParse(locator) != null) return null;
    final personal = await _personal.resolve(locator, userId: userId);
    final wiki = _wiki;
    return personal ?? (wiki == null ? null : await wiki.resolve(locator));
  }

  @override
  Future<void> indexAfterWrite() => _personal.indexAfterWrite();

  static Future<({List<MemorySearchResult> results, List<MemorySearchDegradation> degradations})> _searchEvidence(
    EvidenceSearch evidence,
    String query,
    int limit,
    DomainLabels? anyLabelOf,
  ) async {
    var degradations = const <MemorySearchDegradation>[];
    try {
      final hits = await evidence(
        query,
        limit: limit,
        anyLabelOf: anyLabelOf,
        diagnostics: (diagnostics) => degradations = diagnostics.degradations,
      );
      return (results: hits.map(EvidenceProjection.toSearchResult).toList(growable: false), degradations: degradations);
    } on Object {
      return (
        results: const <MemorySearchResult>[],
        degradations: const [MemorySearchDegradation(layer: 'evidence', reason: 'searchFailure')],
      );
    }
  }

  static int _compareResults(MemorySearchResult left, MemorySearchResult right) {
    final byScore = _sortScore(left).compareTo(_sortScore(right));
    if (byScore != 0) return byScore;
    final byRole = left.role.compareTo(right.role);
    return byRole != 0 ? byRole : left.locator.compareTo(right.locator);
  }

  // PostgreSQL rank is positive, while fused hybrid scores are negative.
  static double _sortScore(MemorySearchResult result) => result.role == 'evidence' ? -result.score.abs() : result.score;

  static String _normalizedNativePath(String locator) {
    return locator.replaceFirst(RegExp(r'^\./'), '').replaceAll('\\', '/');
  }

  static SearchResultLayer _layerFor(MemorySearchResult result) =>
      result.role == 'wiki' ? SearchResultLayer.wiki : SearchResultLayer.memory;

  static MemorySearchOutcome _degradedPersonal(MemorySearchOutcome outcome, String reason) => MemorySearchOutcome(
    results: outcome.results,
    degradedLayers: [
      ...{...outcome.degradedLayers, 'memory'},
    ],
    degradations: [
      ...outcome.degradations,
      if (!outcome.degradations.any((item) => item.layer == 'memory' && item.reason == reason))
        MemorySearchDegradation(layer: 'memory', reason: reason),
    ],
    canonicalRevision: outcome.canonicalRevision,
  );
}
