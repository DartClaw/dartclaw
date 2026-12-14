import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'search_test_support.dart';

void main() {
  late Directory workspace;
  late InMemoryFullTextIndex index;

  setUp(() async {
    workspace = Directory.systemTemp.createTempSync('dartclaw_wiki_search_test_');
    index = InMemoryFullTextIndex();
    Directory(p.join(workspace.path, 'wiki')).createSync(recursive: true);
    File(p.join(workspace.path, 'wiki', 'dart.md')).writeAsStringSync('''
---
provenance: hybrid
sources:
  - "inbox/dart.md"
confidence: high
last_updated: 2026-05-01T00:00:00Z
last_updated_by: "cron:knowledge-inbox"
contradicts: []
related: []
---
# Dart

Dart macros and pattern matching roadmap synthesis.
''');
    await index.upsert([
      memorySearchDocument(text: 'Dart macros and pattern matching raw note.', source: 'MEMORY.md'),
    ], userId: 'owner');
  });

  tearDown(() async {
    if (workspace.existsSync()) workspace.deleteSync(recursive: true);
  });

  test('filters a wiki scan and omits unreadable page locators from degradations', () async {
    void writePage(String name, String fields, {String text = 'release'}) {
      File(p.join(workspace.path, 'wiki', '$name.md'))
          .writeAsStringSync('---\nprovenance: human-authored\n$fields\n---\n$text');
    }

    for (var index = 0; index < 30; index++) {
      writePage('00-sales-$index', 'domains: [sales]', text: 'release status');
    }
    for (var index = 1; index <= 4; index++) {
      writePage('eng-$index', 'domains: [eng]');
    }
    writePage('eng-sales', 'domains: [eng, sales]');
    writePage('public', 'domains: [public]');
    writePage('open', '');
    writePage('bad-type', 'domains: eng');
    writePage('bad-label', 'domains: [Sales!]');
    writePage('bad-yaml', 'domains: [eng\ninvalid');
    File(p.join(workspace.path, 'wiki', 'secret.md')).writeAsBytesSync([0xff]);
    final wiki = WikiSearchSource(workspaceDir: workspace.path);
    final engineering = DomainLabels.parse(['eng', 'public'], field: 'domains');
    final publicOnly = DomainLabels.parse(['public'], field: 'domains');

    final unrestricted = await wiki.searchScan('release status');
    final filtered = await wiki.searchScan('release status', anyLabelOf: engineering);
    final public = await wiki.searchScan('release status', anyLabelOf: publicOnly);

    expect(filtered.results.map((result) => result.locator), [
      'wiki/eng-1.md',
      'wiki/eng-2.md',
      'wiki/eng-3.md',
      'wiki/eng-4.md',
      'wiki/eng-sales.md',
      'wiki/public.md',
    ]);
    expect(public.results.map((result) => result.locator), ['wiki/public.md']);
    final unfilteredDegradation = unrestricted.degradations.single;
    expect(unfilteredDegradation.locator, 'wiki/secret.md');
    expect(unfilteredDegradation.reason, 'readFailure');
    expect(unfilteredDegradation.limit, MemoryResourceLimits.recursiveBodyBytes);
    expect(unfilteredDegradation.omittedCount, 1);
    for (final scan in [filtered, public]) {
      expect(scan.degradations.single.toJson(), {...(unfilteredDegradation.toJson()..remove('locator'))});
    }
  });

  test('resolving a wiki page applies the same label predicate as search', () async {
    final wiki = WikiSearchSource(workspaceDir: workspace.path);
    File(p.join(workspace.path, 'wiki', 'sales.md')).writeAsStringSync('---\ndomains: [sales]\n---\nrelease');
    final engineering = DomainLabels.parse(['eng', 'public'], field: 'domains');

    expect((await wiki.resolve('wiki/sales.md'))?.text, 'release');
    expect(await wiki.resolve('wiki/sales.md', anyLabelOf: engineering), isNull);
    File(p.join(workspace.path, 'wiki', 'secret.md')).writeAsBytesSync([0xff]);
    await expectLater(wiki.resolve('wiki/secret.md'), throwsA(isA<FormatException>()));
    expect(await wiki.resolve('wiki/secret.md', anyLabelOf: engineering), isNull);
  });

  test('a later filtered scan sees a page relabelled since the previous scan', () async {
    final wiki = WikiSearchSource(workspaceDir: workspace.path);
    final engineering = DomainLabels.parse(['eng'], field: 'domains');
    final a = File(p.join(workspace.path, 'wiki', 'a.md'));
    final b = File(p.join(workspace.path, 'wiki', 'b.md'));
    const header = '---\ndomains: [eng]\nprovenance: human-authored\n---\n\n';
    a.writeAsStringSync('${header}release one');
    b.writeAsStringSync('${header}release two');

    final before = await wiki.searchScan('release', anyLabelOf: engineering);
    a.writeAsStringSync('${header.replaceFirst('[eng]', '[sales]')}release one');
    final after = await wiki.searchScan('release', anyLabelOf: engineering);

    expect(before.results.map((result) => result.text), ['release one', 'release two']);
    expect(after.results.single.locator, 'wiki/b.md');
    expect(after.results.single.provenance, 'human-authored');
  });

  test('wiki result outranks raw memory and is labeled synthesized knowledge', () async {
    final backend = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: index),
      wiki: WikiSearchSource(workspaceDir: workspace.path),
    );

    final results = await backend.search('Dart macros', limit: 5);

    expect(results, hasLength(2));
    expect(results.first.source, 'wiki/dart.md');
    expect(results.first.category, 'synthesized knowledge');
  });

  test('source-backed llm-authored wiki result is labeled untrusted but still outranks raw memory', () async {
    File(p.join(workspace.path, 'wiki', 'dart.md')).writeAsStringSync('''
---
provenance: llm-authored
sources:
  - "inbox/dart.md"
confidence: medium
last_updated: 2026-05-01T00:00:00Z
last_updated_by: "cron:knowledge-inbox"
contradicts: []
related: []
---
# Dart

Dart macros and pattern matching roadmap synthesis.
''');
    final backend = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: index),
      wiki: WikiSearchSource(workspaceDir: workspace.path),
    );

    final results = await backend.search('Dart macros', limit: 5);

    expect(results.first.source, 'wiki/dart.md');
    expect(results.first.category, 'untrusted synthesized knowledge');
  });

  // The knowledge-inbox writer reads these page shapes correctly, so a reader
  // that binds to `---\n` and block-style `sources` demotes exactly the pages
  // the writer just declared healthy.
  test('a CRLF page is ranked on its frontmatter, not treated as having none', () async {
    File(p.join(workspace.path, 'wiki', 'dart.md')).writeAsStringSync(_page().replaceAll('\n', '\r\n'));
    final backend = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: index),
      wiki: WikiSearchSource(workspaceDir: workspace.path),
    );

    final results = await backend.search('Dart macros', limit: 5);

    expect(results.first.source, 'wiki/dart.md');
    expect(results.first.provenance, 'human-authored');
    expect(results.first.category, 'synthesized knowledge');
    expect(results.first.text, isNot(contains('provenance:')));
  });

  test('a flow-style sources list still counts as source-backed', () async {
    File(p.join(workspace.path, 'wiki', 'dart.md'))
        .writeAsStringSync(_page(provenance: 'llm-authored', sources: 'sources: ["inbox/dart.md","inbox/more.md"]'));
    final backend = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: index),
      wiki: WikiSearchSource(workspaceDir: workspace.path),
    );

    final results = await backend.search('Dart macros', limit: 5);

    expect(results.first.source, 'wiki/dart.md');
    expect(results.first.category, 'untrusted synthesized knowledge');
    expect(results.first.score, lessThan(0));
  });

  // Ranking a page source-backed on the strength of not understanding its
  // `sources` value is the reader-side form of trust laundering.
  for (final (label, sources) in const [
    ('a flow list of empty strings', 'sources: ["", ""]'),
    ('an explicitly null value', 'sources: null'),
    ('an empty list with a trailing comment', 'sources: [] # TODO'),
    ('a comment-only value', 'sources: # nothing yet'),
  ]) {
    test('$label is not treated as source-backed', () async {
      File(p.join(workspace.path, 'wiki', 'dart.md'))
          .writeAsStringSync(_page(provenance: 'llm-authored', sources: sources));
      final backend = ComposedSearchBackend(
        personal: LexicalSearchBackend(index: index),
        wiki: WikiSearchSource(workspaceDir: workspace.path),
      );

      final results = await backend.search('Dart macros', limit: 5);

      expect(results.singleWhere((item) => item.source == 'wiki/dart.md').score, greaterThan(0));
    });
  }

  test('an empty sources list is not treated as source-backed', () async {
    File(p.join(workspace.path, 'wiki', 'dart.md'))
        .writeAsStringSync(_page(provenance: 'llm-authored', sources: 'sources: []'));
    final backend = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: index),
      wiki: WikiSearchSource(workspaceDir: workspace.path),
    );

    final results = await backend.search('Dart macros', limit: 5);

    expect(results.singleWhere((item) => item.source == 'wiki/dart.md').score, greaterThan(0));
  });

  test('wiki locator resolution rejects a symlinked parent directory', () async {
    final outside = Directory.systemTemp.createTempSync('dartclaw_wiki_outside_');
    addTearDown(() => outside.deleteSync(recursive: true));
    File(p.join(outside.path, 'secret.md')).writeAsStringSync('not workspace knowledge');
    Link(p.join(workspace.path, 'wiki', 'linked')).createSync(outside.path);

    final result = await WikiSearchSource(workspaceDir: workspace.path).resolve('wiki/linked/secret.md');

    expect(result, isNull);
  });

  test('wiki snippets truncate at Unicode scalar boundaries', () async {
    File(p.join(workspace.path, 'wiki', 'dart.md')).writeAsStringSync('${'x' * 239}🦀 trailing text');

    final result = (await WikiSearchSource(workspaceDir: workspace.path).list()).single;

    expect(result.text.runes, hasLength(240));
    expect(result.text, endsWith('🦀'));
  });

  // The snippet anchored a single 240-rune window at the first match, so on a
  // page that grows by appended supplements the oldest section won every query
  // and nothing appended since was visible from search.
  test('snippet shows the newest matching supplement as well as the oldest section', () async {
    final page = StringBuffer('# Falcon\n\nFalcon original synthesis about kestrel airframes.\n');
    for (var index = 1; index <= 40; index++) {
      page
        ..write('\n## Supplement from batch-$index.md (2026-06-01)\n\n')
        ..write('Falcon supplement number $index with enough filler to spread the sections apart.\n');
    }
    File(p.join(workspace.path, 'wiki', 'dart.md')).writeAsStringSync(page.toString());

    final result = (await WikiSearchSource(workspaceDir: workspace.path).searchScan('falcon')).results.single;

    expect(result.text, contains('original synthesis'));
    expect(result.text, contains('supplement number 40'));
    expect(result.text.runes.length, lessThanOrEqualTo(240));
  });

  test('a wider excerpt returns a page under its bound whole and windows a longer one the same way', () async {
    final filler = 'word ' * 120;
    final page = '# Falcon\n\nFalcon opening. ${filler}Falcon closing.';
    File(p.join(workspace.path, 'wiki', 'dart.md')).writeAsStringSync(page);
    final source = WikiSearchSource(workspaceDir: workspace.path);

    final whole = (await source.searchScan('falcon', excerptRunes: 2000)).results.single;
    final windowed = (await source.searchScan('falcon', excerptRunes: 300)).results.single;

    expect(whole.text, page.replaceAll(RegExp(r'\s+'), ' ').trim());
    expect(windowed.text, allOf(contains('Falcon opening'), contains('Falcon closing'), contains(' … ')));
    expect(windowed.text.runes.length, lessThanOrEqualTo(300));
  });

  test('a page whose matches sit inside one window keeps a single contiguous snippet', () async {
    final filler = 'word ' * 120;
    File(p.join(workspace.path, 'wiki', 'dart.md')).writeAsStringSync('${filler}falcon nest falcon $filler');

    final result = (await WikiSearchSource(workspaceDir: workspace.path).searchScan('falcon')).results.single;

    expect(result.text, contains('falcon nest falcon'));
    expect(result.text, isNot(contains('…')));
    expect(result.text.runes, hasLength(240));
  });

  test('wiki scan stops at the fixed file ceiling and reports degraded coverage', () async {
    File(p.join(workspace.path, 'wiki', 'dart.md')).deleteSync();
    for (var index = MemoryResourceLimits.recursiveFiles; index >= 0; index--) {
      File(p.join(workspace.path, 'wiki', '${index.toString().padLeft(4, '0')}.md')).writeAsStringSync('Falcon $index');
    }

    final scan = await WikiSearchSource(workspaceDir: workspace.path).searchScan('Falcon');

    expect(scan.processedFiles, MemoryResourceLimits.recursiveFiles);
    expect(scan.results, hasLength(MemoryResourceLimits.recursiveFiles));
    expect(scan.degraded, isTrue);
    expect(
      scan.degradations.single,
      isA<MemorySearchDegradation>()
          .having((item) => item.reason, 'reason', 'fileLimit')
          .having((item) => item.locator, 'locator', 'wiki/1000.md')
          .having((item) => item.observed, 'observed', MemoryResourceLimits.recursiveFiles + 1)
          .having((item) => item.limit, 'limit', MemoryResourceLimits.recursiveFiles)
          .having((item) => item.omittedCount, 'omittedCount', 1),
    );
  });

  test('malformed bodies consume the aggregate budget and preserve known failure context', () async {
    File(p.join(workspace.path, 'wiki', 'dart.md')).deleteSync();
    const partitionBytes = MemoryResourceLimits.recursiveBodyBytes ~/ 8;
    for (var index = 0; index < 8; index++) {
      final handle = File(p.join(workspace.path, 'wiki', '${index.toString().padLeft(4, '0')}.md'))
          .openSync(mode: FileMode.write);
      handle.writeByteSync(0xff);
      handle.truncateSync(partitionBytes);
      handle.closeSync();
    }
    File(p.join(workspace.path, 'wiki', '0008.md')).writeAsStringSync('Falcon after exhausted budget');

    final scan = await WikiSearchSource(workspaceDir: workspace.path).searchScan('Falcon');

    expect(scan.processedBytes, MemoryResourceLimits.recursiveBodyBytes);
    expect(scan.results, isEmpty);
    expect(scan.degradations.where((item) => item.reason == 'readFailure'), hasLength(8));
    expect(
      scan.degradations.first,
      isA<MemorySearchDegradation>()
          .having((item) => item.locator, 'locator', 'wiki/0000.md')
          .having((item) => item.observed, 'observed', partitionBytes)
          .having((item) => item.limit, 'limit', MemoryResourceLimits.recursiveBodyBytes),
    );
    expect(scan.degradations.last.reason, 'bodyBytes');
    expect(scan.degradations.last.locator, 'wiki/0008.md');
  });

  test('wiki list charges a malformed body before reporting its read failure', () async {
    File(p.join(workspace.path, 'wiki', 'dart.md')).writeAsBytesSync([0xff]);

    final scan = await WikiSearchSource(workspaceDir: workspace.path).listScan();

    expect(scan.processedBytes, 1);
    expect(scan.degradations.single.reason, 'readFailure');
    expect(scan.degradations.single.observed, 1);
    expect(scan.degradations.single.limit, MemoryResourceLimits.recursiveBodyBytes);
  });
}

String _page({String provenance = 'human-authored', String sources = 'sources:\n  - "inbox/dart.md"'}) =>
    '''
---
provenance: $provenance
$sources
confidence: high
last_updated: 2026-05-01T00:00:00Z
last_updated_by: "cron:knowledge-inbox"
contradicts: []
related: []
---
# Dart

Dart macros and pattern matching roadmap synthesis.
''';
