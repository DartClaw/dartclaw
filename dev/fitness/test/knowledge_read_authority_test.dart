import 'package:test/test.dart';

import '_internal/fitness_test_utils.dart';

const _authority = 'packages/dartclaw_runtime/lib/src/knowledge/knowledge_read_authority.dart';
const _allowlistName = 'knowledge_read_authority.txt';

typedef _Source = ({String path, String source});

void main() {
  group('shared knowledge read scanner', () {
    for (final (name, source) in [
      ('graph query', 'await graph.query(asOf: date, entity: name);'),
      ('graph query reference', 'final load = storage.kg.query;'),
      ('graph service reference via a nullable wiring field', 'final load = web.kgService!.query;'),
      ('graph timeline', 'await graph.timeline(entity: name);'),
      ('graph timeline reference', 'final load = graph.timeline;'),
      ('graph fact existence', 'await graph.factExists(id);'),
      ('graph fact existence callback', 'Resolver(kgFactExists: graph.factExists);'),
      ('graph fact existence tear-off', 'final exists = graph.factExists; return exists(id);'),
      ('graph contradictions', 'await graph.contradictions(entity: name, predicate: key, value: next);'),
      ('graph contradictions reference', 'setLookup(graph.contradictions);'),
      ('graph fact locator', 'final TemporalKnowledgeGraphService store; await store.factById(id);'),
      (
        'graph fact locator reference on a typed receiver',
        'final TemporalKnowledgeGraphService store; use(store.factById);',
      ),
      ('graph fact locator via storage wiring', 'await storage.kg.factById(id);'),
      ('graph all facts', 'await graph.allFacts();'),
      ('graph all facts callback', 'Resolver(loadFacts: graph.allFacts);'),
      ('graph open contradictions', 'await graph?.openContradictions();'),
      ('graph open contradictions tear-off', 'final load = graph.openContradictions; return load();'),
      ('wiki', 'await wiki.resolve(locator);'),
      ('wiki store with a differently named receiver', 'final WikiSearchSource source; await source.resolve(locator);'),
      (
        'inbox store with a differently named receiver',
        'final KnowledgeInboxReadService source; await source.read(locator);',
      ),
      ('wiki store constructor read', 'await WikiSearchSource(workspaceDir: root).resolve(locator);'),
      ('inbox store constructor read', 'await KnowledgeInboxReadService(workspaceDir: root).list();'),
      ('wiki scan', 'await source.searchScan(query);'),
      ('inbox folder', 'inboxDir.listSync(followLinks: false);'),
      ('inbox source', 'await _inbox.read(locator);'),
      ('evidence locator', 'await store.recordByLocator(locator);'),
      ('evidence locator callback', 'Resolver(readEvidence: store.recordByLocator);'),
      (
        'evidence chunk descriptor',
        'await PostgresFtsIndex(db, table: PostgresFtsTable.evidenceChunks, language: language)'
            ".fetch(ids, userId: 'shared');",
      ),
      (
        'evidence vector descriptor',
        "await PostgresVectorIndex(db, table: VectorTable.evidenceChunks).list(userId: 'shared');",
      ),
    ]) {
      test('a $name read outside the authority names the path and remediation', () {
        const path = 'lib/caller.dart';
        final violations = _scan([(path: path, source: source)], (_) => false);
        expect(violations, [contains('$path: route shared knowledge reads through KnowledgeReadAuthority')]);
        expect(_scan([(path: _authority, source: source)], (_) => false), isEmpty);
      });
    }

    test('authority calls, graph writers, and read names in comments and strings pass', () {
      expect(
        _scan(const [
          (
            path: 'lib/writer.dart',
            source: '''
              // await graph.query(entity: name);
              const example = 'inboxDir.listSync()';
              final TemporalKnowledgeGraphService graph;
              await graph.addFact(entity: name);
              await authority.timeline(caller: caller, tool: tool, entity: name);
              await authority.factById(id: id, caller: caller, tool: tool);
              use(authority.timeline);
              use(database.query);
            ''',
          ),
        ], (_) => false),
        isEmpty,
      );
    });
  });

  for (final table in ['evidence_records', 'evidence_chunks', 'evidence_vectors']) {
    test('a SQL read of $table outside the authority names the path and remediation', () {
      const path = 'lib/caller.dart';
      final source = """await db.query('SELECT body FROM $table WHERE source = ?', [source]);""";
      expect(_scan([(path: path, source: source)], (_) => false), [
        contains('$path: route shared knowledge reads through KnowledgeReadAuthority'),
      ]);
      expect(_scan([(path: _authority, source: source)], (_) => false), isEmpty);
      expect(
        _scan([
          (path: path, source: "await db.execute('UPDATE evidence_records SET tombstoned_at = ?');"),
        ], (_) => false),
        isEmpty,
      );
    });
  }

  test('shipped shared reads use the authority or a named exception', () {
    final root = findRepoRoot();
    final allowlist = readAllowlist(root, _allowlistName);
    final sources = productionDartFiles(root)
        .where((file) => !file.path.endsWith('.g.dart'))
        .map((file) => (path: relativeTo(file.path, root), source: file.readAsStringSync()));
    expect(_scan(sources, allowlist.containsKey), isEmpty);
    allowlist.assertNoStaleEntries();
    for (final entry in allowlist.rawKeys) {
      expect(allowlist[entry], matches(RegExp(r'^(pending|exempt): \S')), reason: entry);
    }
  });
}

