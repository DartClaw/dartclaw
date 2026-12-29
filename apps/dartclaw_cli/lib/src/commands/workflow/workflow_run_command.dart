import 'workflow_connection.dart';
import '../server_reachability.dart';
import '../command_path.dart';

import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show HarnessFactory, RunOrigin, TaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        ProviderAuthPreflight,
        SkillIntrospector,
        WorkflowDefinitionLoadException,
        WorkflowPreflightException,
        WorkflowRunRepository,
        WorkflowStepExecutionRepository;
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        CredentialPreflight,
        CredentialPreflightException,
        DartclawRuntime,
        ExitFn,
        HeadlessRuntimeStaging,
        StandaloneExecutionLeaseException,
        WorkflowStartPreconditionException,
        WriteLine,
        resolveLaunchDefinition;

import '../cli_global_options.dart';
import '../config_loader.dart';
import '../connected_command_support.dart' show resolveServerUri;
import 'cli_progress_printer.dart';
import 'live_status_line.dart';
import 'standalone_lifecycle_support.dart'
    show exitStandaloneAfterCleanup, requiredWorkflowProviders, withStandaloneLogging;
import 'standalone_run_harness.dart';

/// Runs a workflow either against a live server or in standalone mode.
class WorkflowRunCommand extends Command<void> {
  final DartclawConfig? _config;
  final DatabaseBackendFactory? _taskBackendFactory;
  final bool _taskBackendIsPrepared;
  final TaskRepository Function(DatabaseBackend)? _taskRepositoryFactory;
  final WorkflowRunRepository Function(DatabaseBackend)? _workflowRunRepositoryFactory;
  final AgentExecutionRepository Function(DatabaseBackend)? _agentExecutionRepositoryFactory;
  final WorkflowStepExecutionRepository Function(DatabaseBackend)? _workflowStepExecutionRepositoryFactory;
  final ExecutionRepositoryTransactor Function(DatabaseBackend)? _executionRepositoryTransactorFactory;
  final HarnessFactory? _harnessFactory;
  final WorkflowConnection? connection;
  final Map<String, String>? _environment;
  final WriteLine _stdoutLine;
  final WriteLine _stderrLine;
  final ExitFn _exitFn;
  final Stream<void> Function() _interrupts;
  final SkillIntrospector? _skillIntrospector;
  final ProviderAuthPreflight? _providerAuthPreflight;

  final bool standaloneOnly;
  final Future<bool> Function(Uri) reachabilityProbe;

