import 'dart:math' show min;

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show
        ComposedSearchBackend,
        MemoryIndexProjection,
        MemoryResourceLimits,
        TemporalKnowledgeGraphService,
        WikiSearchSource;

import '../mcp/citation_packet.dart';
import '../mcp/live_citation_source_resolver.dart';
import '../mcp/mcp_server.dart';
import 'knowledge_read_authority.dart';
import 'knowledge_inbox_read_service.dart';
import 'wiki_source_read.dart';

enum KnowledgeHubLayer {
  all('all', 'All'),
  wiki('wiki', 'Wiki'),
  kg('kg', 'KG'),
  memory('memory', 'Memory'),
  inbox('inbox', 'Inbox'),
  evidence('evidence', 'Evidence');

  final String wireName;
  final String label;

  new(this.wireName, this.label);

  static Iterable<KnowledgeHubLayer> get searchable => values.where((layer) => layer != all);

  static KnowledgeHubLayer fromQuery(String? raw) {
    final normalized = raw?.trim().toLowerCase();
    return values.firstWhere((layer) => layer.wireName == normalized, orElse: () => all);
  }
}

final class KnowledgeHubQuery {
  static const maxQueryLength = 160;
  static const defaultPerPage = 12;
  static const maxPerPage = 50;

  /// Keeps `page * perPage` inside a 64-bit integer; no corpus reaches it.
  static const maxPage = 1000000;

  final String query;
  final KnowledgeHubLayer layer;
  final int page;
  final int perPage;

  const new({this.query = '', this.layer = KnowledgeHubLayer.all, this.page = 1, this.perPage = defaultPerPage});

  KnowledgeHubQuery normalized() {
    final trimmed = query.trim();
    return KnowledgeHubQuery(
      query: trimmed.length > maxQueryLength ? trimmed.substring(0, maxQueryLength) : trimmed,
      layer: layer,
      page: page.clamp(1, maxPage),
      perPage: perPage.clamp(1, maxPerPage),
    );
  }
}

final class KnowledgeHubResult {
  final KnowledgeHubQuery query;
  final List<KnowledgeHubItem> items;
  final Map<KnowledgeHubLayer, int> layerCounts;

  /// Layers whose read stopped at its limit, so that [layerCounts] is a minimum.
  final Set<KnowledgeHubLayer> partialLayers;
  final List<KnowledgeHubLayer> failedLayers;
  final List<String> degradedLayers;
  final bool hasPreviousPage;
  final bool hasNextPage;

  const new({
    required this.query,
    required this.items,
    required this.layerCounts,
    this.partialLayers = const {},
    required this.failedLayers,
    this.degradedLayers = const [],
    required this.hasPreviousPage,
    required this.hasNextPage,
  });
}

final class KnowledgeHubItem {
  final KnowledgeHubLayer layer;
  final String title;
  final String snippet;
  final String sourceHref;
  final String sourceLabel;
  final SourceRef sourceRef;

  /// The item labels, or null for a layer that carries none.
  final DomainLabels? labels;

  const new({
    required this.layer,
    required this.title,
    required this.snippet,
    required this.sourceHref,
    required this.sourceLabel,
    required this.sourceRef,
    this.labels,
  });
}

final class KnowledgeHubService {
  final WikiSearchSource wiki;
  final TemporalKnowledgeGraphService kg;
  final FullTextIndex memoryIndex;
  final SearchBackend searchBackend;
  final KnowledgeInboxReadService inbox;
  final CitationSourceResolver? sourceResolver;
  final KnowledgeReadAuthority? _knowledgeReads;

  static const owner = McpCallerContext(
    authorityId: mcpStewardPrincipal,
    sourceEvent: 'knowledge_hub',
    deployment: true,
  );

  new({
    required this.wiki,
    required this.kg,
    required this.memoryIndex,
    required this.searchBackend,
    required this.inbox,
    this.sourceResolver,
    KnowledgeReadAuthority? knowledgeReads,
  }) : _knowledgeReads = knowledgeReads;

