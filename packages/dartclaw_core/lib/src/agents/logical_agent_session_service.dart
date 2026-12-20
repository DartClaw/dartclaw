import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

import '../harness/tool_result.dart';
import '../turn/turn_provenance.dart';

/// Checks the response before the turn can settle successfully. A refusal
/// contains the diagnostic for the caller and the content safe to retain.
typedef LogicalAgentResponseCheck = Future<({String error, String content})?> Function(String response);

/// Dispatches a turn and checks its response before settling it.
typedef LogicalAgentTurnDispatch = Future<ToolResult> Function({
  required String sessionId,
  required String message,
  required String agentId,
  required bool createSession,
  required TurnProvenance? provenance,
  required LogicalAgentResponseCheck checkResponse,
});

/// Callback that makes a failed newly-created logical-agent session inactive.
typedef LogicalAgentSessionDiscard = Future<void> Function(String sessionId);

/// Resolves an agent id to its definition for the duration of a turn.
///
/// Every surface that must decide whether an agent-pinned session names a live
/// agent resolves through one of these, bound to
/// [LogicalAgentSessionService.agentDefinition]. A configured-only snapshot is
/// not a substitute: it cannot see a one-shot agent, so a turn reserved for one
/// would be rejected as belonging to an unknown agent.
typedef AgentDefinitionResolver = AgentDefinition? Function(String agentId);

/// Creates and continues logical-agent sessions.
class LogicalAgentSessionService {
  static final _log = Logger('LogicalAgentSessionService');
  static const _uuid = Uuid();

  final LogicalAgentTurnDispatch _dispatch;
  final LogicalAgentSessionDiscard? _discardSession;
  final Map<String, AgentDefinition> _agents;
  final ContentGuard? _contentGuard;
  final GuardAuditLogger? _auditLogger;
  final Map<String, AgentDefinition> _oneShotAgents = {};

  new({
    required LogicalAgentTurnDispatch dispatch,
    LogicalAgentSessionDiscard? discardSession,
    Map<String, AgentDefinition> agents = const {},
    ContentGuard? contentGuard,
    GuardAuditLogger? auditLogger,
  }) : _dispatch = dispatch,
       _discardSession = discardSession,
       _agents = Map.unmodifiable(agents),
       _contentGuard = contentGuard,
       _auditLogger = auditLogger;

  /// Configured logical agents keyed by their stable IDs.
  Map<String, AgentDefinition> get agents => _agents;

  /// Resolves configured and currently executing internal one-shot agents.
  AgentDefinition? agentDefinition(String id) => _agents[id] ?? _oneShotAgents[id];

  /// Runs one schema-bound internal agent without publishing it as configured.
  /// Returns the checked JSON and its original text. A rejected turn throws [StateError].
  Future<({String text, Object? value})> runOneShot({required AgentDefinition agent, required String message}) async {
    if (agent.outputSchema == null) throw ArgumentError('A one-shot agent requires an output schema.');
    if (_agents.containsKey(agent.id) || _oneShotAgents.containsKey(agent.id)) {
      throw StateError('Agent is already active: ${agent.id}');
    }
    _oneShotAgents[agent.id] = agent;
    final sessionId = SessionKey.logicalAgentSession(agentId: agent.id, conversationId: _uuid.v4());
    try {
      final reply = await _run(sessionId: sessionId, message: message, agent: agent, createSession: true);
      return switch (reply.result) {
        ToolResultText(:final content) => (text: content, value: reply.value),
        ToolResultError(:final message) => throw StateError(message),
      };
    } finally {
      _oneShotAgents.remove(agent.id);
    }
  }

  /// Creates a logical-agent session and waits for its first turn to complete.
  Future<Map<String, dynamic>> handleSessionsSpawn(Map<String, dynamic> params, {TurnProvenance? provenance}) async {
    final agentId = params['agent'] as String?;
    final message = params['message'] as String?;

    if (agentId == null || agentId.trim().isEmpty || message == null || message.trim().isEmpty) {
      return _error('Missing required params: agent and message');
    }

    final agent = _agents[agentId];
    if (agent == null) {
      return _error('Unknown agent: $agentId');
    }
    final workspaceError = agent.workspaceConfigurationError;
    if (workspaceError != null) return _error('$workspaceError. Fix this binding before using agent "$agentId".');

    final sessionId = SessionKey.logicalAgentSession(agentId: agentId, conversationId: _uuid.v4());
    final reply = await _run(
      sessionId: sessionId,
      message: message,
      agent: agent,
      createSession: true,
      provenance: provenance,
    );
    return _sessionResult(reply.result, sessionId: sessionId);
  }

  /// Sends a message to an existing logical-agent session and waits for its turn.
  Future<Map<String, dynamic>> handleSessionsSend(Map<String, dynamic> params, {TurnProvenance? provenance}) async {
    final sessionId = params['session_id'] as String?;
    final message = params['message'] as String?;
    if (sessionId == null || message == null || message.trim().isEmpty) {
      return _error('Missing required params: session_id and message');
    }

    final agentId = _agentIdForSession(sessionId);
    if (agentId == null) {
      return _error('Invalid logical-agent session: $sessionId');
    }
    final agent = _agents[agentId];
    if (agent == null) {
      return _error('Unknown agent for logical-agent session: $agentId');
    }
    final workspaceError = agent.workspaceConfigurationError;
    if (workspaceError != null) return _error('$workspaceError. Fix this binding before using agent "$agentId".');

    final reply = await _run(
      sessionId: sessionId,
      message: message,
      agent: agent,
      createSession: false,
      provenance: provenance,
    );
    return _sessionResult(reply.result);
  }