  new({
    this.standaloneOnly = false,
    this.reachabilityProbe = serverReachable,
    DartclawConfig? config,
    DatabaseBackendFactory? taskBackendFactory,
    bool taskBackendIsPrepared = false,
    TaskRepository Function(DatabaseBackend)? taskRepositoryFactory,
    WorkflowRunRepository Function(DatabaseBackend)? workflowRunRepositoryFactory,
    AgentExecutionRepository Function(DatabaseBackend)? agentExecutionRepositoryFactory,
    WorkflowStepExecutionRepository Function(DatabaseBackend)? workflowStepExecutionRepositoryFactory,
    ExecutionRepositoryTransactor Function(DatabaseBackend)? executionRepositoryTransactorFactory,
    HarnessFactory? harnessFactory,
    this.connection,
    Map<String, String>? environment,
    WriteLine? stdoutLine,
    WriteLine? stderrLine,
    ExitFn? exitFn,
    Stream<void> Function()? interrupts,
    SkillIntrospector? skillIntrospector,
    ProviderAuthPreflight? providerAuthPreflight,
  }) : _config = config,
       _taskBackendFactory = taskBackendFactory,
       _taskBackendIsPrepared = taskBackendIsPrepared,
       _taskRepositoryFactory = taskRepositoryFactory,
       _workflowRunRepositoryFactory = workflowRunRepositoryFactory,
       _agentExecutionRepositoryFactory = agentExecutionRepositoryFactory,
       _workflowStepExecutionRepositoryFactory = workflowStepExecutionRepositoryFactory,
       _executionRepositoryTransactorFactory = executionRepositoryTransactorFactory,
       _harnessFactory = harnessFactory,
       _environment = environment,
       _stdoutLine = stdoutLine ?? stdout.writeln,
       _stderrLine = stderrLine ?? stderr.writeln,
       _exitFn = exitFn ?? exit,
       _interrupts = interrupts ?? (() => ProcessSignal.sigint.watch().map((_) {})),
       _skillIntrospector = skillIntrospector,
       _providerAuthPreflight = providerAuthPreflight {
    argParser
      ..addMultiOption('var', abbr: 'v', help: 'Variable (KEY=VALUE)', valueHelp: 'KEY=VALUE', splitCommas: false)
      ..addOption('project', abbr: 'p', help: 'Project ID for project-scoped steps')
      ..addOption(
        'approvals',
        help: 'Approval-resolution policy for this run',
        allowed: ['manual', 'auto-on-stall', 'auto'],
        allowedHelp: {
          'manual': 'Pause for needsInput and approval steps',
          'auto-on-stall': 'Auto-resolve needsInput stalls but pause at approval steps',
          'auto': 'Auto-resolve needsInput stalls and approval steps',
        },
      )
      ..addFlag(
        'allow-dirty-localpath',
        negatable: false,
        help: 'Allow workflows to run against dirty or branch-mismatched localPath projects',
      )
      ..addFlag(
        'inline',
        negatable: false,
        help:
            'Run on the current branch with no workflow-owned integration branch, worktree, or merge-back. '
            'Overrides the definition git strategy; does not relax --allow-dirty-localpath.',
      )
      ..addFlag(
        'standalone',
        negatable: false,
        help: standaloneOnly
            ? 'Always on; accepted for script compatibility.'
            : 'Run the workflow in-process without using the server API',
      )
      ..addFlag('force', negatable: false, help: 'Bypass the standalone safety check')
      ..addFlag('json', negatable: false, help: 'Output structured JSON events');
  }

  @override
  String get name => 'run';

  @override
  String get description => 'Run a workflow';

  @override
  String get invocation => '${commandPath(this)} <name>';

  @override
  Future<void> run() async {
    final args = argResults!.rest;
    if (args.isEmpty) {
      throw UsageException('Workflow name required', usage);
    }
    final workflowName = args.first;
    final variables = parseWorkflowVariables(argResults!['var'] as List<String>, usage: usage);
    final projectId = argResults!['project'] as String?;
    final approvals = _parseApprovalPolicy(argResults!['approvals'] as String?);
    final allowDirtyLocalPath = argResults!['allow-dirty-localpath'] as bool;
    final inline = argResults!['inline'] as bool;
    final standalone = standaloneOnly || argResults!['standalone'] as bool;
    final force = argResults!['force'] as bool;
    final jsonOutput = argResults!['json'] as bool;

    if (force && !standalone) {
      throw UsageException('--force can only be used together with --standalone', usage);
    }

    if (standalone) {
      final config = _config ?? _loadStandaloneConfigOrExit();
      await _runStandaloneWithSafety(
        config: config,
        workflowName: workflowName,
        variables: variables,
        projectId: projectId,
        approvals: approvals,
        allowDirtyLocalPath: allowDirtyLocalPath,
        inline: inline,
        force: force,
        jsonOutput: jsonOutput,
        preferSourceTreeAssets: _resolvePreferSourceTreeAssets(),
      );
      return;
    }

    await connection!.run(
      (
        globalResults: globalResults,
        config: _config,
        writeLine: _stdoutLine,
        stderrLine: _stderrLine,
        exitFn: _exitFn,
        prefix: commandPrefix(this),
      ),
      workflowName: workflowName,
      variables: variables,
      projectId: projectId,
      approvals: approvals,
      allowDirtyLocalPath: allowDirtyLocalPath,
      inline: inline,
      jsonOutput: jsonOutput,
      interrupts: _interrupts,
    );
  }

