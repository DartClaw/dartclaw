import 'dart:convert';
import 'dart:io';

const _searchQueries = ['latencyboreal', 'latencyestuary', 'latencysundial'];
const _researchQueries = ['latencymissammonite', 'latencymissfeldspar', 'latencymissnautilus'];
const _labels = ['[eng]', '[sales]', '[public]', '[eng, sales]', ''];
const _mcpVersion = '2025-03-26';
final _seededLocator = RegExp(r'^wiki/latency/page-\d{3,}\.md$');

enum LatencyTool(final String name, final List<String> queries) {
  memorySearch('memory_search', _searchQueries),
  contextResearch('context_research', _researchQueries),
}

Future<void> main(List<String> arguments) async {
  exitCode = await runLatencyCommand(arguments, reportError: stderr.writeln);
}

Future<int> runLatencyCommand(
  List<String> arguments, {
  required void Function(String) reportError,
  int Function()? monotonicMicros,
}) async {
  try {
    switch (arguments) {
      case ['seed', ...final options]:
        final values = _options(options, const {'wiki-dir', 'pages'});
        await seedLatencyPages(Directory(values('wiki-dir')), _count(values('pages'), 'pages'));
      case ['time', ...final options]:
        final values = _options(options, const {'url', 'token-file', 'tool', 'warmup', 'calls', 'out', 'baseline'});
        final name = values('tool');
        final tool = LatencyTool.values.firstWhere(
          (tool) => tool.name == name,
          orElse: () => throw const FormatException('--tool must be memory_search or context_research'),
        );
        final url = Uri.tryParse(values('url'));
        if (url == null ||
            !const {'http', 'https'}.contains(url.scheme) ||
            url.host.isEmpty ||
            url.userInfo.isNotEmpty) {
          throw const FormatException('--url must be an HTTP(S) URL with no embedded credentials');
        }
        final token = (await File(values('token-file')).readAsString()).trim();
        if (token.isEmpty) throw const FormatException('--token-file is empty');
        final warmup = _count(values('warmup'), 'warmup', minimum: 0);
        final calls = _count(values('calls'), 'calls');
        final out = File(values('out'));
        final baselinePath = values('baseline', false);
        final baseline = baselinePath.isEmpty ? null : await _readBaseline(File(baselinePath), tool, calls);
        final samples = await measureMcpTool(
          url: url,
          token: token,
          tool: tool,
          warmup: warmup,
          calls: calls,
          monotonicMicros: monotonicMicros,
        );
        final p50 = nearestRank(samples, 50);
        final p95 = nearestRank(samples, 95);
        await out.parent.create(recursive: true);
        await out.writeAsString(
          '${jsonEncode({'tool': tool.name, 'calls': samples.length, 'p50Ms': p50 / 1000, 'p95Ms': p95 / 1000})}\n',
        );
        if (baseline != null && p95 * 10 > baseline * 11) {
          reportError('${tool.name} p95 ${p95 / 1000} ms exceeds 1.10 × baseline p95 ${baseline / 1000} ms');
          return 1;
        }
      default:
        throw const FormatException(
          'Usage: mcp_tool_latency.dart seed --wiki-dir DIR --pages N\n'
          '       mcp_tool_latency.dart time --url URL --token-file FILE --tool TOOL '
          '--warmup N --calls N --out FILE [--baseline FILE]',
        );
    }
    return 0;
  } on FormatException catch (error) {
    reportError(error.message);
    return 1;
  } on IOException catch (error) {
    reportError(error.toString());
    return 1;
  }
}

Future<void> seedLatencyPages(Directory wiki, int pages) async {
  final directory = Directory.fromUri(wiki.uri.resolve('latency/'));
  await directory.create(recursive: true);
  for (var index = 0; index < pages; index++) {
    final page = (index + 1).toString().padLeft(3, '0');
    final labels = _labels[index % _labels.length];
    final vocabulary = _searchQueries[index % _searchQueries.length];
    await File.fromUri(directory.uri.resolve('page-$page.md')).writeAsString(
      '---\nprovenance: human-authored\n'
      '${labels.isEmpty ? '' : 'domains: $labels\n'}'
      '---\n# Latency sample $page\n\n$vocabulary records the scheduled inventory review for this site.\n',
    );
  }
}

int nearestRank(List<int> samples, int percentile) {
  final ordered = [...samples]..sort();
  final rank = (ordered.length * percentile + 99) ~/ 100;
  return ordered[rank - 1];
}

