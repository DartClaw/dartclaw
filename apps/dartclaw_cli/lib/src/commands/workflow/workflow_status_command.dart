import 'workflow_connected_command.dart';
import '../command_path.dart';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show FileExecutionStore, FileTaskRepository, Task, TaskRepository, formatLocalDateTime, humanizeSpan;
import 'package:dartclaw_core/dartclaw_core.dart' show DatabaseTaskRepository, PostgresSchemaGate;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        DatabaseWorkflowRunRepository,
        WorkflowDefinition,
        WorkflowExecutionSurfaceHold,
        WorkflowRun,
        WorkflowStep,
        workflowCanRetry,
        workflowContextValue,
        workflowStatusLabel;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show FileWorkflowRunRepository, WorkflowRunRepository;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show StandaloneExecutionLease;

import '../config_loader.dart';
import '../connected_command_support.dart' hide truncate;
import 'standalone_execution_surface_recovery.dart';
import 'workflow_run_digest.dart' show recordedWorkLocation;

/// Shows workflow run status from the server or the standalone file store.
class WorkflowStatusCommand extends WorkflowConnectedCommand {
  final DatabaseBackendFactory? _taskBackendFactory;
  final bool _taskBackendIsPrepared;
  final TaskRepository Function(DatabaseBackend)? _taskRepositoryFactory;
  final WorkflowRunRepository Function(DatabaseBackend)? _workflowRunRepositoryFactory;
  final String? _currentDirectory;
  final Map<String, String>? _environment;

  final bool standaloneOnly;

  new({
    this.standaloneOnly = false,
    super.config,
    DatabaseBackendFactory? taskBackendFactory,
    bool taskBackendIsPrepared = false,
    TaskRepository Function(DatabaseBackend)? taskRepositoryFactory,
    WorkflowRunRepository Function(DatabaseBackend)? workflowRunRepositoryFactory,
    String? currentDirectory,
    Map<String, String>? environment,
    super.connection,
    super.writeLine,
    super.exitFn,
  }) : _taskBackendFactory = taskBackendFactory,
       _taskBackendIsPrepared = taskBackendIsPrepared,
       _taskRepositoryFactory = taskRepositoryFactory,
       _workflowRunRepositoryFactory = workflowRunRepositoryFactory,
       _currentDirectory = currentDirectory,
       _environment = environment {
    argParser
      ..addFlag('json', negatable: false, help: 'Output as JSON')
      ..addFlag(
        'standalone',
        negatable: false,
        help: standaloneOnly
            ? 'Always on; accepted for script compatibility.'
            : 'Read workflow status from the local standalone execution file',
      );
  }

  @override
  String get name => 'status';

  @override
  String get description => 'Show workflow run status';

  @override
  String get invocation => '${commandPath(this)} <runId>';

  @override
  Future<void> run() async {
    final args = argResults!.rest;
    if (args.isEmpty) {
      throw UsageException('Run ID required', usage);
    }
    final runId = args.first;

    if (standaloneOnly || argResults!['standalone'] as bool) {
      await _runStandalone(runId);
      return;
    }

    await connection!.status(connectionContext, runId, (run) {
      if (argResults!['json'] as bool) {
        writeLine(const JsonEncoder.withIndent('  ').convert(run));
      } else {
        _printApiTable(run);
      }
    });
  }

  Future<void> _runStandalone(String runId) async {
    final configPath = resolveStandaloneWorkflowConfigPath(
      configPath: globalOptionString(globalResults, 'config'),
      currentDirectory: _currentDirectory,
      env: _environment,
    );
    final config = injectedConfig ?? loadCliConfig(configPath: configPath, env: _environment);
    if (_taskBackendFactory != null) {
      await _runWithInjectedBackend(runId, config);
      return;
    }

    final path = config.standaloneExecutionPath;
    if (!File(path).existsSync()) {
      writeLine('No standalone workflow data found at $path. Existing PostgreSQL runs are not imported.');
      exitFn(1);
    }
    final FileExecutionStore store;
    try {
      store = await FileExecutionStore.open(path);
    } on FormatException catch (error) {
      writeLine(error.message);
      exitFn(1);
    }
    try {
      await _printStoredRun(runId, config, FileWorkflowRunRepository(store), FileTaskRepository(store));
    } finally {
      await store.close();
    }
  }