  Future<KnowledgeHubResult> search(KnowledgeHubQuery rawQuery) async {
    final query = rawQuery.normalized();
    final degraded = <String>{};
    final partial = <KnowledgeHubLayer>{};
    final items = <KnowledgeHubItem>[];
    final offset = (query.page - 1) * query.perPage;
    // Reading one page ahead answers whether another page exists.
    final limit = offset + query.perPage * 2;

    Future<void> collect(KnowledgeHubLayer layer, Future<List<KnowledgeHubItem>> Function() read) async {
      if (query.layer != KnowledgeHubLayer.all && query.layer != layer) return;
      try {
        final found = await read();
        if (found.length >= limit) partial.add(layer);
        items.addAll(found);
      } catch (_) {
        degraded.add(layer.wireName);
      }
    }

    if (query.query.isEmpty) {
      if (query.layer == KnowledgeHubLayer.all || query.layer == KnowledgeHubLayer.wiki) {
        try {
          final scan = await wiki.listScan();
          if (scan.degraded) degraded.add('wiki');
          if (scan.results.length > limit) partial.add(KnowledgeHubLayer.wiki);
          items.addAll(_wikiItems(scan.results.take(limit)));
        } on Object {
          degraded.add('wiki');
        }
      }
      await collect(KnowledgeHubLayer.memory, () => _recentMemoryItems(limit: limit));
    } else {
      final layers = switch (query.layer) {
        KnowledgeHubLayer.all => const {SearchResultLayer.memory, SearchResultLayer.wiki, SearchResultLayer.evidence},
        KnowledgeHubLayer.wiki => const {SearchResultLayer.wiki},
        KnowledgeHubLayer.memory => const {SearchResultLayer.memory},
        KnowledgeHubLayer.evidence => const {SearchResultLayer.evidence},
        KnowledgeHubLayer.kg || KnowledgeHubLayer.inbox => const <SearchResultLayer>{},
      };
      if (layers.isNotEmpty) {
        try {
          final outcome = await searchBackend.search(query.query, limit: limit, userId: 'owner', layers: layers);
          degraded.addAll(outcome.degradedLayers);
          if (outcome.results.length >= min(limit, ComposedSearchBackend.maxResults)) {
            partial.addAll(KnowledgeHubLayer.searchable.where((layer) => layers.any((l) => l.name == layer.wireName)));
          }
          for (final result in outcome.results) {
            final layer = switch (result.role) {
              'wiki' => KnowledgeHubLayer.wiki,
              'evidence' => KnowledgeHubLayer.evidence,
              _ => KnowledgeHubLayer.memory,
            };
            if (query.layer != KnowledgeHubLayer.all && query.layer != layer) continue;
            if (layer == KnowledgeHubLayer.evidence) {
              try {
                if (await _evidenceItem(result) case final item?) items.add(item);
              } on Object {
                degraded.add(layer.wireName);
              }
            } else {
              items.add(_searchItem(result, layer));
            }
          }
        } on Object {
          degraded.add(query.layer == KnowledgeHubLayer.evidence ? 'evidence' : 'memory');
        }
      }
    }
    await collect(KnowledgeHubLayer.kg, () => _kgItems(query.query, limit: limit));
    await collect(KnowledgeHubLayer.inbox, () => _inboxItems(query.query, limit: limit));

    final counts = <KnowledgeHubLayer, int>{for (final layer in KnowledgeHubLayer.searchable) layer: 0};
    for (final item in items) {
      counts.update(item.layer, (count) => count + 1, ifAbsent: () => 1);
    }

    final pagedItems = offset >= items.length
        ? const <KnowledgeHubItem>[]
        : items.skip(offset).take(query.perPage).toList();
    final failed = <KnowledgeHubLayer>[
      for (final layer in KnowledgeHubLayer.searchable)
        if (degraded.contains(layer.wireName)) layer,
    ];
    return KnowledgeHubResult(
      query: query,
      items: pagedItems,
      layerCounts: counts,
      partialLayers: partial,
      failedLayers: failed,
      degradedLayers: degraded.toList(),
      hasPreviousPage: query.page > 1,
      hasNextPage: items.length > offset + query.perPage,
    );
  }

  List<KnowledgeHubItem> _wikiItems(Iterable<MemorySearchResult> results) {
    return [
      for (final result in results)
        KnowledgeHubItem(
          layer: KnowledgeHubLayer.wiki,
          title: _titleFromSource(result.source),
          snippet: result.text,
          sourceHref: _sourceHref(CitationLayer.wiki, result.source),
          sourceLabel: result.source,
          labels: _wikiLabels(result.locator),
          sourceRef: SourceRef(layer: CitationLayer.wiki, locator: result.locator, label: result.locator, role: 'wiki'),
        ),
    ];
  }

