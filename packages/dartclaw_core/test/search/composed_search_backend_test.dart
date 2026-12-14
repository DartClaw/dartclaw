import 'dart:async';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

void main() {
  test('starts independent evidence and wiki retrieval before either finishes', () async {
    final finish = Completer<void>();
    final started = <String>[];
    final wiki = _RecordingWiki()
      ..beforeResult = () {
        started.add('wiki');
        return finish.future;
      };
    final backend = ComposedSearchBackend(
      personal: _RecordingPersonalBackend(),
      wiki: wiki,
      evidence: (query, {required limit, anyLabelOf, diagnostics}) async {
        started.add('evidence');
        await finish.future;
        diagnostics?.call(
          SearchDiagnostics(
            candidates: const [],
            degradations: const [MemorySearchDegradation(layer: 'evidence', reason: 'vectorQueryFailed')],
          ),
        );
        return [];
      },
    );

    final search = backend.search('deploys');
    await Future<void>.delayed(Duration.zero);
    final inFlight = [...started];
    finish.complete();

    expect((await search).degradations.single.reason, 'vectorQueryFailed');
    expect(inFlight, ['evidence', 'wiki']);
  });

  test('composes attributed evidence with trusted wiki and preserves corpus ranking', () async {
    final wiki = _RecordingWiki()
      ..results = const [
        MemorySearchResult(
          text: 'Deploys run on Fridays',
          source: 'wiki/deploy.md',
          score: -1000,
          role: 'wiki',
          provenance: 'human-authored',
        ),
      ];
    final personal = _RecordingPersonalBackend()
      ..results = const [MemorySearchResult(text: 'Other memory', source: 'memory', score: 0)];
    final labels = DomainLabels.parse(['eng', 'public'], field: 'domains');
    final received = <DomainLabels?>[];
    var mode = 'hits';
    final backend = ComposedSearchBackend(
      personal: personal,
      wiki: wiki,
      evidence: (query, {required limit, anyLabelOf, diagnostics}) async {
        received.add(anyLabelOf);
        if (mode == 'failure') throw StateError('index failed');
        if (mode == 'empty') return [];
        return [
          for (final (id, score) in [('best', 0.8), ('second', 0.1)])
            SearchResult(
              id: 'evidence:git%3Arepo:$id',
              chunk: 'Deploys moved to Tuesdays',
              chunkIndex: 0,
              metadata: const {'url': 'https://example.test/commit', 'author': 'Kim'},
              timestamp: DateTime.utc(2026),
              score: mode == 'hybrid' ? -score : score,
            ),
        ];
      },
    );

    final outcome = await backend.search('deploys', anyLabelOf: labels);
    expect(outcome.map((result) => result.locator), [
      'wiki/deploy.md',
      'evidence:git%3Arepo:best',
      'evidence:git%3Arepo:second',
      'memory',
    ]);
    expect(outcome.first.toRetrievalJson().keys, ['role', 'snippet', 'provenance', 'locator', 'score']);
    expect(outcome.elementAt(1).toRetrievalJson(), {
      'role': 'evidence',
      'snippet': 'Deploys moved to Tuesdays',
      'provenance': 'third-party',
      'locator': 'evidence:git%3Arepo:best',
      'score': 0.8,
      'url': 'https://example.test/commit',
      'author': 'Kim',
    });
    expect(await backend.resolve('evidence:git%3Arepo:best'), isNull);
    await backend.search('deploys', layers: const {SearchResultLayer.memory});
    await backend.search('deploys', layers: const {SearchResultLayer.memory, SearchResultLayer.wiki});
    expect(received, [labels]);

    mode = 'hybrid';
    final hybrid = await backend.search('deploys', anyLabelOf: labels);
    expect(hybrid.map((result) => result.locator), outcome.map((result) => result.locator));
    expect(hybrid.where((result) => result.role == 'evidence').map((result) => result.score), [-0.8, -0.1]);

    mode = 'failure';
    final failed = await backend.search('deploys');
    expect(failed.map((result) => result.locator), ['wiki/deploy.md', 'memory']);
    expect(failed.degradedLayers, ['evidence']);
    expect(failed.degradations.single.reason, 'searchFailure');

    mode = 'empty';
    final empty = await backend.search('deploys');
    final noEvidence = await ComposedSearchBackend(personal: personal, wiki: wiki).search('deploys');
    expect(empty.map((hit) => hit.toRetrievalJson()), noEvidence.map((hit) => hit.toRetrievalJson()));
    expect(empty.degradedLayers, noEvidence.degradedLayers);
  });

  test('passes one unchanged natural-language query and owner to each request retriever', () async {
    final personal = _RecordingPersonalBackend();
    final wiki = _RecordingWiki();
    final backend = ComposedSearchBackend(personal: personal, wiki: wiki);

    await backend.search('  project "Falcon" AND status?  ', userId: 'owner');

    expect(personal.calls, [('  project "Falcon" AND status?  ', 'owner')]);
    expect(wiki.queries, ['  project "Falcon" AND status?  ']);
  });

  test('ranks every admitted wiki candidate before selecting the best 50', () async {
    final wiki = _RecordingWiki()
      ..results = [
        for (var index = 0; index < 50; index++)
          MemorySearchResult(
            text: 'ordinary $index',
            source: 'wiki/ordinary-$index.md',
            score: index.toDouble(),
            role: 'wiki',
            locator: 'wiki/ordinary-$index.md',
          ),
        const MemorySearchResult(
          text: 'late source-backed synthesis',
          source: 'wiki/zz-late.md',
          category: 'untrusted synthesized knowledge',
          score: -1001,
          role: 'wiki',
          provenance: 'llm-authored',
          locator: 'wiki/zz-late.md',
        ),
      ];
    final backend = ComposedSearchBackend(personal: _RecordingPersonalBackend(), wiki: wiki);

    final outcome = await backend.search('Falcon', limit: 50);

    expect(wiki.queries, ['Falcon']);
    expect(outcome, hasLength(50));
    expect(outcome.first.locator, 'wiki/zz-late.md');
    expect(outcome.first.provenance, 'llm-authored');
  });

  test('fills the requested page with visible wiki results ahead of personal memory', () async {
    final workspace = Directory.systemTemp.createTempSync('dartclaw_wiki_visibility_test_');
    addTearDown(() => workspace.deleteSync(recursive: true));
    final wiki = Directory(p.join(workspace.path, 'wiki'))..createSync();
    void writePage(String name, String domains, String text) {
      File(p.join(wiki.path, '$name.md'))
          .writeAsStringSync('---\nprovenance: human-authored\ndomains: $domains\n---\n$text');
    }

    for (var index = 0; index < 30; index++) {
      writePage('00-sales-$index', '[sales]', 'release status');
    }
    for (var index = 1; index <= 4; index++) {
      writePage('eng-$index', '[eng]', 'release');
    }
    writePage('eng-sales', '[eng, sales]', 'release');
    writePage('public', '[public]', 'release');
    final personal = _RecordingPersonalBackend()
      ..results = const [MemorySearchResult(text: 'release personal', source: 'MEMORY.md', score: 0)];
    final backend = ComposedSearchBackend(
      personal: personal,
      wiki: WikiSearchSource(workspaceDir: workspace.path),
    );
    final admitted = DomainLabels.parse(['eng', 'public'], field: 'domains');

    final outcome = await backend.search('release status', limit: 5, anyLabelOf: admitted);

    expect(outcome.map((result) => result.locator), [
      'wiki/eng-1.md',
      'wiki/eng-2.md',
      'wiki/eng-3.md',
      'wiki/eng-4.md',
      'wiki/eng-sales.md',
    ]);
  });

  test('keeps healthy results and names each failed constituent once', () async {
    final wiki = _RecordingWiki()
      ..results = const [MemorySearchResult(text: 'wiki survives', source: 'wiki/falcon.md', score: -1, role: 'wiki')];
    final personalFailure = await ComposedSearchBackend(personal: _ThrowingBackend(), wiki: wiki).search('Falcon');
    final wikiFailure = await ComposedSearchBackend(
      personal: _RecordingPersonalBackend()
        ..results = const [MemorySearchResult(text: 'memory survives', source: 'id', score: 0, locator: 'id')],
      wiki: _RecordingWiki()..shouldThrow = true,
    ).search('Falcon');

    expect(personalFailure.single.text, 'wiki survives');
    expect(personalFailure.degradedLayers, ['memory']);
    expect(wikiFailure.single.text, 'memory survives');
    expect(wikiFailure.degradedLayers, ['wiki']);
  });

  test('propagates structured wiki degradation with healthy results', () async {
    final wiki = _RecordingWiki()
      ..results = const [MemorySearchResult(text: 'healthy', source: 'wiki/healthy.md', score: 0, role: 'wiki')]
      ..degradations = const [
        MemorySearchDegradation(
          layer: 'wiki',
          reason: 'sourceBytes',
          locator: 'wiki/oversized.md',
          observed: 65,
          limit: 64,
          omittedCount: 1,
        ),
      ];

    final outcome = await ComposedSearchBackend(personal: _RecordingPersonalBackend(), wiki: wiki).search('Falcon');

    expect(outcome.single.text, 'healthy');
    expect(outcome.degradations.single.locator, 'wiki/oversized.md');
  });

  test('applies a requested layer before output top-K', () async {
    final personal = _RecordingPersonalBackend()
      ..results = [
        for (var index = 0; index < 5; index++)
          MemorySearchResult(text: 'memory $index', source: 'memory-$index', score: index.toDouble()),
      ];
    final wiki = _RecordingWiki()
      ..results = [
        for (var index = 0; index < 5; index++)
          MemorySearchResult(text: 'wiki $index', source: 'wiki/$index.md', score: index - 10, role: 'wiki'),
      ];
    final backend = ComposedSearchBackend(personal: personal, wiki: wiki);

    final memoryOnly = await backend.search('Falcon', limit: 3, layers: const {SearchResultLayer.memory});
    final wikiOnly = await backend.search('Falcon', limit: 3, layers: const {SearchResultLayer.wiki});

    expect(memoryOnly, hasLength(3));
    expect(memoryOnly.every((result) => result.role != 'wiki'), isTrue);
    expect(memoryOnly.degradedLayers, isEmpty);
    expect(wikiOnly, hasLength(3));
    expect(wikiOnly.every((result) => result.role == 'wiki'), isTrue);
    expect(wiki.queries, ['Falcon']);
  });

  test('suppresses stale personal rows while retaining native wiki and canonical revision', () async {
    final personal = _RecordingPersonalBackend()
      ..results = const [MemorySearchResult(text: 'stale memory', source: 'memory-id', score: 0)];
    final wiki = _RecordingWiki()
      ..results = const [MemorySearchResult(text: 'wiki survives', source: 'wiki/falcon.md', score: -1, role: 'wiki')];
    final backend = ComposedSearchBackend(
      personal: personal,
      wiki: wiki,
      indexHealthProbe: () async => _health(IndexHealthState.degraded, 42, indexRevision: 41),
    );

    final outcome = await backend.search('Falcon');

    expect(personal.calls, isEmpty);
    expect(outcome.map((result) => result.text), ['wiki survives']);
    expect(outcome.canonicalRevision, 42);
    expect(outcome.degradedLayers, ['memory']);
    expect(outcome.degradations.single.reason, 'indexNotCurrent');
  });

  test('double-probe discards personal rows when canonical identity changes during query', () async {
    final personal = _RecordingPersonalBackend()
      ..results = const [MemorySearchResult(text: 'raced memory', source: 'memory-id', score: 0)];
    final wiki = _RecordingWiki()
      ..results = const [MemorySearchResult(text: 'wiki survives', source: 'wiki/falcon.md', score: -1, role: 'wiki')];
    final evidence = [_health(IndexHealthState.healthy, 41), _health(IndexHealthState.healthy, 42)].iterator;
    final backend = ComposedSearchBackend(
      personal: personal,
      wiki: wiki,
      indexHealthProbe: () async {
        evidence.moveNext();
        return evidence.current;
      },
    );

    final outcome = await backend.search('Falcon');

    expect(personal.calls, [('Falcon', 'owner')]);
    expect(outcome.map((result) => result.text), ['wiki survives']);
    expect(outcome.canonicalRevision, 42);
    expect(outcome.degradations.single.reason, 'indexChangedDuringSearch');
  });

  test('wiki-less composition retains the double-probe current-index guard', () async {
    final personal = _RecordingPersonalBackend()
      ..results = const [MemorySearchResult(text: 'raced memory', source: 'memory-id', score: 0)];
    final evidence = [_health(IndexHealthState.healthy, 41), _health(IndexHealthState.healthy, 42)].iterator;
    final backend = ComposedSearchBackend(
      personal: personal,
      indexHealthProbe: () async {
        evidence.moveNext();
        return evidence.current;
      },
    );

    final outcome = await backend.search('Falcon');

    expect(personal.calls, [('Falcon', 'owner')]);
    expect(outcome, isEmpty);
    expect(outcome.degradedLayers, ['memory']);
    expect(outcome.degradations.single.reason, 'indexChangedDuringSearch');
  });

  test('double-probe discards personal rows when health degrades during query', () async {
    final personal = _RecordingPersonalBackend()
      ..results = const [MemorySearchResult(text: 'unvalidated memory', source: 'memory-id', score: 0)];
    final wiki = _RecordingWiki()
      ..results = const [MemorySearchResult(text: 'wiki survives', source: 'wiki/falcon.md', score: -1, role: 'wiki')];
    final evidence = [_health(IndexHealthState.healthy, 41), _health(IndexHealthState.degraded, 41)].iterator;
    final backend = ComposedSearchBackend(
      personal: personal,
      wiki: wiki,
      indexHealthProbe: () async {
        evidence.moveNext();
        return evidence.current;
      },
    );

    final outcome = await backend.search('Falcon');

    expect(outcome.map((result) => result.text), ['wiki survives']);
    expect(outcome.canonicalRevision, 41);
    expect(outcome.degradations.single.reason, 'indexNotCurrent');
  });

  test('double-probe retains personal rows only across stable current evidence', () async {
    final personal = _RecordingPersonalBackend()
      ..results = const [MemorySearchResult(text: 'current memory', source: 'memory-id', score: 0)];
    var probes = 0;
    final backend = ComposedSearchBackend(
      personal: personal,
      wiki: _RecordingWiki(),
      indexHealthProbe: () async {
        probes++;
        return _health(IndexHealthState.healthy, 41);
      },
    );

    final outcome = await backend.search('Falcon');

    expect(probes, 2);
    expect(outcome.single.text, 'current memory');
    expect(outcome.canonicalRevision, 41);
    expect(outcome.degradedLayers, isEmpty);
  });

  group('queryCurrentIndex', () {
    test('runs without health storage and reports query failure safely', () async {
      final current = await ComposedSearchBackend.queryCurrentIndex(query: () async => 'result');
      final failed = await ComposedSearchBackend.queryCurrentIndex<String>(
        query: () => throw StateError('unavailable'),
      );

      expect(current, (result: 'result', canonicalRevision: null, reason: null));
      expect(failed, (result: null, canonicalRevision: null, reason: 'searchFailure'));
    });

    test('completes the after-probe when a guarded query throws', () async {
      var probes = 0;
      final result = await ComposedSearchBackend.queryCurrentIndex<String>(
        query: () => throw StateError('unavailable'),
        indexHealthProbe: () async {
          probes++;
          return _health(IndexHealthState.healthy, 42);
        },
      );

      expect(probes, 2);
      expect(result, (result: null, canonicalRevision: 42, reason: 'searchFailure'));
    });

    test('refuses a stale index before running the query', () async {
      var queries = 0;
      final result = await ComposedSearchBackend.queryCurrentIndex(
        query: () async {
          queries++;
          return 'stale';
        },
        indexHealthProbe: () async => _health(IndexHealthState.degraded, 42, indexRevision: 41),
      );

      expect(queries, 0);
      expect(result, (result: null, canonicalRevision: 42, reason: 'indexNotCurrent'));
    });

    test('returns a result only across unchanged current evidence', () async {
      var probes = 0;
      final result = await ComposedSearchBackend.queryCurrentIndex(
        query: () async => 'current',
        indexHealthProbe: () async {
          probes++;
          return _health(IndexHealthState.healthy, 42);
        },
      );

      expect(probes, 2);
      expect(result, (result: 'current', canonicalRevision: 42, reason: null));
    });

    test('discards a result when the index identity changes during search', () async {
      final evidence = [_health(IndexHealthState.healthy, 41), _health(IndexHealthState.healthy, 42)].iterator;
      final result = await ComposedSearchBackend.queryCurrentIndex(
        query: () async => 'raced',
        indexHealthProbe: () async {
          evidence.moveNext();
          return evidence.current;
        },
      );

      expect(result, (result: null, canonicalRevision: 42, reason: 'indexChangedDuringSearch'));
    });

    test('reports unavailable health before and after a query', () async {
      final before = await ComposedSearchBackend.queryCurrentIndex<String>(
        query: () async => 'unreachable',
        indexHealthProbe: () => throw StateError('health unavailable'),
      );
      var probes = 0;
      final after = await ComposedSearchBackend.queryCurrentIndex(
        query: () async => 'unverified',
        indexHealthProbe: () async {
          if (++probes == 2) throw StateError('health unavailable');
          return _health(IndexHealthState.healthy, 42);
        },
      );

      expect(before, (result: null, canonicalRevision: null, reason: 'indexHealthUnavailable'));
      expect(after, (result: null, canonicalRevision: 42, reason: 'indexHealthUnavailable'));
    });
  });
}

