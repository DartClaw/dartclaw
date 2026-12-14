import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show EvidenceStore, SessionService, WikiSearchSource;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DomainLabels;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show KnowledgeInboxService, WikiPageOutcome, WikiPageStore;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show FakeTurnManager, InMemoryTemporalKnowledgeGraphService, TurnOutcome, TurnStatus, openPreparedTaskBackend;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory workspace;
  late Directory inbox;
  late WikiPageStore wiki;
  late InMemoryTemporalKnowledgeGraphService graph;
  final engineering = DomainLabels.parse(['eng'], field: 'domains');

  setUp(() {
    workspace = Directory.systemTemp.createTempSync('dartclaw_inbox_labels_');
    addTearDown(() => workspace.deleteSync(recursive: true));
    inbox = Directory(p.join(workspace.path, 'inbox'))..createSync();
    wiki = WikiPageStore(workspaceDir: workspace.path);
    graph = InMemoryTemporalKnowledgeGraphService();
  });

  File page(String slug) => File(p.join(wiki.wikiDir.path, '$slug.md'));

  Map<String, Object?> frontmatter(String slug) =>
      WikiPageStore.parseFrontmatter(WikiPageStore.splitFrontmatter(page(slug).readAsStringSync())!.frontmatter!)!;

  void handEdit(String slug, {String domains = ''}) {
    wiki.wikiDir.createSync(recursive: true);
    page(slug).writeAsStringSync('---\nsources: [inbox/prior.md]\n$domains---\n# Release notes\n\nEarlier summary.\n');
  }

  Future<void> ingest(
    String slug, {
    String file = 'note.md',
    DomainLabels? defaultDomains,
    (String, WikiPageOutcome)? merge,
  }) async {
    File(p.join(inbox.path, file)).writeAsStringSync('Source transcript with meeting details.');
    final payloads = [
      {
        'memory_findings': [
          {'text': 'The release is staffed.'},
        ],
        'wiki_page': {
          'slug': slug,
          'title': 'Release notes',
          'body': 'A synthesized account of the release.',
          'confidence': 'medium',
        },
        'facts': [
          for (final (predicate, value) in [('reviewer', 'Avery'), ('writer', 'Kim')])
            {'entity': slug, 'predicate': predicate, 'value': value, 'valid_from': '2026-05-01T00:00:00Z'},
        ],
      },
      if (merge != null)
        {
          'merge': merge.$1,
          'integrated_from': slug,
          'removed_content': [],
          if (merge.$1 == 'integrated') 'body': 'An integrated synthesis of the release.',
        },
    ].iterator;
    final turns = FakeTurnManager(
      onWaitForOutcome: (sessionId, turnId) async {
        if (!payloads.moveNext()) throw StateError('unexpected extraction or merge turn');
        return TurnOutcome(
          turnId: turnId,
          sessionId: sessionId,
          status: TurnStatus.completed,
          responseText: '<workflow-context>${jsonEncode(payloads.current)}</workflow-context>',
          completedAt: DateTime.utc(2026, 5),
        );
      },
    );
    final backend = await openPreparedTaskBackend();
    addTearDown(backend.close);
    final service = KnowledgeInboxService(
      workspaceDir: workspace.path,
      wiki: wiki,
      turns: turns,
      sessions: SessionService(baseDir: p.join(workspace.path, 'sessions')),
      evidence: EvidenceStore(backend),
      kg: graph,
      defaultDomains: defaultDomains,
      onMemoryObserve: (_, _) async => const {},
      now: () => DateTime.utc(2026, 5),
    );

    final report = await service.runOnce(requireStable: false);

    expect(report.processed, [file]);
    expect(report.quarantined, isEmpty);
    expect(report.wikiMerges.map((entry) => entry.outcome), [if (merge != null) merge.$2]);
    expect(turns.startedTurns, hasLength(merge == null ? 1 : 2));
  }

  Future<void> expectFactLabels(String slug, DomainLabels labels) async {
    final facts = await graph.timeline(entity: slug);
    expect(facts.map((fact) => fact.predicate).toSet(), {'reviewer', 'writer'});
    expect(facts.map((fact) => fact.domains), [labels, labels]);
  }

  test('configured defaults label a new page and both extracted facts', () async {
    await ingest('release-notes', defaultDomains: engineering);

    expect(WikiSearchSource.pageDomains(page('release-notes').readAsStringSync()), engineering);
    await expectFactLabels('release-notes', engineering);
  });

  for (final (declaration, outcome) in [
    ('integrated', WikiPageOutcome.integrated),
    ('new', WikiPageOutcome.supplemented),
    ('unchanged', WikiPageOutcome.unchanged),
  ]) {
    test('$declaration preserves the page labels and labels the newly extracted facts', () async {
      handEdit('pricing', domains: 'domains: [sales]\n');
      handEdit('roadmap');

      for (final slug in ['pricing', 'roadmap']) {
        await ingest(slug, file: '$slug.md', defaultDomains: engineering, merge: (declaration, outcome));

        final saved = frontmatter(slug);
        expect(WikiPageStore.frontmatterSources(saved['sources']), ['inbox/prior.md', 'inbox/$slug.md']);
        if (slug == 'pricing') {
          expect(saved['domains'], ['sales']);
        } else {
          expect(saved, isNot(contains('domains')));
        }
        await expectFactLabels(slug, engineering);
      }
    });
  }

  for (final (input, value) in <(String, Object?)>[
    ('eng', 'eng'),
    ('[Sales!]', ['Sales!']),
    ('', null),
  ]) {
    test('inbox integration preserves the invalid hand-edited value "$input"', () async {
      handEdit('pricing', domains: 'domains: $input\n');

      await ingest('pricing', defaultDomains: engineering, merge: ('integrated', WikiPageOutcome.integrated));

      final saved = frontmatter('pricing');
      expect(saved, containsPair('domains', value));
      expect(WikiSearchSource.pageDomains(page('pricing').readAsStringSync()), DomainLabels.empty);
      await expectFactLabels('pricing', engineering);
    });
  }

  test('an omitted default preserves unlabelled wiki bytes on create and update', () async {
    await ingest('release-notes');
    expect(page('release-notes').readAsStringSync(), '''
---
provenance: llm-authored
sources:
  - "inbox/note.md"
confidence: medium
last_updated: "2026-05-01T00:00:00.000Z"
last_updated_by: "cron:knowledge-inbox"
contradicts: []
related: []
---
# Release notes

A synthesized account of the release.
''');
    await expectFactLabels('release-notes', DomainLabels.empty);

    await ingest('release-notes', file: 'next.md', merge: ('integrated', WikiPageOutcome.integrated));
    expect(page('release-notes').readAsStringSync(), '''
---
provenance: llm-authored
sources:
  - "inbox/note.md"
  - "inbox/next.md"
confidence: medium
last_updated: "2026-05-01T00:00:00.000Z"
last_updated_by: "cron:knowledge-inbox"
contradicts: []
related: []
---
# Release notes

An integrated synthesis of the release.
''');
    final facts = await graph.timeline(entity: 'release-notes');
    expect(
      facts.map((fact) => fact.source),
      unorderedEquals(List.filled(2, 'inbox/note.md') + List.filled(2, 'inbox/next.md')),
    );
    expect(facts.map((fact) => fact.domains), List.filled(4, DomainLabels.empty));
  });
}
