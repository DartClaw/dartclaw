import 'package:dartclaw_core/dartclaw_core.dart';

import '../knowledge/knowledge_reader.dart';
import 'mcp_server.dart' show ContextualMcpTool, McpCallerContext;
import 'mcp_utils.dart';

/// MCP tool that continues an existing logical-agent session.
class SessionsSendTool extends ContextualMcpTool {
  final LogicalAgentSessionService _sessions;
  final KnowledgeReader? Function(TurnProvenance? turn) _restrictedReaderFor;

  new({
    required LogicalAgentSessionService sessions,
    required KnowledgeReader? Function(TurnProvenance? turn) restrictedReaderFor,
  }) : _sessions = sessions,
       _restrictedReaderFor = restrictedReaderFor;

  @override
  String get name => 'sessions_send';

  @override
  String get description =>
      'Send a message to an existing logical-agent session and wait for the result. '
      'Use sessions_spawn to create the session first.';

  @override
  Map<String, dynamic> get inputSchema => {
    'type': 'object',
    'properties': {
      'session_id': {'type': 'string', 'description': 'Logical-agent session handle returned by sessions_spawn'},
      'message': {'type': 'string', 'description': 'The follow-up message to send'},
    },
    'required': ['session_id', 'message'],
    'additionalProperties': false,
  };

  @override
  McpToolAccess get access => McpToolAccess.write;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    if (_restrictedReaderFor(context.turn) case final reader?) {
      return ToolResult.error('$name is refused for reader ${reader.id}');
    }
    final result = await _sessions.handleSessionsSend(args, provenance: context.turn);
    final text = extractMcpText(result);
    return result['isError'] == true ? ToolResult.error(text) : ToolResult.text(text);
  }
}
