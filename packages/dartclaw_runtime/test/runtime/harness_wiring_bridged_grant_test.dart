import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext, mcpStewardPrincipal;
import 'package:dartclaw_runtime/src/mcp/memory_tools.dart' show MemoryObserveTool;
import 'package:dartclaw_runtime/src/runtime/harness_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/security_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/workspace/workspace_service.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        ContainerAuthorityLease,
        ExecutionAdmission,
        ExecutionRequest,
        ExecutionSurface,
        GatewayPrincipal,
        GatewayRequest,
        McpBridgeSurface,
        McpProtocolHandler,
        containerArtifactsPath;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import '../container/gateway/gateway_test_support.dart' show RecordingMcpTool;
import 'fake_container_authority.dart';
import 'harness_wiring_fixture.dart';

Never _unexpectedExit(int code) {
  throw StateError('Unexpected exit($code) during harness wiring test');
}

const _memoryMcpTools = {'memory_apply', 'memory_observe', 'memory_search', 'memory_read'};

/// The tools this story registers on the guarded dispatch seam.
const _taskMcpTools = {'task_create', 'task_review', 'task_list', 'review_list', 'task_bind', 'task_unbind'};

/// The orchestration and content tools. A reviewed widening: they carry
/// canonical entries so the containerized lane reaches exactly what the host
/// lane of the same kind reaches, rather than losing capability to the default
/// posture.
const _orchestrationMcpTools = {
  'workflow_run',
  'workflow_list',
  'workflow_resume',
  'workflow_cancel',
  'workflow_request_changes',
  'workflow_status',
  'schedule_upsert',
  'schedule_list',
  'attach_media',
  'wiki_write',
};

/// The explicitly granted owner-knowledge read. It carries a canonical entry
/// for the same reason the orchestration tools do: an agent's configured
/// `context_research` grant would otherwise be unreachable in the default
/// container posture.
const _knowledgeMcpTools = {'context_research'};

/// The feedback reads: the review feedback listing and the improvement run's signals. Mapped like the task listings,
/// so a containerized lane reaches the same records.
const _feedbackMcpTools = {'feedback_list', 'improvement_signals'};

/// Own-MCP tools that are deliberately unreachable over the container bridge.
const _unbridgedOwnMcpTools = {
  'kg_add',
  'kg_query',
  'kg_timeline',
  'kg_invalidate',
  'kg_contradictions',
  'onboarding_complete',
  'mcp__acme__lookup',
};

/// A deployment whose container profiles are available without a container
/// runtime, recording the host-tool grant every authority is created with.
///
/// Authority acquisition is the only seam that sees the grant, and the real one
/// needs Docker, so the grants are read here instead.
class _GrantRecordingSecurityWiring extends SecurityWiring {
  new({
    required super.config,
    required super.dataDir,
    required super.localRepositoryDir,
    required super.eventBus,
    required super.exitFn,
    required super.auditLogger,
  }) : super(providerProbeEnvironment: (_) => throw UnimplementedError('this test classifies no content'));

  final grants =
      <
        ({
          String sessionId,
          String? taskId,
          Set<String> allowedMcpTools,
          String? artifactsDir,
          String? workspaceDir,
          String? executionDir,
          bool useOwnerWorkspace,
        })
      >[];
  final leases = <FakeContainerAuthorityLease>[];

  @override
  Set<String> get availableContainerProfiles => const {'workspace', 'restricted'};

  @override
  Future<ContainerAuthorityLease> acquireContainerAuthority(
    GatewayPrincipal principal, {
    Set<String> allowedMcpTools = const {},
    String? artifactsDir,
    String? workspaceDir,
    String? executionDir,
    bool useOwnerWorkspace = true,
    bool volatileGeneratedState = false,
  }) async {
    grants.add((
      sessionId: principal.sessionId,
      taskId: principal.taskId,
      allowedMcpTools: allowedMcpTools,
      artifactsDir: artifactsDir,
      workspaceDir: workspaceDir,
      executionDir: executionDir,
      useOwnerWorkspace: useOwnerWorkspace,
    ));
    final lease = FakeContainerAuthorityLease(
      mcpBridgeUrl: 'http://127.0.0.1:8081/mcp',
      pathMapping: const {
        '/host/artifacts': containerArtifactsPath,
        '/host/artifacts/report.md': '$containerArtifactsPath/report.md',
      },
    );
    leases.add(lease);
    return lease;
  }
}

