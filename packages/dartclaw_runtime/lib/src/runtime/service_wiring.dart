import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../task/execution_surface.dart';
import '../task/host_worktree_git.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' as config_tools;
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';

import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        ProcessRunner,
        CliProviderAuthPreflight,
        CliSkillIntrospector,
        ProviderAuthPreflight,
        ProviderProbeEnvironment,
        SkillIntrospector,
        WorkflowAssetSourceResolver,
        WorkflowPreflightException,
        WorkflowDefinitionParser,
        WorkflowDefinitionSource,
        WorkflowDefinitionValidator,
        WorkflowMaterializer,
        WorkspaceSkillInventory,
        WorkflowRegistry,
        WorkflowRoleDefaults,
        WorkflowStepExecutionRepository,
        WorkflowSource,
        WorkflowService,
        WorkflowGitContext,
        WorkflowGitIntegrationBranchResult,
        WorkflowPersistencePorts,
        WorkflowGitPromotionError,
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowPullRequest,
        WorkflowPullRequestHandoff,
        WorkflowRun,
        WorkflowRunRepository,
        workflowBlockedOutcomeSummary,
        workflowApprovedCandidate,
        workflowCleanupEnabledForRun,
        WorkflowServiceOptions,
        WorkflowStartResolution,
        WorkflowTurnAdapter,
        WorkflowTurnOutcome,
        resolveIntegrationBranchName;
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../server.dart'
    show ServerChannelDeps, ServerCoreDeps, ServerObservabilityDeps, ServerTaskDeps, ServerTurnDeps, ServerWebDeps;
import '../server_composition.dart';
import '../conversation/human_command_catalog.dart';
import '../conversation/product_conversation_search.dart';
import '../knowledge/knowledge_read_authority.dart';
import '../improvement/improvement_inbox.dart' show ImprovementInbox;
import '../memory/memory_admin_service.dart';
import '../mcp/context_research_tool.dart' show sourceLinkerFor;
import '../mcp/knowledge_write_gate.dart';
import '../mcp/mcp_server.dart' show McpCallerContext, McpKnowledgeScope;
import '../restart_service.dart' show consumeRestartPending;
import '../task/delegated_turn_provenance.dart' show originProvenance;
import '../task/workflow_run_control.dart';
import '../task/workflow_run_notification_subscriber.dart';
import 'channel_agent_binding.dart';
import 'channel_wiring.dart';
import 'harness_wiring.dart';
import 'improvement_wiring.dart';
import 'model_resolver.dart' show resolveChannelTurnOverrides;
import 'provider_resolution.dart' show collectRegisteredProviderEntries, contextResearchSynthesisToolless;
import 'scheduling_wiring.dart';
import 'security_wiring.dart';
import 'storage_wiring.dart';
import 'standalone_execution_lease.dart';
import 'task_wiring.dart';
import 'project_wiring.dart';

part 'service_wiring_workflow.dart';
part 'service_wiring_notifications.dart';
part 'service_wiring_mcp_tools.dart';
part 'service_wiring_result.dart';
part 'service_wiring_builder.dart';
part 'service_wiring_headless.dart';
part 'service_wiring_workflow_git.dart';

typedef PostMcpStartupHook = Future<void> Function(ChannelWiring channel);

/// Maps credential-presenting providers to their resolved authentication family.
/// Registrars declaring `credentials_required: false` are omitted.
Map<String, String> credentialedProviderFamilies(Map<String, ProviderEntry> entries) => {
  for (final entry in entries.entries)
    if (entry.value.options['credentials_required'] != false)
      entry.key: ProviderIdentity.resolveFamily(
        entry.key,
        options: entry.value.options,
        executable: entry.value.executable,
      ),
};

/// The assembled services and teardown for a connected or headless runtime.
///
/// Use [build] as the application-independent composition entry point.
class DartclawRuntime {
  /// The HTTP/web/MCP surface, or `null` for a headless build.
  final DartclawServer? server;
  final Future<void> Function() closeStorage;
  final AgentExecutionRepository agentExecutionRepository;
  final TaskService taskService;

  /// The primary interactive harness, or `null` when this build drives only
  /// coordinator workers, as standalone workflow execution does.
  final AgentHarness? harness;

  /// Execution allocation, or `null` in a lifecycle-only composition.
  ///
  /// A lifecycle-only build composes no security or harness layer, so nothing
  /// there can lease a worker or reset provider continuity.
  final ExecutionCoordinator? executions;
  final ScheduleService? scheduleService;
  final KvService kvService;

  /// Provider-side continuity reset, or `null` in a lifecycle-only composition.
  final SessionResetService? resetService;

  /// Agent-authored learnings and error records, available only to the connected server runtime.
  final SelfImprovementService? selfImprovement;
  final ChannelManager? channelManager;
  final bool authEnabled;

  /// Whether this composition registered container isolation.
  final bool containerIsolationActive;
  final TokenService? tokenService;
  final EventBus eventBus;

  /// Leases a dedicated container authority for one containerized execution,
  /// or `null` in host-only deployments.
  final ContainerAuthorityProvider? containerAuthorities;
  final Future<void> Function() shutdownExtras;
  final Future<void> Function()? prepareExecutionShutdown;
  final ProjectService projectService;
  final ConfigNotifier configNotifier;
  final OutboundMcpPool? outboundMcpPool;
  final SessionService sessionService;
  final MessageService messageService;
  final WorkflowStepExecutionRepository workflowStepExecutionRepository;

  /// Manages this runtime's task and workflow worktrees, rooted at the
  /// repository the runtime operates on.
  final WorktreeManager worktreeManager;

  /// The repository a task, worktree or workflow without a registered project
  /// operates on, or `null` when this runtime has none because it was started
  /// from its data directory: the workspace it runs in then is never a project
  /// repository, so such work needs a registered project.
  final String? localRepositoryDir;

  /// The queue consumer that runs tasks and workflow steps, or `null` in a
  /// lifecycle-only composition, which dispatches nothing.
  final TaskExecutor? taskExecutor;

  /// Workflow registry populated by [build]. Exposed so tests can assert that
  /// the shipped built-in workflow definitions (`implement-prd`,
  /// `implement-story`, `code-review`) register against the runtime skill
  /// registry.
  final WorkflowRegistry workflowRegistry;

  /// The workflow orchestrator shared by in-`serve` and headless builds. Exposed
  /// so tests can assert on its provider-auth preflight; step execution itself
  /// leases a coordinator worker from [executions].
  final WorkflowService workflowService;

  /// The environment the skill-introspection and auth probes spawn the vendor
  /// CLI with, for [providerId].
  ///
  /// Both probes spawn through `SafeProcess.run` with no injectable starter, so
  /// there is no process seam downstream to observe what they were handed.
  @visibleForTesting
  final Future<ProviderProbeEnvironment> Function(String providerId) providerProbeEnvironment;

  /// The one content scan every guarded boundary classifies through, or null
  /// while the content guard is disabled.
  ///
  /// Its classifier spawns the provider CLI with no injectable starter, so a
  /// classification through this scan is the only way to observe that spawn
  /// from the composition root.
  @visibleForTesting
  final ContentScan? contentScan;

  static final _log = Logger('DartclawRuntime');

  const new({
    required this.server,
    required this.closeStorage,
    required this.agentExecutionRepository,
    required this.taskService,
    required this.harness,
    required this.executions,
    required this.scheduleService,
    required this.kvService,
    required this.resetService,
    required this.selfImprovement,
    required this.channelManager,
    required this.authEnabled,
    required this.containerIsolationActive,
    required this.tokenService,
    required this.eventBus,
    required this.containerAuthorities,
    required this.shutdownExtras,
    this.prepareExecutionShutdown,
    required this.projectService,
    required this.configNotifier,
    this.outboundMcpPool,
    required this.sessionService,
    required this.messageService,
    required this.workflowStepExecutionRepository,
    required this.worktreeManager,
    required this.localRepositoryDir,
    required this.taskExecutor,
    required this.workflowRegistry,
    required this.workflowService,
    required this.providerProbeEnvironment,
    this.contentScan,
  });

