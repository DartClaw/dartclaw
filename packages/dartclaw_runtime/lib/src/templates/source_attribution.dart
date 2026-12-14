import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DomainLabels;
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show CitationLayer, CitationSourceResolver, CitationStatement, SourceRef;

import 'components.dart';
import 'loader.dart';

final class _ResolvedSourceAttribution {
  final SourceRef? sourceRef;
  final bool attributed;
  final int marker;
  final String? excerpt;
  final bool showLayerBadge;

  const new({
    required this.sourceRef,
    required this.attributed,
    required this.marker,
    this.excerpt,
    this.showLayerBadge = true,
  });
}

/// Resolves and renders a single source reference through the shared attribution fragment.
///
/// Set [showLayerBadge] to false when the host row already renders the layer
/// badge; the popover keeps its own copy either way. A host that already
/// resolved the reference may pass [resolved] to avoid resolving it twice.
Future<String> sourceAttributionFragment({
  required SourceRef? sourceRef,
  required int marker,
  required CitationSourceResolver resolver,
  String? excerpt,
  bool showLayerBadge = true,
  bool? resolved,
}) async {
  final live = sourceRef == null
      ? null
      : resolved == null
      ? await resolver.resolve(sourceRef)
      : resolved
      ? sourceRef
      : null;
  return _renderSourceAttribution(
    _ResolvedSourceAttribution(
      sourceRef: live,
      attributed: live != null,
      marker: marker,
      excerpt: excerpt,
      showLayerBadge: showLayerBadge,
    ),
  );
}

/// Renders a cited statement with inline attribution markers.
Future<String> citationStatementHtml({
  required CitationStatement statement,
  required CitationSourceResolver resolver,
  Map<String, int> markerBySourceKey = const {},
}) async {
  final attributions = await _statementAttributions(statement.sourceRefs, resolver, markerBySourceKey);
  final hasAttribution = attributions.any((attribution) => attribution.attributed);
  final attributionHtml = hasAttribution
      ? attributions.where((attribution) => attribution.attributed).map(_renderSourceAttribution).join(' ')
      : _renderSourceAttribution(const _ResolvedSourceAttribution(sourceRef: null, attributed: false, marker: 1));

  return _renderFragment(
    fragment: 'citationStatement',
    context: {
      'text': statement.text,
      'stateClass': hasAttribution ? 'attribution-statement--attributed' : 'attribution-statement--unattributed',
      'attributionHtml': attributionHtml,
    },
  );
}

/// Renders a hub-style item fixture through the same shared attribution fragment.
Future<String> hubItemAttributionFixture({
  required SourceRef sourceRef,
  required CitationSourceResolver resolver,
}) async {
  final attributionHtml = await sourceAttributionFragment(sourceRef: sourceRef, marker: 1, resolver: resolver);
  return _renderFragment(
    fragment: 'hubItemFixture',
    context: {
      'title': sourceRef.label,
      'summary': 'Provenance kept separable across stores.',
      'attributionHtml': attributionHtml,
    },
  );
}

/// Renders a timeline-style item fixture through the same shared attribution fragment.
Future<String> timelineItemAttributionFixture({
  required SourceRef sourceRef,
  required CitationSourceResolver resolver,
}) async {
  final attributionHtml = await sourceAttributionFragment(sourceRef: sourceRef, marker: 1, resolver: resolver);
  return _renderFragment(
    fragment: 'timelineItemFixture',
    context: {'meta': 'turn 312', 'fact': sourceRef.label, 'attributionHtml': attributionHtml},
  );
}

Future<List<_ResolvedSourceAttribution>> _statementAttributions(
  List<SourceRef> sourceRefs,
  CitationSourceResolver resolver,
  Map<String, int> markerBySourceKey,
) async {
  final attributions = <_ResolvedSourceAttribution>[];
  for (var i = 0; i < sourceRefs.length; i++) {
    final ref = sourceRefs[i];
    final live = await resolver.resolve(ref);
    attributions.add(
      _ResolvedSourceAttribution(
        sourceRef: live,
        attributed: live != null,
        marker: markerBySourceKey[_sourceKey(ref)] ?? i + 1,
      ),
    );
  }
  return attributions;
}

String _sourceKey(SourceRef ref) => '${ref.layer.wireName}\u{1f}${ref.locator}';

String evidenceAttributionHtml(SourceRef sourceRef) => _renderFragment(
  fragment: 'evidenceAttribution',
  context: {'provenance': sourceRef.provenance, 'author': sourceRef.author},
);

String _renderSourceAttribution(_ResolvedSourceAttribution attribution) {
  final sourceRef = attribution.sourceRef;
  final attributed = attribution.attributed && sourceRef != null;
  final evidence = attributed && sourceRef.layer == CitationLayer.evidence;

  return _renderFragment(
    fragment: 'sourceAttribution',
    context: {
      'attributed': attributed,
      'inlineBadge': attributed && attribution.showLayerBadge,
      'stateClass': attributed ? 'source-attribution--attributed' : 'source-attribution--unattributed',
      'controllerName': attributed ? 'dc-attribution' : null,
      'marker': '${attribution.marker}',
      'layerClass': attributed ? 'layer-badge--${sourceRef.layer.wireName}' : '',
      'layerLabel': attributed ? citationSourceRoleLabel(sourceRef) : '',
      'sourceHref': attributed ? _sourceHref(sourceRef) : '',
      'sourceRel': evidence ? 'noopener noreferrer' : null,
      'sourceLabel': attributed ? sourceRef.label : '',
      'evidenceAttribution': evidence ? evidenceAttributionHtml(sourceRef) : null,
      'labelsHtml': evidence ? domainLabelsHtml(sourceRef.labels ?? DomainLabels.empty) : null,
      'excerpt': attribution.excerpt ?? (attributed ? sourceRef.label : ''),
      'ariaLabel': attributed ? 'Citation ${attribution.marker}: ${sourceRef.label}' : '',
    },
  );
}

String _renderFragment({required String fragment, required Map<String, dynamic> context}) {
  return templateLoader.trellis.renderFragment(
    templateLoader.source('source_attribution'),
    fragment: fragment,
    context: context,
  );
}

/// Returns the operator-visible source role without collapsing canonical roles.
String citationSourceRoleLabel(SourceRef ref) => switch ((ref.layer, ref.role)) {
  (CitationLayer.memory, 'topic') => 'Curated',
  (CitationLayer.memory, 'archive') => 'Archive',
  (CitationLayer.memory, 'observation') => 'Observation',
  (CitationLayer.memory, 'learning') => 'Learning',
  (CitationLayer.wiki, _) => 'Wiki',
  (CitationLayer.kg, _) => 'KG',
  (CitationLayer.inbox, _) => 'Inbox',
  (CitationLayer.memory, _) => 'Memory',
  (CitationLayer.evidence, _) => 'Evidence',
};

String? _sourceHref(SourceRef ref) {
  final encoded = ref.locator.split('/').map(Uri.encodeComponent).join('/');
  return switch (ref.layer) {
    CitationLayer.wiki => '/knowledge/wiki/$encoded',
    CitationLayer.kg => '/knowledge/timeline#fact-$encoded',
    CitationLayer.memory => '/memory?source=$encoded',
    CitationLayer.inbox => '/knowledge?layer=inbox&source=$encoded',
    CitationLayer.evidence => ref.url,
  };
}
