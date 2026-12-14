import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' show CanonicalTool, HarnessTurnContext, TurnProvenance;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext;
import 'package:test/test.dart';

import '../../mcp/mcp_test_support.dart' show TurnProbeTool;
import 'gateway_test_support.dart';

const _canonicals = {
  'brave_search': CanonicalTool.webSearch,
  'web_fetch': CanonicalTool.webFetch,
  'sessions_spawn': CanonicalTool.sessionsSpawn,
  'memory_apply': CanonicalTool.memoryApply,
  'memory_observe': CanonicalTool.memoryObserve,
  'turn_probe': CanonicalTool.sessionsSend,
};

const _toolResponse = {
  'content': [
    {'type': 'text', 'text': 'ok'},
  ],
};

const _webTurn = HarnessTurnContext(sessionId: 's1', turnId: 'web-turn', source: 'web', agentName: 'main');

void main() {
  late McpProtocolHandler registry;
  late List<String> called;

  setUp(() {
    called = [];
    registry = McpProtocolHandler(toolCanonicals: _canonicals)
      ..registerTool(RecordingMcpTool('brave_search', called))
      ..registerTool(RecordingMcpTool('web_fetch', called))
      ..registerTool(RecordingMcpTool('sessions_spawn', called))
      ..registerTool(RecordingMcpTool('kg_add', called));
  });

  group('bridged MCP discovery', () {
    test('exposes nothing to an authority with no configured allowlist', () async {
      final surface = _surface(registry, const {});

      expect(await _listTools(surface), isEmpty);
    });

    test('exposes only the implementations behind an allowed canonical name', () async {
      final surface = _surface(registry, {'web_search'});

      expect(await _listTools(surface), ['brave_search']);
    });

    test('resolves several canonical names at once', () async {
      final surface = _surface(registry, {'web_search', 'web_fetch'});

      expect(await _listTools(surface), containsAll(['brave_search', 'web_fetch']));
      expect(await _listTools(surface), isNot(contains('sessions_spawn')));
    });

    test('never exposes a tool that has no explicit canonical mapping', () async {
      // `mcp_call` is the canonical for every unmapped tool at once, so
      // honouring it would turn one allowlist entry into a registry-wide
      // wildcard covering outbound third-party MCP adapters.
      expect(await _listTools(_surface(registry, {'web_search'})), isNot(contains('kg_add')));
      expect(await _listTools(_surface(registry, {'mcp_call'})), isEmpty);
      expect((await _call(_surface(registry, {'mcp_call'}), 'kg_add'))['error'], isNotNull);
    });
  });

  group('bridged MCP authorization', () {
    test('dispatches an authorized call to the host implementation', () async {
      final surface = _surface(registry, {'web_search'});

      final response = await _call(surface, 'brave_search');

      expect(response['result'], isNotNull);
      expect(called, ['brave_search']);
    });

    test('denies an unapproved tool before it reaches the implementation', () async {
      final denials = <String>[];
      final surface = _surface(registry, {'web_search'}, onDenied: denials.add);

      // The client calls directly rather than relying on the filtered listing:
      // client-side suppression is not the enforcement point.
      final response = await _call(surface, 'sessions_spawn');

      expect(response['error'], isNotNull);
      expect(called, isEmpty);
      expect(denials, ['sessions_spawn']);
    });

    test('denies every tool when the authority has no allowlist', () async {
      final surface = _surface(registry, const {});

      expect((await _call(surface, 'brave_search'))['error'], isNotNull);
      expect(called, isEmpty);
    });

    test('answers a denied and an unregistered tool with the same shape', () async {
      final surface = _surface(registry, {'web_search'});

      final denied = (await _call(surface, 'sessions_spawn'))['error'] as Map<String, Object?>;
      final unknown = (await _call(surface, 'no_such_tool'))['error'] as Map<String, Object?>;

      // A scoped caller must not be able to tell "exists but denied" from
      // "does not exist" — only the echoed name differs.
      expect(denied['code'], unknown['code']);
      expect(denied['message'], 'Tool not available: sessions_spawn');
      expect(unknown['message'], 'Tool not available: no_such_tool');
    });

    test('two authorities on the same registry get their own policy', () async {
      final searcher = _surface(registry, {'web_search'});
      final fetcher = _surface(registry, {'web_fetch'});

      expect((await _call(searcher, 'brave_search'))['result'], isNotNull);
      expect((await _call(fetcher, 'brave_search'))['error'], isNotNull);
      expect((await _call(fetcher, 'web_fetch'))['result'], isNotNull);
      expect(called, ['brave_search', 'web_fetch']);
    });

    test('refuses a non-POST request', () async {
      final surface = _surface(registry, {'web_search'});

      await expectLater(
        surface.handle(_request(method: 'GET', body: '')),
        throwsA(isA<GatewayDenied>().having((e) => e.status, 'status', 405)),
      );
    });

    test('refuses a body beyond the bridged request cap', () async {
      final surface = _surface(registry, {'web_search'}, maxRequestBytes: 32);

      await expectLater(
        surface.handle(_request(body: 'x' * 128)),
        throwsA(isA<GatewayDenied>().having((e) => e.status, 'status', 413)),
      );
    });
  });

  group('trusted turn context', () {
    late TurnProbeTool probe;
    late McpProtocolHandler probeRegistry;

    setUp(() {
      probe = TurnProbeTool();
      probeRegistry = McpProtocolHandler(toolCanonicals: _canonicals)
        ..registerTool(probe)
        ..registerTool(RecordingMcpTool('web_fetch', called));
    });

    HarnessTurnContext turnFrom(String sender, String thread) => HarnessTurnContext(
      sessionId: 'shared-session',
      turnId: thread,
      source: 'channel',
      agentName: 'ana',
      provenance: TurnProvenance.channel(
        channelType: ChannelType.googlechat,
        recipientId: 'spaces/AAA',
        threadId: thread,
        sessionKey: 'shared-session',
        senderId: sender,
      ),
    );

    test('a retained pipe refuses contextual calls between turns and relays each live turn', () async {
      HarnessTurnContext? active = turnFrom('users/alice', 'T1');
      final surface = _surface(
        probeRegistry,
        {'sessions_send'},
        caller: principal(sessionId: 'authority-1', logicalAgentId: 'ana'),
        activeTurn: () => active,
      );

      await _call(surface, 'turn_probe');
      active = null;
      final idle = await _call(surface, 'turn_probe');
      expect((idle['result'] as Map<String, Object?>)['isError'], isTrue);
      expect(probe.contexts, hasLength(1));

      active = turnFrom('users/bob', 'T2');
      await _call(surface, 'turn_probe');
      expect(probe.contexts.map((context) => context.turn?.senderId), ['users/alice', 'users/bob']);
      expect(probe.contexts.map((context) => context.agentId).toSet(), {'ana'});
    });

    test('the primary authority admits a live non-channel turn with no provenance', () async {
      final surface = _surface(
        probeRegistry,
        {'sessions_send'},
        caller: const GatewayPrincipal(
          sessionId: 'primary',
          providerId: 'claude',
          policy: ExecutionPolicy.container('workspace'),
        ),
        activeTurn: () => _webTurn,
      );

      final response = await _call(surface, 'turn_probe');

      expect((response['result'] as Map<String, Object?>)['isError'], isNull);
      expect(probe.contexts.single.turn, isNull);
      expect(probe.contexts.single.sessionId, isNull);
    });

    test('an allowlisted ordinary tool still runs between turns', () async {
      final surface = _surface(probeRegistry, {'web_search', 'web_fetch'});

      final response = await _call(surface, 'web_fetch');

      expect(response['result'], isNotNull);
      expect(called, ['web_fetch']);
    });
  });

  group('bridged memory provenance', () {
    test('memory tools receive only principal-derived session, task, and agent identity', () async {
      final contexts = <String, McpCallerContext>{};
      final registry = McpProtocolHandler(toolCanonicals: _canonicals)
        ..registerTool(
          MemoryApplyTool(
            handler: (args, context) async {
              contexts['apply'] = context;
              return _toolResponse;
            },
          ),
        )
        ..registerTool(
          MemoryObserveTool(
            handler: (args, context) async {
              contexts['observe'] = context;
              return _toolResponse;
            },
          ),
        );
      final surface = _surface(
        registry,
        {'memory_apply', 'memory_observe'},
        caller: principal(sessionId: 'session-42', taskId: 'task-42', logicalAgentId: 'memory-agent'),
        activeTurn: () => _webTurn,
      );

      expect(
        (await _call(
          surface,
          'memory_apply',
          arguments: {
            'expectedRevision': 1,
            'operations': [
              {'kind': 'add', 'correlationId': 'c1', 'topic': 'preferences', 'content': 'Use metric units'},
            ],
          },
        ))['result'],
        isNotNull,
      );
      expect(
        (await _call(
          surface,
          'memory_observe',
          arguments: {'text': 'Prefers metric units', 'role': 'observation'},
        ))['result'],
        isNotNull,
      );

      for (final context in contexts.values) {
        expect(
          (context.authorityId, context.sessionId, context.taskId, context.agentId),
          ('session-42', 'session-42', 'task-42', 'memory-agent'),
        );
        expect(context.sourceEvent, startsWith('mcp-call:session-42:'));
      }
      expect(contexts.keys, unorderedEquals(['apply', 'observe']));
      expect(contexts['apply']!.sourceEvent, isNot(contexts['observe']!.sourceEvent));
    });

    test('primary, logical-agent, and task calls record only identity the host really owns', () async {
      final contexts = <McpCallerContext>[];
      final registry = McpProtocolHandler(toolCanonicals: _canonicals)
        ..registerTool(
          MemoryObserveTool(
            handler: (args, context) async {
              contexts.add(context);
              return _toolResponse;
            },
          ),
        );
      final cases = <({GatewayPrincipal principal, String? session, String? task, String? agent})>[
        (
          principal: const GatewayPrincipal(
            sessionId: 'primary',
            providerId: 'claude',
            policy: ExecutionPolicy.container('workspace'),
          ),
          session: null,
          task: null,
          agent: null,
        ),
        (
          principal: principal(sessionId: 'logical-session', logicalAgentId: 'researcher'),
          session: 'logical-session',
          task: null,
          agent: 'researcher',
        ),
        (
          principal: principal(sessionId: 'task-session', taskId: 'task-7'),
          session: 'task-session',
          task: 'task-7',
          agent: null,
        ),
      ];

      for (final item in cases) {
        final surface = _surface(registry, {'memory_observe'}, caller: item.principal, activeTurn: () => _webTurn);
        await _call(surface, 'memory_observe', arguments: {'text': 'observed', 'role': 'observation'});
        final context = contexts.last;
        expect(context.authorityId, item.principal.sessionId);
        expect(context.sourceEvent, startsWith('mcp-call:${item.principal.sessionId}:'));
        expect((context.sessionId, context.taskId, context.agentId), (item.session, item.task, item.agent));
        expect(context.turn, isNull);
      }

      expect(contexts.map((context) => context.sourceEvent).toSet(), hasLength(cases.length));
    });

    test('caller arguments cannot forge memory provenance', () async {
      var handlerCalls = 0;
      final registry = McpProtocolHandler(toolCanonicals: _canonicals)
        ..registerTool(
          MemoryObserveTool(
            handler: (args, context) async {
              handlerCalls++;
              return _toolResponse;
            },
          ),
        );
      final surface = _surface(
        registry,
        {'memory_observe'},
        caller: principal(sessionId: 'real-session', taskId: 'real-task', logicalAgentId: 'real-agent'),
        activeTurn: () => _webTurn,
      );

      final response = await _call(
        surface,
        'memory_observe',
        arguments: {
          'text': 'Injected claim',
          'role': 'observation',
          'sessionId': 'forged-session',
          'taskId': 'forged-task',
          'agentId': 'forged-agent',
          'provenance': {'source': 'forged'},
        },
      );

      expect(response['error'], isNotNull);
      expect(handlerCalls, 0);
    });

    test('rejects a bridged memory call when its transport supplies no caller authority', () async {
      final registry = McpProtocolHandler(toolCanonicals: _canonicals)
        ..registerTool(MemoryObserveTool(handler: (args, context) async => _toolResponse));
      final surface = _surface(
        registry,
        {'memory_observe'},
        caller: const GatewayPrincipal(
          sessionId: ' ',
          providerId: 'claude',
          policy: ExecutionPolicy.container('workspace'),
        ),
        activeTurn: () => _webTurn,
      );
      final response = await _call(surface, 'memory_observe', arguments: {'text': 'no context', 'role': 'observation'});

      expect((response['result'] as Map<String, Object?>)['isError'], isTrue);
    });

    test('a failed authority call cannot leak its context into another authority', () async {
      final contexts = <McpCallerContext>[];
      final registry = McpProtocolHandler(toolCanonicals: _canonicals)
        ..registerTool(
          MemoryObserveTool(
            handler: (args, context) async {
              contexts.add(context);
              if (args['text'] == 'fail') throw StateError('expected failure');
              return _toolResponse;
            },
          ),
        );
      final first = _surface(
        registry,
        {'memory_observe'},
        caller: principal(sessionId: 'first-session', taskId: 'first-task'),
        activeTurn: () => _webTurn,
      );
      final second = _surface(
        registry,
        {'memory_observe'},
        caller: principal(sessionId: 'second-session', taskId: 'second-task'),
        activeTurn: () => _webTurn,
      );

      expect(
        (await _call(first, 'memory_observe', arguments: {'text': 'fail', 'role': 'observation'}))['result'],
        isNotNull,
      );
      await _call(second, 'memory_observe', arguments: {'text': 'succeed', 'role': 'observation'});

      expect(contexts, hasLength(2));
      expect((contexts.last.sessionId, contexts.last.taskId), ('second-session', 'second-task'));
      expect(contexts.last.sourceEvent, startsWith('mcp-call:second-session:'));
    });
  });
}

