import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext;
import 'package:dartclaw_runtime/src/mcp/sessions_send_tool.dart';
import 'package:test/test.dart';

import 'mcp_test_support.dart' show checkedLogicalAgentReply;

const _owner = McpCallerContext(authorityId: 'owner', sourceEvent: 'test');

void main() {
  late AgentDefinition searchAgent;

  setUp(() {
    searchAgent = AgentDefinition.searchAgent();
  });

  group('SessionsSendTool', () {
    test('requires a logical-agent session handle and message', () {
      final tool = SessionsSendTool(sessions: _sessions(searchAgent), restrictedReaderFor: (_) => null);

      expect(tool.name, 'sessions_send');
      expect(tool.inputSchema['type'], 'object');
      expect(tool.inputSchema['required'], ['session_id', 'message']);
      expect((tool.inputSchema['properties'] as Map).containsKey('agent'), isFalse);
    });

    test('continues the selected logical-agent session', () async {
      String? dispatchedSession;
      var created = true;
      final sessions = LogicalAgentSessionService(
        dispatch:
            ({
              required sessionId,
              required message,
              required agentId,
              required createSession,
              required provenance,
              required checkResponse,
            }) async {
              dispatchedSession = sessionId;
              created = createSession;
              return checkedLogicalAgentReply('Search result for: $message', checkResponse);
            },
        agents: {'search': searchAgent},
      );
      final tool = SessionsSendTool(sessions: sessions, restrictedReaderFor: (_) => null);
      const sessionId = 'agent:search:logical:018f82d5-99d1-7f8e-a4ea-4f6f72314b17';

      final result = await tool.callWithContext({'session_id': sessionId, 'message': 'What is Dart?'}, _owner);

      expect(result, isA<ToolResultText>());
      expect((result as ToolResultText).content, 'Search result for: What is Dart?');
      expect(dispatchedSession, sessionId);
      expect(created, isFalse);
    });

    test('invalid session handle returns ToolResultError', () async {
      final tool = SessionsSendTool(sessions: _sessions(searchAgent), restrictedReaderFor: (_) => null);

      final result = await tool.callWithContext({'session_id': 'unknown', 'message': 'test'}, _owner);

      expect(result, isA<ToolResultError>());
      expect((result as ToolResultError).message, contains('logical-agent session'));
    });

    test('logical-agent session failure returns ToolResultError', () async {
      final sessions = LogicalAgentSessionService(
        dispatch:
            ({
              required sessionId,
              required message,
              required agentId,
              required createSession,
              required provenance,
              required checkResponse,
            }) async {
              throw StateError('Provider "claude" worker capacity unavailable; increase providers.claude.pool_size');
            },
        agents: {'search': searchAgent},
      );
      final tool = SessionsSendTool(sessions: sessions, restrictedReaderFor: (_) => null);

      final result = await tool.callWithContext({
        'session_id': 'agent:search:logical:018f82d5-99d1-7f8e-a4ea-4f6f72314b17',
        'message': 'test',
      }, _owner);

      expect(result, isA<ToolResultError>());
      expect((result as ToolResultError).message, contains('providers.claude.pool_size'));
    });
  });
}

LogicalAgentSessionService _sessions(AgentDefinition searchAgent) {
  return LogicalAgentSessionService(
    dispatch: ({
      required sessionId,
      required message,
      required agentId,
      required createSession,
      required provenance,
      required checkResponse,
    }) => checkedLogicalAgentReply('ok', checkResponse),
    agents: {'search': searchAgent},
  );
}