List<String> _scan(Iterable<_Source> files, bool Function(String path) allowlisted) => [
  for (final file in files)
    if (file.path != _authority && _readsSharedKnowledge(file.source) && !allowlisted(file.path))
      '${file.path}: route shared knowledge reads through KnowledgeReadAuthority',
];

bool _readsSharedKnowledge(String source) {
  if (_evidenceSqlRead.hasMatch(source)) return true;
  final code = withoutCommentsAndStrings(source);
  return _graphRead.hasMatch(code) ||
      _wikiRead.hasMatch(code) ||
      _inboxRead.hasMatch(code) ||
      _evidenceRead.hasMatch(code) ||
      _readsStore(code, 'TemporalKnowledgeGraphService', _graphMethods, includeReferences: true) ||
      _readsStore(code, 'WikiSearchSource', 'search|list|resolve') ||
      _readsStore(code, 'KnowledgeInboxReadService', 'read|list|exists');
}

bool _readsStore(String code, String type, String methods, {bool includeReferences = false}) {
  if (!code.contains(type)) return false;
  final ending = includeReferences ? r'\b' : r'\s*\(';
  final member =
      r'\s*[?!]?\.\s*'
      '(?:$methods)$ending';
  if (RegExp(r'\b' + type + r'\s*\([^;]*?\)' + member).hasMatch(code)) return true;
  final bindings = RegExp(r'\b' + type + r'\??\s+(\w+)|\b(?:final|var)\s+(\w+)\s*=\s*' + type + r'\s*\(');
  return bindings.allMatches(code).any((match) {
    final receiver = match[1] ?? match[2]!;
    return RegExp(r'\b' + receiver + member).hasMatch(code);
  });
}

const _graphMethods = 'query|timeline|contradictions|factById';
final _graphRead = RegExp(
  r'\.\s*(?:query|timeline|contradictions)\s*\(\s*(?:entity|predicate|asOf|includeInvalidated|anyLabelOf|value)\s*:'
  r'|\.\s*(?:factExists|allFacts|openContradictions)\b'
  r'|\.\s*factById\s*\((?!\s*(?:caller|tool|id)\s*:)'
  r'|\b_?(?:kg(?:Service)?|graph)\s*[?!]?\.\s*(?:'
  '$_graphMethods'
  r')\b(?!\s*\()',
);
final _wikiRead = RegExp(
  r'\.\s*(?:searchAll|searchScan|listScan)\s*\('
  r'|\b_?wiki\w*\??\.\s*(?:search|list|resolve)\s*\('
  r'|(?:\bawait|\breturn|=)\s*readContainedWikiPage\s*\(',
);
final _inboxRead = RegExp(r'\b_?inbox\w*\??\.\s*(?:read|exists|list|listSync|readAsString|readAsStringSync)\s*\(');

final _evidenceSqlRead = RegExp(
  r'\bSELECT\b[^;]*?\b(?:FROM|JOIN)\s+(?:"?\w+"?\.)?"?evidence_(?:records|chunks|vectors)\b',
  caseSensitive: false,
);
final _evidenceRead = RegExp(
  r'\.\s*recordByLocator\b'
  r'|\bevidenceChunks\s*=\s*(?:PostgresFtsTable|VectorTable)(?:\._)?\s*\('
  r'|\b(?:PostgresFtsTable|VectorTable)\.evidenceChunks\b'
  r'|\.\s*(?:search|searchScoped|fetch|fetchScoped|count|countMatches|list|listRecent)\s*\([^;]*?'
  r'\buserId:\s*EvidenceProjection\.userId\b',
);
