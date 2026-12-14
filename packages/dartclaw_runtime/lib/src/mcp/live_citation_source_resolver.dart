import 'package:dartclaw_core/dartclaw_core.dart';

import '../knowledge/knowledge_read_authority.dart';
import 'citation_packet.dart';
import 'mcp_server.dart';

SourceRef evidenceSourceRef(EvidenceRecord record) {
  final result = EvidenceProjection.toReadResult(record);
  return SourceRef(
    layer: CitationLayer.evidence,
    locator: result.locator,
    label: result.source,
    role: result.role,
    url: result.url,
    author: result.author,
    provenance: result.provenance,
    labels: record.domains,
  );
}

/// Resolves citations by reopening each layer's current source of record.
final class LiveCitationSourceResolver implements CitationSourceResolver {
  final MemoryCorpusService? _corpus;
  final KnowledgeReadAuthority _authority;
  final McpCallerContext _caller;
  final String _path;

  /// Creates a resolver that checks each shared reference as [caller].
  new({
    MemoryCorpusService? corpus,
    required KnowledgeReadAuthority authority,
    required McpCallerContext caller,
    required String path,
  }) : _corpus = corpus,
       _authority = authority,
       _caller = caller,
       _path = path;

  @override
  Future<SourceRef?> resolve(SourceRef ref) async {
    return switch (ref.layer) {
      CitationLayer.memory => await _resolvesCanonical(ref) ? ref : null,
      CitationLayer.wiki =>
        ref.role == 'wiki' &&
                await _authority.resolveWikiPage(
                      caller: _caller,
                      tool: _path,
                      locator: ref.locator,
                      auditRefusal: true,
                    ) !=
                    null
            ? ref
            : null,
      CitationLayer.kg => ref.role == 'kg' && await _resolvesKg(ref.locator) ? ref : null,
      CitationLayer.inbox => null,
      CitationLayer.evidence => _resolveEvidence(ref),
    };
  }

  Future<SourceRef?> _resolveEvidence(SourceRef ref) async {
    if (ref.role != 'evidence') return null;
    final record = await _authority.readEvidence(_caller, _path, ref.locator);
    return record == null ? null : evidenceSourceRef(record);
  }

  Future<bool> _resolvesCanonical(SourceRef ref) async {
    final corpusService = _corpus;
    if (corpusService == null) return false;
    final role = ref.role;
    if (!const {'topic', 'archive', 'observation', 'learning'}.contains(role)) return false;
    final canonicalRole = MemoryRole.values.byName(role!);
    final selection = await corpusService.selectRecord(ref.locator, role: canonicalRole);
    if (selection == null) return false;
    final corpus = selection.corpus;
    return switch (role) {
      'topic' => corpus.topics.any((document) => document.entries.any((entry) => entry.locator == ref.locator)),
      'archive' => corpus.archive?.entries.any((entry) => entry.locator == ref.locator) ?? false,
      'observation' => corpus.observations.any(
        (document) => document.observations.any((entry) => entry.id == ref.locator),
      ),
      'learning' => corpus.learnings?.entries.any((entry) => entry.locator == ref.locator) ?? false,
      _ => false,
    };
  }

  Future<bool> _resolvesKg(String locator) async {
    final id = int.tryParse(locator);
    return id != null && await _authority.factById(caller: _caller, tool: _path, id: id, auditRefusal: true) != null;
  }
}