  /// Assembles the whole runtime from [config].
  ///
  /// With [headless] false this composes what `serve` runs. A headless build
  /// omits inbound, scheduled, and personal-memory services while retaining
  /// the guarded execution, task, and workflow stacks. [server] is non-null
  /// exactly when [headless] is false.
  ///
  /// [harnessRegistrars] contribute provider families this package does not
  /// name; the empty default composes exactly what a build with no registrar
  /// composes today. Either registrar member may throw to abort assembly
  /// fail-closed.
  static Future<DartclawRuntime> build(
    DartclawConfig config, {
    required String dataDir,
    required HarnessFactory harnessFactory,
    DatabaseBackendFactory? taskBackendFactory,
    bool taskBackendIsPrepared = false,
    SearchIndexFactory? searchIndexFactory,
    TaskRepository Function(DatabaseBackend)? taskRepositoryFactory,
    WorkflowRunRepository Function(DatabaseBackend)? workflowRunRepositoryFactory,
    AgentExecutionRepository Function(DatabaseBackend)? agentExecutionRepositoryFactory,
    WorkflowStepExecutionRepository Function(DatabaseBackend)? workflowStepExecutionRepositoryFactory,
    ExecutionRepositoryTransactor Function(DatabaseBackend)? executionRepositoryTransactorFactory,
    PostgresInterlock Function()? postgresInterlockFactory,
    required WriteLine stderrLine,
    required ExitFn exitFn,
    required int port,
    required String resolvedConfigPath,
    required MessageRedactor messageRedactor,
    required ResolvedAssets resolvedAssets,
    bool headless = false,
    String? runtimeCwd,
    List<HarnessRegistrar> harnessRegistrars = const [],
    ServerFactory? serverFactory,
    PlatformCapabilities? platformCapabilities,
    OutboundMcpTransportFactory? outboundMcpTransportFactory,
    PostMcpStartupHook? postMcpStartupHook,
    bool runWorkflowSkillsBootstrap = true,
    bool preferSourceTreeAssets = false,
    Map<String, String>? skillProvisionerEnvironment,
    ProcessRunner? skillProvisionerProcessRunner,
    SkillIntrospector? skillIntrospector,
    ProviderAuthPreflight? providerAuthPreflight,
    RemotePushService? remotePushServiceOverride,
    PrCreator? prCreator,
    @visibleForTesting Map<String, String>? environment,
  }) => _assemblyFor(
    config,
    dataDir: dataDir,
    port: port,
    harnessFactory: harnessFactory,
    taskBackendFactory: taskBackendFactory,
    taskBackendIsPrepared: taskBackendIsPrepared,
    searchIndexFactory: searchIndexFactory,
    taskRepositoryFactory: taskRepositoryFactory,
    workflowRunRepositoryFactory: workflowRunRepositoryFactory,
    agentExecutionRepositoryFactory: agentExecutionRepositoryFactory,
    workflowStepExecutionRepositoryFactory: workflowStepExecutionRepositoryFactory,
    executionRepositoryTransactorFactory: executionRepositoryTransactorFactory,
    postgresInterlockFactory: postgresInterlockFactory,
    stderrLine: stderrLine,
    exitFn: exitFn,
    resolvedConfigPath: resolvedConfigPath,
    messageRedactor: messageRedactor,
    resolvedAssets: resolvedAssets,
    headless: headless,
    runtimeCwd: runtimeCwd,
    localRepositoryPosture: false,
    harnessRegistrars: harnessRegistrars,
    serverFactory: serverFactory,
    platformCapabilities: platformCapabilities,
    outboundMcpTransportFactory: outboundMcpTransportFactory,
    postMcpStartupHook: postMcpStartupHook,
    runWorkflowSkillsBootstrap: runWorkflowSkillsBootstrap,
    preferSourceTreeAssets: preferSourceTreeAssets,
    skillProvisionerEnvironment: skillProvisionerEnvironment,
    skillProvisionerProcessRunner: skillProvisionerProcessRunner,
    skillIntrospector: skillIntrospector,
    providerAuthPreflight: providerAuthPreflight,
    remotePushServiceOverride: remotePushServiceOverride,
    prCreator: prCreator,
    environment: environment,
  ).wire();

  /// Assembles the headless base services and stops there, so a caller can read
  /// the workflow registry and the persisted runs — and gate the providers a
  /// definition references — before any execution capacity is provisioned.
  ///
  /// This is the staging the zero-server `dartclaw workflow` lane needs: the
  /// provider-auth gate has to run between base-service assembly and execution
  /// assembly, and the provider set is only known once the definition resolves.
  /// It is the same assembly [build] runs, paused; it composes no second
  /// service graph. Complete it through [HeadlessRuntimeStaging], which owns
  /// teardown until it does.
  static Future<HeadlessRuntimeStaging> stageHeadless(
    DartclawConfig config, {
    required String dataDir,
    required HarnessFactory harnessFactory,
    DatabaseBackendFactory? taskBackendFactory,
    bool taskBackendIsPrepared = false,
    SearchIndexFactory? searchIndexFactory,
    TaskRepository Function(DatabaseBackend)? taskRepositoryFactory,
    WorkflowRunRepository Function(DatabaseBackend)? workflowRunRepositoryFactory,
    AgentExecutionRepository Function(DatabaseBackend)? agentExecutionRepositoryFactory,
    WorkflowStepExecutionRepository Function(DatabaseBackend)? workflowStepExecutionRepositoryFactory,
    ExecutionRepositoryTransactor Function(DatabaseBackend)? executionRepositoryTransactorFactory,
    required WriteLine stderrLine,
    required ExitFn exitFn,
    String? runtimeCwd,
    ResolvedAssets? resolvedAssets,
    MessageRedactor? messageRedactor,
    List<HarnessRegistrar> harnessRegistrars = const [],
    PlatformCapabilities? platformCapabilities,
    bool runWorkflowSkillsBootstrap = true,
    bool preferSourceTreeAssets = false,
    Map<String, String>? skillProvisionerEnvironment,
    ProcessRunner? skillProvisionerProcessRunner,
    SkillIntrospector? skillIntrospector,
    ProviderAuthPreflight? providerAuthPreflight,
    RemotePushService? remotePushServiceOverride,
    PrCreator? prCreator,

    /// The environment the dedicated credential stores and the skill
    /// provisioner resolve against. A production input here, unlike on [build]:
    /// the zero-server lane is its own process and passes the one it was
    /// invoked with.
    Map<String, String>? environment,
  }) async {
    final assembly = _assemblyFor(
      config,
      dataDir: dataDir,
      port: 0,
      harnessFactory: harnessFactory,
      taskBackendFactory: taskBackendFactory,
      taskBackendIsPrepared: taskBackendIsPrepared,
      searchIndexFactory: searchIndexFactory,
      taskRepositoryFactory: taskRepositoryFactory,
      workflowRunRepositoryFactory: workflowRunRepositoryFactory,
      agentExecutionRepositoryFactory: agentExecutionRepositoryFactory,
      workflowStepExecutionRepositoryFactory: workflowStepExecutionRepositoryFactory,
      executionRepositoryTransactorFactory: executionRepositoryTransactorFactory,
      stderrLine: stderrLine,
      exitFn: exitFn,
      resolvedConfigPath: '',
      messageRedactor: messageRedactor,
      resolvedAssets: resolvedAssets,
      headless: true,
      runtimeCwd: runtimeCwd,
      localRepositoryPosture: true,
      harnessRegistrars: harnessRegistrars,
      platformCapabilities: platformCapabilities,
      runWorkflowSkillsBootstrap: runWorkflowSkillsBootstrap,
      preferSourceTreeAssets: preferSourceTreeAssets,
      skillProvisionerEnvironment: skillProvisionerEnvironment,
      skillProvisionerProcessRunner: skillProvisionerProcessRunner,
      skillIntrospector: skillIntrospector,
      providerAuthPreflight: providerAuthPreflight,
      remotePushServiceOverride: remotePushServiceOverride,
      prCreator: prCreator,
      environment: environment,
    );
    await assembly.wireBase();
    return HeadlessRuntimeStaging._(assembly);
  }

