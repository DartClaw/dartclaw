import 'package:dartclaw_core/dartclaw_core.dart' show humanizeDurationMs;

import '../connected_command_support.dart';

class TracesListCommand extends ConnectedCommand {
  new({super.config, super.apiClient, super.writeLine, super.exitFn}) {
    argParser
      ..addOption('task-id')
      ..addOption('session-id')
      ..addOption('provider')
      ..addOption('since')
      ..addOption('until')
      ..addOption('limit')
      ..addFlag('json', negatable: false, help: 'Output as JSON');
  }

  @override
  String get name => 'list';

  @override
  String get description => 'List turn traces';

  @override
  Future<void> run() => runConnected((apiClient) async {
    final payload = await apiClient.getObject(
      '/api/traces',
      queryParameters: {
        'taskId': argResults!['task-id'] as String?,
        'sessionId': argResults!['session-id'] as String?,
        'provider': argResults!['provider'] as String?,
        'since': normalizeDateFilter(argResults!['since'] as String?),
        'until': normalizeDateFilter(argResults!['until'] as String?),
        'limit': argResults!['limit'] as String?,
      },
    );
    if (argResults!['json'] as bool) {
      writePrettyJson(writeLine, payload);
      return;
    }
    final traces = ((payload['traces'] as List?) ?? const [])
        .map((trace) => Map<String, dynamic>.from(trace as Map))
        .toList(growable: false);
    final idWidth = idColumnWidth(traces.map((trace) => trace['id']), 12);
    final sessionWidth = idColumnWidth(traces.map((trace) => trace['sessionId']), 12);
    writeLine(
      '  ${'TURN_ID'.padRight(idWidth)}  ${'SESSION'.padRight(sessionWidth)}  ${'PROVIDER'.padRight(8)}  ${'MODEL'.padRight(12)}  ${'DURATION'.padRight(10)}  ${'IN_TOKENS'.padRight(10)}  ${'OUT_TOKENS'.padRight(10)}  ${'CACHE_R'.padRight(8)}  ${'CACHE_W'.padRight(8)}  TOOLS',
    );
    for (final trace in traces) {
      final retainedToolCalls = ((trace['toolCalls'] as List?) ?? const []).length;
      final toolCallCount = (trace['toolCallCount'] as num?)?.toInt() ?? retainedToolCalls;
      final toolCallSummary = trace['toolCallsTruncated'] == true
          ? '$toolCallCount ($retainedToolCalls retained)'
          : '$toolCallCount';
      writeLine(
        '  ${(trace['id']?.toString() ?? '').padRight(idWidth)}  '
        '${(trace['sessionId']?.toString() ?? '').padRight(sessionWidth)}  '
        '${(trace['provider']?.toString() ?? '—').padRight(8)}  '
        '${truncate(trace['model']?.toString() ?? '—', 12).padRight(12)}  '
        '${humanizeDurationMs(trace['durationMs'] as num?, dropZeroRemainder: false).padRight(10)}  '
        '${formatNumber((trace['inputTokens'] as num?)?.toInt() ?? 0).padRight(10)}  '
        '${formatNumber((trace['outputTokens'] as num?)?.toInt() ?? 0).padRight(10)}  '
        '${formatNumber((trace['cacheReadTokens'] as num?)?.toInt() ?? 0).padRight(8)}  '
        '${formatNumber((trace['cacheWriteTokens'] as num?)?.toInt() ?? 0).padRight(8)}  '
        '$toolCallSummary',
      );
    }
  });
}