  Future<({ToolResult result, Object? value})> _run({
    required String sessionId,
    required String message,
    required AgentDefinition agent,
    required bool createSession,
    TurnProvenance? provenance,
  }) async {
    try {
      final schema = agent.outputSchema;
      ({String text, Object? value})? checked;
      final result = await _dispatch(
        sessionId: sessionId,
        message: message,
        agentId: agent.id,
        createSession: createSession,
        provenance: provenance,
        checkResponse: (response) async {
          final blocked = await _checkGuard(response);
          if (blocked != null || schema == null) return blocked;
          try {
            checked = (text: response, value: _checkOutputSchema(response, schema, agent.maxResponseBytes));
            return null;
          } on _OutputFailure catch (failure) {
            _log.warning('Logical-agent output rejected for agent "${agent.id}": ${failure.kind}');
            return (error: failure.message, content: response);
          }
        },
      );
      switch (result) {
        case ToolResultError():
          if (createSession) await _discardFailedSpawn(sessionId);
          return (result: result, value: null);
        case ToolResultText(:final content):
          if (schema == null) {
            return (result: ToolResult.text(truncateUtf8Bytes(content, agent.maxResponseBytes)), value: null);
          }
          if (checked?.text != content) throw StateError('Agent reply differs from the checked output.');
          return (result: result, value: checked!.value);
      }
    } catch (e) {
      _log.warning('Logical-agent session turn failed for agent "${agent.id}": $e');
      if (createSession) await _discardFailedSpawn(sessionId);
      return (result: ToolResult.error('Agent session failed: $e'), value: null);
    }
  }

  Future<({String error, String content})?> _checkGuard(String response) async {
    final guard = _contentGuard;
    if (guard != null) {
      final context = GuardContext(hookPoint: 'beforeAgentSend', messageContent: response, timestamp: DateTime.now());
      final verdict = await guard.evaluate(context);
      _auditLogger?.logVerdict(
        verdict: verdict,
        guardName: guard.name,
        guardCategory: guard.category,
        hookPoint: context.hookPoint,
        timestamp: context.timestamp,
      );
      if (verdict.isBlock) {
        _log.warning('Content blocked at agent boundary: ${verdict.message}');
        return (
          error: 'Web content blocked by content-guard: ${verdict.message}',
          content: '[Response blocked by guard: ${verdict.message}]',
        );
      }
    }
    return null;
  }

  /// Parses, validates, then size-checks a schema-bound [result].
  ///
  /// Returns the decoded value when [result] conforms. The order matters: truncating first
  /// would turn an oversize result into a parse failure, and parsing first keeps
  /// a non-JSON oversize result reported as the parse failure it is.
  static Object? _checkOutputSchema(String result, Map<String, dynamic> schema, int maxBytes) {
    final Object? decoded;
    try {
      decoded = decodeOutputSchemaJson(result);
    } on FormatException catch (e) {
      final offset = e.offset;
      throw _OutputFailure('parse', 'Agent output ${e.message}${offset == null ? '' : ' (at offset $offset)'}.');
    }

    final violation = validateOutputSchema(decoded, schema);
    if (violation != null) {
      throw _OutputFailure(
        'violation',
        'Agent output violates its output_schema at "${violation.pointer}": ${violation.message}.',
      );
    }

    final bytes = utf8.encode(result).length;
    if (bytes > maxBytes) {
      throw _OutputFailure('size', 'Agent output is $bytes bytes, over the $maxBytes-byte max_response_bytes cap.');
    }
    return decoded;
  }

  Future<void> _discardFailedSpawn(String sessionId) async {
    try {
      await _discardSession?.call(sessionId);
    } catch (e) {
      _log.warning('Failed to discard logical-agent session "$sessionId": $e');
    }
  }

  static String? _agentIdForSession(String sessionId) {
    try {
      final key = SessionKey.parse(sessionId);
      if (key.scope != 'logical' || key.identifiers.isEmpty) return null;
      final agentId = Uri.decodeComponent(key.agentId);
      return agentId.isEmpty ? null : agentId;
    } on FormatException {
      return null;
    } on ArgumentError {
      // Uri.decodeComponent throws ArgumentError, not FormatException, on malformed percent-escapes.
      return null;
    }
  }

  static Map<String, dynamic> _sessionResult(ToolResult result, {String? sessionId}) => switch (result) {
    ToolResultError(:final message) => _error(message),
    ToolResultText(:final content) => {
      'content': [
        {'type': 'text', 'text': content},
      ],
      'sessionId': ?sessionId,
    },
  };

  static Map<String, dynamic> _error(String message) => {
    'content': [
      {'type': 'text', 'text': message},
    ],
    'isError': true,
  };
}

/// A schema-bound result rejected at the agent boundary.
final class const _OutputFailure(final String kind, final String message) implements Exception;