  static _RuntimeAssembly _assemblyFor(
    DartclawConfig config, {
    required String dataDir,
    required int port,
    required HarnessFactory harnessFactory,
    required DatabaseBackendFactory? taskBackendFactory,
    required bool taskBackendIsPrepared,
    required SearchIndexFactory? searchIndexFactory,
    required TaskRepository Function(DatabaseBackend)? taskRepositoryFactory,
    required WorkflowRunRepository Function(DatabaseBackend)? workflowRunRepositoryFactory,
    required AgentExecutionRepository Function(DatabaseBackend)? agentExecutionRepositoryFactory,
    required WorkflowStepExecutionRepository Function(DatabaseBackend)? workflowStepExecutionRepositoryFactory,
    required ExecutionRepositoryTransactor Function(DatabaseBackend)? executionRepositoryTransactorFactory,
    PostgresInterlock Function()? postgresInterlockFactory,
    required WriteLine stderrLine,
    required ExitFn exitFn,
    required String resolvedConfigPath,
    required MessageRedactor? messageRedactor,
    required ResolvedAssets? resolvedAssets,
    required bool headless,
    required String? runtimeCwd,
    required bool localRepositoryPosture,
    required List<HarnessRegistrar> harnessRegistrars,
    ServerFactory? serverFactory,
    PlatformCapabilities? platformCapabilities,
    OutboundMcpTransportFactory? outboundMcpTransportFactory,
    PostMcpStartupHook? postMcpStartupHook,
    required bool runWorkflowSkillsBootstrap,
    required bool preferSourceTreeAssets,
    Map<String, String>? skillProvisionerEnvironment,
    ProcessRunner? skillProvisionerProcessRunner,
    SkillIntrospector? skillIntrospector,
    ProviderAuthPreflight? providerAuthPreflight,
    RemotePushService? remotePushServiceOverride,
    PrCreator? prCreator,
    Map<String, String>? environment,
  }) => _RuntimeAssembly(
    config: config,
    dataDir: dataDir,
    port: port,
    harnessFactory: harnessFactory,
    taskBackendFactory: taskBackendFactory,
    taskBackendIsPrepared: taskBackendIsPrepared,
    searchIndexFactory: searchIndexFactory,
    taskRepositoryFactory: taskRepositoryFactory,
    workflowRunRepositoryFactory: workflowRunRepositoryFactory,
    agentExecutionRepositoryFactory: agentExecutionRepositoryFactory,
    workflowStepExecutionRepositoryFactory: workflowStepExecutionRepositoryFactory,
    executionRepositoryTransactorFactory: executionRepositoryTransactorFactory,
    postgresInterlockFactory: postgresInterlockFactory,
    stderrLine: stderrLine,
    exitFn: exitFn,
    resolvedConfigPath: resolvedConfigPath,
    messageRedactor: messageRedactor ?? MessageRedactor(extraPatterns: config.logging.redactPatterns),
    resolvedAssets: resolvedAssets,
    headless: headless,
    runtimeCwd: runtimeCwd,
    localRepositoryPosture: localRepositoryPosture,
    harnessRegistrars: harnessRegistrars,
    serverFactory: serverFactory,
    platformCapabilities: platformCapabilities,
    outboundMcpTransportFactory: outboundMcpTransportFactory,
    postMcpStartupHook: postMcpStartupHook,
    runWorkflowSkillsBootstrap: runWorkflowSkillsBootstrap,
    preferSourceTreeAssets: preferSourceTreeAssets,
    skillProvisionerEnvironment: skillProvisionerEnvironment,
    skillProvisionerProcessRunner: skillProvisionerProcessRunner,
    skillIntrospector: skillIntrospector,
    providerAuthPreflight: providerAuthPreflight,
    remotePushServiceOverride: remotePushServiceOverride,
    prCreator: prCreator,
    environment: environment,
  );

  /// Stops every assembled service in dependency order, ending with storage.
  ///
  /// Disposal of the services after the server is best-effort — each failure is
  /// logged and the remaining steps still run. A failure in the execution
  /// prepare-shutdown or the server shutdown propagates to the caller, which
  /// owns the overall shutdown deadline.
  Future<void> shutdown() async {
    Object? failure;
    StackTrace? failureStack;
    try {
      scheduleService?.stop();
      resetService?.dispose();
      await prepareExecutionShutdown?.call();
      await server?.shutdown();
      await _disposeExtras();
    } on Object catch (error, stackTrace) {
      failure = error;
      failureStack = stackTrace;
    }
    try {
      await closeStorage();
    } on Object {
      if (failure == null) rethrow;
      _log.warning('Storage cleanup failed after runtime shutdown error');
    }
    if (failure case final error?) Error.throwWithStackTrace(error, failureStack!);
  }

  Future<void> _disposeExtras() async {
    Future<void> attempt(String label, Future<void> Function() action) async {
      try {
        await action();
      } catch (error, stackTrace) {
        _log.warning('Cleanup error during $label', error, stackTrace);
      }
    }

    await attempt('shutdownExtras', shutdownExtras);
    await attempt('kvService.dispose', kvService.dispose);
    final selfImprovement = this.selfImprovement;
    if (selfImprovement != null) {
      await attempt('selfImprovement.dispose', selfImprovement.dispose);
    }
    await attempt('taskService.dispose', taskService.dispose);
    await attempt('eventBus.dispose', eventBus.dispose);
  }

  /// Writes sample log rotation configs for newsyslog (macOS) and logrotate
  /// (Linux).
  static void writeLogRotationSamples(String logsDir) {
    final logPath = p.join(logsDir, 'dartclaw.log');

    // macOS newsyslog.d sample
    final newsyslog = File(p.join(logsDir, 'newsyslog.conf.sample'));
    if (!newsyslog.existsSync()) {
      newsyslog.writeAsStringSync(
        '# newsyslog.d config for DartClaw log rotation (macOS)\n'
        '# Copy to /etc/newsyslog.d/dartclaw.conf\n'
        '$logPath\t\t644\t7\t1024\t*\tJ\n',
      );
    }

    // Linux logrotate sample
    final logrotate = File(p.join(logsDir, 'logrotate.conf.sample'));
    if (!logrotate.existsSync()) {
      logrotate.writeAsStringSync(
        '# logrotate config for DartClaw log rotation (Linux)\n'
        '# Copy to /etc/logrotate.d/dartclaw\n'
        '$logPath {\n'
        '    daily\n'
        '    rotate 7\n'
        '    compress\n'
        '    missingok\n'
        '    notifempty\n'
        '    size 1024k\n'
        '}\n',
      );
    }

    _log.info('Log rotation configs generated in $logsDir');
  }
}

/// Composes domain wiring modules and the final server.
class _RuntimeAssembly {
  final DartclawConfig config;
  final String dataDir;
  final int port;
  final HarnessFactory harnessFactory;
  final ServerFactory? serverFactory;
  final bool headless;
  final List<HarnessRegistrar> harnessRegistrars;
  final DatabaseBackendFactory? taskBackendFactory;
  final bool taskBackendIsPrepared;
  final SearchIndexFactory? searchIndexFactory;
  final TaskRepository Function(DatabaseBackend)? taskRepositoryFactory;
  final WorkflowRunRepository Function(DatabaseBackend)? workflowRunRepositoryFactory;
  final AgentExecutionRepository Function(DatabaseBackend)? agentExecutionRepositoryFactory;
  final WorkflowStepExecutionRepository Function(DatabaseBackend)? workflowStepExecutionRepositoryFactory;
  final ExecutionRepositoryTransactor Function(DatabaseBackend)? executionRepositoryTransactorFactory;
  final PostgresInterlock Function()? postgresInterlockFactory;
  final WriteLine stderrLine;
  final ExitFn exitFn;
  final String resolvedConfigPath;
  final MessageRedactor messageRedactor;
  final ResolvedAssets resolvedAssets;
  final PlatformCapabilities platformCapabilities;

  /// The directory this build runs in, defaulting to the invocation cwd
  /// (`Directory.current.path`), which is read here and nowhere else for it.
  /// An injected relative path is made absolute here, once, so no consumer
  /// re-resolves it against the process cwd.
  ///
  /// Agent spawns and behavior files key off it; the `_local` project keys off
  /// [localRepositoryDir]. A headless caller injects one so a run started from
  /// a repository other than the launch directory still roots there. A
  /// directory that is or lies inside
  /// the data directory (a `serve` installed by `dartclaw service install`
  /// starts there) resolves to `config.workspaceDir` instead: the data
  /// directory is never mounted, so no container could reach it as a working
  /// directory.
  String get runtimeCwd => _directories.runtimeCwd;

