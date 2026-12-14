import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../tools/mcp_tool_latency.dart';

void main() {
  late Directory scratch;
  late File output;
  late File tokenFile;
  late List<String> diagnostics;

  setUp(() {
    scratch = Directory.systemTemp.createTempSync('dartclaw-latency-test-');
    output = File.fromUri(scratch.uri.resolve('latency.json'));
    tokenFile = File.fromUri(scratch.uri.resolve('token'))..writeAsStringSync('fixture-token\n');
    diagnostics = [];
    addTearDown(() => scratch.deleteSync(recursive: true));
  });

  Future<int> time(HttpServer server, {String tool = 'context_research', File? baseline, int? callMicros}) {
    var micros = 0;
    return runLatencyCommand(
      [
        'time',
        '--url',
        'http://127.0.0.1:${server.port}/mcp',
        '--token-file',
        tokenFile.path,
        '--tool',
        tool,
        '--warmup',
        '2',
        '--calls',
        '3',
        '--out',
        output.path,
        if (baseline != null) ...['--baseline', baseline.path],
      ],
      reportError: diagnostics.add,
      monotonicMicros: callMicros == null ? null : () => micros += callMicros,
    );
  }

  test('nearest-rank p95 of twenty samples uses the nineteenth ordered sample', () {
    final samples = [20, 1, for (var n = 18; n >= 2; n--) n, 19];
    expect(nearestRank(samples, 95), 19);
    expect(nearestRank(samples, 50), 10);
  });

  test('seed writes repeatable pages with five ordered domain states', () async {
    final wiki = Directory.fromUri(scratch.uri.resolve('wiki/'));
    final arguments = ['seed', '--wiki-dir', wiki.path, '--pages', '10'];
    expect(await runLatencyCommand(arguments, reportError: diagnostics.add), 0);

    Map<String, String> pages() {
      final directory = Directory.fromUri(wiki.uri.resolve('latency/'));
      return {
        for (final entity in directory.listSync().whereType<File>())
          entity.uri.pathSegments.last: entity.readAsStringSync(),
      };
    }

    final first = pages();
    expect(
      first.keys,
      unorderedEquals([
        'page-001.md',
        'page-002.md',
        'page-003.md',
        'page-004.md',
        'page-005.md',
        'page-006.md',
        'page-007.md',
        'page-008.md',
        'page-009.md',
        'page-010.md',
      ]),
    );
    final labels = ['domains: [eng]\n', 'domains: [sales]\n', 'domains: [public]\n', 'domains: [eng, sales]\n'];
    for (final (index, label) in labels.indexed) {
      expect(first['page-00${index + 1}.md'], contains(label));
      expect(first['page-00${index + 6}.md'], contains(label));
    }
    expect(first['page-005.md'], isNot(contains('domains:')));
    expect(first['page-010.md'], isNot(contains('domains:')));
    expect(await runLatencyCommand(arguments, reportError: diagnostics.add), 0);
    expect(pages(), first);
  });

  test('time initializes MCP, cycles queries and writes only the timed calls', () async {
    final requests = <Map<String, dynamic>>[];
    final server = await _serveMcp(onRequest: requests.add, result: const {'status': 'no_sources_found'});
    expect(await time(server, callMicros: 9000), 0);
    expect(diagnostics, isEmpty);
    expect(jsonDecode(output.readAsStringSync()), {'tool': 'context_research', 'calls': 3, 'p50Ms': 9, 'p95Ms': 9});
    expect(requests.map((request) => request['method']), [
      'initialize',
      'notifications/initialized',
      ...List.filled(5, 'tools/call'),
    ]);
    final queries = [
      for (final request in requests.skip(2))
        ((request['params'] as Map<String, dynamic>)['arguments'] as Map<String, dynamic>)['query'] as String,
    ];
    expect(queries.take(3).toSet(), hasLength(3));
    expect(queries.skip(3), orderedEquals(queries.take(2)));
  });

  test('time accepts exactly 1.10 times baseline and reports the regression above it', () async {
    final server = await _serveMcp(
      result: const {
        'results': [
          {'locator': 'wiki/latency/page-001.md'},
        ],
      },
    );
    final baseline = File.fromUri(scratch.uri.resolve('baseline.json'))
      ..writeAsStringSync('{"tool":"memory_search","calls":3,"p50Ms":9,"p95Ms":10}');
    expect(await time(server, tool: 'memory_search', baseline: baseline, callMicros: 11000), 0);
    expect(await time(server, tool: 'memory_search', baseline: baseline, callMicros: 11001), 1);
    expect(diagnostics.single, allOf(contains('11.001'), contains('10.0')));
    expect(jsonDecode(output.readAsStringSync()), containsPair('p95Ms', 11.001));
  });

  for (final scenario in [
    (
      name: 'research returns candidates',
      tool: 'context_research',
      response: const <String, Object?>{'status': 'no_relevant_sources'},
      rpcError: false,
      toolError: false,
      message: 'no_sources_found',
    ),
    (
      name: 'JSON-RPC error',
      tool: 'context_research',
      response: const <String, Object?>{},
      rpcError: true,
      toolError: false,
      message: 'JSON-RPC error',
    ),
    (
      name: 'MCP tool error',
      tool: 'context_research',
      response: const <String, Object?>{},
      rpcError: false,
      toolError: true,
      message: 'MCP tool error',
    ),
    (
      name: 'memory search misses the seeded wiki',
      tool: 'memory_search',
      response: const <String, Object?>{
        'results': [
          {'locator': 'wiki/release.md', 'snippet': 'wiki/latency/page-001.md'},
        ],
      },
      rpcError: false,
      toolError: false,
      message: 'seeded',
    ),
  ]) {
    test('time exits 1 when ${scenario.name}', () async {
      final server = await _serveMcp(
        result: scenario.response,
        rpcError: scenario.rpcError,
        toolError: scenario.toolError,
      );
      expect(await time(server, tool: scenario.tool), 1);
      expect(diagnostics.single, contains(scenario.message));
      expect(output.existsSync(), isFalse);
    });
  }
}

Future<HttpServer> _serveMcp({
  required Map<String, Object?> result,
  bool rpcError = false,
  bool toolError = false,
  void Function(Map<String, dynamic>)? onRequest,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    expect(request.method, 'POST');
    expect(request.uri.path, '/mcp');
    expect(request.headers.contentType?.mimeType, 'application/json');
    expect(request.headers.value(HttpHeaders.authorizationHeader), 'Bearer fixture-token');
    final message = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
    expect(message['jsonrpc'], '2.0');
    onRequest?.call(message);
    final response = request.response;
    if (message['method'] == 'notifications/initialized') {
      expect(message, isNot(contains('id')));
      response.statusCode = HttpStatus.accepted;
    } else {
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': message['id'],
          if (message['method'] == 'initialize')
            'result': {'protocolVersion': '2025-03-26'}
          else if (rpcError)
            'error': {'code': -32602, 'message': 'fixture RPC refusal'}
          else
            'result': {
              'content': [
                {'type': 'text', 'text': jsonEncode(result)},
              ],
              if (toolError) 'isError': true,
            },
        }),
      );
    }
    await response.close();
  });
  return server;
}
