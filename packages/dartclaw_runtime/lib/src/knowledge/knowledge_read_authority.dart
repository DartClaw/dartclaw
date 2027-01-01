import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

import '../auth/source_link_token.dart';
import '../mcp/context_engine_profile.dart';
import '../mcp/mcp_server.dart';
import 'knowledge_inbox_read_service.dart';
import 'knowledge_reader.dart';
import 'wiki_source_read.dart';

typedef KnowledgeResearchEvidence = ({MemorySearchResult result, DateTime sourceTime});

typedef KnowledgeResearchCandidates = ({
  WikiSearchScan wiki,
  List<KnowledgeFact> facts,
  bool graphDegraded,
  List<KnowledgeResearchEvidence> evidence,
  bool evidenceDegraded,
  bool restricted,
  KnowledgeReader? reader,
});

sealed class SourceLinkRecord {
  const new();
}

final class WikiSourceLinkRecord(final String locator, final String markdown) extends SourceLinkRecord;

final class FactSourceLinkRecord(final KnowledgeFact fact) extends SourceLinkRecord;

final class KnowledgeReadAuthority {
  new({
    required TemporalKnowledgeGraphService kg,
    required Iterable<McpClientConfig> mcpClients,
    GuardAuditLogger? auditLogger,
    GroupConfigResolver? allowlistRows,
    bool Function(AllowlistRowRef)? readerRowAllowed,
    WikiSearchSource? wiki,
    KnowledgeInboxReadService? inbox,
    EvidenceStore? evidence,
    EvidenceSearch? evidenceSearch,
  }) : _kg = kg,
       _clients = {
         for (final client in mcpClients)
           mcpClientPrincipal(client.name): McpClientKnowledgeReader(client.name, client.domains),
       },
       _auditLogger = auditLogger,
       _allowlistRows = allowlistRows,
       _readerRowAllowed = readerRowAllowed,
       _wiki = wiki,
       _inbox = inbox,
       _evidence = evidence,
       _evidenceSearch = evidenceSearch;

  static final _log = Logger('KnowledgeReadAuthority');
  static final _publicOnly = DomainLabels.parse([DomainLabels.publicLabel], field: 'domains');

  final TemporalKnowledgeGraphService _kg;
  final Map<String, McpClientKnowledgeReader> _clients;
  final GuardAuditLogger? _auditLogger;
  final GroupConfigResolver? _allowlistRows;
  final bool Function(AllowlistRowRef)? _readerRowAllowed;
  final WikiSearchSource? _wiki;
  final KnowledgeInboxReadService? _inbox;
  final EvidenceStore? _evidence;
  final EvidenceSearch? _evidenceSearch;

  KnowledgeReader? readerFor(McpCallerContext caller) {
    if (_isMcpClient(caller)) {
      return _clients[caller.authorityId];
    }
    if (caller.knowledgeScope == McpKnowledgeScope.sharedOnly) return null;
    return readerForTurn(caller.turn);
  }

  KnowledgeReader? readerForTurn(TurnProvenance? turn) {
    final ref = turn?.admittingRow;
    return ref == null ? (turn?.channelType == null ? const OwnerKnowledgeReader() : null) : _readerForRow(ref);
  }

  KnowledgeReader? _readerForRow(AllowlistRowRef ref) {
    if (_readerRowAllowed?.call(ref) == false) return null;
    final row = _allowlistRows?.rowFor(ref);
    return row == null ? null : ChannelKnowledgeReader(ref, row.domains);
  }

  bool get hasFilteredReader =>
      _clients.values.any((client) => client.domains != null) || (_allowlistRows?.hasRowsWithDomains ?? false);

  Future<SourceLinkRecord?> openSourceLink(SourceLinkTarget target) async {
    final readerId = target.reader;
    final reader = readerId == null ? null : _readerForLink(readerId);
    if (readerId != null && reader == null) {
      await _auditRead('source_link', reader: readerId, reason: 'unresolved knowledge reader');
      return null;
    }

    final labels = reader == null ? (hasFilteredReader ? _publicOnly : null) : _admittedLabels(reader);
    SourceLinkRecord? record;
    try {
      switch (target.layer) {
        case 'wiki':
          final workspaceDir = _wiki?.workspaceDir;
          final markdown = workspaceDir == null ? null : readContainedWikiPage(workspaceDir, target.locator);
          if (markdown != null && (labels == null || WikiSearchSource.matchesDomains(markdown, labels))) {
            record = WikiSourceLinkRecord(target.locator, markdown);
          }
        case 'kg':
          final id = int.tryParse(target.locator);
          final fact = id == null ? null : await _kg.factById(id, anyLabelOf: labels);
          if (fact != null) {
            final current = readerId == null ? null : _readerForLink(readerId);
            if (readerId == null || (current != null && current.domains == reader?.domains)) {
              record = FactSourceLinkRecord(fact);
            }
          }
      }
    } finally {
      await _auditRead(
        'source_link',
        reader: readerId,
        allowed: record != null,
        reason: record == null ? 'source record unavailable' : null,
      );
    }
    return record;
  }

