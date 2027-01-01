import 'package:dartclaw_kernel/dartclaw_kernel.dart' show SchedulingConfig;

import '../connected_command_support.dart';

class JobsListCommand extends ConnectedCommand {
  new({super.config, super.apiClient, super.writeLine, super.exitFn}) {
    argParser.addFlag('json', negatable: false, help: 'Output as JSON');
  }

  @override
  String get name => 'list';

  @override
  String get description => 'List scheduled jobs';

  @override
  Future<void> run() => runConnected((apiClient) async {
    final jobs = await apiClient.getList('/api/scheduling/jobs');
    if (argResults!['json'] as bool) {
      writePrettyJson(writeLine, jobs);
      return;
    }
    if (jobs.isEmpty) {
      writeLine('No scheduled jobs found.');
      return;
    }
    final ids = [
      for (final job in jobs) SchedulingConfig.configuredJobId(Map<String, dynamic>.from(job as Map))?.toString() ?? '',
    ];
    final idWidth = idColumnWidth(ids, 20);
    writeLine('  ${'ID'.padRight(idWidth)}  ${'SCHEDULE'.padRight(16)}  TYPE');
    for (final (index, raw) in jobs.indexed) {
      final job = Map<String, dynamic>.from(raw as Map);
      final schedule = _formatSchedule(job['schedule']);
      final type = job['type']?.toString() ?? 'prompt';
      writeLine('  ${ids[index].padRight(idWidth)}  ${truncate(schedule, 16).padRight(16)}  $type');
    }
  });
}

String _formatSchedule(Object? raw) {
  const invalid = '<invalid>';
  if (raw is String) return raw.trim().isEmpty ? invalid : raw.trim();
  if (raw is! Map) return invalid;

  final schedule = Map<Object?, Object?>.from(raw);
  switch (schedule['type']) {
    case 'cron':
      final expression = schedule['expression'];
      return expression is String && expression.trim().isNotEmpty ? expression.trim() : invalid;
    case 'interval':
      final minutes = schedule['minutes'];
      return minutes is int && minutes > 0 ? 'every $minutes minutes' : invalid;
    case 'once':
      final at = schedule['at'];
      return at is String && DateTime.tryParse(at) != null ? at : invalid;
    default:
      return invalid;
  }
}