Future<List<int>> measureMcpTool({
  required Uri url,
  required String token,
  required LatencyTool tool,
  required int warmup,
  required int calls,
  int Function()? monotonicMicros,
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  final stopwatch = Stopwatch()..start();
  final clock = monotonicMicros ?? () => stopwatch.elapsedMicroseconds;
  try {
    await _post(
      client,
      url,
      token,
      'initialize',
      id: 1,
      params: const {
        'protocolVersion': _mcpVersion,
        'capabilities': <String, Object?>{},
        'clientInfo': {'name': 'dartclaw-latency', 'version': '1'},
      },
    );
    await _post(client, url, token, 'notifications/initialized');
    final samples = <int>[];
    for (var index = 0; index < warmup + calls; index++) {
      final start = clock();
      final result = await _post(
        client,
        url,
        token,
        'tools/call',
        id: index + 2,
        params: {
          'name': tool.name,
          'arguments': {'query': tool.queries[index % tool.queries.length]},
        },
      );
      final elapsed = clock() - start;
      _verifyToolResult(tool, result);
      if (index >= warmup) samples.add(elapsed);
    }
    return samples;
  } finally {
    client.close(force: true);
  }
}

Future<Object?> _post(
  HttpClient client,
  Uri url,
  String token,
  String method, {
  int? id,
  Map<String, Object?>? params,
}) async {
  final request = await client.postUrl(url);
  request.followRedirects = false;
  request.headers.contentType = ContentType.json;
  request.headers.set(HttpHeaders.acceptHeader, 'application/json');
  request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  request.write(jsonEncode({'jsonrpc': '2.0', 'method': method, 'id': ?id, 'params': ?params}));
  final response = await request.close();
  final body = await utf8.decoder.bind(response).join();
  if (response.statusCode != (id == null ? HttpStatus.accepted : HttpStatus.ok)) {
    throw FormatException('$method returned HTTP ${response.statusCode}');
  }
  if (id == null) return null;
  final message = jsonDecode(body);
  if (message case {'jsonrpc': '2.0', 'id': final int responseId} when responseId == id) {
    final envelope = message as Map<String, dynamic>;
    if (envelope['error'] case {'code': final int code, 'message': final String error}) {
      throw FormatException('$method JSON-RPC error $code: $error');
    }
    if (envelope['result'] case final Map<String, dynamic> result) return result;
  }
  throw FormatException('$method returned an invalid JSON-RPC response');
}

void _verifyToolResult(LatencyTool tool, Object? result) {
  if (result case {'isError': true}) throw FormatException('${tool.name} returned an MCP tool error');
  if (result case {'content': [{'type': 'text', 'text': final String text}]}) {
    final body = jsonDecode(text);
    switch (tool) {
      case LatencyTool.memorySearch:
        if (body case {'results': final List<Object?> results} when results.any(_namesSeededPage)) return;
        throw const FormatException('memory_search returned no seeded wiki/latency page');
      case LatencyTool.contextResearch:
        if (body case {'status': 'no_sources_found'}) return;
        throw const FormatException('context_research did not return no_sources_found');
    }
  }
  throw FormatException('${tool.name} returned no MCP text result');
}

bool _namesSeededPage(Object? result) {
  if (result case {'locator': final String locator}) {
    return _seededLocator.hasMatch(locator.replaceAll('\\', '/'));
  }
  return false;
}

Future<int> _readBaseline(File file, LatencyTool tool, int calls) async {
  final data = jsonDecode(await file.readAsString());
  if (data case {'tool': final String name, 'calls': final int count, 'p95Ms': final num p95}
      when name == tool.name && count == calls && p95.isFinite && p95 > 0) {
    // Both runs measure whole microseconds; compare them without floating-point rounding at the budget boundary.
    return (p95 * 1000).round();
  }
  throw const FormatException('--baseline must report a positive p95Ms for the same tool and timed call count');
}

String Function(String, [bool]) _options(List<String> arguments, Set<String> allowed) {
  final values = <String, String>{};
  for (var index = 0; index < arguments.length; index += 2) {
    final flag = arguments[index];
    if (!flag.startsWith('--') || !allowed.contains(flag.substring(2)) || index + 1 >= arguments.length) {
      throw FormatException('Invalid option or missing value: $flag');
    }
    final name = flag.substring(2);
    if (values.containsKey(name)) throw FormatException('Repeated option: $flag');
    values[name] = arguments[index + 1];
  }
  return (String key, [bool required = true]) {
    final value = values[key];
    if (required && (value == null || value.isEmpty)) throw FormatException('--$key is required');
    return value ?? '';
  };
}

int _count(String text, String flag, {int minimum = 1}) {
  final value = int.tryParse(text);
  if (value == null || value < minimum) throw FormatException('--$flag must be an integer of at least $minimum');
  return value;
}
