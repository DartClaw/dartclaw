import 'package:dartclaw_core/dartclaw_core.dart' show humanizeDurationMs;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show RunMetricsKind, runMetricDefinitions;

import 'connected_command_support.dart';

class MetricsCommand extends ConnectedCommand {
  new({super.config, super.apiClient, super.writeLine, super.exitFn}) {
    argParser
      ..addOption(
        'since',
        help: 'Created at or after: ISO-8601, or relative such as 30m, 2h, 7d (default: 30 days ago)',
      )
      ..addOption('until', help: 'Created at or before: ISO-8601, or relative such as 30m, 2h, 7d (default: now)')
      ..addOption('project', help: 'Tasks bound to this project and workflow runs whose PROJECT is it')
      ..addOption(
        'kind',
        help: 'Only this kind of row',
        allowed: [for (final kind in RunMetricsKind.values) kind.wireName],
      )
      ..addFlag('json', negatable: false, help: 'Output the report as JSON');
  }

  @override
  String get name => 'metrics';

  @override
  String get description => 'Summarize interventions, time and tokens per task, workflow run and prompt-job fire';

  @override
  String get usageFooter => [
    '',
    'Rows are top-level tasks, workflow runs (their child tasks summed in) and scheduled prompt-job fires, by creation',
    'time. A metric whose input is missing reads n/a and is left out of its total, which counts the rows it excluded.',
    for (final MapEntry(key: metric, value: definition) in runMetricDefinitions.entries) '\n$metric: $definition',
  ].join('\n');

  @override
  Future<void> run() => runConnected((apiClient) async {
    final report = await apiClient.getObject(
      '/api/metrics/runs',
      queryParameters: {
        'since': normalizeDateFilter(argResults!['since'] as String?),
        'until': normalizeDateFilter(argResults!['until'] as String?),
        'projectId': argResults!['project'] as String?,
        'kind': argResults!['kind'] as String?,
      },
    );
    if (argResults!['json'] as bool) {
      writePrettyJson(writeLine, report);
      return;
    }
    final rows = ((report['rows'] as List?) ?? const [])
        .map((row) => Map<String, dynamic>.from(row as Map))
        .toList(growable: false);
    if (rows.isEmpty) {
      writeLine('No runs found.');
    } else {
      writeLine(_tableLine([for (final (title, _) in _columns) title]));
      for (final row in rows) {
        final tokens = row['tokens'] is Map ? Map<String, dynamic>.from(row['tokens'] as Map) : null;
        writeLine(
          _tableLine([
            '${row['kind']}',
            '${row['id']}',
            '${row['title']}',
            '${row['projectId'] ?? '—'}',
            '${row['status']}',
            formatDateTime(row['createdAt']),
            _count(row['interventions']),
            _duration(row['durationMs']),
            _count(tokens?['input']),
            _count(tokens?['output']),
            _count(tokens?['cacheRead']),
            _count(tokens?['cacheWrite']),
            _usd(row['usd'] is Map ? Map<String, dynamic>.from(row['usd'] as Map) : null),
          ]),
        );
      }
    }
    writeLine('');
    writeLine(_totalsLine(Map<String, dynamic>.from(report['totals'] as Map? ?? const {})));
  });
}

const _columns = [
  ('KIND', 10),
  ('ID', 8),
  ('TITLE', 24),
  ('PROJECT', 10),
  ('STATUS', 16),
  ('CREATED', 19),
  ('INTERVENTIONS', 13),
  ('TIME', 8),
  ('IN_TOKENS', 10),
  ('OUT_TOKENS', 10),
  ('CACHE_R', 9),
  ('CACHE_W', 9),
  ('USD', 0),
];

/// Pads each cell to its column, truncating all but the last.
String _tableLine(List<String> cells) => [
  for (final (i, (_, width)) in _columns.indexed)
    i == _columns.length - 1 ? cells[i] : truncate(cells[i], width).padRight(width),
].join('  ');

String _count(Object? value) => value is num ? formatNumber(value.toInt()) : 'n/a';

String _duration(Object? ms) => ms is num ? humanizeDurationMs(ms, hours: true) : 'n/a';

String _usd(Map<String, dynamic>? usd) {
  if (usd == null) return 'n/a';
  final estimate = usd['estimate'];
  if (estimate is! num) return 'not reported';
  final amount = estimate > 0 && estimate < 0.01 ? '<\$0.01' : '\$${estimate.toStringAsFixed(2)}';
  return usd['state'] == 'partial' ? '$amount partial' : amount;
}

String _totalsLine(Map<String, dynamic> totals) {
  Map<String, dynamic> part(String key) => Map<String, dynamic>.from(totals[key] as Map? ?? const {});
  final interventions = part('interventions');
  final duration = part('duration');
  final tokens = part('tokens');
  final usd = part('usd');
  String excluded(Map<String, dynamic> metric) => '(${_count(metric['excluded'] ?? 0)} excluded)';
  final tokenSums = [
    for (final key in ['input', 'output', 'cacheRead', 'cacheWrite']) _count(tokens[key] ?? 0),
  ];
  return [
    'TOTAL ${_count(totals['runs'] ?? 0)} runs',
    'interventions ${_count(interventions['sum'] ?? 0)} ${excluded(interventions)}',
    'time ${_duration(duration['sumMs'] ?? 0)}, mean ${_duration(duration['meanMs'])} ${excluded(duration)}',
    'tokens in/out/cache-r/cache-w ${tokenSums.join(' / ')} ${excluded(tokens)}',
    'USD ${_usd(usd)} (${_count(usd['notReported'] ?? 0)} not reported)',
  ].join('  ');
}
