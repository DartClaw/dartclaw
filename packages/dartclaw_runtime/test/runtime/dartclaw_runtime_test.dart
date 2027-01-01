import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'headless_runtime_test_support.dart' show armAgentWritableRepository, expectAgentTrapsLive, seedOrphanTask;

void _git(String workingDirectory, List<String> args) {
  final result = Process.runSync('git', args, workingDirectory: workingDirectory);
  if (result.exitCode != 0) throw StateError('git ${args.join(' ')} failed: ${result.stderr}');
}

Never _unexpectedExit(int code) {
  throw StateError('Unexpected exit($code) during runtime composition test');
}

HarnessFactory _harnessFactoryFor(AgentHarness harness) {
  final factory = HarnessFactory();
  factory.register('claude', (_) => harness);
  return factory;
}

DartclawConfig _config(
  String dataDir, {
  GatewayConfig gateway = const GatewayConfig(authMode: 'none'),
  TurnLimitsConfig turnLimits = const TurnLimitsConfig.defaults(),
  TaskConfig tasks = const TaskConfig.defaults(),
}) => DartclawConfig(
  agent: const AgentConfig(provider: 'claude'),
  credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
  providers: ProvidersConfig(entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)}),
  gateway: gateway,
  governance: GovernanceConfig(turnLimits: turnLimits),
  scheduling: const SchedulingConfig(heartbeatEnabled: true),
  server: ServerConfig(dataDir: dataDir, claudeExecutable: Platform.resolvedExecutable),
  tasks: tasks,
);

