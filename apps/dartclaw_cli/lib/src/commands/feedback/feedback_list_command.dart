import 'package:dartclaw_core/dartclaw_core.dart' show ReviewFeedbackResolution, ReviewResolverKind;

import '../connected_command_support.dart';

class FeedbackListCommand extends ConnectedCommand {
  new({super.config, super.apiClient, super.writeLine, super.exitFn}) {
    argParser
      ..addOption('project', help: 'Filter by project id')
      ..addOption('task', help: 'Filter by task id')
      ..addOption('run', help: "Filter by workflow run id, its child tasks' rows included")
      ..addOption('step', help: 'Filter by gate step id')
      ..addOption(
        'resolution',
        help: 'Filter by resolution',
        allowed: [for (final value in ReviewFeedbackResolution.values) value.wireName],
      )
      ..addOption(
        'resolver-kind',
        help: 'Filter by resolver kind',
        allowed: [for (final value in ReviewResolverKind.values) value.name],
      )
      ..addOption('since', help: 'Created at or after: ISO-8601, or relative such as 30m, 2h, 7d')
      ..addOption('until', help: 'Created at or before: ISO-8601, or relative such as 30m, 2h, 7d')
      ..addOption('limit', help: 'Maximum number of rows (server default 50, at most 500)')
      ..addFlag('json', negatable: false, help: 'Output as JSON');
  }

  @override
  String get name => 'list';

  @override
  String get description => 'List review feedback, newest first';

  @override
  Future<void> run() => runConnected((apiClient) async {
    final payload = await apiClient.getObject(
      '/api/feedback',
      queryParameters: {
        'projectId': argResults!['project'] as String?,
        'taskId': argResults!['task'] as String?,
        'runId': argResults!['run'] as String?,
        'stepId': argResults!['step'] as String?,
        'resolution': argResults!['resolution'] as String?,
        'resolverKind': argResults!['resolver-kind'] as String?,
        'since': normalizeDateFilter(argResults!['since'] as String?),
        'until': normalizeDateFilter(argResults!['until'] as String?),
        'limit': argResults!['limit'] as String?,
      },
    );
    final rows = ((payload['feedback'] as List?) ?? const [])
        .map((row) => Map<String, dynamic>.from(row as Map))
        .toList(growable: false);
    if (argResults!['json'] as bool) {
      writePrettyJson(writeLine, rows);
      return;
    }
    if (rows.isEmpty) {
      writeLine('No feedback found.');
      return;
    }
    final [taskWidth, runWidth, stepWidth, projectWidth] = [
      for (final (key, min) in const [('taskId', 8), ('runId', 8), ('stepId', 14), ('projectId', 12)])
        idColumnWidth(rows.map((row) => row[key]), min),
    ];
    writeLine(
      '  ${'CREATED'.padRight(19)}  ${'RESOLUTION'.padRight(17)}  ${'RESOLVER'.padRight(8)}  '
      '${'SURFACE'.padRight(10)}  ${'TASK'.padRight(taskWidth)}  ${'RUN'.padRight(runWidth)}  ${'STEP'.padRight(stepWidth)}  '
      '${'PROJECT'.padRight(projectWidth)}  TEXT',
    );
    String cell(Object? value, int width) => truncate(value?.toString() ?? '—', width).padRight(width);
    for (final row in rows) {
      final resolver = row['resolver'] is Map ? Map<String, dynamic>.from(row['resolver'] as Map) : const {};
      writeLine(
        '  ${formatDateTime(row['createdAt']).padRight(19)}  ${cell(row['resolution'], 17)}  '
        '${cell(resolver['kind'], 8)}  ${cell(row['surface'], 10)}  ${cell(row['taskId'], taskWidth)}  '
        '${cell(row['runId'], runWidth)}  ${cell(row['stepId'], stepWidth)}  ${cell(row['projectId'], projectWidth)}  '
        '${(row['text']?.toString() ?? '').replaceAll('\n', ' ')}',
      );
    }
  });
}