  Future<List<KnowledgeHubItem>> _kgItems(String query, {required int limit}) async {
    final facts = await kg.allFacts(search: query, limit: limit);
    return [
      for (final fact in facts)
        KnowledgeHubItem(
          layer: KnowledgeHubLayer.kg,
          title: fact.entity,
          snippet: '${fact.predicate}: ${fact.value}',
          sourceHref: _sourceHref(CitationLayer.kg, '${fact.id}'),
          sourceLabel: fact.source,
          labels: fact.domains,
          sourceRef: SourceRef(layer: CitationLayer.kg, locator: '${fact.id}', label: fact.source, role: 'kg'),
        ),
    ];
  }

  Future<List<KnowledgeHubItem>> _recentMemoryItems({required int limit}) async {
    final results = await memoryIndex.listRecent(limit: limit, userId: 'owner');
    return [
      for (final result in results.map(MemoryIndexProjection.toSearchResult))
        _searchItem(result, KnowledgeHubLayer.memory),
    ];
  }

  KnowledgeHubItem _searchItem(MemorySearchResult result, KnowledgeHubLayer layer) {
    final isWiki = layer == KnowledgeHubLayer.wiki;
    final citationLayer = isWiki ? CitationLayer.wiki : CitationLayer.memory;
    return KnowledgeHubItem(
      layer: layer,
      title: isWiki ? _titleFromSource(result.locator) : result.category ?? 'Memory',
      snippet: result.text,
      sourceHref: _sourceHref(citationLayer, result.locator),
      sourceLabel: result.locator,
      labels: isWiki ? _wikiLabels(result.locator) : null,
      sourceRef: SourceRef(layer: citationLayer, locator: result.locator, label: result.locator, role: result.role),
    );
  }

  Future<KnowledgeHubItem?> _evidenceItem(MemorySearchResult result) async {
    final record = await _knowledgeReads?.readEvidence(owner, 'knowledge_hub', result.locator);
    if (record == null) return null;
    final sourceRef = evidenceSourceRef(record);
    return KnowledgeHubItem(
      layer: KnowledgeHubLayer.evidence,
      title: record.title ?? sourceRef.label,
      snippet: result.text,
      sourceHref: _sourceHref(CitationLayer.evidence, sourceRef.locator, externalUrl: record.url),
      sourceLabel: sourceRef.label,
      sourceRef: sourceRef,
      labels: record.domains,
    );
  }

  DomainLabels _wikiLabels(String locator) {
    final text = readContainedWikiPage(wiki.workspaceDir, locator, maxBytes: MemoryResourceLimits.sourceBytes);
    return text == null ? DomainLabels.empty : WikiSearchSource.pageDomains(text);
  }

  Future<List<KnowledgeHubItem>> _inboxItems(String query, {required int limit}) async {
    final results = await inbox.list(query: query, limit: limit);
    return [
      for (final item in results)
        KnowledgeHubItem(
          layer: KnowledgeHubLayer.inbox,
          title: item.label,
          snippet: item.snippet,
          sourceHref: _sourceHref(CitationLayer.inbox, item.locator),
          sourceLabel: item.locator,
          sourceRef: SourceRef(
            layer: CitationLayer.inbox,
            locator: item.locator,
            label: item.locator,
            role: 'knowledge-inbox',
          ),
        ),
    ];
  }

  static String _titleFromSource(String source) {
    final name = source.split('/').last;
    return name.endsWith('.md') ? name.substring(0, name.length - 3) : name;
  }

  static String _sourceHref(CitationLayer layer, String locator, {String? externalUrl}) {
    final encoded = locator.split('/').map(Uri.encodeComponent).join('/');
    return switch (layer) {
      CitationLayer.wiki => '/knowledge/wiki/$encoded',
      CitationLayer.kg => '/knowledge/timeline#fact-$encoded',
      CitationLayer.memory => '/memory?source=$encoded',
      CitationLayer.inbox => '/knowledge?layer=inbox&source=$encoded',
      CitationLayer.evidence => externalUrl ?? (throw ArgumentError.notNull('externalUrl')),
    };
  }
}