  KnowledgeReader? _readerForLink(String id) {
    try {
      return switch (KnowledgeReader.parse(id)) {
        final OwnerKnowledgeReader owner => owner,
        McpClientKnowledgeReader() => _clients[id],
        ChannelKnowledgeReader(:final row) => _readerForRow(row),
      };
    } on FormatException {
      return null;
    }
  }

  KnowledgeReader? restrictedReaderFor(TurnProvenance? turn) {
    final ref = turn?.admittingRow;
    if (ref == null) return null;
    final row = _allowlistRows?.rowFor(ref);
    if (row != null && row.domains == null) return null;
    return ChannelKnowledgeReader(ref, row?.domains);
  }

  /// Audits a private corpus refusal made by the conversation audience.
  Future<void> auditPrivateMemoryRefusal(McpCallerContext caller, {required String tool}) => _auditRead(
    tool,
    caller: caller,
    reader: caller.turn?.admittingRow?.id ?? caller.authorityId,
    reason: 'private memory is refused for this conversation audience',
  );

  static bool _isMcpClient(McpCallerContext caller) => caller.authorityId.startsWith(mcpClientPrincipal(''));

  Future<List<KnowledgeFact>> query({
    required McpCallerContext caller,
    required String tool,
    required String entity,
    String? predicate,
    String? asOf,
    bool includeInvalidated = false,
  }) => _read(
    caller,
    tool,
    const <KnowledgeFact>[],
    (_, labels) => _kg.query(
      entity: entity,
      predicate: predicate,
      asOf: asOf,
      includeInvalidated: includeInvalidated,
      anyLabelOf: labels,
    ),
  );

  Future<List<KnowledgeFact>> timeline({
    required McpCallerContext caller,
    required String tool,
    required String entity,
    String? predicate,
  }) => _read(
    caller,
    tool,
    const <KnowledgeFact>[],
    (_, labels) => _kg.timeline(entity: entity, predicate: predicate, anyLabelOf: labels),
  );

  Future<List<KnowledgeContradiction>> contradictions({
    required McpCallerContext caller,
    required String tool,
    required String entity,
    required String predicate,
    required String value,
  }) => _read(
    caller,
    tool,
    const <KnowledgeContradiction>[],
    (_, labels) => _kg.contradictions(entity: entity, predicate: predicate, value: value, anyLabelOf: labels),
  );

  Future<bool> factVisible(McpCallerContext caller, int id, {required String tool}) =>
      _read(caller, tool, false, (_, labels) => _kg.factExists(id, anyLabelOf: labels));

  Future<MemorySearchOutcome> searchMemory({
    required McpCallerContext caller,
    required String tool,
    required SearchBackend backend,
    required String query,
    required int limit,
    required String userId,
  }) => _read(
    caller,
    tool,
    const MemorySearchOutcome(results: []),
    (_, labels) => backend.search(query, limit: limit, userId: userId, anyLabelOf: labels),
    auditRefusal: false,
  );

  Future<EvidenceRecord?> readEvidence(McpCallerContext caller, String path, String locator) => _read(
    caller,
    path,
    null,
    (_, labels) async => _evidence?.recordByLocator(locator, anyLabelOf: labels),
    auditRefusal: false,
  );

  Future<MemorySearchResult?> resolveWikiPage({
    required McpCallerContext caller,
    required String tool,
    required String locator,
    bool auditRefusal = false,
  }) => _read(
    caller,
    tool,
    null,
    (_, labels) async => _wiki?.resolve(locator, anyLabelOf: labels),
    auditRefusal: auditRefusal,
  );

  Future<KnowledgeFact?> factById({
    required McpCallerContext caller,
    required String tool,
    required int id,
    bool auditRefusal = false,
  }) => _read(caller, tool, null, (_, labels) => _kg.factById(id, anyLabelOf: labels), auditRefusal: auditRefusal);

