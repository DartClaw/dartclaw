import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/context_engine_profile.dart';
import 'package:dartclaw_runtime/src/mcp/context_research_tool.dart';
import 'package:dartclaw_runtime/src/mcp/kg_tools.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_router.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/mcp/memory_tools.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryTemporalKnowledgeGraphService, openPreparedTaskBackend;
import 'package:shelf/shelf.dart' show Request;
import 'package:test/test.dart';

import 'mcp_test_support.dart' show resultPayload, toolResult;

class _NamedTool implements McpTool {
  new(this.name, this.access);

  @override
  final String name;
  @override
  final McpToolAccess access;

  @override
  String get description => 'test tool $name';
  @override
  Map<String, dynamic> get inputSchema => {'type': 'object', 'properties': <String, dynamic>{}};

  @override
  Future<ToolResult> call(Map<String, dynamic> args) async => ToolResult.text('called $name');
}

class _ContextResearchProbe extends _NamedTool implements ContextualMcpTool {
  new() : super('context_research', McpToolAccess.read);

  McpCallerContext? caller;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    caller = context;
    return ToolResult.text(context.knowledgeScope.name);
  }
}

List<Map<String, dynamic>> _entries(Directory dataDir) => [
  for (final file in dataDir.listSync().whereType<File>().where((f) => f.path.endsWith('.ndjson')))
    for (final line in file.readAsLinesSync())
      if (line.trim().isNotEmpty) jsonDecode(line) as Map<String, dynamic>,
];