void main() {
  late Directory tempDir;
  late DartclawConfig config;
  late EventBus eventBus;
  late List<HarnessFactoryConfig> recordedConfigs;
  StorageWiring? storage;
  _GrantRecordingSecurityWiring? security;
  HarnessWiring? harnessWiring;

  const braveSearch = SearchConfig(providers: {'brave': SearchProviderEntry(enabled: true, apiKey: 'brave-key')});

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_bridged_grant_');
    config = DartclawConfig(
      server: ServerConfig(dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      agent: const AgentConfig(provider: 'claude'),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 2)},
      ),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      gateway: const GatewayConfig(authMode: 'none'),
      search: braveSearch,
    );
    await writeWorkspacePromptFiles(config.workspaceDir);
    eventBus = EventBus();
    recordedConfigs = <HarnessFactoryConfig>[];
  });

  tearDown(() async {
    await harnessWiring?.executions.dispose();
    await security?.dispose();
    await storage?.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  late List<TurnContextHarness> createdHarnesses;

  HarnessFactory fakeFactory() {
    createdHarnesses = [];
    final factory = HarnessFactory();
    factory.register('claude', (factoryConfig) {
      recordedConfigs.add(factoryConfig);
      final harness = TurnContextHarness();
      createdHarnesses.add(harness);
      return harness;
    });
    return factory;
  }

  Future<List<LogRecord>> wireAll() async {
    storage = await wireTestStorage(config: config, eventBus: eventBus, exitFn: _unexpectedExit);
    security = _GrantRecordingSecurityWiring(
      // The subclass stands in for wired containers, so the real runtime probe
      // and bridge delivery (which need Docker and a built `build/bridge`) are
      // skipped by wiring it disabled; placement still reads [config].
      config: config.copyWith(container: const ContainerConfig.disabled()),
      dataDir: tempDir.path,
      localRepositoryDir: tempDir.path,
      eventBus: eventBus,
      exitFn: _unexpectedExit,
      auditLogger: GuardAuditLogger(dataDir: tempDir.path),
    );
    final records = <LogRecord>[];
    final subscription = Logger('HarnessWiring').onRecord.listen(records.add);
    try {
      await security!.wire(agentDefs: config.agent.definitions);
      harnessWiring = HarnessWiring(
        config: config,
        dataDir: tempDir.path,
        runtimeCwd: tempDir.path,
        port: 3333,
        harnessFactory: fakeFactory(),
        exitFn: _unexpectedExit,
        storage: storage!,
        security: security!,
        messageRedactor: MessageRedactor(),
        eventBus: eventBus,
      );
      await harnessWiring!.wire(
        turnManagerGetter: () => throw UnimplementedError('serverRefGetter should not be called'),
      );
      return records;
    } finally {
      await subscription.cancel();
    }
  }

  test('composed model guidance keeps routine capture private and requires deliberate publication intent', () async {
    await wireAll();

    final prompt = recordedConfigs.first.harnessConfig.appendSystemPrompt!;
    expect(prompt, contains('Capture routine observations and preferences in personal memory'));
    expect(prompt, contains('Use wiki_write or kg_add only when the user deliberately asks to share or publish'));
    expect(prompt, contains('If publication intent is ambiguous, ask which audience they intend'));
    expect(prompt, contains('Temporary conversations cannot write personal memory or shared durable knowledge'));
  });

  test('temporary conversations cannot reach personal-memory writes', () async {
    await wireAll();
    final temporary = await storage!.sessions.createSession(retention: ConversationRetention.process);
    final observe = harnessWiring!.semanticMcpTools.whereType<MemoryObserveTool>().single;
    final before = File('${config.workspaceDir}/MEMORY.md').readAsBytesSync();

    await expectLater(
      observe.callWithContext(
        {'text': 'temporary durable marker', 'role': 'observation'},
        McpCallerContext(
          authorityId: mcpStewardPrincipal,
          sourceEvent: 'turn:temporary-turn',
          sessionId: temporary.id,
          agentId: 'main',
        ),
      ),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('cannot write memory'))),
    );
    expect(File('${config.workspaceDir}/MEMORY.md').readAsBytesSync(), before);
  });

  test('a restricted task in a container is granted the host tools its own policy allows', () async {
    await wireAll();

    final lease = await harnessWiring!.executions.acquire(
      ExecutionRequest(
        surface: ExecutionSurface.task,
        providerId: 'claude',
        policy: const ExecutionPolicy.container('restricted'),
        sessionId: 'restricted-session',
        admission: ExecutionAdmission.failFast,
        taskId: 'restricted-task',
        allowedTools: const ['web_search', 'web_fetch'],
      ),
    );
    addTearDown(() async => lease?.release());

    final grant = security!.grants.singleWhere((entry) => entry.taskId == 'restricted-task');
    expect(grant.allowedMcpTools, {
      'web_search',
      'web_fetch',
    }, reason: 'background work carries no agent definition, so its own tool policy is what authorizes host tools');
  });

  test('an unsupported empty policy releases its container authority before provider startup', () async {
    await wireAll();

    await expectLater(
      harnessWiring!.executions.acquire(
        const ExecutionRequest(
          surface: ExecutionSurface.logicalAgent,
          providerId: 'claude',
          policy: ExecutionPolicy.container('restricted'),
          sessionId: 'container-judge',
          admission: ExecutionAdmission.failFast,
          allowedTools: [],
        ),
      ),
      throwsA(isA<UnsupportedHarnessCapabilityException>()),
    );

    expect(security!.leases, hasLength(1));
    expect(security!.leases.single.released, isTrue);
    expect(harnessWiring!.executions.snapshot.providers['claude']!.active, 0);
    expect(harnessWiring!.executions.snapshot.providers['claude']!.queued, 0);
  });

  test('S03 container workflow worker mounts artifacts and translates its spawn paths', () async {
    await wireAll();

    final lease = await harnessWiring!.executions.acquire(
      const ExecutionRequest(
        surface: ExecutionSurface.workflow,
        providerId: 'claude',
        policy: ExecutionPolicy.container('restricted'),
        sessionId: 'workflow-container',
        taskId: 'workflow-task',
        artifactsDir: '/host/artifacts',
        spawnEnvironment: {
          'DARTCLAW_STEP_ARTIFACTS_DIR': '/host/artifacts',
          'ANDTHEN_REPORT_PATH': '/host/artifacts/report.md',
          'ANTHROPIC_API_KEY': '/host/unmounted',
          'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '0',
        },
      ),
    );
    addTearDown(() async => lease?.release());

    final grant = security!.grants.singleWhere((entry) => entry.taskId == 'workflow-task');
    expect(grant.artifactsDir, '/host/artifacts');
    final environment = recordedConfigs.last.environment;
    expect(recordedConfigs.last.containerEnvironment, {
      'DARTCLAW_STEP_ARTIFACTS_DIR': containerArtifactsPath,
      'ANDTHEN_REPORT_PATH': '$containerArtifactsPath/report.md',
    });
    expect(environment['ANTHROPIC_API_KEY'], 'anthropic-key');
    expect(environment['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC'], '1');
    expect(environment['DARTCLAW_STEP_ARTIFACTS_DIR'], containerArtifactsPath);
    expect(environment['ANDTHEN_REPORT_PATH'], '$containerArtifactsPath/report.md');
  });

  test('S03 container workflow worker refuses an unmounted absolute spawn path', () async {
    await wireAll();

    await expectLater(
      harnessWiring!.executions.acquire(
        const ExecutionRequest(
          surface: ExecutionSurface.workflow,
          providerId: 'claude',
          policy: ExecutionPolicy.container('restricted'),
          sessionId: 'workflow-unmounted',
          taskId: 'workflow-unmounted-task',
          artifactsDir: '/host/artifacts',
          spawnEnvironment: {'OPERATOR_REPORT_DIR': '/host/unmounted'},
        ),
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(contains('OPERATOR_REPORT_DIR'), contains('/host/unmounted'), contains('not mounted')),
        ),
      ),
    );
  });

  test('a task with no tool policy is granted nothing, and the capability loss is named', () async {
    final records = <LogRecord>[];
    final subscription = Logger('HarnessWiring').onRecord.listen(records.add);
    addTearDown(subscription.cancel);
    await wireAll();

    final lease = await harnessWiring!.executions.acquire(
      ExecutionRequest(
        surface: ExecutionSurface.task,
        providerId: 'claude',
        policy: const ExecutionPolicy.container('restricted'),
        sessionId: 'plain-session',
        admission: ExecutionAdmission.failFast,
        taskId: 'plain-task',
      ),
    );
    addTearDown(() async => lease?.release());

    expect(security!.grants.singleWhere((entry) => entry.taskId == 'plain-task').allowedMcpTools, isEmpty);
    expect(
      records.map((record) => record.message),
      contains(allOf(contains('no host MCP tools'), contains('restricted'), contains('allowed_tools'))),
      reason: 'silent capability loss is the failure mode this diagnostic exists for',
    );
  });

  test('trusted turn context: the primary container authority is bound to the harness created after it', () async {
    config = config.copyWith(
      agent: const AgentConfig(provider: 'claude', execution: ExecutionMode.container),
    );
    await wireAll();
    final authority = security!.leases.single;
    final turn = TurnProvenance.channel(
      channelType: ChannelType.googlechat,
      recipientId: 'spaces/AAA',
      sessionKey: 'session-key',
      senderId: 'users/alice',
    );

    expect(authority.activeTurn, isNotNull, reason: 'the harness only exists after its authority was acquired');
    expect(authority.activeTurn!(), isNull);
    createdHarnesses.single.setTurnContext(
      HarnessTurnContext(sessionId: 's', turnId: 't', source: 'channel', agentName: 'main', provenance: turn),
    );
    expect(authority.activeTurn!()?.provenance, turn);
    const webTurn = HarnessTurnContext(sessionId: 's', turnId: 'web-t', source: 'web', agentName: 'main');
    createdHarnesses.single.setTurnContext(webTurn);
    expect(authority.activeTurn!(), same(webTurn));
    createdHarnesses.single.setTurnContext(null);
    expect(authority.activeTurn!(), isNull);
    expect(
      recordedConfigs.single.harnessConfig.mcpGatewayToken,
      isNull,
      reason: 'a containerized harness identifies itself by its bridge pipe, not by a bearer',
    );
  });

  test('trusted turn context: a container worker authority resolves its own harness turn, per turn', () async {
    await wireAll();
    final lease = await harnessWiring!.executions.acquire(
      ExecutionRequest(
        surface: ExecutionSurface.logicalAgent,
        providerId: 'claude',
        policy: const ExecutionPolicy.container('workspace'),
        sessionId: 'agent-session',
        admission: ExecutionAdmission.failFast,
        logicalAgentId: 'search',
      ),
    );
    addTearDown(() async => lease?.release());
    final authority = security!.leases.single;
    final worker = createdHarnesses.last;
    TurnProvenance turnFrom(String sender) => TurnProvenance.channel(
      channelType: ChannelType.googlechat,
      recipientId: 'spaces/AAA',
      sessionKey: 'shared-session',
      senderId: sender,
    );

    final seen = <String?>[];
    for (final sender in ['users/alice', 'users/bob']) {
      worker.setTurnContext(
        HarnessTurnContext(
          sessionId: 'agent-session',
          turnId: sender,
          source: 'channel',
          agentName: 'search',
          provenance: turnFrom(sender),
        ),
      );
      seen.add(authority.activeTurn!()?.provenance?.senderId);
      worker.setTurnContext(null);
    }
    seen.add(authority.activeTurn!()?.provenance?.senderId);

    expect(seen, ['users/alice', 'users/bob', null]);
  });

  test('a containerized primary keeps the deployment capability tools but not session spawning', () async {
    config = config.copyWith(
      agent: const AgentConfig(provider: 'claude', execution: ExecutionMode.container),
    );

    await wireAll();

    final grant = security!.grants.singleWhere((entry) => entry.sessionId == 'primary');
    expect(grant.allowedMcpTools, {
      'web_search',
      'web_fetch',
      ..._memoryMcpTools,
      ..._taskMcpTools,
      ..._orchestrationMcpTools,
      ..._knowledgeMcpTools,
      ..._feedbackMcpTools,
    });
    expect(
      grant.allowedMcpTools,
      isNot(anyOf(contains('sessions_spawn'), contains('sessions_send'))),
      reason: 'orchestrating other executions is not a capability a container keeps',
    );
    expect(
      recordedConfigs.first.harnessConfig.disallowedTools,
      containsAll(['WebFetch', 'WebSearch']),
      reason: 'the bridged tools replace the native ones',
    );
  });

  test('a provider-native-spelled global deny still subtracts from the primary bridged grant', () async {
    config = config.copyWith(
      agent: const AgentConfig(
        provider: 'claude',
        execution: ExecutionMode.container,
        // `WebSearch` is the spelling the harness --disallowedTools flag needs;
        // the grant is derived from canonical names, so it must normalize before
        // subtracting or the operator's deny silently does nothing.
        disallowedTools: ['WebSearch'],
      ),
    );

    await wireAll();

    final grant = security!.grants.singleWhere((entry) => entry.sessionId == 'primary');
    expect(grant.allowedMcpTools, {
      'web_fetch',
      ..._memoryMcpTools,
      ..._taskMcpTools,
      ..._orchestrationMcpTools,
      ..._knowledgeMcpTools,
      ..._feedbackMcpTools,
    }, reason: 'a native-spelled global deny of WebSearch must remove the canonical web_search grant');
  });

  test('a provider-native-spelled task allow-list still grants the canonical bridged tool', () async {
    await wireAll();

    final lease = await harnessWiring!.executions.acquire(
      ExecutionRequest(
        surface: ExecutionSurface.task,
        providerId: 'claude',
        policy: const ExecutionPolicy.container('restricted'),
        sessionId: 'native-allow-session',
        admission: ExecutionAdmission.failFast,
        taskId: 'native-allow-task',
        // Provider-native spelling; the host guard chain normalizes it, so the
        // bridged grant must too or the allow-list collapses to an empty grant.
        allowedTools: const ['WebFetch'],
      ),
    );
    addTearDown(() async => lease?.release());

    expect(security!.grants.singleWhere((entry) => entry.taskId == 'native-allow-task').allowedMcpTools, {
      'web_fetch',
    }, reason: 'a native-spelled allow of WebFetch must resolve to the canonical web_fetch grant, not nothing');
  });

  test('a containerized primary granted no bridged search still loses its native search', () async {
    config = config.copyWith(
      agent: const AgentConfig(provider: 'claude', execution: ExecutionMode.container),
      search: const SearchConfig(),
    );

    await wireAll();

    final grant = security!.grants.singleWhere((entry) => entry.sessionId == 'primary');
    expect(grant.allowedMcpTools, {
      'web_fetch',
      ..._memoryMcpTools,
      ..._taskMcpTools,
      ..._orchestrationMcpTools,
      ..._knowledgeMcpTools,
      ..._feedbackMcpTools,
    });
    expect(
      recordedConfigs.first.harnessConfig.disallowedTools,
      containsAll(['WebFetch', 'WebSearch']),
      reason:
          'the native tools run at the provider, so the host gateway refuses them from any container profile — '
          'keeping one only moves the failure to the agent first calling it',
    );
  });

  test('an ordinary workspace-container task never declares the tools the gateway refuses', () async {
    final records = <LogRecord>[];
    final subscription = Logger('HarnessWiring').onRecord.listen(records.add);
    addTearDown(subscription.cancel);
    await wireAll();

    final lease = await harnessWiring!.executions.acquire(
      ExecutionRequest(
        surface: ExecutionSurface.task,
        providerId: 'claude',
        policy: const ExecutionPolicy.container('workspace'),
        sessionId: 'workspace-session',
        admission: ExecutionAdmission.failFast,
        taskId: 'workspace-task',
      ),
    );
    addTearDown(() async => lease?.release());

    final workerConfig = recordedConfigs.last;
    expect(workerConfig.containerManager, isNotNull);
    expect(
      workerConfig.harnessConfig.disallowedTools,
      containsAll(['WebFetch', 'WebSearch']),
      reason:
          'the harness layer must not enable what the gateway 403s — otherwise every default containerized turn '
          'fails on its first provider request',
    );
    expect(
      records.map((record) => record.message),
      isNot(contains(contains('no host MCP tools'))),
      reason: 'a workspace-profile task with no tool policy is the intended default, not a capability loss to warn on',
    );
  });

  test('a configured agent authority receives only its pinned workspace and admitted execution directory', () async {
    final workspace = Directory('${tempDir.path}/agents/search/workspace');
    final project = Directory('${tempDir.path}/authorized-project')..createSync();
    await WorkspaceService(dataDir: tempDir.path)
        .prepareManagedAgents([AgentWorkspace.pinned(agentId: 'search', directory: workspace.path)]);
    await writeWorkspacePromptFiles(workspace.path);
    config = config.copyWith(
      agent: AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(
            id: 'search',
            description: 'Search',
            prompt: 'Search',
            workspace: AgentWorkspace(agentId: 'search', directory: workspace.path),
          ),
        ],
      ),
    );
    await wireAll();

    final lease = await harnessWiring!.executions.acquire(
      ExecutionRequest(
        surface: ExecutionSurface.logicalAgent,
        providerId: 'claude',
        policy: const ExecutionPolicy.container('workspace'),
        sessionId: 'configured-agent-session',
        admission: ExecutionAdmission.failFast,
        logicalAgentId: 'search',
        workspace: AgentWorkspace(agentId: 'search', directory: workspace.path),
        directory: project.path,
      ),
    );
    addTearDown(() async => lease?.release());

    final authority = security!.grants.singleWhere((entry) => entry.sessionId == 'configured-agent-session');
    expect(authority.workspaceDir, workspace.path);
    expect(authority.executionDir, project.path);
    expect(authority.useOwnerWorkspace, isFalse);
  });

  test('an agent allowed a tool this deployment cannot serve is reported at startup, not at its first turn', () async {
    config = config.copyWith(
      search: const SearchConfig(),
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(
            id: 'search',
            description: 'Search',
            prompt: 'Search',
            allowedTools: {'web_search', 'web_fetch'},
          ),
        ],
      ),
    );

    final records = await wireAll();

    expect(
      records.map((record) => record.message),
      contains(
        allOf(
          contains('Agent "search"'),
          contains('web_search'),
          contains('registers no such tool'),
          contains('search.providers'),
        ),
      ),
    );

    final lease = await harnessWiring!.executions.acquire(
      ExecutionRequest(
        surface: ExecutionSurface.logicalAgent,
        providerId: 'claude',
        policy: const ExecutionPolicy.container('restricted'),
        sessionId: 'agent-session',
        admission: ExecutionAdmission.failFast,
        logicalAgentId: 'search',
      ),
    );
    addTearDown(() async => lease?.release());

    expect(security!.grants.singleWhere((entry) => entry.sessionId == 'agent-session').allowedMcpTools, {
      'web_fetch',
    }, reason: 'an unservable canonical is dropped rather than granted against nothing');
  });

  group('a step allowed shell, file tools and an unservable web_search', () {
    const stepTools = ['shell', 'file_read', 'file_write', 'file_edit', 'web_search'];

    Future<List<String>> warningsFor(ExecutionPolicy policy) async {
      config = config.copyWith(search: const SearchConfig());
      final records = <LogRecord>[];
      final subscription = Logger('HarnessWiring').onRecord.listen(records.add);
      addTearDown(subscription.cancel);
      await wireAll();

      final lease = await harnessWiring!.executions.acquire(
        ExecutionRequest(
          surface: ExecutionSurface.workflow,
          providerId: 'claude',
          policy: policy,
          sessionId: 'step-session',
          admission: ExecutionAdmission.failFast,
          taskId: 'step-task',
          allowedTools: stepTools,
        ),
      );
      addTearDown(() async => lease?.release());
      // The built-in `search` agent is reported at startup under its own name.
      return [
        for (final record in records)
          if (!record.message.startsWith('Agent "search"')) record.message,
      ];
    }

    test('on the host is told nothing about containers', () async {
      final warnings = await warningsFor(const ExecutionPolicy.host());

      expect(warnings, isNot(contains(contains('registers no such tool'))));
      expect(warnings, isNot(contains(contains('no host MCP tools'))));
    });

    test('in a container is told only about the tool the host would have served', () async {
      final warnings = await warningsFor(const ExecutionPolicy.container('workspace'));

      final unservable = warnings.where((message) => message.contains('registers no such tool')).toList();
      expect(unservable, [contains('"web_search"')]);
    });

    test('in a container is not told it reaches no host tools when it asked for none', () async {
      config = config.copyWith(search: const SearchConfig());
      final records = <LogRecord>[];
      final subscription = Logger('HarnessWiring').onRecord.listen(records.add);
      addTearDown(subscription.cancel);
      await wireAll();

      final lease = await harnessWiring!.executions.acquire(
        const ExecutionRequest(
          surface: ExecutionSurface.workflow,
          providerId: 'claude',
          policy: ExecutionPolicy.container('workspace'),
          sessionId: 'native-only-session',
          admission: ExecutionAdmission.failFast,
          taskId: 'native-only-task',
          allowedTools: ['shell', 'file_read'],
        ),
      );
      addTearDown(() async => lease?.release());

      expect(records.map((record) => record.message), isNot(contains(contains('no host MCP tools'))));
    });
  });

  group('the container bridge reaches the mapped tools, at parity with the host', () {
    /// Drives the real bridge policy over [grant] and returns the tools it served.
    Future<Set<String>> servedOverBridge(Set<String> grant, {required Map<String, CanonicalTool> canonicals}) async {
      final called = <String>[];
      final registry = McpProtocolHandler(toolCanonicals: canonicals);
      for (final name in {
        ..._taskMcpTools,
        ..._orchestrationMcpTools,
        ..._memoryMcpTools,
        ..._knowledgeMcpTools,
        ..._feedbackMcpTools,
        ..._unbridgedOwnMcpTools,
        'web_fetch',
      }) {
        registry.registerTool(RecordingMcpTool(name, called));
      }
      final surface = McpBridgeSurface(
        handler: () => registry,
        principal: GatewayPrincipal(
          sessionId: 'primary',
          providerId: 'claude',
          policy: const ExecutionPolicy.container('workspace'),
          sourceSessionId: 'primary',
        ),
        allowedCanonicalTools: grant,
      );
      for (final name in {
        ..._taskMcpTools,
        ..._orchestrationMcpTools,
        ..._knowledgeMcpTools,
        ..._feedbackMcpTools,
        ..._unbridgedOwnMcpTools,
      }) {
        await surface.handle(
          GatewayRequest(
            principal: GatewayPrincipal(
              sessionId: 'primary',
              providerId: 'claude',
              policy: const ExecutionPolicy.container('workspace'),
              sourceSessionId: 'primary',
            ),
            method: 'POST',
            path: '/mcp',
            headers: const {},
            body: Stream.value(
              utf8.encode(
                jsonEncode({
                  'jsonrpc': '2.0',
                  'id': 1,
                  'method': 'tools/call',
                  'params': {'name': name, 'arguments': const <String, Object?>{}},
                }),
              ),
            ),
          ),
        );
      }
      return called.toSet();
    }

    test('a containerized primary is granted the whole host set, and serves every one', () async {
      config = config.copyWith(
        agent: const AgentConfig(provider: 'claude', execution: ExecutionMode.container),
      );

      await wireAll();

      final grant = security!.grants.singleWhere((entry) => entry.sessionId == 'primary');
      expect(grant.allowedMcpTools, {
        'web_search',
        'web_fetch',
        ..._memoryMcpTools,
        ..._taskMcpTools,
        ..._orchestrationMcpTools,
        ..._knowledgeMcpTools,
        ..._feedbackMcpTools,
      });
      expect(
        grant.allowedMcpTools,
        isNot(anyOf(contains('sessions_spawn'), contains('sessions_send'))),
        reason: 'the deliberate session-spawning exclusion is unchanged by the widening',
      );

      final served = await servedOverBridge(grant.allowedMcpTools, canonicals: harnessWiring!.ownMcpToolCanonicals);
      expect(served, {
        ..._taskMcpTools,
        ..._orchestrationMcpTools,
        ..._knowledgeMcpTools,
        ..._feedbackMcpTools,
      }, reason: 'the dispatch-time re-check must serve exactly what it granted');
    });

    test('container.enabled alone grants the same set, with no execution mode written', () async {
      // Nothing selects container execution; enabling containers places the
      // primary there. That must cost it none of the tools it reaches on the host.
      config = config.copyWith(container: const ContainerConfig(enabled: true));

      await wireAll();

      expect(
        config.agent.execution,
        isNull,
        reason: 'container.enabled, not an execution selection, placed this agent',
      );
      final grant = security!.grants.singleWhere((entry) => entry.sessionId == 'primary');
      expect(grant.allowedMcpTools, {
        'web_search',
        'web_fetch',
        ..._memoryMcpTools,
        ..._taskMcpTools,
        ..._orchestrationMcpTools,
        ..._knowledgeMcpTools,
        ..._feedbackMcpTools,
      });
      expect(grant.allowedMcpTools, isNot(anyOf(contains('sessions_spawn'), contains('sessions_send'))));
      expect(grant.allowedMcpTools.intersection(_unbridgedOwnMcpTools), isEmpty);
    });

    test('no lane that is capability-free today gains a mapped tool', () async {
      await wireAll();

      final containerizedTask = await harnessWiring!.executions.acquire(
        ExecutionRequest(
          surface: ExecutionSurface.task,
          providerId: 'claude',
          policy: const ExecutionPolicy.container('workspace'),
          sessionId: 'no-policy-session',
          admission: ExecutionAdmission.failFast,
          taskId: 'no-policy-task',
        ),
      );
      addTearDown(() async => containerizedTask?.release());
      final mcpCallOnlyTask = await harnessWiring!.executions.acquire(
        ExecutionRequest(
          surface: ExecutionSurface.task,
          providerId: 'claude',
          policy: const ExecutionPolicy.container('workspace'),
          sessionId: 'mcp-call-session',
          admission: ExecutionAdmission.failFast,
          taskId: 'mcp-call-task',
          allowedTools: const ['mcp_call'],
        ),
      );
      addTearDown(() async => mcpCallOnlyTask?.release());

      final lanes = {
        'no tool policy': security!.grants.singleWhere((entry) => entry.taskId == 'no-policy-task').allowedMcpTools,
        'mcp_call only': security!.grants.singleWhere((entry) => entry.taskId == 'mcp-call-task').allowedMcpTools,
        'workflow step allowing only mcp_call': harnessWiring!.workflowBridgedMcpTools(const ['mcp_call']),
      };

      for (final MapEntry(key: lane, value: granted) in lanes.entries) {
        expect(
          granted.intersection({
            ..._taskMcpTools,
            ..._orchestrationMcpTools,
            ..._knowledgeMcpTools,
            ..._feedbackMcpTools,
          }),
          isEmpty,
          reason: '$lane is capability-free today and must stay so — mcp_call grants no mapped tool',
        );
      }
    });

    test('nothing outside the mapped tools becomes reachable over the bridge', () async {
      config = config.copyWith(
        agent: const AgentConfig(provider: 'claude', execution: ExecutionMode.container),
      );

      await wireAll();

      final grant = security!.grants.singleWhere((entry) => entry.sessionId == 'primary');
      final served = await servedOverBridge(grant.allowedMcpTools, canonicals: harnessWiring!.ownMcpToolCanonicals);

      expect(
        served.intersection(_unbridgedOwnMcpTools),
        isEmpty,
        reason: 'kg_*, onboarding_complete and outbound adapters have no canonical entry',
      );
      expect(harnessWiring!.ownMcpToolCanonicals.keys.toSet(), {
        'sessions_spawn',
        'sessions_send',
        'web_fetch',
        'brave_search',
        ..._memoryMcpTools,
        ..._taskMcpTools,
        ..._orchestrationMcpTools,
        ..._knowledgeMcpTools,
        ..._feedbackMcpTools,
      }, reason: 'the servable map holds exactly the mapped tools, and nothing else becomes bridgeable');
    });

    test('a bound agent reaches the run-control tools only through its own allowed tools', () async {
      const controlTools = {'workflow_resume', 'workflow_cancel', 'workflow_request_changes', 'workflow_status'};
      config = config.copyWith(
        agent: const AgentConfig(
          provider: 'claude',
          definitions: [
            AgentDefinition(
              id: 'operator',
              description: 'Operator',
              prompt: 'Operate',
              allowedTools: {'workflow_resume', 'workflow_status'},
            ),
            AgentDefinition(
              id: 'starter',
              description: 'Starter',
              prompt: 'Start runs',
              allowedTools: {'workflow_run'},
            ),
          ],
        ),
      );

      await wireAll();

      for (final id in ['operator', 'starter']) {
        final lease = await harnessWiring!.executions.acquire(
          ExecutionRequest(
            surface: ExecutionSurface.logicalAgent,
            providerId: 'claude',
            policy: const ExecutionPolicy.container('workspace'),
            sessionId: '$id-session',
            admission: ExecutionAdmission.failFast,
            logicalAgentId: id,
          ),
        );
        addTearDown(() async => lease?.release());
      }

      Future<Set<String>> reachable(String id) async {
        final grant = security!.grants.singleWhere((entry) => entry.sessionId == '$id-session').allowedMcpTools;
        final served = await servedOverBridge(grant, canonicals: harnessWiring!.ownMcpToolCanonicals);
        return served.intersection(controlTools);
      }

      expect(await reachable('operator'), {'workflow_resume', 'workflow_status'});
      expect(await reachable('starter'), isEmpty);
    });

    test('an agent granted context_research reaches it over the bridge', () async {
      config = config.copyWith(
        agent: const AgentConfig(
          provider: 'claude',
          definitions: [
            AgentDefinition(
              id: 'researcher',
              description: 'Researcher',
              prompt: 'Research',
              allowedTools: {'context_research', 'memory_search'},
            ),
          ],
        ),
      );

      await wireAll();

      final lease = await harnessWiring!.executions.acquire(
        ExecutionRequest(
          surface: ExecutionSurface.logicalAgent,
          providerId: 'claude',
          policy: const ExecutionPolicy.container('workspace'),
          sessionId: 'researcher-session',
          admission: ExecutionAdmission.failFast,
          logicalAgentId: 'researcher',
        ),
      );
      addTearDown(() async => lease?.release());

      final grant = security!.grants.singleWhere((entry) => entry.sessionId == 'researcher-session');
      expect(grant.allowedMcpTools, {'context_research', 'memory_search'});
      expect(
        await servedOverBridge(grant.allowedMcpTools, canonicals: harnessWiring!.ownMcpToolCanonicals),
        contains('context_research'),
        reason: 'the owner-knowledge read is unreachable from a container unless both halves admit it',
      );
    });
  });

  test('the workflow one-shot grant resolver subtracts the deployment-wide deny', () async {
    config = config.copyWith(
      agent: const AgentConfig(provider: 'claude', disallowedTools: ['web_fetch']),
    );

    await wireAll();

    expect(harnessWiring!.workflowBridgedMcpTools(const ['web_fetch', 'web_search']), {
      'web_search',
    }, reason: 'agent.disallowed_tools must bound a containerized workflow step — pre-fix it subtracted nothing');
  });

  test('the workflow one-shot grant resolver normalizes a native-spelled deny before subtracting', () async {
    config = config.copyWith(
      agent: const AgentConfig(provider: 'claude', disallowedTools: ['WebFetch']),
    );

    await wireAll();

    expect(harnessWiring!.workflowBridgedMcpTools(const ['web_fetch', 'web_search']), {
      'web_search',
    }, reason: 'a native-spelled global deny of WebFetch must remove the canonical web_fetch grant');
  });

  test('the no-tools policy grants no bridged MCP tool, even with an explicit tool beside it', () async {
    await wireAll();

    expect(harnessWiring!.workflowBridgedMcpTools(const [TaskToolFilterGuard.noToolsPolicy]), isEmpty);
    expect(harnessWiring!.workflowBridgedMcpTools(const [TaskToolFilterGuard.noToolsPolicy, 'memory_search']), isEmpty);
  });

  test('the workflow one-shot grant resolver drops an unservable grant so no MCP bridge is falsely declared', () async {
    // No search providers configured, so web_search is unservable. Pre-fix the
    // workflow site intersected nothing, silently declaring an MCP bridge that
    // denies everything.
    config = config.copyWith(search: const SearchConfig());

    await wireAll();

    expect(
      harnessWiring!.workflowBridgedMcpTools(const ['web_search']),
      isEmpty,
      reason: 'an unservable canonical must not become a grant (empty grant → hasMcpBridge false)',
    );
  });
}