  /// The repository a task, worktree, merge, diff or workflow without a
  /// registered project operates on, and the container `/project` mount: the
  /// [runtimeCwd], or `null` when that is the substituted workspace. The
  /// workspace is never a project repository — agents write it, `.git/`
  /// included, so host Git there would run their config and hooks.
  String? get localRepositoryDir => _directories.localRepositoryDir;

  final ({String runtimeCwd, String? localRepositoryDir}) _directories;

  /// The directory a workflow run falls back to when it resolves no project —
  /// non-null only for the zero-server lane with a local repository, and the
  /// one arm that selects its local-repository posture: worktree root, workflow
  /// output root, publish strategy, and the source-tree asset precedence a
  /// checkout run expects.
  String? get localFallbackDir => _localRepositoryPosture ? localRepositoryDir : null;

  final bool _localRepositoryPosture;

  /// Inverts asset precedence so the live source tree wins over the embedded
  /// built-ins, for skills and workflow YAML alike. The maintainer profile
  /// depends on it; every other caller leaves it `false`.
  final bool preferSourceTreeAssets;

  final SkillIntrospector? skillIntrospector;
  final ProviderAuthPreflight? providerAuthPreflight;
  final RemotePushService? remotePushServiceOverride;
  final PrCreator? prCreatorOverride;

  final OutboundMcpTransportFactory? outboundMcpTransportFactory;
  final PostMcpStartupHook postMcpStartupHook;

  /// When `false`, [wire] skips the [SkillProvisioner] bootstrap. Production
  /// callers leave the default. Tests opt out when they do not need native
  /// workflow skill materialization.
  final bool runWorkflowSkillsBootstrap;

  /// Environment passed to [SkillProvisioner] when [runWorkflowSkillsBootstrap]
  /// is true. Defaults to [Platform.environment] in production. Tests inject a
  /// controlled `HOME` here so optional user-tier discovery cannot read the
  /// developer's real `~/.agents` or `~/.claude` trees.
  final Map<String, String>? skillProvisionerEnvironment;

  /// Child-process seam passed to [SkillProvisioner] for deterministic tests.
  final ProcessRunner? skillProvisionerProcessRunner;

  /// Environment the dedicated credential stores resolve the operator's own
  /// login paths from, as [HarnessWiring] holds its own.
  ///
  /// Replaces the process environment rather than overlaying it, so a partial
  /// map silently narrows the login-collision guard: without `HOME` the guard
  /// stops covering `~/.codex` and `~/.claude` and checks only the relocation
  /// variables it was given. Pass a complete environment or none.
  final Map<String, String> _environment;

  /// Bound at step 8 of [wire] — the monitor needs the built
  /// `ProviderStatusService` — and read only by closures the probe lanes invoke
  /// long afterwards.
  CredentialHealthMonitor? _credentialHealth;

  late final _WiringContext _ctx;
  late final ProjectWiring _project;
  late final StorageWiring _storage;
  late final WorkflowRegistry _workflowRegistry;
  StorageWiring? _ownedStorage;
  StandaloneExecutionLease? _ownedExecutionLease;
  bool _baseWired = false;

  void _requireBaseWired() {
    if (!_baseWired) throw StateError('Runtime completion requested before base services were wired');
  }

  static final _log = Logger('DartclawRuntime');

  new({
    required this.config,
    required this.dataDir,
    required this.port,
    required this.harnessFactory,
    required this.taskBackendFactory,
    required this.taskBackendIsPrepared,
    required this.searchIndexFactory,
    required this.taskRepositoryFactory,
    required this.workflowRunRepositoryFactory,
    required this.agentExecutionRepositoryFactory,
    required this.workflowStepExecutionRepositoryFactory,
    required this.executionRepositoryTransactorFactory,
    this.postgresInterlockFactory,
    required this.stderrLine,
    required this.exitFn,
    required this.resolvedConfigPath,
    required this.messageRedactor,
    required ResolvedAssets? resolvedAssets,
    this.headless = false,
    String? runtimeCwd,
    bool localRepositoryPosture = false,
    this.harnessRegistrars = const [],
    ServerFactory? serverFactory,
    PlatformCapabilities? platformCapabilities,
    this.outboundMcpTransportFactory,
    PostMcpStartupHook? postMcpStartupHook,
    this.runWorkflowSkillsBootstrap = true,
    this.preferSourceTreeAssets = false,
    this.skillProvisionerEnvironment,
    this.skillProvisionerProcessRunner,
    this.skillIntrospector,
    this.providerAuthPreflight,
    this.remotePushServiceOverride,
    PrCreator? prCreator,
    @visibleForTesting Map<String, String>? environment,
  }) : serverFactory = serverFactory,
       platformCapabilities =
           platformCapabilities ?? PlatformCapabilities(environment: environment ?? Platform.environment),
       _environment = environment ?? Platform.environment,
       _directories = _runtimeDirectories(
         runtimeCwd ?? Directory.current.path,
         dataDir: dataDir,
         workspaceDir: config.workspaceDir,
       ),
       _localRepositoryPosture = localRepositoryPosture,
       resolvedAssets =
           resolvedAssets ?? const AssetResolver().resolveAssets(const AssetResolutionRequest.noConfiguredAssets()),
       prCreatorOverride = prCreator,
       postMcpStartupHook = postMcpStartupHook ?? _startSpaceEvents;

  static DartclawServer _identityServerFactory(DartclawServer server) => server;

  static ({String runtimeCwd, String? localRepositoryDir}) _runtimeDirectories(
    String requested, {
    required String dataDir,
    required String workspaceDir,
  }) {
    final resolved = p.normalize(p.absolute(requested));
    final canonical = canonicalizePathWithExistingAncestors(resolved);
    final canonicalDataDir = canonicalizePathWithExistingAncestors(dataDir);
    if (!p.equals(canonicalDataDir, canonical) && !p.isWithin(canonicalDataDir, canonical)) {
      return (runtimeCwd: resolved, localRepositoryDir: resolved);
    }
    final workspace = p.normalize(p.absolute(workspaceDir));
    _log.info(
      'Runtime directory $resolved is or lies inside the data directory $dataDir, which is never mounted into a '
      'container; using the workspace directory $workspace instead, with no local repository: tasks and workflows '
      'that need Git must name a registered project',
    );
    return (runtimeCwd: workspace, localRepositoryDir: null);
  }

  Future<void> wireBase() async {
    final builtInSkillsSourceDir = _builtInSkillsSourceDir(resolvedAssets);

    // Native skills must exist before the registry decides whether a named
    // skill is loadable.
    await _wireWorkflowSkillsBootstrap(builtInSkillsSourceDir);
    // The collision guard must precede every credential read in this build.
    final subscriptions = _openSubscriptionStore();
    final ctx = _WiringContext(
      eventBus: EventBus(),
      configNotifier: ConfigNotifier(
        config,
        platformCapabilities: platformCapabilities,
        // Reloads bypass this composition root, so registrar sections must be
        // primed before their warnings are judged.
        sectionPrimers: [for (final registrar in harnessRegistrars) registrar.primeConfigSections],
      ),
      dataDir: dataDir,
      port: port,
      resolvedAssets: resolvedAssets,
      builtInSkillsSourceDir: builtInSkillsSourceDir,
      messageRedactor: messageRedactor,
      subscriptions: subscriptions,
      codexRefresh: CodexRefreshAuthority(
        store: subscriptions,
        vendorRefresh: (codexHome) => refreshCodexAuth(codexHome, executable: resolveCodexVendorExecutable(config)),
      ),
    );
    _ctx = ctx;
    _project = await _wireProjects(ctx);
    _storage = await _wireStorage(ctx);
    // A zero-server caller resolves its definition before provider auth gates.
    _workflowRegistry = await _wireWorkflowRegistry(ctx, workflowRoleDefaultsFromConfig(config));
    _baseWired = true;
  }

