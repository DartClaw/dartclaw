import 'dart:async';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DomainLabels;

/// Knowledge layer carried by a source reference in a citation packet.
enum CitationLayer {
  /// Synthesized wiki page source.
  wiki('wiki'),

  /// Temporal knowledge graph fact source.
  kg('kg'),

  /// Lexical memory chunk source.
  memory('memory'),

  /// Knowledge inbox file source.
  inbox('inbox'),

  /// Attributed third-party evidence.
  evidence('evidence');

  /// Stable JSON wire value.
  final String wireName;

  new(this.wireName);

  /// Parses [value] from the wire shape.
  static CitationLayer fromWire(String value) => switch (value) {
    'wiki' => CitationLayer.wiki,
    'kg' => CitationLayer.kg,
    'memory' => CitationLayer.memory,
    'inbox' => CitationLayer.inbox,
    'evidence' => CitationLayer.evidence,
    _ => throw ArgumentError('unknown citation layer "$value"'),
  };
}

/// Resolvable reference to source material for a synthesized statement.
final class SourceRef {
  /// Source layer that owns [locator].
  final CitationLayer layer;

  /// Stable locator in the source layer.
  final String locator;

  /// Human-readable label shown to agents or UI renderers.
  final String label;

  /// Role that owns [locator] when the layer contains multiple source roles.
  final String? role;

  /// Host-resolved link to the source.
  final String? url;

  /// Stored author for evidence.
  final String? author;

  /// Attribution provenance for evidence.
  final String? provenance;

  /// Domain labels for rendering in-process. They are omitted from the wire shape.
  final DomainLabels? labels;

  /// Stored graph interval, supplied only by the host.
  final ({String from, String? to, String? invalidatedAt})? validity;

  /// When the cited third-party original was created.
  final DateTime? sourceTime;

  /// Creates a source reference.
  const new({
    required this.layer,
    required this.locator,
    required this.label,
    this.role,
    this.url,
    this.author,
    this.provenance,
    this.labels,
    this.validity,
    this.sourceTime,
  });

  /// Hydrates a source reference from JSON.
  ///
  /// Link and attribution fields come from the host and are ignored during hydration.
  factory fromJson(Map<String, dynamic> json) => SourceRef(
    layer: CitationLayer.fromWire(json['layer'] as String),
    locator: json['locator'] as String,
    label: json['label'] as String,
    role: json['role'] as String?,
  );

  /// This reference carrying [url].
  SourceRef withUrl(String url) => SourceRef(
    layer: layer,
    locator: locator,
    label: label,
    role: role,
    url: url,
    author: author,
    provenance: provenance,
    labels: labels,
    validity: validity,
    sourceTime: sourceTime,
  );

  /// Inline references retain the link. Evidence author and time live once
  /// on the matching source-list entry to preserve the packet budget.
  Map<String, dynamic> toJson({bool inline = false}) => {
    'layer': layer.wireName,
    'locator': locator,
    'label': label,
    if (role != null) 'role': role,
    if (url != null) 'url': url,
    if (author != null && (!inline || layer != CitationLayer.evidence)) 'author': author,
    if (provenance != null) 'provenance': provenance,
    if (validity case final interval?) ...{
      'valid_from': interval.from,
      'valid_to': ?interval.to,
      'invalidated_at': ?interval.invalidatedAt,
    },
    if (sourceTime case final instant? when !inline) 'sourceTime': instant.toUtc().toIso8601String(),
  };
}

/// Synthesized statement with one or more source references.
final class CitationStatement {
  /// Statement text.
  final String text;

  /// Source references attached to this statement.
  final List<SourceRef> sourceRefs;

  /// Whether no attached reference resolved to live source material.
  final bool unattributed;

  /// Creates a cited statement.
  const new({required this.text, required this.sourceRefs, this.unattributed = false});

  /// Hydrates a statement from JSON.
  factory fromJson(Map<String, dynamic> json) => CitationStatement(
    text: json['text'] as String,
    sourceRefs: ((json['sourceRefs'] as List?) ?? const [])
        .cast<Map<String, dynamic>>()
        .map(SourceRef.fromJson)
        .toList(),
    unattributed: json['unattributed'] == true,
  );

