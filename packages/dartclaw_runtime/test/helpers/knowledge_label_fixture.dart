import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'evidence_read_fixture.dart';

Future<void> seedKnowledgeLabels(Directory workspace, TemporalKnowledgeGraphService kg) async {
  final wiki = Directory('${workspace.path}/wiki')..createSync(recursive: true);
  for (final (slug, labelLine) in [
    ('release', 'domains: [ops, eng]'),
    ('pricing', 'domains: [public]'),
    ('notes', 'provenance: human-authored'),
    ('draft', 'domains: Eng'),
  ]) {
    File('${wiki.path}/$slug.md').writeAsStringSync('---\n$labelLine\n---\n# $slug\nThe release $slug.');
  }
  for (final (value, labels) in [
    ('engineering', ['eng']),
    ('sales', ['sales', 'public']),
    ('unlabelled', <String>[]),
  ]) {
    await kg.addFact(
      entity: 'release',
      predicate: 'audience',
      value: value,
      source: 'wiki/release.md',
      validFrom: '2026-01-01T00:00:00Z',
      domains: DomainLabels.parse(labels, field: 'labels'),
    );
  }
}

Future<({EvidenceReadFixture store, List<SearchResult> hits})> seedKnowledgeEvidence() async {
  final store = EvidenceReadFixture()
    ..add('1', 'release moved to Tuesdays', ['eng'], title: 'Release moved', url: 'https://example.com/c/1')
    ..add('2', 'release notes from Lee', [], author: 'lee', url: 'https://example.com/c/2')
    ..add('3', 'release for retired record', ['eng']);
  final hits = await store.search('release', limit: 3);
  store.records.remove('3');
  return (store: store, hits: hits);
}

void seedWikiLintLabels(Directory workspace) {
  final wiki = Directory('${workspace.path}/wiki')..createSync(recursive: true);
  for (final (name, labelLine) in [
    ('README', 'domains: [public]'),
    ('release', 'domains: [eng]'),
    ('pricing', 'domains: [public]'),
    ('notes', 'provenance: human-authored'),
    ('draft', 'domains: Eng'),
    ('empty', 'domains: []'),
    ('broken', 'domains: [eng'),
  ]) {
    File('${wiki.path}/$name.md').writeAsStringSync('---\n$labelLine\n---\n# $name');
  }
}
