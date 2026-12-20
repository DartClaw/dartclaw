import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_acp/dartclaw_acp.dart';
import 'package:dartclaw_runtime/src/runtime/harness_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/security_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show DartclawServer, ExecutionAdmission, ExecutionRequest, ExecutionSurface, WorkerCreationException;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show ProviderProbeEnvironment;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../acp_section_fixture.dart';

import 'package:dartclaw_runtime/src/server.dart' show ServerCoreDeps, ServerTurnDeps;
import 'package:dartclaw_runtime/src/server_composition.dart';

import 'harness_wiring_fixture.dart';

Never _unexpectedExit(int code) {
  throw StateError('Unexpected exit($code) during harness wiring test');
}

/// Polls [read] until [isReady] holds, then returns that value.
///
/// Harness construction is asynchronous, so a fixed delay can lose the race
/// under parallel test load.
Future<T> _pollFor<T>(T Function() read, bool Function(T) isReady) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  var value = read();
  while (!isReady(value) && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    value = read();
  }
  return value;
}

void main() {
  late Directory tempDir;
  late DartclawConfig config;
  late EventBus eventBus;
  late List<HarnessFactoryConfig> recordedConfigs;
  late List<FakeAgentHarness> createdHarnesses;
  StorageWiring? storage;
  SecurityWiring? security;
  HarnessWiring? harnessWiring;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_harness_wiring_');
    config = DartclawConfig(
      server: ServerConfig(dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      agent: const AgentConfig(provider: 'claude'),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      gateway: const GatewayConfig(authMode: 'none'),
    );

    await writeWorkspacePromptFiles(config.workspaceDir);

    eventBus = EventBus();
    recordedConfigs = <HarnessFactoryConfig>[];
    createdHarnesses = <FakeAgentHarness>[];
  });

  tearDown(() async {
    await harnessWiring?.executions.dispose();
    await security?.dispose();
    await storage?.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<void> wireStorageAndSecurity({
    Future<ProviderProbeEnvironment> Function(String providerId)? providerProbeEnvironment,
  }) async {
    storage = await wireTestStorage(config: config, eventBus: eventBus, exitFn: _unexpectedExit);
    security = await wireTestSecurity(
      config: config,
      dataDir: tempDir.path,
      eventBus: eventBus,
      exitFn: _unexpectedExit,
      providerProbeEnvironment: providerProbeEnvironment,
    );
  }

  ExecutionRequest executionRequest({
    required String providerId,
    required String sessionId,
    ExecutionPolicy policy = const ExecutionPolicy.host(),
    ExecutionSurface surface = ExecutionSurface.task,
    ExecutionAdmission admission = ExecutionAdmission.wait,
  }) => ExecutionRequest(
    surface: surface,
    providerId: providerId,
    policy: policy,
    sessionId: sessionId,
    admission: admission,
  );

  Future<void> wireHarness(HarnessFactory factory) async {
    harnessWiring = await wireTestHarness(
      config: config,
      dataDir: tempDir.path,
      harnessFactory: factory,
      exitFn: _unexpectedExit,
      storage: storage!,
      security: security!,
      eventBus: eventBus,
      harnessRegistrars: const [AcpHarnessRegistrar()],
      serverRefGetter: () => throw UnimplementedError('serverRefGetter should not be called'),
    );
  }

  /// Wires a [HarnessWiring] directly (bypassing [wireTestHarness]) and composes
  /// a [DartclawServer] around it, mirroring production's turn-manager-getter cycle.
  Future<void> wireHarnessWithServer(HarnessFactory factory) async {
    late DartclawServer wiredServer;
    harnessWiring = HarnessWiring(
      config: config,
      dataDir: tempDir.path,
      runtimeCwd: tempDir.path,
      port: 3333,
      harnessFactory: factory,
      exitFn: _unexpectedExit,
      storage: storage!,
      security: security!,
      messageRedactor: MessageRedactor(),
      eventBus: eventBus,
    );
    await harnessWiring!.wire(turnManagerGetter: () => wiredServer.turns);
    wiredServer = composeServer(
      core: ServerCoreDeps(
        sessions: storage!.sessions,
        messages: storage!.messages,
        worker: harnessWiring!.primaryHarness,
        staticDir: tempDir.path,
        config: config,
      ),
      turn: ServerTurnDeps(
        turns: composeServerTurns(
          sessions: storage!.sessions,
          messages: storage!.messages,
          worker: harnessWiring!.primaryHarness,
          behavior: harnessWiring!.behavior,
          executions: harnessWiring!.executions,
          sessionsForTurns: storage!.sessions,
          config: config,
        ),
        executions: harnessWiring!.executions,
      ),
    );
  }

  /// Wires an unwired [HarnessWiring] so a test can assert on `wire()` itself.
  Future<void> wireHarnessExpectingFailure(HarnessFactory factory, Matcher matcher) async {
    harnessWiring = HarnessWiring(
      config: config,
      dataDir: tempDir.path,
      runtimeCwd: tempDir.path,
      port: 3333,
      harnessFactory: factory,
      exitFn: _unexpectedExit,
      storage: storage!,
      security: security!,
      messageRedactor: MessageRedactor(),
      eventBus: eventBus,
      harnessRegistrars: const [AcpHarnessRegistrar()],
    );
    try {
      await expectLater(
        harnessWiring!.wire(turnManagerGetter: () => throw UnimplementedError('serverRefGetter should not be called')),
        matcher,
      );
    } finally {
      // An unwired instance has no coordinator for tearDown to dispose.
      harnessWiring = null;
    }
  }

  HarnessFactory fakeFactory(
    Iterable<String> providerIds, {
    void Function(String providerId, HarnessFactoryConfig)? onCreate,
    bool supportsStructuredOutput = false,
  }) {
    final factory = HarnessFactory();
    for (final providerId in providerIds) {
      factory.register(providerId, (factoryConfig) {
        onCreate?.call(providerId, factoryConfig);
        final harness = FakeAgentHarness(
          promptStrategy: PromptStrategy.append,
          supportsStructuredOutput: supportsStructuredOutput,
          supportsNoWorkTools: true,
        );
        createdHarnesses.add(harness);
        return harness;
      });
    }
    return factory;
  }

  test('S06 full harness wiring still delivers SSE frames', () async {
    await wireStorageAndSecurity();
    await wireHarness(fakeFactory(['claude']));
    final broadcast = harnessWiring!.sseBroadcast!;
    final client = broadcast.subscribe();
    final iterator = StreamIterator(client.stream);
    expect(await iterator.moveNext(), isTrue);
    expect(utf8.decode(iterator.current), ': connected\n\n');
    broadcast.broadcast('budget_warning', {'percentage': 80});
    expect(await iterator.moveNext(), isTrue);
    expect(utf8.decode(iterator.current), 'event: budget_warning\ndata: {"percentage":80}\n\n');
    await iterator.cancel();
    await broadcast.dispose();
  });

  test('S06 scoped workers omit SSE and retain the headless logical-agent refusal', () async {
    config = config.copyWith(
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [AgentDefinition(id: 'helper', description: 'Helper', prompt: 'Assist')],
      ),
    );
    await wireStorageAndSecurity();
    harnessWiring = HarnessWiring(
      config: config,
      dataDir: tempDir.path,
      runtimeCwd: tempDir.path,
      port: 0,
      harnessFactory: fakeFactory(['claude']),
      exitFn: _unexpectedExit,
      storage: storage!,
      security: security!,
      messageRedactor: MessageRedactor(),
      eventBus: eventBus,
      headless: true,
      workflowProviderScope: const {},
    );
    expect(harnessWiring!.sseBroadcast, isNull);
    await harnessWiring!.wire(turnManagerGetter: () => null);
    expect(harnessWiring!.sseBroadcast, isNull);
    final result = await harnessWiring!.logicalAgentSessions.handleSessionsSpawn({
      'agent': 'helper',
      'message': 'Assist with this task',
    });
    expect(result['isError'], isTrue);
    expect((result['content'] as List).first['text'], contains('Logical-agent sessions require the server surface'));
    expect(createdHarnesses, isEmpty);
  });

  test('direct config rejects a blank primary provider', () async {
    config = config.copyWith(agent: const AgentConfig(provider: ' '));
    await wireStorageAndSecurity();

    await expectLater(() => wireHarness(fakeFactory(['claude'])), throwsStateError);
  });

  test('direct config rejects a blank logical-agent provider', () async {
    config = config.copyWith(
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [AgentDefinition(id: 'reviewer', description: 'Review', prompt: 'Review', provider: ' ')],
      ),
    );
    await wireStorageAndSecurity();

    await expectLater(() => wireHarness(fakeFactory(['claude'])), throwsStateError);
  });

  test('the coordinator reports admission capacity from the shared global lock manager', () async {
    await wireStorageAndSecurity();
    await wireHarness(fakeFactory(['claude']));
    final locks = harnessWiring!.lockManager;
    for (var slot = 0; slot < locks.maxParallel; slot++) {
      await locks.acquire('slot-$slot');
    }

    var signalled = false;
    final waiting = harnessWiring!.executions.whenAdmissionCapacityAvailable().then((_) => signalled = true);
    await pumpEventQueue();
    expect(signalled, isFalse);

    locks.release('slot-0');
    await waiting;
    expect(signalled, isTrue);
  });

  test('primary runner keeps interactive prompt while spawned worker gets lean task prompt', () async {
    config = config.copyWith(
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 2)},
      ),
    );
    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);
    File(p.join(config.workspaceDir, 'SOUL.md')).writeAsStringSync('Changed after wiring');

    expect(harnessWiring!.executions.runners, hasLength(1));
    expect(createdHarnesses, hasLength(1));

    final workerLease = await harnessWiring!.executions.acquire(
      executionRequest(providerId: 'claude', sessionId: 'task-session'),
    );
    expect(harnessWiring!.executions.runners, hasLength(2));
    expect(recordedConfigs, hasLength(2));
    expect(createdHarnesses, hasLength(2));
    expect(recordedConfigs.first.harnessConfig.mcpServerUrl, 'http://localhost:3333/mcp');
    // Each host harness presents a bearer minted for it alone, never a shared token.
    expect(recordedConfigs.first.harnessConfig.mcpGatewayToken, isNotNull);
    expect(recordedConfigs.last.harnessConfig.mcpGatewayToken, isNotNull);
    expect(
      recordedConfigs.last.harnessConfig.mcpGatewayToken,
      isNot(recordedConfigs.first.harnessConfig.mcpGatewayToken),
    );

    // Primary and task harnesses each get a layered chain: all base security
    // guards plus their own per-runner TaskToolFilterGuard.
    final primaryChain = recordedConfigs.first.guardChain!;
    final taskChain = recordedConfigs.last.guardChain!;
    expect(primaryChain, isNot(same(security!.guardChain)));
    expect(primaryChain.guards.map((g) => g.name), containsAll(security!.guardChain!.guards.map((g) => g.name)));
    expect(primaryChain.guards.whereType<TaskToolFilterGuard>(), hasLength(1));
    expect(taskChain.guards.whereType<TaskToolFilterGuard>(), hasLength(1));
    expect(
      primaryChain.guards.whereType<TaskToolFilterGuard>().single,
      isNot(same(taskChain.guards.whereType<TaskToolFilterGuard>().single)),
    );
    final primaryPrompt = recordedConfigs.first.harnessConfig.appendSystemPrompt ?? '';
    final taskPrompt = recordedConfigs.last.harnessConfig.appendSystemPrompt ?? '';

    expect(primaryPrompt, contains('Soul prompt'));
    expect(primaryPrompt, contains('User prompt'));
    expect(primaryPrompt, contains('Tool prompt'));
    expect(primaryPrompt, contains('## Agent prompt'));
    expect(primaryPrompt, isNot(contains('## Recent Errors')));
    expect(primaryPrompt, isNot(contains('Recent error')));
    expect(primaryPrompt, isNot(contains('Recent learning')));
    expect(primaryPrompt, isNot(contains('memory_read tool')));

    expect(taskPrompt, contains('Soul prompt'));
    expect(taskPrompt, isNot(contains('Changed after wiring')));
    expect(taskPrompt, contains('Tool prompt'));
    expect(taskPrompt, contains('## Agent prompt'));
    expect(taskPrompt, contains('memory_read tool'));
    expect(taskPrompt, isNot(contains('User prompt')));
    expect(taskPrompt, isNot(contains('## Recent Errors')));
    expect(taskPrompt, isNot(contains('## Recent learning')));

    final secondWorkerLease = await harnessWiring!.executions.acquire(
      executionRequest(providerId: 'claude', sessionId: 'other-session'),
    );
    final firstRunner = workerLease!.runner;
    await secondWorkerLease!.release();
    await workerLease.release();
    final reusedLease = await harnessWiring!.executions.acquire(
      executionRequest(providerId: 'claude', sessionId: 'task-session'),
    );
    addTearDown(reusedLease!.release);
    expect(reusedLease.runner, same(firstRunner));
  });

  test('S02 host workflow worker overlays step variables without displacing provider environment', () async {
    await wireStorageAndSecurity();
    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);

    final lease = await harnessWiring!.executions.acquire(
      const ExecutionRequest(
        surface: ExecutionSurface.workflow,
        providerId: 'claude',
        policy: ExecutionPolicy.host(),
        sessionId: 'workflow-env',
        artifactsDir: '/tmp/workflow-env',
        spawnEnvironment: {
          'DARTCLAW_STEP_ARTIFACTS_DIR': '/tmp/workflow-env',
          'ANDTHEN_REPORT_PATH': '/tmp/workflow-env/report.md',
          'ANTHROPIC_API_KEY': 'step-owned-key',
          'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '0',
        },
      ),
    );
    addTearDown(() async => lease?.release());

    final environment = recordedConfigs.last.environment;
    expect(environment['ANTHROPIC_API_KEY'], 'anthropic-key');
    expect(environment['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC'], '1');
    expect(environment['DARTCLAW_STEP_ARTIFACTS_DIR'], '/tmp/workflow-env');
    expect(environment['ANDTHEN_REPORT_PATH'], '/tmp/workflow-env/report.md');
  });

  test('a workflow step carries its declared policy and its artifacts root to the spawn', () async {
    await wireStorageAndSecurity();
    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);

    final lease = await harnessWiring!.executions.acquire(
      const ExecutionRequest(
        surface: ExecutionSurface.workflow,
        providerId: 'claude',
        policy: ExecutionPolicy.host(),
        sessionId: 'workflow-declared',
        allowedTools: ['shell', 'file_write'],
        artifactsDir: '/tmp/workflow-declared',
        spawnEnvironment: {'DARTCLAW_STEP_ARTIFACTS_DIR': '/tmp/workflow-declared'},
      ),
    );
    addTearDown(() async => lease?.release());

    final factoryConfig = recordedConfigs.last;
    final filter = factoryConfig.guardChain!.guards.whereType<TaskToolFilterGuard>().single;
    expect(factoryConfig.declaredCanonicalTools, ['shell', 'file_write']);
    expect(factoryConfig.declaredWritableRoots, ['/tmp/workflow-declared']);
    expect(filter.denyEmptyAllowlist, isTrue);
    expect(filter.allowedTools, ['shell', 'file_write']);
    expect((await factoryConfig.guardChain!.evaluateBeforeToolCall('shell', const {})).isPass, isTrue);
    expect((await factoryConfig.guardChain!.evaluateBeforeToolCall('claude:Skill', const {})).isBlock, isTrue);
  });

  test('an omitted workflow policy keeps provider-native user tools unrestricted', () async {
    await wireStorageAndSecurity();
    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);

    final lease = await harnessWiring!.executions.acquire(
      const ExecutionRequest(
        surface: ExecutionSurface.workflow,
        providerId: 'claude',
        policy: ExecutionPolicy.host(),
        sessionId: 'workflow-undeclared',
        artifactsDir: '/tmp/workflow-undeclared',
        spawnEnvironment: {'DARTCLAW_STEP_ARTIFACTS_DIR': '/tmp/workflow-undeclared'},
      ),
    );
    addTearDown(() async => lease?.release());

    final factoryConfig = recordedConfigs.last;
    final filter = factoryConfig.guardChain!.guards.whereType<TaskToolFilterGuard>().single;
    expect(
      factoryConfig.declaredCanonicalTools,
      containsAll(<String>['shell', 'file_read', 'file_write', 'file_edit', 'web_fetch', 'web_search', 'mcp_call']),
    );
    expect(filter.denyEmptyAllowlist, isTrue);
    expect(filter.allowedTools, isNull);
    expect((await factoryConfig.guardChain!.evaluateBeforeToolCall('claude:Skill', const {})).isPass, isTrue);
  });

  test('an explicit empty workflow policy blocks ordinary and provider-native tools', () async {
    await wireStorageAndSecurity();
    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);

    final lease = await harnessWiring!.executions.acquire(
      const ExecutionRequest(
        surface: ExecutionSurface.workflow,
        providerId: 'claude',
        policy: ExecutionPolicy.host(),
        sessionId: 'workflow-empty',
        allowedTools: [],
      ),
    );
    addTearDown(() async => lease?.release());

    final factoryConfig = recordedConfigs.last;
    final filter = factoryConfig.guardChain!.guards.whereType<TaskToolFilterGuard>().single;
    expect(factoryConfig.declaredCanonicalTools, isEmpty);
    expect(filter.denyEmptyAllowlist, isTrue);
    expect(filter.allowedTools, isEmpty);
    expect((await factoryConfig.guardChain!.evaluateBeforeToolCall('file_read', const {})).isBlock, isTrue);
    expect((await factoryConfig.guardChain!.evaluateBeforeToolCall('claude:Skill', const {})).isBlock, isTrue);
  });

  test('a non-workflow surface derives no step policy and keeps inheritance', () async {
    await wireStorageAndSecurity();
    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);

    final lease = await harnessWiring!.executions.acquire(
      const ExecutionRequest(
        surface: ExecutionSurface.task,
        providerId: 'claude',
        policy: ExecutionPolicy.host(),
        sessionId: 'plain-task',
      ),
    );
    addTearDown(() async => lease?.release());

    expect(recordedConfigs.last.declaredCanonicalTools, isNull);
  });

  test('a non-workflow explicit policy receives strict construction and provider-native grants', () async {
    await wireStorageAndSecurity();
    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);

    final lease = await harnessWiring!.executions.acquire(
      const ExecutionRequest(
        surface: ExecutionSurface.task,
        providerId: 'claude',
        policy: ExecutionPolicy.host(),
        sessionId: 'declared-task',
        allowedTools: ['shell'],
      ),
    );
    addTearDown(() async => lease?.release());

    final factoryConfig = recordedConfigs.last;
    final filter = factoryConfig.guardChain!.guards.whereType<TaskToolFilterGuard>().single;
    expect(factoryConfig.declaredCanonicalTools, ['shell']);
    expect(filter.denyEmptyAllowlist, isTrue);
    expect(filter.allowedTools, ['shell']);
  });

  test('lazy worker ACP decisions use that worker identity and active tool policy', () async {
    config = config.copyWith(
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(id: 'shell-worker', description: 'Shell worker', prompt: 'Work', allowedTools: {'shell'}),
        ],
      ),
      harness: acpHarnessConfig({
        'goose': AcpAgentConfig(
          binary: Platform.resolvedExecutable,
          topology: AcpAgentTopology.direct,
          modelProvider: 'anthropic',
          verification: 'a0_1_goose_direct',
          requiresGuardMediation: false,
          requiredBuiltins: const ['developer'],
        ),
      }),
      providers: ProvidersConfig(
        entries: {
          'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1),
          'goose': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 2),
        },
      ),
    );
    await wireStorageAndSecurity();
    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);
    factory.register('goose', (factoryConfig) {
      recordedConfigs.add(factoryConfig);
      final harness = FakeAgentHarness(promptStrategy: PromptStrategy.append);
      createdHarnesses.add(harness);
      return harness;
    });

    final readOnlyLease = await harnessWiring!.executions.acquire(
      executionRequest(providerId: 'goose', sessionId: 'read-only-task'),
    );
    final shellLease = await harnessWiring!.executions.acquire(
      executionRequest(providerId: 'goose', sessionId: 'shell-task'),
    );
    addTearDown(() => readOnlyLease?.release());
    addTearDown(() => shellLease?.release());
    readOnlyLease!.runner.setTaskToolFilter(const ['file_read']);
    shellLease!.runner.setTaskToolFilter(const ['shell']);

    // The decision an ACP registration derives is a pure function of the
    // runner's own chain, so the per-runner isolation is read off the recorded
    // chains rather than off a pre-bound callback.
    final readOnlyChain = recordedConfigs[1].guardChain!;
    final shellChain = recordedConfigs[2].guardChain!;
    const shellRequest = AcpPermissionRequest(operation: 'shell', params: {'command': 'pwd'}, agentId: 'shell-worker');

    expect((await acpPermissionDecision(readOnlyChain, shellRequest)).granted, isFalse);
    expect((await acpPermissionDecision(shellChain, shellRequest)).granted, isTrue);
    final identityDenied = await acpPermissionDecision(
      shellChain,
      const AcpPermissionRequest(operation: 'file_read', params: {'path': 'README.md'}, agentId: 'shell-worker'),
    );
    expect(identityDenied.granted, isFalse);
  });

  test('configured tool policy remains active when optional security guards are disabled', () async {
    config = config.copyWith(
      security: const SecurityConfig(guards: GuardConfig(enabled: false)),
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(id: 'search', description: 'Search', prompt: 'Search', deniedTools: {'sessions_spawn'}),
        ],
      ),
    );

    await wireStorageAndSecurity();
    await wireHarness(fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig)));

    final verdict = await recordedConfigs.single.guardChain!.evaluateBeforeToolCall(
      'sessions_spawn',
      const {'agent': 'search', 'message': 'nested'},
      agentId: 'search',
      rawProviderToolName: 'mcp__dartclaw__sessions_spawn',
    );
    expect(verdict, isA<GuardBlock>());
  });

  test('token-authenticated harness reaches the server on its bound loopback host', () async {
    config = config.copyWith(
      gateway: const GatewayConfig(authMode: 'token', token: 'test-token'),
    );

    await wireStorageAndSecurity();
    await wireHarness(fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig)));

    expect(recordedConfigs.single.harnessConfig.mcpServerUrl, 'http://localhost:3333/mcp');
  });

  test('authentication-disabled loopback harness uses the standard MCP endpoint', () async {
    await wireStorageAndSecurity();
    await wireHarness(fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig)));

    final harnessConfig = recordedConfigs.single.harnessConfig;
    expect(harnessConfig.mcpServerUrl, 'http://localhost:3333/mcp');
    expect(harnessConfig.mcpGatewayToken, isNotNull);
    expect(harnessWiring!.resolvedGatewayToken, isNull);
  });

  test('unknown search providers do not suppress the native search tool', () async {
    config = config.copyWith(
      gateway: const GatewayConfig(authMode: 'token', token: 'test-token'),
      search: const SearchConfig(providers: {'unknown': SearchProviderEntry(enabled: true, apiKey: 'key')}),
    );

    await wireStorageAndSecurity();
    await wireHarness(fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig)));

    expect(recordedConfigs.single.harnessConfig.disallowedTools, isNot(contains('WebSearch')));
  });

  test('authentication-disabled non-loopback harness does not advertise an unauthenticated MCP endpoint', () async {
    config = config.copyWith(
      server: ServerConfig(dataDir: tempDir.path, host: '0.0.0.0'),
    );

    await wireStorageAndSecurity();
    await wireHarness(fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig)));

    expect(recordedConfigs.single.harnessConfig.mcpServerUrl, isNull);
  });

  test('wired logical-agent sessions apply configured persona, model, and effort', () async {
    config = config.copyWith(
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(
            id: 'search',
            description: 'Search',
            prompt: 'SEARCH PERSONA',
            securityProfile: 'workspace',
            allowedTools: {'web_search', 'web_fetch'},
          ),
          AgentDefinition(
            id: 'summarizer',
            description: 'Summarize',
            prompt: 'SUMMARY PERSONA',
            model: 'custom-model',
            effort: 'low',
          ),
        ],
      ),
    );
    await wireStorageAndSecurity();
    await wireHarnessWithServer(fakeFactory(['claude']));

    Future<void> expectLogicalAgentSession({
      required String agent,
      required String persona,
      required String? model,
      required String? effort,
    }) async {
      final harnessCount = createdHarnesses.length;
      final resultFuture = harnessWiring!.logicalAgentSessions.handleSessionsSpawn({
        'agent': agent,
        'message': 'Handle this',
      });
      await _pollFor(() => createdHarnesses.length, (length) => length == harnessCount + 1);
      final logicalAgentHarness = createdHarnesses.last;
      await logicalAgentHarness.turnInvoked;
      final internalSessionId = logicalAgentHarness.lastSessionId!;
      expect(logicalAgentHarness.lastAgentId, agent);
      expect(logicalAgentHarness.lastSystemPrompt, contains(persona));
      expect(logicalAgentHarness.lastModel, model);
      expect(logicalAgentHarness.lastEffort, effort);
      logicalAgentHarness.emit(DeltaEvent('$agent result'));
      logicalAgentHarness.completeSuccess();
      final result = await resultFuture;
      expect(result['isError'], isNull);
      expect(result['content'], contains(containsPair('text', '$agent result')));
      final sessionId = result['sessionId'] as String;
      final followUpHarnessCount = createdHarnesses.length;
      final followUpFuture = harnessWiring!.logicalAgentSessions.handleSessionsSend({
        'session_id': sessionId,
        'message': 'Continue this',
      });
      await _pollFor(() => createdHarnesses.length, (length) => length == followUpHarnessCount + 1);
      final followUpHarness = createdHarnesses.last;
      await followUpHarness.turnInvoked;
      expect(followUpHarness, isNot(same(logicalAgentHarness)));
      expect(followUpHarness.lastSessionId, internalSessionId);
      expect(followUpHarness.lastAgentId, agent);
      expect(followUpHarness.lastSystemPrompt, contains(persona));
      expect(followUpHarness.lastModel, model);
      expect(followUpHarness.lastEffort, effort);
      final input = followUpHarness.lastMessages;
      final active = (await storage!.messages.getMessages(internalSessionId)).last;
      followUpHarness.emit(DeltaEvent('$agent follow-up'));
      followUpHarness.completeSuccess();
      final followUp = await followUpFuture;
      expect(input, [
        {'role': 'user', 'content': 'Handle this'},
        {'role': 'assistant', 'content': '$agent result', admittedCompletionKey: true},
        {'role': 'user', 'content': 'Continue this', admittedRequestIdKey: active.id},
      ]);
      expect(followUp['isError'], isNull);
      expect(followUp['content'], contains(containsPair('text', '$agent follow-up')));
    }

    await expectLogicalAgentSession(agent: 'search', persona: 'SEARCH PERSONA', model: null, effort: null);
    await expectLogicalAgentSession(
      agent: 'summarizer',
      persona: 'SUMMARY PERSONA',
      model: 'custom-model',
      effort: 'low',
    );
    final sessionsBefore = await storage!.sessions.listSessions(type: SessionType.logicalAgent);
    expect(sessionsBefore, hasLength(2));
    expect(
      (await storage!.sessions.listSessions()).map((session) => session.type),
      isNot(contains(SessionType.logicalAgent)),
    );
    for (final session in sessionsBefore) {
      expect(session.type, SessionType.logicalAgent);
      expect(session.provider, 'claude');
      expect(await storage!.messages.getMessages(session.id), isNotEmpty);
    }
    final unknown = await harnessWiring!.logicalAgentSessions.handleSessionsSend({
      'session_id': 'agent:search:logical:missing',
      'message': 'Do not create this',
    });
    expect(unknown['isError'], isTrue);
    expect((unknown['content'] as List).first['text'], contains('Unknown logical-agent session'));
    expect(await storage!.sessions.listSessions(type: SessionType.logicalAgent), hasLength(sessionsBefore.length));
  });

  /// Spawns a schema-bound logical agent and returns the schema its harness saw.
  Future<Map<String, dynamic>?> spawnSchemaBoundAgent({required bool supportsStructuredOutput}) async {
    config = config.copyWith(
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(
            id: 'extractor',
            description: 'Extract',
            prompt: 'EXTRACT PERSONA',
            outputSchema: {
              'type': 'object',
              'properties': {
                'answer': {'type': 'string'},
              },
              'required': ['answer'],
              'additionalProperties': false,
            },
          ),
        ],
      ),
    );
    await wireStorageAndSecurity();
    await wireHarnessWithServer(fakeFactory(['claude'], supportsStructuredOutput: supportsStructuredOutput));

    final resultFuture = harnessWiring!.logicalAgentSessions.handleSessionsSpawn({
      'agent': 'extractor',
      'message': 'Extract the answer',
    });
    await _pollFor(() => createdHarnesses.length, (length) => length == 2);
    final agentHarness = createdHarnesses.last;
    await agentHarness.turnInvoked;
    final observed = agentHarness.lastOutputSchema;
    // A harness without structured output answers in text; the host check is what the schema rests on there.
    agentHarness.completeSuccess(
      supportsStructuredOutput
          ? const TurnResult(structuredOutput: {'answer': 'extracted'})
          : const TurnResult(finalText: '{"answer":"extracted"}'),
    );
    final result = await resultFuture;
    expect(result['isError'], isNull, reason: 'the host-side schema check passes on the bare JSON value');
    expect(result['content'], contains(containsPair('text', '{"answer":"extracted"}')));
    return observed;
  }

  test('a schema-bound agent with provider-native tools can use them and return its result', () async {
    config = config.copyWith(
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(
            id: 'researcher',
            description: 'Research',
            prompt: 'RESEARCH PERSONA',
            allowedTools: {'WebSearch'},
            outputSchema: {
              'type': 'object',
              'properties': {
                'answer': {'type': 'string'},
              },
              'required': ['answer'],
              'additionalProperties': false,
            },
          ),
        ],
      ),
    );
    final guardChains = <GuardChain?>[];
    await wireStorageAndSecurity();
    await wireHarnessWithServer(
      fakeFactory(
        ['claude'],
        supportsStructuredOutput: true,
        onCreate: (_, factoryConfig) => guardChains.add(factoryConfig.guardChain),
      ),
    );

    final resultFuture = harnessWiring!.logicalAgentSessions.handleSessionsSpawn({
      'agent': 'researcher',
      'message': 'Look this up',
    });
    await _pollFor(() => createdHarnesses.length, (length) => length == 2);
    final agentHarness = createdHarnesses.last;
    await agentHarness.turnInvoked;
    final chain = guardChains.last!;
    Future<bool> blocks(String tool, String raw) async => (await chain.evaluateBeforeToolCall(
      tool,
      const {},
      sessionId: agentHarness.lastSessionId,
      agentId: 'researcher',
      rawProviderToolName: raw,
    )).isBlock;

    expect(await blocks('web_search', 'WebSearch'), isFalse);
    expect(await blocks('claude:StructuredOutput', 'StructuredOutput'), isFalse);
    expect(await blocks('web_fetch', 'WebFetch'), isTrue);
    agentHarness.completeSuccess(const TurnResult(structuredOutput: {'answer': 'found'}));
    expect((await resultFuture)['isError'], isNull);
  });

  test('a schema-bound logical agent hands its schema to a harness that enforces it', () async {
    expect(await spawnSchemaBoundAgent(supportsStructuredOutput: true), {
      'type': 'object',
      'properties': {
        'answer': {'type': 'string'},
      },
      'required': ['answer'],
      'additionalProperties': false,
    });
  });

  test('a schema-bound logical agent still runs on a harness that cannot enforce the schema', () async {
    // Codex declares no structured-output support; the host check at the agent
    // boundary is what the schema rests on there, so the turn must not be refused.
    expect(await spawnSchemaBoundAgent(supportsStructuredOutput: false), isNull);
  });

  test('logical-agent restricted profile fails closed when container isolation is unavailable', () async {
    config = config.copyWith(
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(id: 'search', description: 'Search', prompt: 'SEARCH PERSONA', securityProfile: 'restricted'),
        ],
      ),
    );
    await wireStorageAndSecurity();
    await wireHarness(fakeFactory(['claude']));
    final result = await harnessWiring!.logicalAgentSessions.handleSessionsSpawn({
      'agent': 'search',
      'message': 'Search safely',
    });
    expect(result['isError'], isTrue);
    expect(
      (result['content'] as List).first['text'],
      allOf(
        contains('logical agent "search"'),
        contains('"restricted"'),
        contains('agent.agents.search.execution: host'),
      ),
      reason: 'the diagnostic names the agent, its container profile, and the accepted remediation',
    );
    expect(createdHarnesses, hasLength(1));
  });

  test('wired logical-agent sessions use the configured provider and trim unset overrides', () async {
    const configuredProviderId = 'OpenAI-Work';
    const providerId = 'openai-work';
    config = config.copyWith(
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(
            id: 'search',
            description: 'Search',
            prompt: 'SEARCH PERSONA',
            provider: configuredProviderId,
          ),
          AgentDefinition(
            id: 'blank',
            description: 'Blank',
            prompt: '   ',
            provider: configuredProviderId,
            model: '   ',
            effort: '   ',
          ),
        ],
      ),
      providers: ProvidersConfig(
        entries: {
          'claude': ProviderEntry(
            executable: Platform.resolvedExecutable,
            poolSize: 1,
            options: const {'credentials_required': false},
          ),
          configuredProviderId: ProviderEntry(
            executable: Platform.resolvedExecutable,
            poolSize: 1,
            options: const {'family': 'codex', 'approval': 'on-request', 'credentials_required': false},
          ),
        },
      ),
      credentials: const CredentialsConfig(entries: {'openai': CredentialEntry(apiKey: 'openai-key')}),
    );
    await wireStorageAndSecurity();
    await wireHarnessWithServer(fakeFactory(['claude', providerId]));

    Future<void> completeLogicalAgentSession(String agentId) async {
      final harnessCount = createdHarnesses.length;
      final resultFuture = harnessWiring!.logicalAgentSessions.handleSessionsSpawn({
        'agent': agentId,
        'message': 'Handle this',
      });
      await _pollFor(() => createdHarnesses.length, (length) => length == harnessCount + 1);
      final logicalAgentHarness = createdHarnesses.last;
      await logicalAgentHarness.turnInvoked;
      if (agentId == 'search') {
        expect(logicalAgentHarness.lastSystemPrompt, contains('SEARCH PERSONA'));
        expect(logicalAgentHarness.lastModel, isNull);
        expect(logicalAgentHarness.lastEffort, isNull);
      } else {
        expect(logicalAgentHarness.lastSystemPrompt, isNot('   '));
        expect(logicalAgentHarness.lastModel, isNull);
        expect(logicalAgentHarness.lastEffort, isNull);
      }
      logicalAgentHarness.emit(DeltaEvent('$agentId result'));
      logicalAgentHarness.completeSuccess();
      expect((await resultFuture)['isError'], isNull);
    }

    await completeLogicalAgentSession('search');
    await completeLogicalAgentSession('blank');
    expect(
      (await storage!.sessions.listSessions(type: SessionType.logicalAgent)).map((session) => session.provider),
      everyElement(providerId),
    );
  });

  test('wired logical-agent sessions apply the configured content guard', () async {
    final classifier = File(p.join(tempDir.path, 'classifier'))
      ..writeAsStringSync('#!/bin/sh\necho prompt_injection\n');
    Process.runSync('chmod', ['+x', classifier.path]);
    config = config.copyWith(
      providers: ProvidersConfig(entries: {'claude': ProviderEntry(executable: classifier.path, poolSize: 1)}),
      agent: const AgentConfig(
        provider: 'claude',
        definitions: [AgentDefinition(id: 'search', description: 'Search', prompt: 'Search')],
      ),
      // Fail-open, so only the classifier's verdict can block: a failed
      // classification would pass the result through.
      security: const SecurityConfig(contentGuardFailOpen: true),
    );
    await wireStorageAndSecurity(
      providerProbeEnvironment: (_) async => ProviderProbeEnvironment(const {'PATH': '/usr/bin:/bin'}),
    );
    await wireHarnessWithServer(fakeFactory(['claude']));

    final resultFuture = harnessWiring!.logicalAgentSessions.handleSessionsSpawn({
      'agent': 'search',
      'message': 'Handle this',
    });
    await _pollFor(() => createdHarnesses.length, (length) => length == 2);
    final logicalAgentHarness = createdHarnesses.last;
    await logicalAgentHarness.turnInvoked;
    logicalAgentHarness.emit(DeltaEvent('unsafe result'));
    logicalAgentHarness.completeSuccess();

    final result = await resultFuture;
    expect(result['isError'], isTrue);
    expect((result['content'] as List).first['text'], contains('content-guard'));
    expect(await storage!.sessions.listSessions(type: SessionType.logicalAgent), isEmpty);
    expect(await storage!.sessions.listSessions(type: SessionType.archive), hasLength(1));
  }, testOn: 'posix');

  test('knowledge-inbox no-tools turn policy blocks tool calls on the acquired worker chain', () async {
    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);

    final session = await storage!.sessions.createSession();
    final existingConfigCount = recordedConfigs.length;
    final workerLease = await harnessWiring!.executions
        .acquire(executionRequest(providerId: 'claude', sessionId: session.id))
        .timeout(const Duration(seconds: 2));
    addTearDown(() => workerLease?.release());
    final workerChain = recordedConfigs.skip(existingConfigCount).single.guardChain!;
    final workerRunner = workerLease!.runner;
    final turnId = await workerRunner
        .reserveAdmittedTurn(session.id, allowedTools: const [TaskToolFilterGuard.noToolsPolicy], readOnly: true)
        .timeout(const Duration(seconds: 2));
    workerRunner.executeTurn(session.id, turnId, [
      {'role': 'user', 'content': 'extract facts'},
    ]);
    final harness = workerRunner.harness as FakeAgentHarness;
    await harness.turnInvoked.timeout(const Duration(seconds: 2));

    // The harness consults its guard chain for every tool call mid-turn; the
    // turn's session-keyed no-tools policy must block.
    final midTurn = await workerChain.evaluateBeforeToolCall('shell', {'command': 'ls'}, sessionId: session.id);
    expect(midTurn.isBlock, isTrue);
    expect(midTurn.message, contains(TaskToolFilterGuard.noToolsPolicy));

    // Other sessions on the same chain are unaffected.
    final otherSession = await workerChain.evaluateBeforeToolCall('shell', {'command': 'ls'}, sessionId: 'other');
    expect(otherSession.isBlock, isFalse);

    harness.completeSuccess();
    await workerRunner.waitForOutcome(session.id, turnId).timeout(const Duration(seconds: 2));
    await workerLease.release().timeout(const Duration(seconds: 2));

    // The policy is cleared once the turn settles.
    final postTurn = await workerChain.evaluateBeforeToolCall('shell', {'command': 'ls'}, sessionId: session.id);
    expect(postTurn.isBlock, isFalse);
  });

  test('guards hot-reload keeps the primary tool filter and picks up rebuilt base guards', () async {
    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude'], onCreate: (_, factoryConfig) => recordedConfigs.add(factoryConfig));
    await wireHarness(factory);

    final primaryChain = recordedConfigs.single.guardChain!;
    final filterBefore = primaryChain.guards.whereType<TaskToolFilterGuard>().single;
    final commandGuardBefore = primaryChain.guards.whereType<CommandGuard>().single;

    security!.reconfigure(
      ConfigDelta(
        previous: config,
        current: const DartclawConfig(security: SecurityConfig(guards: GuardConfig(enabled: true, failOpen: false))),
        changedKeys: const {'security.*'},
      ),
    );

    // Base guards were rebuilt (new instances) and reach the primary chain
    // live; the per-runner filter survives the rebuild as the same instance.
    expect(primaryChain.guards.whereType<CommandGuard>().single, isNot(same(commandGuardBefore)));
    expect(primaryChain.guards.whereType<TaskToolFilterGuard>().single, same(filterBefore));

    filterBefore.setSessionToolFilter('session-1', const [TaskToolFilterGuard.noToolsPolicy]);
    final verdict = await primaryChain.evaluateBeforeToolCall('shell', {'command': 'ls'}, sessionId: 'session-1');
    expect(verdict.isBlock, isTrue);
  });

  test('provider-specific lazy spawn consumes the requested provider entry', () async {
    config = config.copyWith(
      providers: ProvidersConfig(
        entries: {
          'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1),
          'codex': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1),
        },
      ),
      credentials: const CredentialsConfig(
        entries: {
          'anthropic': CredentialEntry(apiKey: 'anthropic-key'),
          'openai': CredentialEntry(apiKey: 'openai-key'),
        },
      ),
    );

    await wireStorageAndSecurity();
    final createdProviderIds = <String>[];
    final factory = fakeFactory(
      ['claude', 'codex'],
      onCreate: (providerId, factoryConfig) {
        createdProviderIds.add(providerId);
        recordedConfigs.add(factoryConfig);
      },
    );
    await wireHarness(factory);

    expect(harnessWiring!.executions.snapshot.cachedWorkers, 0);
    final codexLease = await harnessWiring!.executions.acquire(
      executionRequest(providerId: 'codex', sessionId: 'codex-task'),
    );
    addTearDown(() => codexLease?.release());
    expect(createdProviderIds, ['claude', 'codex']);
    expect(codexLease!.runner.providerId, 'codex');
    expect(codexLease.runner.executionPolicy, const ExecutionPolicy.host());
    expect(harnessWiring!.executions.runners.where((runner) => runner.providerId == 'claude'), hasLength(1));
  });

  test('configured ACP agents register provider identity and default pool capacity', () async {
    final records = <LogRecord>[];
    final subscription = Logger('HarnessWiring').onRecord.listen(records.add);
    addTearDown(subscription.cancel);
    config = config.copyWith(
      harness: acpHarnessConfig({
        'goose': AcpAgentConfig(
          binary: Platform.resolvedExecutable,
          args: const ['acp'],
          topology: AcpAgentTopology.direct,
          modelProvider: 'anthropic',
          verification: 'a0_1_goose_direct',
          requiresGuardMediation: false,
          requiredBuiltins: const ['developer'],
        ),
      }),
    );

    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude']);
    await wireHarness(factory);

    expect(factory.supports('goose'), isTrue);
    expect(harnessWiring!.executions.snapshot.configuredWorkers, 3);
    expect(
      records.map((record) => record.message),
      contains(contains('Tool-restricted agent or job turns are configured for an ACP')),
    );
  });

  test('configured Goose and Vibe ACP agents register without unknown-provider fallback', () async {
    config = config.copyWith(
      harness: acpHarnessConfig({
        'goose': AcpAgentConfig(
          binary: Platform.resolvedExecutable,
          args: const ['acp', '--with-builtin', 'developer'],
          topology: AcpAgentTopology.direct,
          modelProvider: 'anthropic',
          verification: 'a0_1_goose_direct',
          requiresGuardMediation: false,
          requiredBuiltins: const ['developer'],
        ),
        'vibe': AcpAgentConfig(
          binary: Platform.resolvedExecutable,
          topology: AcpAgentTopology.direct,
          modelProvider: 'mistral',
          verification: 'vibe_acp_direct_probe',
          requiresGuardMediation: false,
        ),
      }),
      credentials: const CredentialsConfig(
        entries: {
          'anthropic': CredentialEntry(apiKey: 'anthropic-key'),
          'mistral': CredentialEntry(apiKey: 'mistral-key'),
        },
      ),
    );

    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude']);
    await wireHarness(factory);

    expect(factory.supports('goose'), isTrue);
    expect(factory.supports('vibe'), isTrue);
    expect(factory.supports('missing_acp_agent'), isFalse);
    expect(
      harnessWiring!.providerStatusEntries['goose']!.options['registration_validation_result'],
      containsPair('securityClassification', 'host_only'),
    );
    expect(harnessWiring!.providerStatusEntries['goose']!.options['registration_validation_owned'], isTrue);
    expect(
      harnessWiring!.providerStatusEntries['vibe']!.options['registration_validation_result'],
      containsPair('securityClassification', 'host_only'),
    );
  });

  test('guarded ACP agent without runtime probe evidence fails before registration', () async {
    config = config.copyWith(
      harness: acpHarnessConfig({
        'vibe': AcpAgentConfig(
          binary: Platform.resolvedExecutable,
          topology: AcpAgentTopology.direct,
          modelProvider: 'mistral',
          verification: 'vibe_acp_direct_probe',
          requiresGuardMediation: true,
        ),
      }),
    );

    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude']);
    await wireHarnessExpectingFailure(
      factory,
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('operation probe evidence'))),
    );
    expect(factory.supports('vibe'), isFalse);
  });

  test('ACP agents are included in task capacity when providers section is absent', () async {
    config = config.copyWith(
      harness: acpHarnessConfig({
        'goose': AcpAgentConfig(
          binary: Platform.resolvedExecutable,
          args: const ['acp'],
          topology: AcpAgentTopology.direct,
          modelProvider: 'anthropic',
          verification: 'a0_1_goose_direct',
          requiresGuardMediation: false,
          requiredBuiltins: const ['developer'],
        ),
      }),
      providers: const ProvidersConfig(),
    );

    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude']);
    await wireHarness(factory);

    expect(factory.supports('goose'), isTrue);
    expect(harnessWiring!.executions.snapshot.configuredWorkers, 4);
  });

  test('providers pool_size overrides configured ACP agent default capacity', () async {
    config = config.copyWith(
      harness: acpHarnessConfig({
        'goose': AcpAgentConfig(
          binary: Platform.resolvedExecutable,
          args: const ['acp'],
          topology: AcpAgentTopology.direct,
          modelProvider: 'anthropic',
          verification: 'a0_1_goose_direct',
          requiresGuardMediation: false,
          requiredBuiltins: const ['developer'],
        ),
      }),
      providers: ProvidersConfig(
        entries: {
          'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1),
          'goose': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 2),
        },
      ),
    );

    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude']);
    await wireHarness(factory);

    expect(factory.supports('goose'), isTrue);
    expect(harnessWiring!.executions.snapshot.configuredWorkers, 3);
    final gooseHarness = factory.create(
      'goose',
      const HarnessFactoryConfig(cwd: '/', executable: '/wrong/provider/executable'),
    );
    addTearDown(gooseHarness.dispose);
    expect(
      gooseHarness,
      isA<AcpHarness>().having((harness) => harness.executable, 'executable', Platform.resolvedExecutable),
    );
  });

  test('a container-required ACP registration is rejected at startup with its exact configuration path', () async {
    config = config.copyWith(
      harness: acpHarnessConfig({
        'goose': AcpAgentConfig(
          binary: Platform.resolvedExecutable,
          topology: AcpAgentTopology.relay,
          containerIsolationRequired: true,
          containerProfile: AcpContainerProfile.restricted,
        ),
      }),
      providers: const ProvidersConfig(),
    );

    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude']);
    await wireHarnessExpectingFailure(
      factory,
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(contains('harness.acp.agents.goose.topology'), contains('mediation for an ACP client')),
        ),
      ),
    );
    expect(factory.supports('goose'), isFalse, reason: 'a doomed registration never reaches the factory');
  });

  test('a container policy this deployment cannot provide fails closed naming the profile', () async {
    await wireStorageAndSecurity();
    await wireHarness(fakeFactory(['claude']));
    final capacityBefore = harnessWiring!.executions.snapshot.availableWorkers;

    // No container runtime is available here, so authority acquisition fails;
    // the failure must surface as a worker-creation rejection naming the
    // profile rather than escaping raw, and must release the capacity it took.
    await expectLater(
      harnessWiring!.executions.acquire(
        executionRequest(
          providerId: 'claude',
          sessionId: 'claude-task',
          policy: const ExecutionPolicy.container('workspace'),
        ),
      ),
      throwsA(
        isA<WorkerCreationException>().having(
          (error) => error.message,
          'message',
          contains('requires unavailable container profile "workspace"'),
        ),
      ),
    );
    expect(harnessWiring!.executions.snapshot.availableWorkers, capacityBefore);
  });

  test('a host-only ACP registration composes the inventory and is refused a container policy', () async {
    config = config.copyWith(
      harness: acpHarnessConfig({
        'goose': AcpAgentConfig(
          binary: Platform.resolvedExecutable,
          args: const ['acp'],
          topology: AcpAgentTopology.direct,
          modelProvider: 'anthropic',
          verification: 'a0_1_goose_direct',
          requiredBuiltins: const ['developer'],
        ),
      }),
      providers: const ProvidersConfig(),
    );

    await wireStorageAndSecurity();

    final factory = fakeFactory(['claude']);
    await wireHarness(factory);

    final inventory = harnessWiring!.executionInventory;
    expect(inventory.supports['goose']!.registrationYamlPath, 'harness.acp.agents.goose');
    expect(inventory.supports, contains('goose'));
    expect(inventory.supports['claude']!.containerMediationGap, isNull);

    final capacityBefore = harnessWiring!.executions.snapshot.availableWorkers;
    await expectLater(
      harnessWiring!.executions.acquire(
        executionRequest(
          providerId: 'goose',
          sessionId: 'goose-task',
          policy: const ExecutionPolicy.container('workspace'),
        ),
      ),
      throwsA(
        isA<WorkerCreationException>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('"goose" cannot run as container/workspace'),
            contains('harness.acp.agents.goose'),
            contains('Select host execution'),
            isNot(contains('anthropic-key')),
          ),
        ),
      ),
    );
    expect(harnessWiring!.executions.runners.where((runner) => runner.providerId == 'goose'), isEmpty);
    expect(harnessWiring!.executions.snapshot.availableWorkers, capacityBefore, reason: 'capacity is released');
    expect(factory.supports('goose'), isTrue, reason: 'the registration itself stays valid for host execution');
  });
}