  Future<DartclawRuntime> wire() async {
    try {
      await wireBase();
      return await completeWithExecution(null);
    } catch (error, stackTrace) {
      await _disposeOwnedBase();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<DartclawRuntime> completeWithExecution(Set<String>? workflowProviderScope) async {
    _requireBaseWired();
    await _prepareHeadlessExecution(this);
    final ctx = _ctx;
    final project = _project;
    final storage = _storage;
    final workflowRegistry = _workflowRegistry;
    final agentDefs = config.agent.definitions.isNotEmpty ? config.agent.definitions : [AgentDefinition.searchAgent()];
    final security = await _wireSecurity(ctx, agentDefs);
    final harness = await _wireHarness(ctx, storage, security, workflowProviderScope);
    final task = await _wirePreServerTasks(ctx, storage, project);
    late final ChannelWiring? channel;
    // Injected before the channels are wired: it rebuilds the review handler
    // ChannelWiring.wire captures by value, so a later injection would leave
    // the chat review path on a delivery-less service.
    task.setPushBackFeedbackDelivery(_pushBackFeedbackDelivery(ctx, storage, () => channel));
    channel = headless ? null : await _wireChannels(ctx, storage, task, harness);
    final alertRouter = channel == null ? null : _wireAlertRouter(ctx, storage, channel);
    _wireRestartSentinel(ctx);
    final providerStatus = await _composeProviderStatus(config, harness, _credentialRegistry(ctx));
    ctx.bindTurns(_composeTurns(config, ctx, storage, harness, security));
    // One-shot clients must not acknowledge the serving runtime's turn records.
    if (!headless && harness.executions.primary != null) {
      await ctx._serverTurns.detectAndCleanOrphanedTurns();
    }
    await task.wirePostServer(
      turns: ctx._serverTurns,
      executions: harness.executions,
      policyResolver: harness.policyResolver,
      taskContainerStopProof: security.taskContainerStopProof,
    );
    final workflowRoleDefaults = workflowRoleDefaultsFromConfig(config);
    final workflowService = await _wireWorkflowService(ctx, storage, task, project, workflowRoleDefaults);
    // Chat, tools and HTTP resolve runs through this one gate and audit writer. A server-less build has none.
    final runControl = channel == null
        ? null
        : wireRunControl(config: config, workflows: workflowService, auditLogger: security.auditLogger);
    if (runControl != null) channel!.bindRunApprovals(runControl.handleApproval);
    final lifecycleManager = channel == null ? null : await _wireThreadBinding(ctx, storage, workflowService, channel);
    final runNotifications = channel == null
        ? null
        : wireRunNotifications(
            config: config,
            eventBus: ctx.eventBus,
            lookupRun: workflowService.get,
            channelManager: channel.channelManager,
            threadBindings: channel.threadBindingStore,
            issueInteraction: workflowService.issueApprovalInteraction,
            bindPost: workflowService.bindApprovalPost,
          );
    final credentialHealth = _wireCredentialHealth(ctx, harness, providerStatus);
    // Bound here rather than constructed with the security and harness layers:
    // the monitor needs the ProviderStatusService the API reads, which exists
    // only once the provider status probe has run. Both active boundaries
    // announce through it: the container via the gateway and host workers via
    // HarnessWiring admission and dedicated-home preparation. TaskWiring is
    // bound only for its retained, active-step-unreachable CLI compatibility
    // cluster. The probe lane reports through the assembly-level sink.
    security.credentialHealth = credentialHealth;
    harness.credentialHealth = credentialHealth;
    _credentialHealth = credentialHealth;
    // One instance for the config API, the scheduling-mutation seam and the
    // live-job applier — two would keep two backup timestamps. It opens a stream
    // subscription only the server disposes, so it stays under the same
    // `channel != null` condition as the server branch below.
    final configWriter = channel == null ? null : config_tools.ConfigWriter(configPath: resolvedConfigPath);
    final scheduling = channel == null || configWriter == null
        ? null
        : await _wireScheduling(ctx, storage, channel, harness, security, credentialHealth, configWriter);
    final groupSessionInit = channel == null ? null : await _wireGroupSessionInit(ctx, storage, channel);

    DartclawServer? server;
    OutboundMcpPool? outboundMcpPool;
    if (channel != null && scheduling != null && configWriter != null && runControl != null) {
      server = (serverFactory ?? _identityServerFactory)(
        _composeRuntimeServer(
          config,
          resolvedConfigPath,
          ctx,
          storage,
          task,
          harness,
          scheduling,
          project,
          providerStatus,
          workflowService,
          runControl,
          workflowRegistry,
          _buildRestartService(ctx, harness),
          channel,
          security,
          configWriter,
          harnessFactory,
          skillIntrospector,
          prCreatorOverride,
        ),
      );
      ctx.bindServer(server);
      outboundMcpPool = await _registerMcpTools(
        config,
        ctx,
        server,
        harness,
        storage,
        security,
        task,
        channel.taskThreadBindingStore,
        channel.channelManager,
        scheduling,
        workflowRegistry,
        workflowService,
        runControl,
        configWriter,
        harnessFactory: harnessFactory,
        allowlistRows: channel.allowlistRows,
        outboundMcpTransportFactory: outboundMcpTransportFactory,
      );
    }
    final runtime = _assembleRuntime(
      ctx,
      (providerId) => _providerProbeEnvironment(ctx, providerId),
      server,
      storage,
      harness,
      scheduling,
      channel,
      security,
      task,
      project,
      workflowRegistry,
      workflowService,
      alertRouter,
      lifecycleManager,
      runNotifications,
      channel?.scopeReconciler,
      groupSessionInit,
      outboundMcpPool,
      localRepositoryDir: localRepositoryDir,
      trackedWorkflowGitCleanup: _trackedWorkflowGitCleanup(storage, project, workflowService),
      standaloneExecutionLease: _ownedExecutionLease,
    );
    _ownedStorage = null;
    _ownedExecutionLease = null;
    try {
      await harness.startPrimary();
      if (server != null) harness.startModelCatalogueDiscovery();
      if (channel != null) await postMcpStartupHook(channel);
      runtime.taskExecutor?.start();
      runtime.scheduleService?.start();
      return runtime;
    } catch (error, stackTrace) {
      try {
        await runtime.shutdown();
      } catch (cleanupError, cleanupStackTrace) {
        _log.warning('Failed to shut down runtime after startup error', cleanupError, cleanupStackTrace);
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<void> Function()? _trackedWorkflowGitCleanup(
    StorageWiring storage,
    ProjectWiring project,
    WorkflowService workflowService,
  ) {
    final localDir = localFallbackDir;
    if (localDir == null) return null;
    return () => cleanupTrackedWorkflowGit(
      taskService: storage.taskService,
      workflowService: workflowService,
      projectService: project.projectService,
      localFallbackDir: localDir,
    );
  }

  /// The collision guard is a security refusal, so it must reach the operator
  /// as an actionable line rather than an unhandled stack trace out of `wire()`.
  SubscriptionCredentialStore _openSubscriptionStore() {
    try {
      return SubscriptionCredentialStore.open(credentialsDir: config.credentialsDir, environment: _environment);
    } on LoginStoreCollisionError catch (error) {
      stderrLine(error.toString());
      exitFn(1);
    }
  }

  static Future<void> _startSpaceEvents(ChannelWiring channel) async {
    if (channel.spaceEventsWiring != null) {
      await channel.spaceEventsWiring!.start();
    }
  }

  /// Where the built-in DartClaw skills are provisioned from.
  ///
  /// `serve` takes what its resolved assets name. A zero-server run is started
  /// from a checkout, so a source tree beside it is a legitimate source too —
  /// and [preferSourceTreeAssets] makes it the preferred one, which is what
  /// lets edits to checked-out skills take effect without a rebuild.
  String? _builtInSkillsSourceDir(ResolvedAssets resolvedAssets) {
    final assetSkillsDir = resolvedAssets.skillsDir;
    if (localFallbackDir == null) return assetSkillsDir;
    final sourceSkillsDir = WorkflowAssetSourceResolver.resolveBuiltInSkillsSourceDir();
    return preferSourceTreeAssets ? (sourceSkillsDir ?? assetSkillsDir) : (assetSkillsDir ?? sourceSkillsDir);
  }

  Future<ProjectWiring> _wireProjects(_WiringContext ctx) async {
    final project = ProjectWiring(
      config: config,
      dataDir: ctx.dataDir,
      localRepositoryDir: localRepositoryDir,
      eventBus: ctx.eventBus,
    );
    await project.wire(readOnly: headless);
    return project;
  }

  Future<void> _wireWorkflowSkillsBootstrap(String? builtInSkillsSourceDir) async {
    if (!runWorkflowSkillsBootstrap) return;
    await bootstrapWorkflowSkills(
      config: config,
      dataDir: dataDir,
      builtInSkillsSourceDir: builtInSkillsSourceDir,
      fallbackWorkspaceDir: localFallbackDir,
      environment: skillProvisionerEnvironment,
      processRunner: skillProvisionerProcessRunner,
    );
  }

  Future<StorageWiring> _wireStorage(_WiringContext ctx) async {
    final storage = StorageWiring(
      config: config,
      eventBus: ctx.eventBus,
      taskBackendFactory: taskBackendFactory,
      taskBackendIsPrepared: taskBackendIsPrepared,
      searchIndexFactory: searchIndexFactory,
      taskRepositoryFactory: taskRepositoryFactory,
      workflowRunRepositoryFactory: workflowRunRepositoryFactory,
      agentExecutionRepositoryFactory: agentExecutionRepositoryFactory,
      workflowStepExecutionRepositoryFactory: workflowStepExecutionRepositoryFactory,
      executionRepositoryTransactorFactory: executionRepositoryTransactorFactory,
      credentialRegistry: _credentialRegistry(ctx),
      auditLogger: ctx.auditLogger,
      exitFn: exitFn,
      personalMemoryEnabled: !headless,
      serving: !headless,
      postgresInterlockFactory: postgresInterlockFactory,
    );
    await storage.wire();
    _ownedStorage = storage;
    if (!headless) await _dropLegacySessionCostEntries(storage.kvService);
    return storage;
  }

  Future<SecurityWiring> _wireSecurity(_WiringContext ctx, List<AgentDefinition> agentDefs) async {
    final security = SecurityWiring(
      config: config,
      dataDir: ctx.dataDir,
      localRepositoryDir: localRepositoryDir,
      eventBus: ctx.eventBus,
      exitFn: exitFn,
      platformCapabilities: platformCapabilities,
      environment: _environment,
      configNotifier: ctx.configNotifier,
      messageRedactor: ctx.messageRedactor,
      auditLogger: ctx.auditLogger,
      subscriptionCredentials: ctx.subscriptions.readAll,
      codexRefresh: ctx.codexRefresh,
      // Primary authority acquisition precedes composition; harness startup
      // waits until the MCP registry is ready. Headless builds have no registry
      // and the gateway refuses bridged-MCP grants.
      mcpHandlerRef: headless ? null : () => ctx.composedServerGetter().mcpHandler,
      // `declare` is synchronous and I/O-free by contract, so declaring here
      // ahead of HarnessWiring's own declare is safe; the content guard needs
      // the registrar-owned (ACP) providers before harness wiring runs.
      declaredProviderEntries: collectRegisteredProviderEntries([
        for (final registrar in harnessRegistrars) registrar.declare(config),
      ]),
      providerProbeEnvironment: (providerId) => _providerProbeEnvironment(ctx, providerId),
    );
    await security.wire(agentDefs: agentDefs);
    return security;
  }

  Future<HarnessWiring> _wireHarness(
    _WiringContext ctx,
    StorageWiring storage,
    SecurityWiring security,
    Set<String>? workflowProviderScope,
  ) async {
    final harness = HarnessWiring(
      config: config,
      dataDir: ctx.dataDir,
      runtimeCwd: runtimeCwd,
      port: ctx.port,
      harnessFactory: harnessFactory,
      exitFn: exitFn,
      storage: storage,
      security: security,
      messageRedactor: ctx.messageRedactor,
      eventBus: ctx.eventBus,
      configNotifier: ctx.configNotifier,
      subscriptionCredentials: ctx.subscriptions.readAll,
      codexRefresh: ctx.codexRefresh,
      headless: headless,
      workflowProviderScope: workflowProviderScope,
      harnessRegistrars: harnessRegistrars,
      environment: _environment,
      platformCapabilities: platformCapabilities,
    );
    await harness.wire(turnManagerGetter: () => headless ? null : ctx._serverTurns);
    ctx.registeredProviderEntries = harness.registeredProviderEntries;
    ctx.registrarCredentialOverlay = harness.registrarCredentialOverlay;
    return harness;
  }

  Future<TaskWiring> _wirePreServerTasks(_WiringContext ctx, StorageWiring storage, ProjectWiring project) async {
    final task = TaskWiring(
      config: config,
      dataDir: ctx.dataDir,
      runtimeCwd: runtimeCwd,
      localRepositoryDir: localRepositoryDir,
      localFallbackDir: localFallbackDir,
      remotePushServiceOverride: remotePushServiceOverride,
      eventBus: ctx.eventBus,
      storage: storage,
      project: project,
      workflowOnly: headless,
    );
    await task.wirePreServer();
    return task;
  }

  Future<ChannelWiring> _wireChannels(
    _WiringContext ctx,
    StorageWiring storage,
    TaskWiring task,
    HarnessWiring harness,
  ) async {
    final channel = ChannelWiring(
      config: config,
      dataDir: ctx.dataDir,
      port: ctx.port,
      eventBus: ctx.eventBus,
      storage: storage,
      task: task,
      resolvedConfigPath: resolvedConfigPath,
      agentBinder: ChannelAgentBinder.forHarness(harness),
      auditLogger: ctx.auditLogger,
    );
    await channel.wire(
      serverRefGetter: ctx.composedServerGetter,
      turnManagerGetter: ctx.turnManagerGetter,
      sseBroadcast: harness.sseBroadcast!,
      messageRedactor: ctx.messageRedactor,
      healthService: harness.primaryHealthService,
      configNotifier: ctx.configNotifier,
      budgetEnforcer: harness.budgetEnforcer,
    );
    _configureBudgetWarningNotifiers(
      executions: harness.executions,
      sessions: storage.sessions,
      taskService: storage.taskService,
      channelManager: channel.channelManager,
    );
    _configureLoopDetectionNotifiers(
      executions: harness.executions,
      sessions: storage.sessions,
      taskService: storage.taskService,
      channelManager: channel.channelManager,
    );
    return channel;
  }

  AlertRouter _wireAlertRouter(_WiringContext ctx, StorageWiring storage, ChannelWiring channel) {
    Channel? lookupAlertChannel(String channelTypeName) {
      final manager = channel.channelManager;
      if (manager == null) return null;
      for (final candidate in manager.channels) {
        if (candidate.type.name == channelTypeName) return candidate;
      }
      return null;
    }

    final alertRouter = AlertRouter(
      bus: ctx.eventBus,
      adapter: AlertDeliveryAdapter(lookupAlertChannel),
      config: config.alerts,
      taskLookup: storage.taskService.get,
    );
    ctx.configNotifier.register(alertRouter);
    return alertRouter;
  }

  void _wireRestartSentinel(_WiringContext ctx) {
    final pending = consumeRestartPending(ctx.dataDir);
    if (pending == null) return;
    final rawFields = pending['fields'];
    final fields = rawFields is List ? rawFields.join(', ') : null;
    stderrLine(fields == null ? 'Restarted after config change' : 'Restarted after config change (pending: $fields)');
  }

  /// A registry over the current credential state, including the dedicated
  /// subscription stores, rebuilt per use so a re-issued token needs no restart.
  config_tools.CredentialRegistry _credentialRegistry(_WiringContext ctx, {config_tools.ProvidersConfig? providers}) =>
      config_tools.CredentialRegistry(
        credentials: config.credentials,
        env: _environment,
        providers: providers ?? config.providers,
        subscriptions: ctx.subscriptions.readAll(),
      );

  CredentialHealthMonitor _wireCredentialHealth(
    _WiringContext ctx,
    HarnessWiring harness,
    ProviderStatusService providerStatus,
  ) {
    final providers = ProvidersConfig(entries: harness.providerStatusEntries);
    final credentialed = credentialedProviderFamilies(providers.entries);
    return CredentialHealthMonitor(
      eventBus: ctx.eventBus,
      providerStatus: providerStatus,
      credentialsDir: config.credentialsDir,
      // Re-read per probe: a credential renewed between runs must be seen
      // without a restart, and the registry holds a snapshot.
      resolveCredentials: () {
        final registry = _credentialRegistry(ctx, providers: providers);
        return {
          for (final entry in credentialed.entries)
            entry.key: (family: entry.value, resolution: registry.resolve(entry.key, family: entry.value)),
        };
      },
    );
  }

  /// The environment the skill-introspection and auth probes spawn the vendor
  /// CLI with. The registry is built here rather than passed in, so a credential
  /// stored or rotated after wiring is the one the probe presents.
  Future<ProviderProbeEnvironment> _providerProbeEnvironment(_WiringContext ctx, String providerId) {
    return buildProviderProbeEnvironment(
      target: resolveProviderTarget(config, providerId, registeredProviders: ctx.registeredProviderEntries),
      registry: _credentialRegistry(ctx),
      baseEnvironment: _environment,
      codexRefresh: ctx.codexRefresh,
      credentialsDir: config.credentialsDir,
      onCredentialHealth: _reportProbeCredentialHealth,
      registrarOverlay: ctx.registrarCredentialOverlay,
    );
  }

  /// Announces a probe-lane Codex credential condition through the deployment's
  /// single credential-health writer.
  ///
  /// The probes run the vendor CLI on the host, so their refusals reach no
  /// gateway; and the hourly probe drives no refresh, so a spent or unreachable
  /// refresh lineage discovered while preparing a probe's dedicated `CODEX_HOME`
  /// would otherwise produce no credential-health event at all. The severe
  /// line is the required degradation while no monitor is bound — probes run after
  /// wiring, so that is only the case for a probe during startup.
  void _reportProbeCredentialHealth({
    required String providerId,
    required CredentialHealthState state,
    required String detail,
    String? remediation,
  }) {
    final monitor = _credentialHealth;
    if (monitor == null) {
      _log.severe('Provider "$providerId" credential unusable: $detail${remediation == null ? '' : ' $remediation'}');
      return;
    }
    monitor.report(providerId: providerId, state: state, detail: detail, remediation: remediation);
  }

  Future<WorkflowService> _wireWorkflowService(
    _WiringContext ctx,
    StorageWiring storage,
    TaskWiring task,
    ProjectWiring project,
    WorkflowRoleDefaults workflowRoleDefaults,
  ) async {
    final workflowService = WorkflowService(
      repository: storage.workflowRunRepository,
      taskService: storage.taskService,
      messageService: storage.messages,
      persistencePorts: WorkflowPersistencePorts(
        taskRepository: storage.taskRepository,
        agentExecutionRepository: storage.agentExecutionRepository,
        workflowStepExecutionRepository: storage.workflowStepExecutionRepository,
        executionRepositoryTransactor: storage.executionRepositoryTransactor,
        reviewFeedback: storage.reviewFeedbackRepository,
      ),
      gitContext: WorkflowGitContext(
        gitPort: WorkflowGitPortProcess(
          worktreeManager: task.worktreeManager,
          remotePushService: task.remotePushService,
        ),
        projectService: project.projectService,
        // Only the zero-server lane has one: a workflow step's declared output
        // is validated against the repository the run was invoked in.
        defaultWorkspaceRoot: localFallbackDir,
        hydrateBinding: task.taskExecutor.hydrateWorkflowSharedWorktreeBinding,
      ),
      options: WorkflowServiceOptions(
        stopWorkflowTask: headless ? null : task.taskExecutor.stopWorkflowTask,
        isWorkflowTaskStopConfirmed: headless ? null : task.taskExecutor.isWorkflowTaskStopConfirmed,
        bashStepEnvAllowlist: config.security.bashStep.envAllowlist,
        bashStepExtraStripPatterns: config.security.bashStep.extraStripPatterns,
        roleDefaults: workflowRoleDefaults,
        approvalPolicyDefault: config.workflow.approvals,
        structuredOutputFallbackRecorder:
            (taskId, {required stepId, required outputKey, required failureReason, providerSubtype}) {
              unawaited(
                storage.taskEventRecorder
                    .recordStructuredOutputFallbackUsed(
                      taskId,
                      stepId: stepId,
                      outputKey: outputKey,
                      failureReason: failureReason,
                      providerSubtype: providerSubtype,
                    )
                    .catchError((Object error, StackTrace stackTrace) {
                      _log.warning('Failed to record structured-output fallback for task $taskId', error, stackTrace);
                    }),
              );
            },
        skillIntrospector:
            skillIntrospector ?? _buildSkillIntrospector(ctx, (id) => _providerProbeEnvironment(ctx, id)),
        // The in-engine backstop is inert without this, so an in-`serve`
        // workflow step assigned to a provider with no usable credential would
        // otherwise acquire its coordinator worker ungated. The standalone lane injects the
        // same preflight; both must gate or the two lanes disagree.
        //
        // The registry is resolved per evaluation, like HarnessWiring's worker
        // creation behind this gate: a boot-time snapshot would refuse a step
        // whose newly stored credential the coordinator worker would use.
        providerAuthPreflight: _resolveProviderAuthPreflight(ctx),
        skillPreflightConfig: buildWorkflowSkillPreflightConfig(
          config,
          bundledSkills: WorkspaceSkillInventory.fromDataDir(ctx.dataDir).skillNames.toSet(),
        ),
      ),
      turnAdapter: _buildWorkflowTurnAdapter(
        config,
        ctx,
        storage,
        task,
        project,
        localFallbackDir: localFallbackDir,
        prCreator: prCreatorOverride,
      ),
      eventBus: ctx.eventBus,
      kvService: storage.kvService,
      dataDir: ctx.dataDir,
    );
    if (!headless) await workflowService.recoverIncompleteRuns();
    return workflowService;
  }

  Future<WorkflowRegistry> _wireWorkflowRegistry(_WiringContext ctx, WorkflowRoleDefaults workflowRoleDefaults) async {
    // Capability probes only (`cwd: '/'`, no spawn), so the registry loads
    // before any execution capacity exists.
    final continuityProviders = harnessFactory.probeContinuityProviders();
    await WorkflowMaterializer.materialize(
      dataDir: ctx.dataDir,
      sourceDir: ctx.resolvedAssets.workflowsDir,
      preferSourceTree: preferSourceTreeAssets,
      // A zero-server run is started from the checkout it operates on, so a
      // source tree beside it is a legitimate definition source; `serve` takes
      // only what its resolved assets name.
      discoverSourceTree: localFallbackDir != null,
    );
    final workflowRegistry = WorkflowRegistry(
      parser: WorkflowDefinitionParser(),
      validator: WorkflowDefinitionValidator(roleDefaults: workflowRoleDefaults),
      continuityProviders: continuityProviders,
    );
    await workflowRegistry.loadFromDirectory(
      WorkflowMaterializer.builtInDir(ctx.dataDir),
      source: WorkflowSource.materialized,
    );
    await workflowRegistry.loadFromDirectory(WorkflowMaterializer.customDir(ctx.dataDir));
    await workflowRegistry.loadFromDeprecatedLegacyDirectory(
      p.join(ctx.dataDir, 'workflows'),
      replacementDirectory: WorkflowMaterializer.customDir(ctx.dataDir),
    );
    for (final projectDef in config.projects.definitions.values) {
      await workflowRegistry.loadFromDirectory(p.join(configuredProjectDirectory(config, projectDef), 'workflows'));
    }
    return workflowRegistry;
  }

  Future<ThreadBindingLifecycleManager?> _wireThreadBinding(
    _WiringContext ctx,
    StorageWiring storage,
    WorkflowService workflowService,
    ChannelWiring channel,
  ) async {
    final threadBindingStore = channel.threadBindingStore;
    if (threadBindingStore == null) return null;

    final pruned = await reconcileThreadBindings(
      threadBindingStore,
      tasks: storage.taskService,
      workflows: workflowService,
    );
    if (pruned > 0) {
      _log.info('Pruned $pruned stale thread binding(s) during startup reconciliation');
    }

    final idleTimeoutMinutes = config.features.threadBinding.idleTimeoutMinutes;
    final lifecycleManager = ThreadBindingLifecycleManager(
      store: threadBindingStore,
      eventBus: ctx.eventBus,
      idleTimeout: Duration(minutes: idleTimeoutMinutes),
    );
    lifecycleManager.start();
    _log.info('ThreadBindingLifecycleManager started (idle timeout: ${idleTimeoutMinutes}m)');

    return lifecycleManager;
  }

  /// Delivers push-back feedback as a new turn on the session of the chat the task came from.
  ///
  /// The turn carries the origin channel as its provenance but no sender, because the review seam does not carry
  /// who pushed back: the shared-knowledge write gate then refuses it wherever admin senders are configured,
  /// rather than treating a channel session's turn as unattributed.
  ///
  /// The channels and turn manager are bound after this closure is installed.
  PushBackFeedbackDelivery _pushBackFeedbackDelivery(
    _WiringContext ctx,
    StorageWiring storage,
    ChannelWiring? Function() channelGetter,
  ) {
    return ({required String taskId, required RunOrigin origin, required String feedback}) async {
      final sessionKey = origin.chat!.sessionKey;
      final provenance = originProvenance(origin, includeSender: false)!;
      final channel = channelGetter();
      final ref = origin.admittingRow;
      final row = ref == null ? null : channel?.allowlistRows?.rowFor(ref);
      ChannelAgentBinding? binding;
      if (ref != null) {
        final key = SessionKey.parse(sessionKey);
        if (key.scope == 'dm' || key.scope == 'group') {
          // A stored origin can outlive its row or binding while its key still names the original agent.
          final agent = row?.agent ?? 'main';
          if (Uri.decodeComponent(key.agentId) != agent) {
            throw StateError('Channel session "$sessionKey" does not belong to agent "$agent".');
          }
          binding = channel?.bindingFor(row);
        }
      }
      final session = await getOrCreateChannelSession(storage.sessions, sessionKey, binding);
      final messages = [
        {'role': 'user', 'content': feedback},
      ];
      final turns = ctx.turnManagerGetter();
      if (binding != null) {
        final overrides = resolveChannelTurnOverrides(sessionKey: sessionKey, config: config, row: row);
        await binding.startTurn(
          turns,
          session.id,
          messages,
          source: 'push-back',
          provenance: provenance,
          model: overrides.model,
          effort: overrides.effort,
        );
        return;
      }
      await turns.startTurn(
        session.id,
        messages,
        source: 'push-back',
        isHumanInput: true,
        promptScope: PromptScope.primary,
        provenance: provenance,
      );
    };
  }

  Future<SchedulingWiring> _wireScheduling(
    _WiringContext ctx,
    StorageWiring storage,
    ChannelWiring channel,
    HarnessWiring harness,
    SecurityWiring security,
    CredentialHealthMonitor credentialHealth,
    config_tools.ConfigWriter configWriter,
  ) async {
    final scheduling = SchedulingWiring(
      config: config,
      eventBus: ctx.eventBus,
      storage: storage,
      channel: channel,
      security: security,
      sseBroadcast: harness.sseBroadcast!,
      memoryHandlers: harness.memoryHandlers,
      memoryHandlersByPrincipal: harness.memoryHandlersByPrincipal,
      credentialHealth: credentialHealth,
      messageRedactor: ctx.messageRedactor,
      behavior: harness.behavior,
      configNotifier: ctx.configNotifier,
      hasFilteredReader: () => harness.knowledgeReadAuthority?.hasFilteredReader ?? false,
    );
    await scheduling.wire(
      turns: ctx._serverTurns,
      contextMonitor: harness.contextMonitor,
      policyResolver: harness.policyResolver,
      configWriter: configWriter,
      projects: _project.projectService,
    );
    return scheduling;
  }

  Future<GroupSessionInitializer> _wireGroupSessionInit(
    _WiringContext ctx,
    StorageWiring storage,
    ChannelWiring channel,
  ) async {
    final groupSessionInit = GroupSessionInitializer(
      sessions: storage.sessions,
      eventBus: ctx.eventBus,
      channelConfigs: channel.channelGroupConfigs,
      displayNameResolver: (channelType, groupId) async {
        if (channelType != 'googlechat') return null;
        final googleChatChannel = channel.googleChatChannel;
        if (googleChatChannel == null) return null;
        final space = await googleChatChannel.restClient.getSpace(groupId);
        return space?.displayName;
      },
    );
    await groupSessionInit.initialize();
    return groupSessionInit;
  }

  /// Completes the assembly with a lifecycle-only workflow service.
  ///
  /// Persisted run state is mutable; nothing that could dispatch a step exists —
  /// no execution capacity, no task executor, no workflow CLI runner, and no
  /// turn seam, so an agent step refuses instead of spawning.
  Future<DartclawRuntime> completeLifecycleOnly() async {
    _requireBaseWired();
    final ctx = _ctx;
    // Neither the security nor the harness layer is composed: nothing a
    // lifecycle verb does needs them, and composing them runs ACP validation
    // subprocesses and touches the container runtime, so a `cancel` could fail
    // over a misconfiguration it has no use for.
    final task = await _wirePreServerTasks(ctx, _storage, _project);
    final workflowService = WorkflowService.lifecycleOnly(
      repository: _storage.workflowRunRepository,
      taskService: _storage.taskService,
      messageService: _storage.messages,
      eventBus: ctx.eventBus,
      kvService: _storage.kvService,
      dataDir: ctx.dataDir,
      options: WorkflowServiceOptions(
        roleDefaults: workflowRoleDefaultsFromConfig(config),
        approvalPolicyDefault: config.workflow.approvals,
      ),
    );
    final runtime = _assembleRuntime(
      ctx,
      (providerId) => _providerProbeEnvironment(ctx, providerId),
      null,
      _storage,
      null,
      null,
      null,
      null,
      task,
      _project,
      _workflowRegistry,
      workflowService,
      null,
      null,
      null,
      null,
      null,
      null,
      localRepositoryDir: localRepositoryDir,
    );
    _ownedStorage = null;
    return runtime;
  }

  Future<void> disposeBase() => _disposeOwnedBase();
  Future<void> _disposeOwnedBase() async {
    final storage = _ownedStorage;
    if (storage != null) {
      _ownedStorage = null;
      _baseWired = false;
      await _attemptBaseCleanup('project services', _project.dispose);
      await _attemptBaseCleanup('key-value service', storage.kvService.dispose);
      await _attemptBaseCleanup('storage', storage.dispose);
      await _attemptBaseCleanup('event bus', _ctx.eventBus.dispose);
    }
    await _ownedExecutionLease?.release();
    _ownedExecutionLease = null;
  }

  Future<void> _attemptBaseCleanup(String component, Future<void> Function() cleanup) async {
    try {
      await cleanup();
    } catch (error, stackTrace) {
      _log.warning('Failed to dispose partial runtime $component', error, stackTrace);
    }
  }

  /// Gates [providers] before execution capacity is provisioned, raising
  /// [WorkflowPreflightException] with the provider-named remediation on the
  /// first unauthenticated one.
  ///
  /// This is the same gate `WorkflowServiceOptions.providerAuthPreflight`
  /// installs inside the engine, run early enough that a logged-out referenced
  /// provider aborts before any step dispatches.
  Future<void> preflightProviderAuth(Set<String> providers) async {
    _requireBaseWired();
    final preflight = _resolveProviderAuthPreflight(_ctx);
    for (final provider in providers.map(ProviderIdentity.normalize).toSet()) {
      final target = resolveProviderTarget(config, provider);
      final result = await preflight.evaluate(
        provider: provider,
        executable: target.executable,
        providerOptions: target.options,
      );
      if (!result.authenticated) {
        throw WorkflowPreflightException(
          result.remediationMessage ?? 'Workflow provider "$provider" is not authenticated.',
        );
      }
    }
  }

  ProviderAuthPreflight _resolveProviderAuthPreflight(_WiringContext ctx) =>
      providerAuthPreflight ??
      CliProviderAuthPreflight(
        credentials: () => _credentialRegistry(ctx),
        environmentForProvider: (providerId) => _providerProbeEnvironment(ctx, providerId),
        credentialsDir: config.credentialsDir,
      );

  RestartService _buildRestartService(_WiringContext ctx, HarnessWiring harness) {
    return RestartService(
      turns: ctx._serverTurns,
      drainDeadline: const Duration(seconds: 30),
      exit: exitFn,
      broadcastSse: harness.sseBroadcast!.broadcast,
      writeRestartPending: writeRestartPending,
      dataDir: ctx.dataDir,
    );
  }
}