void main() {
  late Directory tempDir;
  late GuardAuditLogger auditLogger;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_context_engine_');
    auditLogger = GuardAuditLogger(dataDir: tempDir.path);
  });

  tearDown(() async {
    await auditLogger.flush();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('the context-engine profile', () {
    test('is exactly the three shared read tools the client surface promises', () {
      expect(contextEngineProfileTools, unorderedEquals(['context_research', 'kg_query', 'kg_timeline']));
    });

    test('namespaces the client principal so it cannot be read as the steward or a session', () {
      expect(mcpClientPrincipal('ide'), 'mcp-client:ide');
      expect(mcpClientPrincipal('ide'), isNot(mcpStewardPrincipal));
    });
  });

  test('exposes exactly the temporal research profile to named clients', () async {
    final domains = DomainLabels.parse(['eng'], field: 'domains');
    final client = McpClientConfig(name: 'ide', tokenReference: 'IDE_TOKEN', token: 'named-reader', domains: domains);
    final kg = InMemoryTemporalKnowledgeGraphService();
    final id = await kg.addFact(
      entity: 'Öresund',
      predicate: 'launch',
      value: 'Thursday',
      validFrom: '2026-07-09',
      source: 'private provenance',
      domains: domains,
    );
    await kg.addFact(
      entity: 'Öresund',
      predicate: 'launch',
      value: 'Hidden Friday',
      validFrom: '2026-07-10',
      source: 'private sales provenance',
      domains: DomainLabels.parse(['sales'], field: 'domains'),
    );
    final authority = KnowledgeReadAuthority(kg: kg, mcpClients: [client]);
    var synthesisCalls = 0;
    var privateReads = 0;
    final registry = McpProtocolHandler()
      ..registerTool(
        ContextResearchTool(
          scopeResolver: (caller) async {
            expect(caller.knowledgeScope, McpKnowledgeScope.sharedOnly);
            expect(caller.authorityId, mcpClientPrincipal(client.name));
            return const ContextResearchScope.sharedOnly();
          },
          authority: authority,
          synthesisToolless: true,
          synthesizer: ContextResearchSynthesizer.fromText((request) async {
            synthesisCalls++;
            final candidate = request.candidates.single;
            expect(candidate.sourceRef.locator, '$id');
            return jsonEncode({
              'statements': [
                {
                  'text': candidate.text,
                  'sourceRefs': [
                    {'layer': 'kg', 'role': 'kg', 'locator': '$id'},
                  ],
                },
              ],
            });
          }),
        ),
      )
      ..registerTool(KgTimelineTool(authority: authority))
      ..registerTool(KgQueryTool(authority: authority))
      ..registerTool(KgAddTool(kg: kg, authority: authority))
      ..registerTool(KgInvalidateTool(kg: kg, authority: authority))
      ..registerTool(MemoryReadTool(handler: (_, _) async => {'reads': ++privateReads}))
      ..registerTool(MemorySearchTool(handler: (_, _) async => {'reads': ++privateReads}))
      ..registerTool(_NamedTool('conversation_lookup', McpToolAccess.read));
    final route = mcpRoute(registry, clients: [client], gatewayToken: 'steward-token');

    Future<Map<String, dynamic>> rpc(String method, [Map<String, dynamic> params = const {}]) async {
      final response = await route(
        Request(
          'POST',
          Uri.parse('http://localhost/mcp'),
          headers: {'authorization': 'Bearer ${client.token}', 'content-type': 'application/json'},
          body: jsonEncode({'jsonrpc': '2.0', 'id': 42, 'method': method, 'params': params}),
        ),
      );
      expect(response.statusCode, 200);
      return jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    }

    final tools = ((await rpc('tools/list'))['result'] as Map)['tools'] as List;
    expect(
      tools.map((Object? tool) => (tool as Map)['name']),
      unorderedEquals(['context_research', 'kg_query', 'kg_timeline']),
    );
    Future<Map<String, dynamic>> call(String name, [Map<String, dynamic> arguments = const {}]) =>
        rpc('tools/call', {'name': name, 'arguments': arguments});
    for (final tool in ['context_research', 'kg_query', 'kg_timeline']) {
      final args = tool == 'context_research' ? {'query': 'Vad gäller för Öresund?'} : {'entity': 'Öresund'};
      final payload = resultPayload(toolResult(await call(tool, args)));
      expect(payload['status'], 'ok');
      expect(jsonEncode(payload), allOf(contains('Thursday'), isNot(contains('Hidden Friday'))));
      expect(jsonEncode(payload), isNot(contains('private provenance')));
    }
    expect(synthesisCalls, 1);
    final unknown = (await call('unregistered-tool'))['error'] as Map<String, dynamic>;
    expect(unknown, {'code': -32601, 'message': 'Tool not available: unregistered-tool'});
    for (final name in [
      'conversation_lookup',
      'conversation_recovery',
      'memory_read',
      'memory_search',
      'kg_add',
      'kg_invalidate',
    ]) {
      expect((await call(name))['error'], {...unknown, 'message': 'Tool not available: $name'});
    }
    expect(privateReads, 0);
    expect((await kg.timeline(entity: 'Öresund')).map((fact) => fact.value), ['Thursday', 'Hidden Friday']);
  });

  group('ContextEngineCallerPolicy', () {
    test('allows the profile and denies every other name, registered or not', () {
      final policy = ContextEngineCallerPolicy(principal: mcpClientPrincipal('ide'));

      for (final tool in contextEngineProfileTools) {
        expect(policy.allows(tool), isTrue, reason: tool);
      }
      for (final tool in [
        'kg_add',
        'kg_invalidate',
        'kg_contradictions',
        'memory_apply',
        'memory_observe',
        'web_fetch',
        'brave_search',
        'sessions_spawn',
        'wiki_write',
        'onboarding_complete',
        'never_registered',
      ]) {
        expect(policy.allows(tool), isFalse, reason: tool);
      }
    });

    test(
      'writes one audit entry naming the client and the tool for each refusal, and none for an allowed call',
      () async {
        final policy = ContextEngineCallerPolicy(principal: mcpClientPrincipal('ide'), auditLogger: auditLogger);

        policy.onDenied('kg_add');
        await auditLogger.flush();

        final entries = _entries(tempDir);
        expect(entries, hasLength(1));
        expect(entries.single['principal'], 'mcp-client:ide');
        expect(entries.single['tool'], 'kg_add');
        expect(entries.single['decision'], 'deny');
        expect(entries.single['hook'], 'mcp_tool_call');
        // An allowed call never reaches onDenied; the dispatch seam owns its entry.
        expect(policy.allows('kg_query'), isTrue);
        await auditLogger.flush();
        expect(_entries(tempDir), hasLength(1));
      },
    );
  });

  group('a handler scoped to one client', () {
    late McpProtocolHandler handler;
    late DatabaseBackend backend;
    late TemporalKnowledgeGraphService kg;

    McpProtocolHandler scoped() => handler.forCaller(
      McpCaller(
        identity: () =>
            McpCallerIdentity(authorityId: mcpClientPrincipal('ide'), knowledgeScope: McpKnowledgeScope.sharedOnly),
        policy: ContextEngineCallerPolicy(principal: mcpClientPrincipal('ide'), auditLogger: auditLogger),
        guardsAsCaller: true,
      ),
    );

    Future<Map<String, dynamic>> call(McpProtocolHandler target, String method, Map<String, dynamic> params) async {
      final response = await target.handleRequest(
        jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}),
      );
      return jsonDecode(response!) as Map<String, dynamic>;
    }

    setUp(() async {
      backend = await openPreparedTaskBackend();
      kg = InMemoryTemporalKnowledgeGraphService();
      final authority = KnowledgeReadAuthority(
        kg: kg,
        mcpClients: [const McpClientConfig(name: 'ide', tokenReference: 'IDE', token: 'test')],
        auditLogger: auditLogger,
      );
      handler = McpProtocolHandler(auditLogger: auditLogger);
      handler.registerTool(KgQueryTool(authority: authority));
      handler.registerTool(KgTimelineTool(authority: authority));
      handler.registerTool(KgAddTool(kg: kg, authority: authority));
      handler.registerTool(KgContradictionsTool(authority: authority));
      handler.registerTool(_ContextResearchProbe());
      handler.registerTool(MemoryReadTool(handler: (args, _) async => {'echo': args}));
      handler.registerTool(MemorySearchTool(handler: (args, _) async => {'echo': args}));
      handler.registerTool(_NamedTool('web_fetch', McpToolAccess.write));
      handler.registerTool(_NamedTool('brave_search', McpToolAccess.read));
    });

    tearDown(() => backend.close());

    test('discovers only the profile tools that are registered', () async {
      final result = await call(scoped(), 'tools/list', {});
      final names = ((result['result'] as Map<String, dynamic>)['tools'] as List)
          .map((tool) => (tool as Map<String, dynamic>)['name'])
          .toList();

      expect(names, unorderedEquals(['context_research', 'kg_query', 'kg_timeline']));
    });

    test('refuses a write tool, a read-classified egress tool and an unknown name identically', () async {
      final target = scoped();
      final denied = <Map<String, dynamic>>[
        for (final name in ['kg_add', 'brave_search', 'never_registered'])
          (await call(target, 'tools/call', {'name': name, 'arguments': <String, dynamic>{}}))['error']
              as Map<String, dynamic>,
      ];

      expect(denied.map((error) => error['code']).toSet(), {-32601});
      expect(
        denied.map((error) => (error['message'] as String).replaceAll(RegExp(r': .*$'), '')).toSet(),
        hasLength(1),
      );
      // The unregistered name is indistinguishable from the two that exist.
      expect(denied[2]['message'], 'Tool not available: never_registered');
    });

    test('audits a refused registered tool as the client, and never invokes it', () async {
      final before = (await kg.timeline(entity: 'Fact')).length;

      await call(scoped(), 'tools/call', {
        'name': 'kg_add',
        'arguments': {
          'entity': 'Fact',
          'predicate': 'p',
          'value': 'v',
          'valid_from': '2026-05-01T00:00:00Z',
          'source': 'wiki/x.md',
        },
      });
      await auditLogger.flush();

      expect(await kg.timeline(entity: 'Fact'), hasLength(before), reason: 'a refused write must not reach the tool');
      final denials = _entries(tempDir).where((entry) => entry['decision'] == 'deny').toList();
      expect(denials, hasLength(1));
      expect(denials.single['principal'], 'mcp-client:ide');
      expect(denials.single['tool'], 'kg_add');
    });

    test('audits an allowed read as the client, while the owner audits as the steward', () async {
      await call(scoped(), 'tools/call', {
        'name': 'kg_query',
        'arguments': {'entity': 'Anything'},
      });
      await call(handler, 'tools/call', {
        'name': 'kg_query',
        'arguments': {'entity': 'Anything'},
      });
      await auditLogger.flush();

      final allows = _entries(tempDir).where((entry) => entry['decision'] == 'allow').toList();
      expect(allows.map((entry) => entry['principal']), ['mcp-client:ide', mcpStewardPrincipal]);
      expect(allows.every((entry) => entry['tool'] == 'kg_query'), isTrue);
    });

    test('reads published knowledge facts with safe provenance while private memory tools are unavailable', () async {
      await kg.addFact(
        entity: 'Release',
        predicate: 'channel',
        value: 'stable',
        validFrom: '2026-05-01T00:00:00Z',
        source: '/private/owner/release.md',
        owner: 'owner',
      );
      await kg.addFact(
        entity: 'Release',
        predicate: 'runner',
        value: 'ubuntu',
        validFrom: '2026-05-01T00:00:00Z',
        source: 'wiki/release.md',
        owner: 'system',
      );

      const params = {
        'name': 'kg_timeline',
        'arguments': {'entity': 'Release'},
      };
      final ownerView = await call(handler, 'tools/call', params);
      final clientView = await call(scoped(), 'tools/call', params);

      expect(clientView['result'], ownerView['result']);
      expect(jsonEncode(clientView['result']), allOf(contains('stable'), contains('ubuntu'), contains('published')));
      expect(jsonEncode(clientView['result']), isNot(contains('/private/owner/release.md')));

      const readParams = {
        'name': 'memory_read',
        'arguments': {'locator': 'wiki/release.md'},
      };
      final scopedMemory = (await call(scoped(), 'tools/call', readParams))['error'] as Map<String, dynamic>;
      expect(scopedMemory['code'], -32601);
      expect(scopedMemory['message'], 'Tool not available: memory_read');
      expect(((await call(handler, 'tools/call', readParams))['result'] as Map<String, dynamic>)['isError'], isNull);
    });

    test('context research receives a host-selected shared-only scope', () async {
      final target = scoped();
      final response = await call(target, 'tools/call', {'name': 'context_research', 'arguments': <String, dynamic>{}});

      expect(jsonEncode(response['result']), contains('sharedOnly'));
    });
  });
}
