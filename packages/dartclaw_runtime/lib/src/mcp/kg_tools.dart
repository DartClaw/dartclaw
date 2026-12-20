import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../knowledge/knowledge_read_authority.dart';

import 'mcp_server.dart';

typedef KgPrincipalProvider = String Function();

/// Steward identity for KG fact ownership.
///
/// Persisted as the owner of every steward-written fact, so changing it
/// orphans facts written by earlier runs. It matches `mcpStewardPrincipal` by
/// value; do not make either an alias of the other, since only this one is
/// durable.
const systemKgPrincipal = 'system';

/// MCP tool for adding source-linked temporal facts.
class KgAddTool extends ContextualMcpTool {
  final TemporalKnowledgeGraphService kg;
  final KnowledgeReadAuthority authority;
  final GuardAuditLogger? auditLogger;
  final KgPrincipalProvider principalProvider;
  final Future<ToolResult?> Function(McpCallerContext context)? contextualWriteGuard;

  new({
    required this.kg,
    required this.authority,
    this.auditLogger,
    KgPrincipalProvider? principalProvider,
    this.contextualWriteGuard,
  }) : principalProvider = principalProvider ?? _systemPrincipal;

  @override
  String get name => 'kg_add';

  @override
  String get description => 'Add a source-linked temporal fact to the knowledge graph.';

  @override
  Map<String, dynamic> get inputSchema => _schema(
    {
      'entity': {'type': 'string'},
      'predicate': {'type': 'string'},
      'value': {'type': 'string'},
      'valid_from': {'type': 'string'},
      'valid_to': {'type': 'string'},
      'source': {'type': 'string'},
      'domains': {
        'type': 'array',
        'items': {'type': 'string'},
      },
    },
    ['entity', 'predicate', 'value', 'valid_from', 'source'],
  );

  @override
  McpToolAccess get access => McpToolAccess.write;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    final (id, refusal) = await writeFact(args, context);
    return refusal ?? _jsonText({'status': 'added', 'id': id});
  }

  /// Contextual graph admission used by both the tool and a verified channel publication.
  Future<ToolResult?> writeRefusal(McpCallerContext context) async => contextualWriteGuard?.call(context);

  Future<(int?, ToolResult?)> writeFact(Map<String, dynamic> args, McpCallerContext context) async {
    final refusal = await writeRefusal(context);
    if (refusal != null) return (null, refusal);
    DomainLabels domains;
    try {
      domains = args.containsKey('domains')
          ? DomainLabels.parse(args['domains'], field: 'domains')
          : DomainLabels.empty;
    } on FormatException catch (error) {
      return (null, ToolResult.error(error.message));
    }
    final principal = principalProvider();
    final entity = _string(args, 'entity');
    final predicate = _string(args, 'predicate');
    final value = _string(args, 'value');
    final contradictions = await authority.contradictions(
      caller: context,
      tool: name,
      entity: entity,
      predicate: predicate,
      value: value,
    );
    if (contradictions.isNotEmpty) {
      final failure = await _auditFailureResult(
        auditLogger,
        tool: name,
        principal: principal,
        decision: 'deny',
        reason: 'contradiction',
      );
      return (
        null,
        failure ?? _jsonText({'status': 'contradiction', 'contradictions': _contradictionsJson(contradictions)}),
      );
    }
    final failure = await _auditFailureResult(
      auditLogger,
      tool: name,
      principal: principal,
      decision: 'allow',
      reason: 'entity=$entity predicate=$predicate',
    );
    if (failure != null) return (null, failure);
    final id = await kg.addFact(
      entity: entity,
      predicate: predicate,
      value: value,
      validFrom: _string(args, 'valid_from'),
      validTo: args['valid_to'] as String?,
      source: _string(args, 'source'),
      owner: principal,
      domains: domains,
    );
    return (id, null);
  }
}

/// MCP tool for querying valid facts.
class KgQueryTool extends ContextualMcpTool {
  final KnowledgeReadAuthority authority;

  new({required this.authority});