McpBridgeSurface _surface(
  McpProtocolHandler registry,
  Set<String> allowed, {
  void Function(String toolName)? onDenied,
  int maxRequestBytes = 1024 * 1024,
  GatewayPrincipal? caller,
  HarnessTurnContext? Function()? activeTurn,
}) => McpBridgeSurface(
  handler: () => registry,
  activeTurn: activeTurn,
  principal: caller ?? principal(logicalAgentId: 'search-agent'),
  allowedCanonicalTools: allowed,
  onDenied: onDenied == null ? null : (_, toolName) => onDenied(toolName),
  maxRequestBytes: maxRequestBytes,
);

GatewayRequest _request({String method = 'POST', required String body}) => GatewayRequest(
  principal: principal(),
  method: method,
  path: '/mcp',
  headers: const {},
  body: body.isEmpty ? const Stream<List<int>>.empty() : Stream.value(utf8.encode(body)),
);

Future<List<String>> _listTools(McpBridgeSurface surface) async {
  final response = await _exchange(surface, {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'});
  final tools = (response['result'] as Map<String, Object?>)['tools'] as List<Object?>;
  return [for (final tool in tools) (tool as Map<String, Object?>)['name'] as String];
}

Future<Map<String, Object?>> _call(
  McpBridgeSurface surface,
  String toolName, {
  Map<String, Object?> arguments = const {},
}) => _exchange(surface, {
  'jsonrpc': '2.0',
  'id': 2,
  'method': 'tools/call',
  'params': {'name': toolName, 'arguments': arguments},
});

Future<Map<String, Object?>> _exchange(McpBridgeSurface surface, Map<String, Object?> request) async {
  final response = await surface.handle(_request(body: jsonEncode(request)));
  expect(response.status, 200);
  final body = utf8.decode((await response.body.toList()).expand((chunk) => chunk).toList());
  return jsonDecode(body) as Map<String, Object?>;
}
