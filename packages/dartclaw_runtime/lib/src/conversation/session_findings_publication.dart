part of 'session_findings.dart';

/// Private evidence for a publication from an authorized channel handoff.
typedef PublicationEvidence = ({
  Map<String, dynamic> draft,
  Iterable<String> originalIds,
  String supportingSourceId,
  int lifetime,
  String scope,
});

String? _supportingPublicationSource(List<SessionFinding> findings, List<String> citations) {
  final supporting = findings
      .where((row) => row.kind == 'decision' || row.kind == 'correction')
      .expand((row) => row.sources)
      .toSet();
  return citations.where(supporting.contains).firstOrNull;
}

extension SessionFindingsPublication on SessionFindings {
  Future<PublicationEvidence?> publicationEvidence(
    String id,
    String summaryId,
    TurnProvenance provenance, {
    bool fresh = false,
  }) async {
    final opened = await _open(id, summaryId, provenance);
    if (opened == null) return null;
    final (source, record, _) = opened;
    final scope = source.scope;
    final draft = record['publication_draft'];
    if (scope == null || draft is! Map<String, dynamic>) return null;
    final summary = SessionSummary.fromJson(record['summary'] as Map<String, dynamic>, reviewId: null);
    final supportingSourceId = _supportingPublicationSource(
      summary.findings,
      (draft['sources'] as List).cast<String>(),
    );
    if (supportingSourceId == null) return null;
    if (fresh) {
      final last = summary.last;
      final later = await _originals(source, after: last);
      if (!later.completeAfter ||
          later.exchanges.any((exchange) => exchange.position > last) ||
          !SessionFindings._sameSource(source, await _source(id, provenance))) {
        return null;
      }
    }
    return (
      draft: draft,
      originalIds: (record['versions'] as Map<String, dynamic>).keys,
      supportingSourceId: supportingSourceId,
      lifetime: source.state.lifetime,
      scope: scope,
    );
  }

  /// Stored alongside the handoff so clear, archive and deletion close the action scope.
  Future<Map<String, dynamic>> publicationControls(String id, TurnProvenance provenance) async {
    final source = await _source(id, provenance);
    if (source?.scope == null) return {};
    return SessionFindings._section(await _read(source!), 'publication_controls');
  }

  /// The caller holds the session mutation boundary while binding or retiring a native post.
  Future<bool> storePublicationControl(
    String id,
    TurnProvenance provenance,
    PublicationEvidence evidence,
    String control,
    Map<String, dynamic> record,
  ) async {
    final source = await _source(id, provenance);
    if (source == null || source.scope != evidence.scope || source.state.lifetime != evidence.lifetime) return false;
    final store = await _read(source);
    final controls = SessionFindings._section(store, 'publication_controls')..remove(control);
    if (controls.length >= SessionFindings._maxReviews) controls.remove(controls.keys.first);
    controls[control] = record;
    return sessions.writeConversationArtifact(
      id,
      evidence.lifetime,
      SessionFindings._kind,
      generation: store['generation'] as String?,
      next: {...store, 'generation': SessionFindings._uuid.v4(), 'publication_controls': controls},
      stillAllowed: () => channelScope?.call(source.session, provenance) == evidence.scope,
    );
  }
}