/// The composition-root contract a caller outside the CLI app depends on:
/// what `headless` omits, what it must still carry, and what `shutdown()` owns.
void main() {
  late Directory tempDir;
  late File configFile;
  late LogService logService;
  late MessageRedactor messageRedactor;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_runtime_composition_');
    configFile = File(p.join(tempDir.path, 'dartclaw.yaml'))..writeAsStringSync('# test config\n');
    messageRedactor = MessageRedactor();
    logService = LogService.fromConfig(
      format: 'human',
      level: 'WARNING',
      redactor: LogRedactor(redactor: messageRedactor),
    );
  });

  tearDown(() async {
    await logService.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<DartclawRuntime> build({
    bool headless = false,
    String? runtimeCwd,
    GatewayConfig gateway = const GatewayConfig(authMode: 'none'),
    TurnLimitsConfig turnLimits = const TurnLimitsConfig.defaults(),
    List<DatabaseBackend>? openedBackends,
    TaskRepository Function(DatabaseBackend)? taskRepositoryFactory,
    AgentHarness? harness,
    TaskConfig tasks = const TaskConfig.defaults(),
    PlatformCapabilities? platformCapabilities,
  }) => DartclawRuntime.build(
    _config(tempDir.path, gateway: gateway, turnLimits: turnLimits, tasks: tasks),
    dataDir: tempDir.path,
    port: 3000,
    harnessFactory: _harnessFactoryFor(harness ?? FakeAgentHarness()),
    taskBackendFactory: headless
        ? null
        : (_) async {
            final backend = await openPreparedTaskBackend();
            openedBackends?.add(backend);
            return backend;
          },
    taskRepositoryFactory: taskRepositoryFactory,
    stderrLine: (_) {},
    exitFn: _unexpectedExit,
    resolvedConfigPath: configFile.path,
    messageRedactor: messageRedactor,
    resolvedAssets: const ResolvedAssets.embedded(),
    headless: headless,
    runtimeCwd: runtimeCwd,
    platformCapabilities: platformCapabilities,
  );

  Future<HeadlessRuntimeStaging> stage() => DartclawRuntime.stageHeadless(
    _config(tempDir.path),
    dataDir: tempDir.path,
    harnessFactory: _harnessFactoryFor(FakeAgentHarness()),
    stderrLine: (_) {},
    exitFn: _unexpectedExit,
    runtimeCwd: tempDir.path,
    providerAuthPreflight: FakeProviderAuthPreflight(),
  );

  test('a headless build omits every ingress and scheduled surface', () async {
    final runtime = await build(headless: true);
    addTearDown(runtime.shutdown);

    expect(runtime.server, isNull, reason: 'no HTTP routes, web UI or server-hosted MCP endpoint');
    expect(runtime.channelManager, isNull);
    expect(runtime.scheduleService, isNull, reason: 'no schedule service means no heartbeat either');
    expect(runtime.tokenService, isNull);
  });

  test('a headless build keeps the full guarded execution and workflow stack', () async {
    final runtime = await build(headless: true);
    addTearDown(runtime.shutdown);

    expect(runtime.harness, isNotNull);
    expect(runtime.executions, isNotNull);
    expect(runtime.workflowRegistry, isNotNull);
    expect(runtime.workflowService, isNotNull);
    expect(runtime.taskService, isNotNull);
    expect(runtime.kvService, isNotNull);
    expect(runtime.agentExecutionRepository, isNotNull);
    expect(runtime.projectService, isNotNull);
  });

  test('the guard audit records a blocked command through the deployment redactor', () async {
    messageRedactor.registerLiterals(['hunter2-signing-secret']);
    final runtime = await build(headless: true);
    addTearDown(runtime.shutdown);

    final timestamp = DateTime.now();
    runtime.eventBus.fire(
      GuardBlockEvent(
        guardName: 'command',
        guardCategory: 'command',
        verdict: 'block',
        verdictMessage: 'Command blocked: interpreter escape',
        hookPoint: 'beforeToolCall',
        toolName: 'shell',
        command: 'perl -e 1 hunter2-signing-secret',
        timestamp: timestamp,
      ),
    );

    final auditFile = File(p.join(tempDir.path, 'audit-${timestamp.toIso8601String().substring(0, 10)}.ndjson'));
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!(auditFile.existsSync() && auditFile.readAsStringSync().contains('perl -e 1'))) {
      if (DateTime.now().isAfter(deadline)) fail('no audit entry for the blocked command');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(auditFile.readAsStringSync(), contains('"command":"perl -e 1 [REDACTED]"'));
  });

  test('a headless build mints no gateway token and advertises no MCP endpoint', () async {
    // `authMode` defaults to `token`, so this is the shape a headless embedder
    // gets without opting out of auth: a secret written to the data directory
    // and every harness pointed at an endpoint nothing serves.
    final runtime = await build(headless: true, gateway: const GatewayConfig());
    addTearDown(runtime.shutdown);

    expect(runtime.tokenService, isNull);
    expect(
      File(p.join(tempDir.path, 'gateway_token')).existsSync(),
      isFalse,
      reason: 'no surface serves the token, so nothing may persist one',
    );
  });

  test('the default build carries the server, and server is non-null exactly when headless is false', () async {
    final runtime = await build();
    addTearDown(runtime.shutdown);

    expect(runtime.server, isNotNull);
    expect(runtime.scheduleService, isNotNull);
  });

  test('a reload refuses a capability the composed platform lacks', () async {
    final runtime = await build(platformCapabilities: PlatformCapabilities(operatingSystem: 'windows'));
    addTearDown(runtime.shutdown);

    expect(
      () => runtime.configNotifier.reload(
        _config(tempDir.path).copyWith(container: const ContainerConfig(enabled: true)),
      ),
      throwsA(isA<UnsupportedCapabilityError>()),
    );
  });

  test('production composition gives the manager and primary runner the configured turn limits', () async {
    const limits = TurnLimitsConfig(stallTimeout: Duration(seconds: 17), turnTimeout: Duration(seconds: 41));
    final runtime = await build(turnLimits: limits);
    addTearDown(runtime.shutdown);

    expect(runtime.server!.turns.turnLimits, limits);
    expect(runtime.requireExecutions.primary!.turnLimits, limits);
  });

  test('a headless workflow composition drives no primary lane and only its scoped providers', () async {
    // The zero-server lane provisions worker runners only. A primary harness
    // would spawn a vendor CLI the run never uses, and an unreferenced provider
    // could let a logged-out one block a run that does not touch it.
    final staging = await stage();
    final runtime = await staging.completeForExecution({'claude'});
    addTearDown(runtime.shutdown);

    expect(runtime.harness, isNull);
    expect(runtime.requireExecutions.primary, isNull);
    expect(runtime.requireExecutions.snapshot.providers.keys, {'claude'});
    expect(runtime.taskExecutor, isNotNull);
  });

  test('a lifecycle-only composition can mutate run state and nothing else', () async {
    // cancel/pause only transition persisted state, so nothing that could
    // dispatch a step may exist: no capacity, no executor, and
    // no turn seam for an agent step to reach.
    final staging = await stage();
    final runtime = await staging.completeForLifecycle();
    addTearDown(runtime.shutdown);

    expect(runtime.workflowService, isNotNull);
    expect(runtime.taskService, isNotNull);
    expect(runtime.harness, isNull);
    expect(runtime.taskExecutor, isNull);

    // The security and harness layers are not composed at all, rather than
    // composed with empty capacity. That is what keeps a `cancel` from running
    // ACP validation subprocesses or touching the container runtime because of
    // a misconfiguration the verb has no use for.
    expect(runtime.executions, isNull);
    expect(runtime.resetService, isNull);
    expect(runtime.selfImprovement, isNull);
    expect(runtime.containerAuthorities, isNull);

    // And reading one refuses by name instead of throwing a bare null error.
    expect(
      () => runtime.requireExecutions,
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(contains('executions'), contains('lifecycle-only')),
        ),
      ),
    );
  });

  test('the coordinator serves a workflow execution with a real worker in headless composition', () async {
    final staging = await stage();
    final runtime = await staging.completeForExecution({'claude'});
    addTearDown(runtime.shutdown);

    final lease = await runtime.requireExecutions.acquire(
      const ExecutionRequest(
        sessionId: 'workflow-session',
        providerId: 'claude',
        surface: ExecutionSurface.workflow,
        policy: ExecutionPolicy.host(),
      ),
    );
    expect(lease, isNotNull);
    expect(lease!.runner, isNotNull);
    expect(lease.runner.harness.state, WorkerState.idle);
    await lease.release();
  });

  test('a headless embedder keeps the managed-workspace posture and sweeps no repository', () async {
    // `stageHeadless` is the zero-server door; `build(headless: true)` is the
    // embedder's. Only the former force-removes worktrees and deletes branches
    // at teardown, and it does that to the repository it was pointed at — so an
    // embedder pointed at a repository must find it untouched afterwards.
    final repoDir = Directory(p.join(tempDir.path, 'embedder-repo'))..createSync(recursive: true);
    _git(repoDir.path, ['init', '-b', 'main']);
    _git(repoDir.path, ['config', 'user.name', 'Test User']);
    _git(repoDir.path, ['config', 'user.email', 'test@example.com']);
    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('hello\n');
    _git(repoDir.path, ['add', 'README.md']);
    _git(repoDir.path, ['commit', '-m', 'initial']);
    // The name the sweep derives from the run id, so a sweep that ran would
    // delete exactly this branch.
    _git(repoDir.path, ['branch', 'dartclaw/workflow/embedderrun']);

    // The sweep only looks at tasks carrying a workflow run id, so give it one.
    await seedOrphanTask(_config(tempDir.path), taskId: 'embedder-task', runId: 'embedderrun');
    final runtime = await build(headless: true, runtimeCwd: repoDir.path);

    await runtime.shutdown();

    final branches = Process.runSync('git', ['branch', '--list'], workingDirectory: repoDir.path).stdout as String;
    expect(branches, contains('dartclaw/workflow/embedderrun'), reason: 'an embedder build must delete no branch');
  });

  group('a runtime started from its data directory', () {
    // The `dartclaw service install` layout: `serve` starts in the data directory,
    // whose workspace every workspace container mounts read-write, `.git/` included.
    late String workspace;
    late String marker;
    late DartclawRuntime runtime;
    late FakeAgentHarness harness;

    setUp(() async {
      workspace = p.join(tempDir.path, 'workspace');
      marker = p.join(tempDir.path, 'agent-command-ran');
      armAgentWritableRepository(workspace, marker);
      harness = FakeAgentHarness();
      runtime = await build(
        runtimeCwd: tempDir.path,
        taskRepositoryFactory: (_) => InMemoryTaskRepository(),
        harness: harness,
      );
      addTearDown(runtime.shutdown);
      runtime.taskExecutor!.stopPolling();
    });

    Future<Task?> runUntil(Task task, bool Function(TaskStatus status) settledWhen) async {
      await runtime.taskExecutor!.pollOnce();
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      Task? current;
      while (DateTime.now().isBefore(deadline)) {
        current = await runtime.taskService.get(task.id);
        if (current != null && settledWhen(current.status)) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      return current;
    }

    void expectRefusedBeforeGit(Task? settled) {
      expect(File(marker).existsSync(), isFalse, reason: 'host Git ran a command the agent wrote into the workspace');
      expect(settled?.status, TaskStatus.failed);
      expect(settled?.retryCount, 0, reason: 'no retry can find a local repository');
      expect(settled?.worktreeJson, isNull);
      expect(
        settled?.configJson['errorSummary'],
        allOf(contains('no local repository'), contains('registered project')),
      );
      expectAgentTrapsLive(workspace, marker);
    }

    test('refuses a no-project worktree task before host Git runs', () async {
      final task = await runtime.taskService.create(
        id: 'no-project-worktree',
        origin: const RunOrigin(surface: 'api'),
        title: 'No-project worktree task',
        description: 'Must fail at worktree setup.',
        autoStart: true,
        provider: 'claude',
        maxRetries: 2,
        configJson: const {'needsWorktree': true},
      );

      expectRefusedBeforeGit(await runUntil(task, (status) => status == TaskStatus.failed));
    });

    test('refuses a task naming _local before host Git runs', () async {
      final task = await runtime.taskService.create(
        id: 'explicit-local',
        origin: const RunOrigin(surface: 'api'),
        title: 'Explicit _local task',
        description: 'Must fail at project resolution.',
        autoStart: true,
        provider: 'claude',
        projectId: '_local',
        maxRetries: 2,
        configJson: const {'readOnly': true},
      );

      expectRefusedBeforeGit(await runUntil(task, (status) => status == TaskStatus.failed));
    });

    for (final withRegisteredProject in [false, true]) {
      final label = withRegisteredProject ? ' beside a registered default project' : '';
      test('runs a read-only no-project task without a Git baseline in the workspace$label', () async {
        if (withRegisteredProject) {
          // The default project a task without a projectId resolves; it still runs in the runtime directory.
          final repository = Directory.systemTemp.createTempSync('dartclaw_registered_project_');
          addTearDown(() => repository.deleteSync(recursive: true));
          Process.runSync('git', ['init', '-q', '-b', 'main'], workingDirectory: repository.path);
          await runtime.projectService.create(name: 'registered', localPath: repository.path);
          expect((await runtime.projectService.defaultProject)?.id, 'registered');
        }
        final task = await runtime.taskService.create(
          id: 'read-only-no-project',
          origin: const RunOrigin(surface: 'api'),
          title: 'Read-only task',
          description: 'Looks around the workspace.',
          autoStart: true,
          provider: 'claude',
          configJson: const {'readOnly': true},
        );

        await runtime.taskExecutor!.pollOnce();
        // The baseline is taken before the turn, so a started turn means it was decided.
        await harness.turnInvoked.timeout(const Duration(seconds: 5));

        expect(File(marker).existsSync(), isFalse, reason: 'the read-only baseline ran host Git in the workspace');
        expect((await runtime.taskService.get(task.id))?.status, TaskStatus.running);
        harness.completeSuccess();
        expectAgentTrapsLive(workspace, marker);
      });
    }
  });

  for (final (how, completionAction, reviewMode) in [
    ('tasks.completion_action: accept', 'accept', null),
    ('its own reviewMode: auto-accept', 'review', 'auto-accept'),
  ]) {
    test(
      'a no-project worktree task beside a registered default project diffs and accepts into that project by $how',
      () async {
        // The `dartclaw service install` layout: no local repository, so the default
        // project is the registered one, and every step after the worktree must use it.
        final workspace = p.join(tempDir.path, 'workspace');
        final marker = p.join(tempDir.path, 'agent-command-ran');
        armAgentWritableRepository(workspace, marker);
        final repository = Directory.systemTemp.createTempSync('dartclaw_registered_project_');
        addTearDown(() => repository.deleteSync(recursive: true));
        _git(repository.path, ['init', '-b', 'main']);
        _git(repository.path, ['config', 'user.name', 'Test User']);
        _git(repository.path, ['config', 'user.email', 'test@example.com']);
        File(p.join(repository.path, 'README.md')).writeAsStringSync('hello\n');
        _git(repository.path, ['add', 'README.md']);
        _git(repository.path, ['commit', '-m', 'initial']);
        // Accepting a project-backed task pushes its branch to the project's remote.
        final origin = Directory.systemTemp.createTempSync('dartclaw_registered_origin_');
        addTearDown(() => origin.deleteSync(recursive: true));
        _git(origin.path, ['init', '--bare', '-b', 'main']);
        _git(repository.path, ['remote', 'add', 'origin', origin.path]);
        _git(repository.path, ['push', '-q', 'origin', 'main']);
        final harness = FakeAgentHarness();
        final runtime = await build(
          runtimeCwd: tempDir.path,
          taskRepositoryFactory: (_) => InMemoryTaskRepository(),
          harness: harness,
          tasks: TaskConfig(completionAction: completionAction),
        );
        addTearDown(runtime.shutdown);
        runtime.taskExecutor!.stopPolling();
        await runtime.projectService.create(name: 'registered', localPath: repository.path);
        expect(runtime.localRepositoryDir, isNull);
        expect((await runtime.projectService.defaultProject)?.id, 'registered');

        final task = await runtime.taskService.create(
          id: 'default-project-worktree',
          origin: const RunOrigin(surface: 'api'),
          title: 'Default-project worktree task',
          description: 'Adds a file.',
          autoStart: true,
          provider: 'claude',
          configJson: {'needsWorktree': true, 'reviewMode': ?reviewMode},
        );
        await runtime.taskExecutor!.pollOnce();
        await harness.turnInvoked.timeout(const Duration(seconds: 5));
        final worktree = (await runtime.taskService.get(task.id))!.worktreeJson!;
        final worktreePath = worktree['path'] as String;
        final branch = Process.runSync('git', [
          'rev-parse',
          '--verify',
          'refs/heads/${worktree['branch']}',
        ], workingDirectory: repository.path);
        expect(branch.exitCode, 0, reason: 'the worktree is created from the registered project');
        File(p.join(worktreePath, 'agent.txt')).writeAsStringSync('from the agent\n');
        harness.completeSuccess();

        final deadline = DateTime.now().add(const Duration(seconds: 10));
        Task? settled;
        while (DateTime.now().isBefore(deadline)) {
          settled = await runtime.taskService.get(task.id);
          if (settled != null && (settled.status.terminal || settled.status == TaskStatus.accepted)) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(settled?.status, TaskStatus.accepted, reason: '${settled?.configJson}');
        final diff = (await runtime.taskService.listArtifacts(task.id)).where((a) => a.kind == ArtifactKind.diff);
        expect(diff, hasLength(1), reason: 'the diff is collected against the registered project');
        expect(File(diff.single.path).readAsStringSync(), contains('agent.txt'));
        final pushed = Process.runSync('git', [
          'show',
          '${worktree['branch']}:agent.txt',
        ], workingDirectory: origin.path);
        expect(pushed.exitCode, 0, reason: "accept pushes the registered project's branch: ${pushed.stderr}");
        expect(File(marker).existsSync(), isFalse, reason: 'host Git ran in the workspace');
        expectAgentTrapsLive(workspace, marker);
      },
    );
  }

  group('an auto-accept worktree task of the local repository', () {
    late Directory repository;
    late FakeAgentHarness harness;
    late DartclawRuntime runtime;

    setUp(() async {
      repository = Directory.systemTemp.createTempSync('dartclaw_local_repository_');
      addTearDown(() => repository.deleteSync(recursive: true));
      _git(repository.path, ['init', '-b', 'main']);
      _git(repository.path, ['config', 'user.name', 'Test User']);
      _git(repository.path, ['config', 'user.email', 'test@example.com']);
      File(p.join(repository.path, 'README.md')).writeAsStringSync('hello\n');
      _git(repository.path, ['add', 'README.md']);
      _git(repository.path, ['commit', '-m', 'initial']);
      harness = FakeAgentHarness();
      runtime = await build(
        runtimeCwd: repository.path,
        taskRepositoryFactory: (_) => InMemoryTaskRepository(),
        harness: harness,
      );
      addTearDown(runtime.shutdown);
      runtime.taskExecutor!.stopPolling();
    });

    Future<Task> complete(void Function(String worktreePath) agentWork) async {
      await runtime.taskService.create(
        id: 'local-worktree',
        origin: const RunOrigin(surface: 'api'),
        title: 'Local worktree task',
        description: 'Changes the README.',
        autoStart: true,
        provider: 'claude',
        configJson: const {'needsWorktree': true, 'reviewMode': 'auto-accept'},
      );
      await runtime.taskExecutor!.pollOnce();
      await harness.turnInvoked.timeout(const Duration(seconds: 5));
      agentWork((await runtime.taskService.get('local-worktree'))!.worktreeJson!['path'] as String);
      harness.completeSuccess();
      await runtime.taskExecutor!.drain();
      return (await runtime.taskService.get('local-worktree'))!;
    }

    void commitReadme(String checkout, String text) {
      File(p.join(checkout, 'README.md')).writeAsStringSync(text);
      _git(checkout, ['commit', '-am', 'change the README']);
    }

    String readmeOnMain() =>
        Process.runSync('git', ['show', 'main:README.md'], workingDirectory: repository.path).stdout as String;

    test('is merged before it is accepted', () async {
      final task = await complete((worktree) => commitReadme(worktree, 'from the agent\n'));

      expect(task.status, TaskStatus.accepted);
      expect(readmeOnMain(), 'from the agent\n');
      expect(Directory(task.worktreeJson!['path'] as String).existsSync(), isFalse);
    });

    test('is committed and merged when the agent left its changes uncommitted', () async {
      final task = await complete((worktree) {
        File(p.join(worktree, 'README.md')).writeAsStringSync('from the agent\n');
        File(p.join(worktree, 'new.txt')).writeAsStringSync('new\n');
      });

      expect(task.status, TaskStatus.accepted);
      expect(readmeOnMain(), 'from the agent\n');
      final files = Process.runSync('git', ['ls-tree', '--name-only', 'main'], workingDirectory: repository.path);
      expect(files.stdout, contains('new.txt'));
      expect(Directory(task.worktreeJson!['path'] as String).existsSync(), isFalse);
    });

    test('waits in review with nothing merged when it changes an execution surface', () async {
      final task = await complete((worktree) {
        commitReadme(worktree, 'from the agent\n');
        File(p.join(worktree, '.mcp.json')).writeAsStringSync('{}');
      });

      expect(task.status, TaskStatus.review);
      expect(readmeOnMain(), 'hello\n');
    });

    test('waits in review with its worktree when the merge conflicts', () async {
      final task = await complete((worktree) {
        commitReadme(worktree, 'from the agent\n');
        commitReadme(repository.path, 'from someone else\n');
      });

      expect(task.status, TaskStatus.review);
      expect(readmeOnMain(), 'from someone else\n');
      expect(File(p.join(task.worktreeJson!['path'] as String, 'README.md')).readAsStringSync(), 'from the agent\n');
    });
  });

  test('a completion that fails leaves the staging owning teardown', () async {
    // Between "a completion started" and "a runtime exists" nobody else can
    // close the checkpoint: the caller's `finally` only has the staging.
    final staging = await stage();

    await expectLater(
      staging.completeForExecution({'not-configured'}),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('not-configured'))),
    );
    expect(await staging.loadWorkflowRun('missing'), isNull);
    await staging.dispose();

    await expectLater(
      () => staging.loadWorkflowRun('missing'),
      throwsStateError,
      reason: 'the standalone checkpoint was left open',
    );
  });

  test('shutdown stops the scheduled lane and closes the shared database', () async {
    final openedBackends = <DatabaseBackend>[];
    final runtime = await build(openedBackends: openedBackends);

    await runtime.shutdown();

    expect(openedBackends, hasLength(1));
    for (final backend in openedBackends) {
      await expectLater(() => backend.query('SELECT 1'), throwsStateError);
    }
    // Every post-server disposal step is best-effort: a second shutdown drives
    // each one against an already-disposed service, so anything that rethrew
    // instead of logging would surface here.
    await expectLater(runtime.shutdown(), completes);
  });
}