IndexHealthEvidence _health(IndexHealthState state, int revision, {int? indexRevision}) => IndexHealthEvidence(
  state: state,
  canonicalRevision: revision,
  canonicalFingerprint: 'fingerprint-$revision',
  indexRevision: indexRevision ?? revision,
  indexFingerprint: 'fingerprint-${indexRevision ?? revision}',
);

class _RecordingPersonalBackend implements SearchBackend {
  final calls = <(String, String)>[];
  List<MemorySearchResult> results = const [];

  @override
  Future<MemorySearchOutcome> search(
    String query, {
    int limit = 10,
    String userId = 'owner',
    Set<SearchResultLayer>? layers,
    DomainLabels? anyLabelOf,
  }) async {
    calls.add((query, userId));
    return MemorySearchOutcome(results: results);
  }

  @override
  Future<MemorySearchResult?> resolve(String locator, {String userId = 'owner'}) async => null;

  @override
  Future<void> indexAfterWrite() async {}
}

final class _ThrowingBackend extends _RecordingPersonalBackend {
  @override
  Future<MemorySearchOutcome> search(
    String query, {
    int limit = 10,
    String userId = 'owner',
    Set<SearchResultLayer>? layers,
    DomainLabels? anyLabelOf,
  }) => throw StateError('memory unavailable');
}

final class _RecordingWiki extends WikiSearchSource {
  new() : super(workspaceDir: '.');

  final queries = <String>[];
  List<MemorySearchResult> results = const [];
  List<MemorySearchDegradation> degradations = const [];
  bool shouldThrow = false;
  Future<void> Function()? beforeResult;

  @override
  Future<WikiSearchScan> searchScan(
    String query, {
    int excerptRunes = WikiSearchSource.searchSnippetRunes,
    DomainLabels? anyLabelOf,
  }) async {
    queries.add(query);
    if (shouldThrow) throw StateError('wiki unavailable');
    await beforeResult?.call();
    return WikiSearchScan(results: results, degraded: degradations.isNotEmpty, degradations: degradations);
  }
}