  Future<KnowledgeResearchCandidates> researchCandidates(
    McpCallerContext caller,
    String path, {
    required String query,
    required int graphLimit,
    DateTime? asOf,
    required int excerptRunes,
    required int evidenceLimit,
  }) => _read(
    caller,
    path,
    (
      wiki: const WikiSearchScan(results: []),
      facts: const <KnowledgeFact>[],
      graphDegraded: false,
      evidence: const <KnowledgeResearchEvidence>[],
      evidenceDegraded: false,
      restricted: true,
      reader: null,
    ),
    (reader, labels) async {
      final (wiki, graph, evidence) = await (
        _researchWiki(query, excerptRunes, labels),
        _researchFacts(query, graphLimit, labels, asOf),
        _researchEvidence(query, evidenceLimit, labels),
      ).wait;
      return (
        wiki: wiki,
        facts: graph.facts,
        graphDegraded: graph.degraded,
        evidence: evidence.results,
        evidenceDegraded: evidence.degraded,
        restricted: labels != null,
        reader: reader,
      );
    },
  );

  Future<({List<KnowledgeResearchEvidence> results, bool degraded})> _researchEvidence(
    String query,
    int limit,
    DomainLabels? labels,
  ) async {
    final search = _evidenceSearch;
    if (search == null) return (results: const <KnowledgeResearchEvidence>[], degraded: false);
    try {
      var degraded = false;
      final results = await search(
        query,
        limit: limit,
        anyLabelOf: labels,
        diagnostics: (diagnostics) => degraded = diagnostics.degradations.isNotEmpty,
      );
      return (
        results: [
          for (final hit in results) (result: EvidenceProjection.toSearchResult(hit), sourceTime: hit.timestamp),
        ],
        degraded: degraded,
      );
    } on Object {
      return (results: const <KnowledgeResearchEvidence>[], degraded: true);
    }
  }

  Future<WikiSearchScan> _researchWiki(String query, int excerptRunes, DomainLabels? labels) async {
    try {
      return await _wiki?.searchScan(query, excerptRunes: excerptRunes, anyLabelOf: labels) ??
          const WikiSearchScan(results: []);
    } catch (_) {
      return const WikiSearchScan(results: [], degraded: true);
    }
  }

  Future<({List<KnowledgeFact> facts, bool degraded})> _researchFacts(
    String query,
    int limit,
    DomainLabels? labels,
    DateTime? asOf,
  ) async {
    try {
      return (facts: await _kg.researchFacts(query, limit: limit, anyLabelOf: labels, asOf: asOf), degraded: false);
    } catch (_) {
      return (facts: const <KnowledgeFact>[], degraded: true);
    }
  }

  Future<String?> readInboxFile({required McpCallerContext caller, required String tool, required String locator}) =>
      _read(
        caller,
        tool,
        null,
        (_, labels) async => labels == null ? _inbox?.read(locator) : null,
        auditRefusal: false,
      );

  Future<T> _read<T>(
    McpCallerContext caller,
    String tool,
    T refused,
    Future<T> Function(KnowledgeReader reader, DomainLabels? anyLabelOf) read, {
    bool auditRefusal = true,
  }) async {
    final reader = readerFor(caller);
    if (reader == null) {
      if (!auditRefusal) return refused;
      await _auditRead(
        tool,
        caller: caller,
        reader: _isMcpClient(caller) || caller.knowledgeScope == McpKnowledgeScope.sharedOnly
            ? caller.authorityId
            : caller.turn?.admittingRow?.id ?? caller.authorityId,
        reason: 'unresolved knowledge reader',
      );
      return refused;
    }
    return read(reader, _admittedLabels(reader));
  }

  static DomainLabels? _admittedLabels(KnowledgeReader reader) {
    final domains = reader.domains;
    return domains == null ? null : DomainLabels.parse([...domains.values, DomainLabels.publicLabel], field: 'domains');
  }

  Future<void> _auditRead(
    String tool, {
    McpCallerContext? caller,
    required String? reader,
    bool allowed = false,
    required String? reason,
  }) async {
    try {
      await _auditLogger?.writeEntry(
        AuditEntry(
          timestamp: DateTime.now(),
          guard: 'KnowledgeReadAuthority',
          hook: 'knowledge_read',
          verdict: allowed ? 'pass' : 'block',
          reason: reason,
          sessionId: caller?.sessionId,
          agentId: caller?.agentId,
          channel: caller?.turn?.channelType,
          tool: tool,
          decision: allowed ? 'allow' : 'deny',
          reader: reader,
          principal: caller?.authorityId,
        ),
      );
    } catch (error) {
      _log.severe('Failed to audit knowledge read: $error');
    }
  }
}