  DartclawConfig _loadStandaloneConfigOrExit() {
    final configPath = resolveStandaloneWorkflowConfigPath(
      configPath: globalOptionString(globalResults, 'config'),
      env: _environment,
    );
    if (!File(configPath).existsSync()) {
      _stderrLine('No config found at $configPath. Run: ${runner!.executableName} init --workflow');
      _exitFn(1);
    }
    return loadCliConfig(configPath: configPath, env: _environment);
  }

  Future<void> _runStandaloneWithSafety({
    required DartclawConfig config,
    required String workflowName,
    required Map<String, String> variables,
    required String? projectId,
    required WorkflowApprovalPolicy? approvals,
    required bool allowDirtyLocalPath,
    required bool inline,
    required bool force,
    required bool jsonOutput,
    required bool preferSourceTreeAssets,
  }) async {
    final serverUri = resolveServerUri(config: config, serverOverride: serverOverride(globalResults));
    final serverReachable = await reachabilityProbe(serverUri);
    if (serverReachable && !force) {
      _stderrLine(
        'A DartClaw server is running at ${serverUri.origin}. Use connected mode or add --force to override.',
      );
      _exitFn(1);
    }

    final dataDir = config.server.dataDir;
    Directory(dataDir).createSync(recursive: true);

    final liveStatusLine = LiveStatusLine.forStdout(jsonOutput: jsonOutput);
    final code = await withStandaloneLogging(config, liveStatusLine, () async {
      final environment = _environment ?? Platform.environment;
      try {
        CredentialPreflight.enforce(config, environment);
      } on CredentialPreflightException catch (error) {
        for (final item in error.errors) {
          _stderrLine(item.message);
        }
        return 1;
      }

      final staging = await DartclawRuntime.stageHeadless(
        config,
        dataDir: dataDir,
        environment: environment,
        harnessFactory: _harnessFactory ?? HarnessFactory(),
        taskBackendFactory: _taskBackendFactory,
        taskBackendIsPrepared: _taskBackendIsPrepared,
        taskRepositoryFactory: _taskRepositoryFactory,
        workflowRunRepositoryFactory: _workflowRunRepositoryFactory,
        agentExecutionRepositoryFactory: _agentExecutionRepositoryFactory,
        workflowStepExecutionRepositoryFactory: _workflowStepExecutionRepositoryFactory,
        executionRepositoryTransactorFactory: _executionRepositoryTransactorFactory,
        stderrLine: _stderrLine,
        exitFn: exitStandaloneAfterCleanup,
        preferSourceTreeAssets: preferSourceTreeAssets,
        skillIntrospector: _skillIntrospector,
        providerAuthPreflight: _providerAuthPreflight,
      );

      DartclawRuntime? runtime;
      try {
        final definition = await resolveLaunchDefinition(
          staging.workflowRegistry,
          staging.projects,
          workflowName,
          projectId: projectId,
          variables: variables,
          inCurrentCheckout: staging.startsInCurrentCheckout,
        );
        if (definition == null) {
          _reportUnknownWorkflow(staging, workflowName);
          return 1;
        }
        // Gate referenced-provider auth before configuring execution services.
        // An unreferenced provider (for example a logged-out default) is never
        // probed or made eligible for workflow execution.
        final referencedProviders = requiredWorkflowProviders(definition, config);
        try {
          await staging.preflightProviderAuth(referencedProviders);
        } on WorkflowPreflightException catch (error) {
          _stderrLine(error.message);
          return 1;
        }
        try {
          runtime = await staging.completeForExecution(referencedProviders);
        } on StandaloneExecutionLeaseException catch (error) {
          _stderrLine(error.message);
          return 1;
        }

        final printer = CliProgressPrinter(
          commandPrefix: commandPrefix(this),
          totalSteps: definition.steps.length,
          workflowName: definition.name,
          writeLine: _stdoutLine,
          standalone: true,
          liveStatusLine: liveStatusLine,
        );

        final finalRun = await driveStandaloneWorkflowRun(
          service: runtime.workflowService,
          taskService: runtime.taskService,
          definition: definition,
          eventBus: runtime.eventBus,
          printer: printer,
          jsonOutput: jsonOutput,
          stdoutLine: _stdoutLine,
          interrupts: _interrupts,
          exitFn: _exitFn,
          trigger: () async {
            try {
              return await runtime!.workflowService.start(
                definition,
                variables,
                projectId: projectId,
                allowDirtyLocalPath: allowDirtyLocalPath,
                inline: inline,
                approvals: approvals,
                origin: const RunOrigin(surface: 'cli', starter: 'operator'),
              );
            } on ArgumentError catch (error) {
              throw _StartRefusedException('${error.message}');
            } on WorkflowStartPreconditionException catch (error) {
              throw _StartRefusedException(error.message);
            }
          },
          onStarted: runtime.standaloneLease!.recordRun,
        );
        return standaloneWorkflowExitCode(finalRun.status);
      } on WorkflowDefinitionLoadException catch (error) {
        _stderrLine(error.message);
        return 1;
      } on _StartRefusedException catch (error) {
        _stderrLine(error.message);
        return 1;
      } finally {
        if (runtime != null) {
          await runtime.shutdown();
        } else {
          await staging.dispose();
        }
      }
    });
    _exitFn(code);
  }

