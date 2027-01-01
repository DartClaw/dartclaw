import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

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
    sourceTime: record.createdAt,
    provenance: result.provenance,
    labels: record.domains,
  );
}

/// Resolves citations by reopening each layer's current source of record.
final class LiveCitationSourceResolver implements CitationSourceResolver {
  final MemoryCorpusService? _corpus;
  final String _principal;
  final KnowledgeReadAuthority _authority;
  final McpCallerContext _caller;
  final String _path;

  /// Creates a resolver that checks each shared reference as [caller].
  new({
    MemoryCorpusService? corpus,
    String principal = 'owner',
    required KnowledgeReadAuthority authority,
    required McpCallerContext caller,
    required String path,
  }) : _corpus = corpus,
       _principal = principal,
       _authority = authority,
       _caller = caller,
       _path = path;

  @override
  Future<SourceRef?> resolve(SourceRef ref) async {
    return switch (ref.layer) {
      CitationLayer.memory => await _canonicalMemory(ref) != null ? ref : null,
      CitationLayer.wiki => await _wiki(ref) != null ? ref : null,
      CitationLayer.kg => await _fact(ref) != null ? ref : null,
      CitationLayer.inbox => null,
      CitationLayer.evidence => switch (await evidence(ref)) {
        final record? => evidenceSourceRef(record),
        null => null,
      },
    };
  }

  /// Reads the current version of a supplied source without minting a link.
  Future<Object?> versionOf(SourceRef ref) async => switch (ref.layer) {
    CitationLayer.memory => (await memory(ref))?.version,
    CitationLayer.wiki => (await _wiki(ref))?.sourceVersion,
    CitationLayer.kg => switch (await _fact(ref)) {
      final fact? => factVersion(fact),
      null => null,
    },
    CitationLayer.evidence => switch (await evidence(ref)) {
      final record? => evidenceVersion(record),
      null => null,
    },
    CitationLayer.inbox => null,
  };

  static String factVersion(KnowledgeFact fact) => jsonEncode([fact.toJson(), fact.domains.values]);

  static Object evidenceVersion(EvidenceRecord record) =>
      (record.title, record.body, record.author, record.url, record.createdAt, record.domains);

  Future<EvidenceRecord?> evidence(SourceRef ref) async =>
      ref.role == 'evidence' ? _authority.readEvidence(_caller, _path, ref.locator) : null;

  Future<({SearchDocument document, Object version})?> memory(SourceRef ref) async {
    final selection = await _canonicalMemory(ref);
    if (selection == null) return null;
    for (final document in MemoryIndexProjection.documents(selection.corpus, principal: _principal)) {
      if (document.id != ref.locator) continue;
      final source = selection.corpus.reuseSource(ref.locator)!;
      return (
        document: document,
        version: jsonEncode([
          document.metadata,
          document.chunks,
          document.timestamp.toIso8601String(),
          source.originKind?.name,
          source.sourceLocator,
          source.sourceEvent,
          source.caller,
          source.sessionRef,
          source.audiencePrincipal,
        ]),
      );
    }
    return null;
  }

  Future<MemoryCorpusSelection?> _canonicalMemory(SourceRef ref) async {
    final role = ref.role;
    if (!const {'topic', 'archive', 'observation', 'learning'}.contains(role)) return null;
    return _corpus?.selectReusableRecord(ref.locator, role: MemoryRole.values.byName(role!), principal: _principal);
  }

  Future<MemorySearchResult?> _wiki(SourceRef ref) async => ref.role != 'wiki'
      ? null
      : _authority.resolveWikiPage(caller: _caller, tool: _path, locator: ref.locator, auditRefusal: true);

  Future<KnowledgeFact?> _fact(SourceRef ref) async {
    final id = int.tryParse(ref.locator);
    return ref.role != 'kg' || id == null
        ? null
        : _authority.factById(caller: _caller, tool: _path, id: id, auditRefusal: true);
  }
}