  @override
  String get name => 'kg_query';

  @override
  String get description => 'Query temporal knowledge graph facts by entity, predicate, and optional as_of timestamp.';

  @override
  Map<String, dynamic> get inputSchema => _schema(
    {
      'entity': {'type': 'string'},
      'predicate': {'type': 'string'},
      'as_of': {'type': 'string'},
      'include_invalidated': {'type': 'boolean'},
    },
    ['entity'],
  );

  @override
  McpToolAccess get access => McpToolAccess.read;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    final facts = await authority.query(
      caller: context,
      tool: name,
      entity: _string(args, 'entity'),
      predicate: args['predicate'] as String?,
      asOf: args['as_of'] as String?,
      includeInvalidated: args['include_invalidated'] == true,
    );
    return _factResult(facts);
  }
}

/// MCP tool for returning a fact timeline.
class KgTimelineTool extends ContextualMcpTool {
  final KnowledgeReadAuthority authority;

  new({required this.authority});

  @override
  String get name => 'kg_timeline';

  @override
  String get description => 'Return the full temporal fact timeline for an entity.';

  @override
  Map<String, dynamic> get inputSchema => _schema(
    {
      'entity': {'type': 'string'},
      'predicate': {'type': 'string'},
    },
    ['entity'],
  );

  @override
  McpToolAccess get access => McpToolAccess.read;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    final facts = await authority.timeline(
      caller: context,
      tool: name,
      entity: _string(args, 'entity'),
      predicate: args['predicate'] as String?,
    );
    return _factResult(facts);
  }
}

/// MCP tool for invalidating a fact while preserving history.
class KgInvalidateTool extends ContextualMcpTool {
  final TemporalKnowledgeGraphService kg;
  final KnowledgeReadAuthority authority;
  final GuardAuditLogger? auditLogger;
  final KgPrincipalProvider principalProvider;
  final String stewardPrincipal;
  final Future<ToolResult?> Function(McpCallerContext context)? contextualWriteGuard;

  new({
    required this.kg,
    required this.authority,
    this.auditLogger,
    KgPrincipalProvider? principalProvider,
    this.stewardPrincipal = systemKgPrincipal,
    this.contextualWriteGuard,
  }) : principalProvider = principalProvider ?? _systemPrincipal;

  @override
  String get name => 'kg_invalidate';

  @override
  String get description => 'Invalidate a temporal fact without deleting its history.';

  @override
  Map<String, dynamic> get inputSchema => _schema(
    {
      'id': {'type': 'number'},
      'invalidated_at': {'type': 'string'},
      'reason': {'type': 'string'},
    },
    ['id', 'invalidated_at', 'reason'],
  );

  @override
  McpToolAccess get access => McpToolAccess.write;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    final refusal = await contextualWriteGuard?.call(context);
    if (refusal != null) return refusal;

    final principal = principalProvider();
    final id = (args['id'] as num).toInt();
    final reason = _string(args, 'reason');
    if (!(await authority.factVisible(context, id, tool: name))) {
      final failure = await _auditFailureResult(
        auditLogger,
        tool: 'kg_invalidate',
        principal: principal,
        decision: 'deny',
        reason: 'not_found',
      );
      if (failure != null) return failure;
      return _jsonText({'status': 'not_found', 'id': id});
    }
    final owner = await kg.ownerForFact(id);
    if (owner == null && !_samePrincipal(principal, stewardPrincipal)) {
      final failure = await _auditFailureResult(
        auditLogger,
        tool: 'kg_invalidate',
        principal: principal,
        decision: 'deny',
        reason: 'legacy/system-owned fact requires steward principal',
      );
      if (failure != null) return failure;
      return _jsonText({'status': 'denied', 'id': id, 'reason': 'legacy/system-owned fact requires steward principal'});
    }
    if (owner != null && !_samePrincipal(owner, principal)) {
      final failure = await _auditFailureResult(
        auditLogger,
        tool: 'kg_invalidate',
        principal: principal,
        decision: 'deny',
        reason: 'principal does not own fact',
      );
      if (failure != null) return failure;
      return _jsonText({'status': 'denied', 'id': id, 'reason': 'principal does not own fact'});
    }
    final failure = await _auditFailureResult(
      auditLogger,
      tool: 'kg_invalidate',
      principal: principal,
      decision: 'allow',
      reason: 'fact_invalidated',
    );
    if (failure != null) return failure;
    final updated = await kg.invalidate(id: id, invalidatedAt: _string(args, 'invalidated_at'), reason: reason);
    if (!updated) return _jsonText({'status': 'not_found', 'id': id});
    return _jsonText({'status': 'invalidated'});
  }
}