  /// Converts this statement to the shared JSON wire shape.
  Map<String, dynamic> toJson() => {
    'text': text,
    'sourceRefs': sourceRefs.map((ref) => ref.toJson(inline: true)).toList(),
    if (unattributed) 'unattributed': true,
  };
}

/// Compact synthesized packet returned by `context_research`.
final class CitationPacket {
  /// Cited statements retained in the packet.
  final List<CitationStatement> statements;

  /// Deduplicated source references used by [statements].
  final List<SourceRef> sourceList;

  /// Retrieval layers that failed during this call.
  final List<String> degradedLayers;

  /// Layers withheld from synthesis because the selected harness cannot run toolless.
  final List<String> withheldLayers;

  /// True when no matching source material was available to synthesis.
  final bool noSourcesFound;

  /// Creates a citation packet.
  const new({
    required this.statements,
    required this.sourceList,
    this.degradedLayers = const [],
    this.withheldLayers = const [],
    this.noSourcesFound = false,
  });

  /// Hydrates a citation packet from JSON.
  factory fromJson(Map<String, dynamic> json) => CitationPacket(
    statements: ((json['statements'] as List?) ?? const [])
        .cast<Map<String, dynamic>>()
        .map(CitationStatement.fromJson)
        .toList(),
    sourceList: ((json['sourceList'] as List?) ?? const [])
        .cast<Map<String, dynamic>>()
        .map(SourceRef.fromJson)
        .toList(),
    degradedLayers: ((json['degradedLayers'] as List?) ?? const []).cast<String>(),
    withheldLayers: ((json['withheldLayers'] as List?) ?? const []).cast<String>(),
    noSourcesFound: json['noSourcesFound'] == true,
  );

  /// Converts this packet to the shared JSON wire shape.
  Map<String, dynamic> toJson() => {
    'statements': statements.map((statement) => statement.toJson()).toList(),
    'sourceList': sourceList.map((ref) => ref.toJson()).toList(),
    'degradedLayers': degradedLayers,
    if (withheldLayers.isNotEmpty) 'withheldLayers': withheldLayers,
    'noSourcesFound': noSourcesFound,
  };
}

/// Shared locator resolver consumed by packet assembly and UI renderers.
abstract interface class CitationSourceResolver {
  /// Returns a reference to currently live source material, or null if unavailable.
  Future<SourceRef?> resolve(SourceRef ref);
}

/// Resolver backed by layer-local live locator sets.
final class CitationSourceIndexResolver implements CitationSourceResolver {
  final Set<String> _wikiLocators;
  final Set<String> _memoryLocators;
  final Set<String> _inboxLocators;
  final FutureOr<bool> Function(int id) _kgFactExists;

  /// Creates a resolver over known live source locators.
  new({
    Iterable<String> wikiLocators = const [],
    Iterable<String> memoryLocators = const [],
    Iterable<String> inboxLocators = const [],
    FutureOr<bool> Function(int id)? kgFactExists,
  }) : _wikiLocators = Set.unmodifiable(wikiLocators),
       _memoryLocators = Set.unmodifiable(memoryLocators),
       _inboxLocators = Set.unmodifiable(inboxLocators),
       _kgFactExists = kgFactExists ?? ((_) => false);

  @override
  Future<SourceRef?> resolve(SourceRef ref) async {
    final live = switch (ref.layer) {
      CitationLayer.wiki => _wikiLocators.contains(ref.locator),
      CitationLayer.memory => _memoryLocators.contains(ref.locator),
      CitationLayer.inbox => _inboxLocators.contains(ref.locator),
      CitationLayer.kg => await _resolvesKg(ref.locator),
      CitationLayer.evidence => false,
    };
    return live ? ref : null;
  }

  Future<bool> _resolvesKg(String locator) async {
    final id = int.tryParse(locator);
    return id != null && await _kgFactExists(id);
  }
}
