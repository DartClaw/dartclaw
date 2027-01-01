import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show FileExecutionStore, formatLocalDateTime;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show FileWorkflowRunRepository, workflowRunProjectId;

import '../cli_command.dart' show idColumnWidth;
import '../cli_global_options.dart' show globalOptionString;
import '../config_loader.dart';
import 'workflow_connected_command.dart';

/// Lists workflow runs, newest first, from the server or the standalone file store.
class WorkflowRunsCommand extends WorkflowConnectedCommand {
  final bool standaloneOnly;

  new({this.standaloneOnly = false, super.config, super.connection, super.writeLine, super.exitFn}) {
    argParser
      ..addOption('status', help: 'Filter by workflow status')
      ..addOption('definition', help: 'Filter by workflow definition name')
      ..addFlag('json', negatable: false, help: 'Output as JSON')
      ..addFlag(
        'standalone',
        negatable: false,
        help: standaloneOnly
            ? 'Always on; accepted for script compatibility.'
            : 'List the runs of the local standalone execution file',
      );
  }

  @override
  String get name => 'runs';

  @override
  String get description => 'List recent workflow runs';

  @override
  Future<void> run() async {
    final status = argResults!['status'] as String?;
    final definition = argResults!['definition'] as String?;
    if (standaloneOnly || argResults!['standalone'] as bool) {
      _print(await _standaloneRuns(status, definition));
      return;
    }
    await connection!.runs(connectionContext, status: status, definition: definition, onResult: _print);
  }

  Future<List<Map<String, dynamic>>> _standaloneRuns(String? statusName, String? definitionName) async {
    final statuses = WorkflowRunStatus.values.asNameMap();
    final status = statuses[statusName];
    if (statusName != null && status == null) {
      throw UsageException('Unknown workflow status "$statusName". Accepted: ${statuses.keys.join(', ')}.', usage);
    }
    final configPath = resolveStandaloneWorkflowConfigPath(configPath: globalOptionString(globalResults, 'config'));
    final config = injectedConfig ?? loadCliConfig(configPath: configPath);
    final path = config.standaloneExecutionPath;
    // Opening a missing store creates it.
    if (!File(path).existsSync()) return const [];
    try {
      final store = await FileExecutionStore.open(path);
      try {
        final runs = await FileWorkflowRunRepository(store).list(status: status, definitionName: definitionName);
        return [
          for (final run in runs) {...run.toJson(), 'project': workflowRunProjectId(run)},
        ];
      } finally {
        await store.close();
      }
    } on FormatException catch (error) {
      writeLine(error.message);
      exitFn(1);
    }
  }

  void _print(List<dynamic> runs) {
    if (argResults!['json'] as bool) {
      writeLine(const JsonEncoder.withIndent('  ').convert(runs));
      return;
    }
    if (runs.isEmpty) {
      writeLine('No workflow runs found.');
      return;
    }
    final idWidth = idColumnWidth(runs.map((run) => (run as Map)['id']), 12);
    writeLine('  ${'ID'.padRight(idWidth)}  ${'DEFINITION'.padRight(24)}  ${'STATUS'.padRight(10)}  STARTED');
    for (final raw in runs) {
      final run = Map<String, dynamic>.from(raw as Map);
      final id = (run['id']?.toString() ?? '').padRight(idWidth);
      final definition = truncate(run['definitionName']?.toString() ?? '', 24, suffix: '...').padRight(24);
      final status = (run['status']?.toString() ?? '').padRight(10);
      final started = formatLocalDateTime(run['startedAt']?.toString());
      writeLine('  $id  $definition  $status  $started');
    }
  }
}
