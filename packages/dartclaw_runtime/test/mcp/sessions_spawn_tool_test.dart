import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext;
import 'package:dartclaw_runtime/src/mcp/sessions_send_tool.dart';
import 'package:dartclaw_runtime/src/mcp/sessions_spawn_tool.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTemporalKnowledgeGraphService;
import 'package:test/test.dart';

import 'mcp_test_support.dart' show checkedLogicalAgentReply;

const _owner = McpCallerContext(authorityId: 'owner', sourceEvent: 'test');

void main() {
  late AgentDefinition searchAgent;

  setUp(() {
    searchAgent = AgentDefinition.searchAgent();
  });

  group('SessionsSpawnTool', () {
    test('requires an agent and initial message', () {
      final tool = SessionsSpawnTool(sessions: _sessions(searchAgent), restrictedReaderFor: (_) => null);

      expect(tool.name, 'sessions_spawn');
      expect(tool.inputSchema['type'], 'object');
      expect(tool.inputSchema['required'], ['agent', 'message']);
      expect((tool.inputSchema['properties'] as Map).containsKey('session_id'), isFalse);
      final agentSchema = (tool.inputSchema['properties'] as Map)['agent'] as Map;
      expect(agentSchema['enum'], ['search']);
      expect(agentSchema['description'], contains(searchAgent.description));
    });

    test('returns the new session handle with the first result', () async {
      final tool = SessionsSpawnTool(sessions: _sessions(searchAgent), restrictedReaderFor: (_) => null);

      final result = await tool.callWithContext({'agent': 'search', 'message': 'What is Dart?'}, _owner);

      expect(result, isA<ToolResultText>());
      final payload = jsonDecode((result as ToolResultText).content) as Map<String, dynamic>;
      expect(payload['session_id'], startsWith('agent:search:logical:'));
      expect(payload['result'], 'Search result for: What is Dart?');
    });

    test('unknown agent returns ToolResultError', () async {
      final tool = SessionsSpawnTool(sessions: _sessions(searchAgent), restrictedReaderFor: (_) => null);

      final result = await tool.callWithContext({'agent': 'nonexistent', 'message': 'test'}, _owner);

      expect(result, isA<ToolResultError>());
      expect((result as ToolResultError).message, contains('Unknown agent'));
    });
  });

  test('spawn and send use the same channel reader restriction before dispatch', () async {
    final authority = KnowledgeReadAuthority(
      kg: InMemoryTemporalKnowledgeGraphService(),
      mcpClients: const [],
      allowlistRows: GroupConfigResolver.fromChannelEntries({
        ChannelType.slack: [
          GroupEntry(
            id: 'C0ENG',
            domains: DomainLabels.parse(['eng'], field: 'domains'),
          ),
          const GroupEntry(id: 'C0PLAIN'),
        ],
      }),
    );
    var dispatches = 0;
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
            dispatches++;
            return checkedLogicalAgentReply('result', checkResponse);
          },
      agents: {'search': searchAgent},
    );
    final spawn = SessionsSpawnTool(sessions: sessions, restrictedReaderFor: authority.restrictedReaderFor);
    final send = SessionsSendTool(sessions: sessions, restrictedReaderFor: authority.restrictedReaderFor);
    const spawnArgs = {'agent': 'search', 'message': 'start'};
    const sendArgs = {'session_id': 'agent:search:logical:018f82d5-99d1-7f8e-a4ea-4f6f72314b17', 'message': 'follow'};
    TurnProvenance channel(String id, {required bool delegated}) => TurnProvenance.channel(
      channelType: ChannelType.slack,
      sessionKey: 'channel-task',
      admittingRow: AllowlistRowRef.parse('channel:slack:group:$id'),
      delegated: delegated,
    );
    for (final turn in [
      channel('C0ENG', delegated: false),
      channel('C0ENG', delegated: true),
      channel('C0GONE', delegated: true),
    ]) {
      final caller = McpCallerContext(authorityId: 'owner', sourceEvent: 'test', turn: turn);
      for (final refusal in [
        await spawn.callWithContext(spawnArgs, caller),
        await send.callWithContext(sendArgs, caller),
      ]) {
        expect(
          refusal,
          isA<ToolResultError>().having((result) => result.message, 'message', contains(turn.admittingRow!.id)),
        );
      }
    }
    expect(await spawn.call(spawnArgs), isA<ToolResultError>());
    expect(await send.call(sendArgs), isA<ToolResultError>());
    expect(dispatches, 0);

    for (final turn in [null, const TurnProvenance.web(), channel('C0PLAIN', delegated: true)]) {
      final caller = McpCallerContext(authorityId: 'owner', sourceEvent: 'test', turn: turn);
      expect(await spawn.callWithContext(spawnArgs, caller), isA<ToolResultText>());
      expect(await send.callWithContext(sendArgs, caller), isA<ToolResultText>());
    }
    expect(dispatches, 6);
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
    }) => checkedLogicalAgentReply('Search result for: $message', checkResponse),
    agents: {'search': searchAgent},
  );
}