  /// Explains why a requested workflow did not resolve: its own load-time
  /// exclusion when it has one, the available names, and any sibling exclusion,
  /// so partial-registry damage stays visible either way.
  void _reportUnknownWorkflow(HeadlessRuntimeStaging staging, String workflowName) {
    final allExclusions = staging.workflowRegistry.exclusions;
    final namedExclusions = allExclusions.where((excl) => excl.matches(workflowName)).toList();
    final otherExclusions = allExclusions.where((excl) => !excl.matches(workflowName)).toList();
    if (namedExclusions.isNotEmpty) {
      _stderrLine('Workflow "$workflowName" was excluded at load time:');
      for (final excl in namedExclusions) {
        _stderrLine('  ${excl.sourcePath}:');
        for (final err in excl.errors) {
          _stderrLine('    - $err');
        }
      }
    } else {
      _stderrLine('Unknown workflow: $workflowName');
    }
    final available = staging.workflowRegistry.listAll().map((item) => item.name).join(', ');
    if (available.isNotEmpty) {
      _stderrLine('Available: $available');
    }
    if (otherExclusions.isNotEmpty) {
      // Surface sibling failures so partial-registry damage is visible
      // even when the operator's requested workflow exists or doesn't.
      _stderrLine(
        available.isEmpty
            ? 'No workflows are registered. Excluded at load time:'
            : 'Other workflows excluded at load time:',
      );
      for (final excl in otherExclusions) {
        final label = excl.workflowName ?? excl.sourcePath;
        _stderrLine('  $label: ${excl.errors.join('; ')}');
      }
    }
  }

  /// Reads the `DARTCLAW_WORKFLOWS_PREFER_SOURCE` env var.
  ///
  /// `1` makes source-tree workflow YAMLs win over embedded built-ins.
  /// Consulted only on the `--standalone` path; a connected `dartclaw run`
  /// dispatches to whatever the running server's wiring decided at startup.
  bool _resolvePreferSourceTreeAssets() {
    final env = _environment ?? Platform.environment;
    final value = env['DARTCLAW_WORKFLOWS_PREFER_SOURCE']?.trim().toLowerCase();
    return value == '1' || value == 'true' || value == 'yes';
  }

  WorkflowApprovalPolicy? _parseApprovalPolicy(String? raw) {
    if (raw == null) return null;
    return WorkflowApprovalPolicy.fromYaml(raw);
  }
}

/// A start the service refused, told apart from the same error types raised later in the run, which must propagate.
class const _StartRefusedException(final String message) implements Exception;