  Future<void> _runWithInjectedBackend(String runId, DartclawConfig config) async {
    final backend = await _taskBackendFactory!(config.dartclawDbPath);
    try {
      if (!_taskBackendIsPrepared) {
        await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: 'configured PostgreSQL database');
      }
      await _printStoredRun(
        runId,
        config,
        _workflowRunRepositoryFactory?.call(backend) ?? DatabaseWorkflowRunRepository(backend),
        _taskRepositoryFactory?.call(backend) ?? DatabaseTaskRepository(backend),
      );
    } finally {
      await backend.close();
    }
  }

  Future<void> _printStoredRun(
    String runId,
    DartclawConfig config,
    WorkflowRunRepository runs,
    TaskRepository tasks,
  ) async {
    // Read before the run: an owner that finishes in between must not make its run look orphaned.
    final owner = await StandaloneExecutionLease.probe(config.standaloneDir);
    final run = await runs.getById(runId);
    if (run == null) {
      writeLine('Standalone workflow run not found: $runId');
      exitFn(1);
    }

    final childTasks = (await tasks.list()).where((task) => task.workflowRunId == runId).toList()
      ..sort((a, b) => (a.stepIndex ?? 0).compareTo(b.stepIndex ?? 0));

    if (argResults!['json'] as bool) {
      writeLine(
        const JsonEncoder.withIndent('  ').convert({
          ...run.toJson(),
          'owner': owner == null ? {'active': false} : {'active': true, 'pid': owner.pid, 'runId': owner.runId},
          'steps': childTasks.map((t) => t.toJson()).toList(),
        }),
      );
    } else {
      _printStandaloneTable(run, childTasks);
    }
  }

  void _printApiTable(Map<String, dynamic> run) {
    writeLine('Workflow Run: ${run['id']}');
    writeLine('  Definition:  ${run['definitionName']}');
    writeLine('  Status:      ${run['status']}');
    writeLine('  Started:     ${formatLocalDateTime(run['startedAt']?.toString())}');
    if (run['completedAt'] != null) {
      writeLine('  Completed:   ${formatLocalDateTime(run['completedAt']?.toString())}');
    }
    final steps = ((run['steps'] as List?) ?? const [])
        .map((step) => Map<String, dynamic>.from(step as Map))
        .toList(growable: false);
    writeLine(
      '  Steps:       ${steps.where((step) => step['status'] == 'completed').length}/${steps.length} completed',
    );
    writeLine(
      '  Tokens:      ${formatNumber((run['totalTokens'] as num?)?.toInt() ?? 0)}${run['tokenUsageComplete'] == true ? '' : ' (incomplete lower bound)'}',
    );
    _printWorkLocation(Map<String, dynamic>.from((run['contextJson'] as Map?) ?? const {}));
    _printApiWhyPaused(run);
    if (run['errorMessage'] != null) {
      writeLine('  Error:       ${scrubAgentReportedText('${run['errorMessage']}')}');
    }

    if (steps.isEmpty) {
      return;
    }
    writeLine('');
    writeLine(
      '  ${'STEP'.padRight(6)}  ${'NAME'.padRight(30)}  ${'STATUS'.padRight(18)}  ${'TOKENS'.padRight(11)}  TASK',
    );
    for (var index = 0; index < steps.length; index++) {
      final step = Map<String, dynamic>.from(steps[index]);
      final label = '${index + 1}/${steps.length}'.padRight(6);
      final name = truncate(step['name']?.toString() ?? '', 30, suffix: '...').padRight(30);
      final rawStatus = step['status']?.toString() ?? 'pending';
      final status = rawStatus.padRight(18);
      final tokens = step['tokenCount'] is num
          ? formatNumber((step['tokenCount'] as num).toInt())
          : switch (rawStatus) {
              'skipped' => '0',
              'pending' => '—',
              _ => 'unavailable',
            };
      final taskId = step['taskId']?.toString() ?? '—';
      writeLine('  $label  $name  $status  ${tokens.padRight(11)}  $taskId');
      final reason = step['reason']?.toString();
      if (reason != null && reason.isNotEmpty) {
        writeLine('          Reason: ${scrubAgentReportedText(reason)}');
      }
    }
  }

  /// Appends the same why-paused / what-to-do synthesis the standalone table
  /// prints, sourced from the connected enriched-detail payload
  /// (`isApprovalPaused`, `pendingApprovalStepId`) plus the pending step's
  /// message at the flat context key `<stepId>.approval.message` — the same key
  /// the standalone path reads, so approval *and* needsInput holds both surface
  /// their reason.
  void _printApiWhyPaused(Map<String, dynamic> run) {
    final runId = run['id'];
    if (run['isApprovalPaused'] == true) {
      final pendingStepId = run['pendingApprovalStepId']?.toString();
      writeLine('  Approval:    Step "$pendingStepId" is awaiting approval');
      final contextJson = Map<String, dynamic>.from((run['contextJson'] as Map?) ?? const {});
      final hold = WorkflowExecutionSurfaceHold.read(contextJson);
      if (hold != null) {
        // Every path is printed, never the capped message: the candidate approves all of them.
        final lines = executionSurfaceHoldLines(hold);
        writeLine('  Request:     ${lines.first}');
        for (final line in lines.skip(1)) {
          writeLine('               $line');
        }
      } else if (contextJson['$pendingStepId.approval.message']?.toString() case final message?
          when message.isNotEmpty) {
        writeLine('  Request:     ${scrubAgentReportedText(message)}');
      }
      if (hold == null) {
        writeLine('  Actions:     Run `${commandPrefix(this)} resume $runId` to approve');
      } else {
        final candidate = scrubAgentReportedText(hold.candidate);
        writeLine('  Candidate:   $candidate');
        writeLine(
          '  Actions:     After review, run `${commandPrefix(this)} resume $runId --candidate $candidate` to approve',
        );
      }
      writeLine('               Run `${commandPrefix(this)} cancel $runId` to reject');
    } else if (run['status'] == 'paused') {
      writeLine('  Actions:     Run `${commandPrefix(this)} resume $runId` to continue');
    } else if (run['status'] == 'failed') {
      _printFailedActions(WorkflowRun.fromJson(run), standalone: false);
    }
  }

  void _printWorkLocation(Map<String, dynamic> contextJson) {
    final (:branch, :localReason) = recordedWorkLocation(contextJson);
    if (branch != null) writeLine('  Branch:      $branch');
    if (localReason != null) writeLine('  Kept local:  $localReason');
  }

  void _printFailedActions(WorkflowRun run, {required bool standalone}) {
    if (!workflowCanRetry(run)) {
      writeLine('  Actions:     Correct the failure and start a new run.');
      return;
    }
    final standaloneFlag = standalone ? ' --standalone' : '';
    writeLine('  Actions:     Run `${commandPrefix(this)} retry ${run.id}$standaloneFlag` to retry');
  }

  void _printStandaloneTable(WorkflowRun run, List<Task> childTasks) {
    writeLine('Workflow Run: ${run.id}');
    writeLine('  Definition:  ${run.definitionName}');
    final pendingApprovalStepId = run.contextJson['_approval.pending.stepId'] as String?;
    final isAwaitingApproval =
        pendingApprovalStepId != null &&
        (run.status == WorkflowRunStatus.awaitingApproval || run.status == WorkflowRunStatus.paused);
    final statusDisplay = isAwaitingApproval
        ? 'paused (awaiting approval)'
        : workflowStatusLabel(run.status).toLowerCase();
    writeLine('  Status:      $statusDisplay');
    writeLine('  Started:     ${formatLocalDateTime(run.startedAt.toIso8601String())}');
    if (run.completedAt != null) {
      writeLine('  Completed:   ${formatLocalDateTime(run.completedAt!.toIso8601String())}');
    }
    writeLine('  Steps:       ${run.currentStepIndex}/${_totalSteps(run)} completed');
    writeLine(
      '  Tokens:      ${formatNumber(run.totalTokens)}${run.tokenUsageComplete ? '' : ' (incomplete lower bound)'}',
    );
    _printWorkLocation(run.contextJson);
    final executionSurfaceHold = standaloneExecutionSurfaceHold(run);
    if (executionSurfaceHold != null) {
      for (final line in standaloneExecutionSurfaceRecoveryLines(executionSurfaceHold)) {
        writeLine('  $line');
      }
    } else if (isAwaitingApproval) {
      final approvalMessage = run.contextJson['$pendingApprovalStepId.approval.message'] as String?;
      writeLine('  Approval:    Step "$pendingApprovalStepId" is awaiting approval');
      if (approvalMessage != null) {
        writeLine('  Request:     ${scrubAgentReportedText(approvalMessage)}');
      }
      writeLine('  Actions:     Run `${commandPrefix(this)} resume ${run.id} --standalone` to approve');
      writeLine('               Run `${commandPrefix(this)} cancel ${run.id} --standalone` to reject');
    } else if (run.status == WorkflowRunStatus.failed) {
      _printFailedActions(run, standalone: true);
    }
    if (executionSurfaceHold == null && run.errorMessage != null) {
      writeLine('  Error:       ${scrubAgentReportedText(run.errorMessage!)}');
    }

    WorkflowDefinition? definition;
    try {
      definition = WorkflowDefinition.fromJson(run.definitionJson);
    } catch (_) {}
    for (final step in definition?.steps ?? const <WorkflowStep>[]) {
      if (workflowContextValue(run, '${step.id}.status') != 'failed') continue;
      final reason =
          workflowContextValue(run, 'step.${step.id}.outcome.reason') ?? workflowContextValue(run, '${step.id}.error');
      writeLine('  Step error:  ${step.name}${reason == null ? '' : ': ${scrubAgentReportedText('$reason')}'}');
    }

    if (childTasks.isEmpty) {
      return;
    }
    const nameWidth = 30;
    var stepWidth = 6;
    var statusWidth = 10;
    var tokenWidth = 8;
    final totalSteps = _totalSteps(run);
    final rows = <({String step, String name, String status, String tokens, String duration})>[];
    for (final task in childTasks) {
      final stepNum = task.stepIndex != null ? '${task.stepIndex! + 1}' : '?';
      final step = '$stepNum/$totalSteps';
      final name = truncate(scrubAgentReportedText(task.title), nameWidth, suffix: '...');
      final status = task.status.name;
      final stepId = task.stepIndex != null && definition != null && task.stepIndex! < definition.steps.length
          ? definition.steps[task.stepIndex!].id
          : null;
      final count = stepId == null ? null : workflowContextValue(run, '$stepId.tokenCount');
      final tokens = count is num ? formatNumber(count.toInt()) : 'unavailable';
      if (step.length > stepWidth) stepWidth = step.length;
      if (status.length > statusWidth) statusWidth = status.length;
      if (tokens.length > tokenWidth) tokenWidth = tokens.length;
      rows.add((step: step, name: name, status: status, tokens: tokens, duration: _taskDuration(task)));
    }

    writeLine('');
    writeLine(
      '  ${'STEP'.padRight(stepWidth)}  ${'NAME'.padRight(nameWidth)}  '
      '${'STATUS'.padRight(statusWidth)}  ${'TOKENS'.padRight(tokenWidth)}  DURATION',
    );
    for (final row in rows) {
      writeLine(
        '  ${row.step.padRight(stepWidth)}  ${row.name.padRight(nameWidth)}  '
        '${row.status.padRight(statusWidth)}  ${row.tokens.padRight(tokenWidth)}  ${row.duration}',
      );
    }
  }

  int _totalSteps(WorkflowRun run) {
    final steps = run.definitionJson['steps'];
    if (steps is List) {
      return steps.length;
    }
    return 0;
  }

  String _taskDuration(Task task) {
    if (task.startedAt == null) {
      return '—';
    }
    return humanizeSpan(task.startedAt!, task.completedAt, false, false);
  }
}
