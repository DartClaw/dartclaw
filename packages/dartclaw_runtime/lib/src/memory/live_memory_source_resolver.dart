import 'package:dartclaw_core/dartclaw_core.dart' show EvidenceLocator, EvidenceProjection;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../knowledge/knowledge_read_authority.dart';
import '../mcp/mcp_server.dart' show McpCallerContext;

/// Reopens role-discriminated native memory locators through the caller's authority.
final class LiveMemorySourceResolver {
  /// Creates a resolver without binding it to a workspace or reader.
  const new();

  /// Reopens [locator] for [caller] in memory principal [userId], or returns
  /// `null` when it is absent or outside scope.
  Future<MemorySearchResult?> resolve(
    String locator, {
    required String userId,
    required McpCallerContext caller,
    required KnowledgeReadAuthority authority,
  }) async {
    const tool = 'memory_read';
    if (EvidenceLocator.tryParse(locator) != null) {
      final record = await authority.readEvidence(caller, tool, locator);
      return record == null ? null : EvidenceProjection.toReadResult(record);
    }
    if (_kgLocator.hasMatch(locator)) {
      final id = int.tryParse(locator);
      final fact = id == null ? null : await authority.factById(caller: caller, tool: tool, id: id);
      if (fact == null) return null;
      final owner = fact.owner;
      if (owner != null && owner != 'system' && owner != userId) return null;
      return MemorySearchResult(
        text: '${fact.entity} ${fact.predicate} ${fact.value}',
        source: fact.source,
        category: 'knowledge graph',
        score: 0,
        role: 'kg',
        provenance: fact.source,
        locator: locator,
      );
    }

    final wiki = await authority.resolveWikiPage(caller: caller, tool: tool, locator: locator);
    if (wiki != null) return wiki;

    final content = await authority.readInboxFile(caller: caller, tool: tool, locator: locator);
    if (content == null) return null;
    return MemorySearchResult(
      text: content,
      source: locator,
      category: 'knowledge inbox',
      score: 0,
      role: 'knowledge-inbox',
      provenance: locator,
      locator: locator,
    );
  }

  static final _kgLocator = RegExp(r'^[1-9][0-9]*$');
}
