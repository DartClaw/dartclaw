import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DomainLabels;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show CitationLayer, CitationSourceResolver, SourceRef;

import 'components.dart';
import 'loader.dart';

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
  final evidence = live?.layer == CitationLayer.evidence;

  return _renderFragment(
    fragment: 'sourceAttribution',
    context: {
      'attributed': live != null,
      'inlineBadge': live != null && showLayerBadge,
      'stateClass': live != null ? 'source-attribution--attributed' : 'source-attribution--unattributed',
      'controllerName': live != null ? 'dc-attribution' : null,
      'marker': '$marker',
      'layerClass': live != null ? 'layer-badge--${live.layer.wireName}' : '',
      'layerLabel': live != null ? citationSourceRoleLabel(live) : '',
      'sourceHref': live != null ? _sourceHref(live) : '',
      'sourceRel': evidence ? 'noopener noreferrer' : null,
      'sourceLabel': live?.label ?? '',
      'evidenceAttribution': live != null && evidence ? evidenceAttributionHtml(live) : null,
      'labelsHtml': live != null && evidence ? domainLabelsHtml(live.labels ?? DomainLabels.empty) : null,
      'excerpt': excerpt ?? live?.label ?? '',
      'ariaLabel': live != null ? 'Citation $marker: ${live.label}' : '',
    },
  );
}

String evidenceAttributionHtml(SourceRef sourceRef) => _renderFragment(
  fragment: 'evidenceAttribution',
  context: {'provenance': sourceRef.provenance, 'author': sourceRef.author},
);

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