/// MCP tool for cheap contradiction pre-screening.
class KgContradictionsTool extends ContextualMcpTool {
  final KnowledgeReadAuthority authority;

  new({required this.authority});

  @override
  String get name => 'kg_contradictions';

  @override
  String get description => 'Find open facts that would contradict an incoming fact.';

  @override
  Map<String, dynamic> get inputSchema => _schema(
    {
      'entity': {'type': 'string'},
      'predicate': {'type': 'string'},
      'value': {'type': 'string'},
    },
    ['entity', 'predicate', 'value'],
  );

  @override
  McpToolAccess get access => McpToolAccess.read;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    final contradictions = await authority.contradictions(
      caller: context,
      tool: name,
      entity: _string(args, 'entity'),
      predicate: _string(args, 'predicate'),
      value: _string(args, 'value'),
    );
    final status = contradictions.isEmpty ? 'ok' : 'contradiction';
    return _jsonText({'status': status, 'contradictions': _contradictionsJson(contradictions)});
  }
}

ToolResult _jsonText(Map<String, Object?> payload) => ToolResult.text(jsonEncode(payload));

ToolResult _factResult(List<KnowledgeFact> facts) =>
    _jsonText({'status': facts.isEmpty ? 'no_result' : 'ok', 'facts': facts.map(_publishedFactJson).toList()});

Map<String, Object?> _publishedFactJson(KnowledgeFact fact) => {...fact.toJson(), 'source': 'published'};

List<Map<String, Object?>> _contradictionsJson(List<KnowledgeContradiction> contradictions) =>
    contradictions.map((contradiction) => contradiction.toJson()).toList();

Map<String, dynamic> _schema(Map<String, dynamic> properties, List<String> required) => {
  'type': 'object',
  'properties': properties,
  'required': required,
  'additionalProperties': false,
};

String _string(Map<String, dynamic> args, String key) {
  final value = args[key];
  if (value is! String || value.trim().isEmpty) {
    throw ArgumentError('$key must be a non-empty string');
  }
  return value;
}

String _systemPrincipal() => systemKgPrincipal;

bool _samePrincipal(String left, String right) => left.trim() == right.trim();

Future<void> _auditKgDecision(
  GuardAuditLogger? auditLogger, {
  required String tool,
  required String principal,
  required String decision,
  String? reason,
}) async {
  if (auditLogger == null) return;
  await auditLogger.writeEntry(
    AuditEntry(
      timestamp: DateTime.now(),
      guard: 'KgWriteGuard',
      hook: 'mcp_tool_call',
      verdict: decision == 'allow' ? 'pass' : 'block',
      reason: reason,
      rawProviderToolName: tool,
      sessionId: principal,
      server: 'kg',
      tool: tool,
      decision: decision,
      principal: principal,
    ),
  );
}

Future<ToolResult?> _auditFailureResult(
  GuardAuditLogger? auditLogger, {
  required String tool,
  required String principal,
  required String decision,
  String? reason,
}) async {
  try {
    await _auditKgDecision(auditLogger, tool: tool, principal: principal, decision: decision, reason: reason);
    return null;
  } catch (error) {
    return _jsonText(_auditFailurePayload('audit failure: $error'));
  }
}

Map<String, Object?> _auditFailurePayload(String reason) => {'status': 'denied', 'decision': 'deny', 'reason': reason};
