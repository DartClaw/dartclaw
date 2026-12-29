import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart' show OnErrorPolicy, WorkflowTaskType;

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        DartclawRuntime,
        AssetSource,
        DartclawRuntimeExecutionStack,
        ResolvedAssets,
        WorkflowStartPreconditionException,
        WorkspaceService,
        dartclawVersion;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OutputConfig,
        OutputFormat,
        PluginState,
        WorkflowDefinition,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowStep,
        WorkflowVariable,
        WorkflowRun;
import 'package:dartclaw_workflow/testing.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'headless_runtime_test_support.dart';
import 'memory_wiring_test_support.dart';

void expectNoPersonalMemoryArtifacts(DartclawConfig config) {
  for (final path in [
    p.join(config.server.dataDir, 'search.db'),
    p.join(config.workspaceDir, '.dartclaw-memory-index.json'),
    p.join(config.workspaceDir, '.dartclaw-memory-corpus.json'),
    p.join(config.workspaceDir, '.dartclaw-memory-transaction.json'),
    p.join(config.workspaceDir, 'MEMORY.audit.md'),
  ]) {
    expect(File(path).existsSync(), isFalse, reason: path);
  }
  for (final path in [
    p.join(config.workspaceDir, '.dartclaw-memory-transaction'),
    p.join(config.workspaceDir, 'memory'),
  ]) {
    expect(Directory(path).existsSync(), isFalse, reason: path);
  }
}

/// An agent that finishes every turn at once, first handing [onTurn] the directory the turn runs in.
final class _DirectoryReportingHarness extends FakeAgentHarness {
  new(this.onTurn);

  final void Function(String directory) onTurn;

  @override
  Future<TurnResult> turn({
    required String sessionId,
    required List<Map<String, dynamic>> messages,
    required String systemPrompt,
    String? agentId,
    Map<String, dynamic>? mcpServers,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? directory,
    String? model,
    String? effort,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
  }) async {
    onTurn(directory!);
    return const TurnResult(finalText: 'Done.');
  }
}

void main() {
  late Directory tempDir;
  late HeadlessRuntimeFixture fixture;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_headless_runtime_test_');
    fixture = HeadlessRuntimeFixture(tempDir);
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('headless execution preserves serving orphan records', () async {
    final statePath = p.join(tempDir.path, 'turn_state.json');
    await openTurnStateStore(statePath).set('serving-session', 'serving-turn', DateTime.utc(2026, 9, 1));
    final before = File(statePath).readAsBytesSync();
    await fixture.runtime(fixture.config());
    expect(File(statePath).readAsBytesSync(), before);
  });

  test('TI01 base-service phase completes registry without starting any harness', () async {
    // Every registered provider's start() throws; the base-service phase must
    // load the registry without reaching any harness.start().
    final workflowsDir = Directory(p.join(tempDir.path, 'workflows', 'custom'))..createSync(recursive: true);
    File(p.join(workflowsDir.path, 'ci-demo.yaml')).writeAsStringSync('''
name: ci-demo
description: Demo standalone workflow
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    prompt: |
      printf 'ok\\n'
''');

    final staging = await fixture.stage(
      fixture.config(),
      harnessFactory: throwOnStartHarnessFactory(const ['claude', 'codex']),
    );

    expect(staging.workflowRegistry.getByName('ci-demo'), isNotNull);
  });

  test('standalone lifecycle wiring leaves personal memory untouched and absent', () async {
    final config = fixture.config();
    final memory = seedInvalidCurrentMemory(config.workspaceDir);
    final before = memory.readAsBytesSync();
    final staging = await fixture.stage(config, autoDispose: false);
    final runtime = await staging.completeForLifecycle();
    addTearDown(runtime.shutdown);

    expect(runtime.selfImprovement, isNull);
    expect(memory.readAsBytesSync(), before);
    expectNoPersonalMemoryArtifacts(config);
  });

  test('standalone workflow workers expose no DartClaw personal-memory capability', () async {
    final workflowWorkspace = Directory(p.join(tempDir.path, 'workflow-workspace'))..createSync(recursive: true);
    final projectInstructions = File(p.join(workflowWorkspace.path, 'AGENTS.md'));
    final config = fixture.config(
      providers: const ProvidersConfig(entries: {'claude': ProviderEntry(executable: 'claude', poolSize: 1)}),
      workflow: WorkflowConfig(workspaceDir: workflowWorkspace.path),
    );
    final memory = seedInvalidCurrentMemory(config.workspaceDir);
    final before = memory.readAsBytesSync();
    final captured = <HarnessFactoryConfig>[];
    final worker = FakeAgentHarness();
    final factory = HarnessFactory()
      ..register('claude', (factoryConfig) {
        if (factoryConfig.cwd == '/') return FakeAgentHarness();
        captured.add(factoryConfig);
        return worker;
      });
    final runtime = await fixture.runtime(config, harnessFactory: factory, autoDispose: false);
    addTearDown(runtime.shutdown);
    runtime.taskExecutor!.stopPolling();

    final unrelated = await runtime.taskService.create(
      id: 'unrelated-generic-task',
      origin: const RunOrigin(surface: 'cli'),
      title: 'Unrelated generic task',
      description: 'Must remain queued during standalone workflow execution.',
      autoStart: true,
      provider: 'claude',
      configJson: const {'needsWorktree': false},
    );

    final run = await runtime.workflowService.start(
      const WorkflowDefinition(
        name: 'memory-free-worker',
        description: 'Runs one standalone workflow turn',
        steps: [
          WorkflowStep(id: 'run', name: 'Run', taskType: WorkflowTaskType.agent, prompts: ['Inspect the project.']),
        ],
      ),
      const {},
      origin: const RunOrigin(surface: 'cli'),
    );
    final taskDeadline = DateTime.now().add(const Duration(seconds: 5));
    while ((await runtime.taskService.list()).every((task) => task.workflowRunId != run.id) &&
        DateTime.now().isBefore(taskDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect((await runtime.taskService.list()).any((task) => task.workflowRunId == run.id), isTrue);
    unawaited(runtime.taskExecutor!.pollOnce());
    await worker.turnInvoked.timeout(const Duration(seconds: 5));

    expect((await runtime.taskService.get(unrelated.id))?.status, TaskStatus.queued);
    expect(captured, hasLength(1));
    final factoryConfig = captured.single;
    expect(factoryConfig.harnessConfig.appendSystemPrompt, isNot(contains('Memory retrieval')));
    expect(factoryConfig.harnessConfig.appendSystemPrompt, isNot(contains('memory_read')));
    expect(worker.lastSystemPrompt, isNot(contains('Memory retrieval')));
    expect(worker.lastSystemPrompt, isNot(contains('memory_read')));
    expect(worker.lastDirectory, workflowWorkspace.path);
    expect(factoryConfig.ownMcpToolCanonicals.keys.where((name) => name.startsWith('memory_')), isEmpty);
    expect(runtime.selfImprovement, isNull);

    worker.completeSuccess(const TurnResult(finalText: 'Done.'));
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while ((await runtime.workflowService.get(run.id))?.status != WorkflowRunStatus.completed &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect((await runtime.workflowService.get(run.id))?.status, WorkflowRunStatus.completed);
    expect((await runtime.taskService.get(unrelated.id))?.status, TaskStatus.queued);
    expect(worker.turnCallCount, 1);
    final task = (await runtime.taskService.list()).singleWhere((candidate) => candidate.workflowRunId == run.id);
    expect(task.agentExecution?.workspaceDir, workflowWorkspace.path);
    expect(projectInstructions.readAsStringSync(), contains('# DartClaw Workflow Step'));
    expect(memory.readAsBytesSync(), before);
    expectNoPersonalMemoryArtifacts(config);
  });

  test('loads canonical custom workflows without legacy deprecation warning', () async {
    final workflowsDir = Directory(p.join(tempDir.path, 'workflows', 'custom'))..createSync(recursive: true);
    File(p.join(workflowsDir.path, 'my-review.yaml')).writeAsStringSync('''
name: my-review
description: Local review workflow
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    prompt: |
      printf 'ok\\n'
''');
    final records = <LogRecord>[];
    final previousLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    final sub = Logger.root.onRecord.listen(records.add);
    addTearDown(() async {
      await sub.cancel();
      Logger.root.level = previousLevel;
    });

    final staging = await fixture.stage(fixture.config());

    expect(staging.workflowRegistry.getByName('my-review'), isNotNull);
    expect(
      records.where((record) => record.level == Level.WARNING && record.message.toLowerCase().contains('deprecated')),
      isEmpty,
    );
  });

  test('loads custom workflows with missing skills and fails at runtime preflight', () async {
    final workspaceWorkflowsDir = Directory(p.join(tempDir.path, 'workflows', 'custom'))..createSync(recursive: true);
    File(p.join(workspaceWorkflowsDir.path, 'invalid.yaml')).writeAsStringSync('''
name: invalid-missing-skill
description: Should load but fail at runtime preflight
steps:
  - id: review
    name: Review
    skill: missing-skill
''');

    final wired = await fixture.runtime(
      fixture.config(),
      skillIntrospector: FakeSkillIntrospector({
        'claude': {'andthen:review'},
      }),
    );

    final definition = wired.workflowRegistry.getByName('invalid-missing-skill');
    expect(definition, isNotNull);

    final failed = Completer<WorkflowRunStatusChangedEvent>();
    final sub = wired.eventBus
        .on<WorkflowRunStatusChangedEvent>()
        .where((event) => event.newStatus == WorkflowRunStatus.failed)
        .listen((event) {
          if (!failed.isCompleted) {
            failed.complete(event);
          }
        });
    addTearDown(sub.cancel);

    final run = await wired.workflowService.start(definition!, const {}, origin: const RunOrigin(surface: 'cli'));
    final event = await failed.future.timeout(const Duration(seconds: 5));

    expect(event.runId, run.id);
    final failedRun = await wired.workflowService.get(run.id);
    expect(failedRun?.errorMessage, contains('Missing skills for provider "claude": missing-skill'));
    expect(await wired.taskService.list(), isEmpty);
  });

  test('loads legacy workflow yaml files directly under the data-dir workflows folder and warns', () async {
    final workflowsDir = Directory(p.join(tempDir.path, 'workflows'))..createSync(recursive: true);
    File(p.join(workflowsDir.path, 'my-review.yaml')).writeAsStringSync('''
name: my-review
description: Local review workflow
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    prompt: |
      printf 'ok\\n'
''');
    final records = <LogRecord>[];
    final previousLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    final sub = Logger.root.onRecord.listen(records.add);
    addTearDown(() async {
      await sub.cancel();
      Logger.root.level = previousLevel;
    });

    final wired = await fixture.runtime(fixture.config());

    expect(wired.workflowRegistry.getByName('my-review'), isNotNull);
    final warnings = records
        .where(
          (record) =>
              record.level == Level.WARNING &&
              record.message.toLowerCase().contains('deprecated') &&
              record.message.contains('workflows/custom'),
        )
        .toList();
    expect(warnings, hasLength(1));
  });

  test('built-ins come from supplied assets, else the checkout, which prefer-source puts first', () async {
    String definitions(String root, String description) {
      final dir = p.join(fixture.reposDir.path, root, 'packages/dartclaw_workflow/lib/src/workflow/definitions');
      File(p.join(dir, 'implement-plan.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          'name: implement-plan\ndescription: $description\nsteps:\n  - id: a\n    name: A\n    prompt: Do it.\n',
        );
      return dir;
    }

    final supplied = definitions('supplied', 'From supplied assets');
    definitions('checkout', 'From the checkout');
    final repository = fixture.seedGitRepo('repository');

    Future<String> description({String? suppliedDir, bool preferSourceTree = false}) => IOOverrides.runZoned(() async {
      final staging = await fixture.stage(
        fixture.config(),
        runtimeCwd: repository.path,
        resolvedAssets: ResolvedAssets(
          templatesDir: null,
          staticDir: null,
          workflowsDir: suppliedDir,
          source: AssetSource.embedded,
        ),
        preferSourceTreeAssets: preferSourceTree,
      );
      return staging.workflowRegistry.getByName('implement-plan')!.description;
    }, getCurrentDirectory: () => Directory(p.join(fixture.reposDir.path, 'checkout')));

    expect(await description(suppliedDir: supplied), 'From supplied assets');
    expect(await description(), 'From the checkout');
    expect(await description(suppliedDir: supplied, preferSourceTree: true), 'From the checkout');
  });

  test('a retired built-in directory is reported on stderr once', () async {
    final retiredDir = Directory(p.join(tempDir.path, 'workflows', 'built-in'))..createSync(recursive: true);
    final errors = <String>[];

    await fixture.stage(fixture.config(), stderrLine: errors.add);
    expect(errors, [allOf(contains(retiredDir.path), contains('no longer read'))]);

    errors.clear();
    await fixture.stage(fixture.config(), stderrLine: errors.add);
    expect(errors, isEmpty);
  });

  test("a project's workflow definition wins over the canonical custom one for that project only", () async {
    final customDir = Directory(p.join(tempDir.path, 'workflows', 'custom'))..createSync(recursive: true);
    File(p.join(customDir.path, 'dup.yaml')).writeAsStringSync('''
name: dup
description: Custom workflow
steps:
  - id: custom-step
    name: Custom Step
    prompt: Custom.
''');
    final projectDir = Directory(p.join(tempDir.path, 'live-project'))..createSync(recursive: true);
    final projectWorkflowsDir = Directory(p.join(projectDir.path, 'workflows'))..createSync(recursive: true);
    File(p.join(projectWorkflowsDir.path, 'dup.yaml')).writeAsStringSync('''
name: dup
description: Project workflow
steps:
  - id: project-step
    name: Project Step
    prompt: Project.
''');

    final cfg = fixture.config(
      projects: ProjectConfig(
        definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path)},
      ),
    );
    final staging = await fixture.stage(cfg);

    final registry = staging.workflowRegistry;
    expect(registry.getByName('dup', projectId: 'alpha')?.description, 'Project workflow');
    expect(registry.getByName('dup')?.description, 'Custom workflow');
  });

  test('loads per-project workflows from configured localPath directories', () async {
    final projectDir = Directory(p.join(tempDir.path, 'live-project'))..createSync(recursive: true);
    final workflowsDir = Directory(p.join(projectDir.path, 'workflows'))..createSync(recursive: true);
    File(p.join(workflowsDir.path, 'local-only.yaml')).writeAsStringSync('''
name: local-only
description: Loaded from a localPath project
steps:
  - id: check
    name: Check
    type: agent
    prompt: |
      Say OK.
''');

    final cfg = fixture.config(
      projects: ProjectConfig(
        definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path)},
      ),
    );

    final wired = await fixture.runtime(
      cfg,
      skillIntrospector: FakeSkillIntrospector({
        'claude': {'andthen:review'},
      }),
    );

    expect(wired.workflowRegistry.getByName('local-only', projectId: 'alpha'), isNotNull);
    expect(wired.workflowRegistry.getByName('local-only'), isNull);
  });

  test('workflow start rejects local-path branch mismatch even when BRANCH matches the observed branch', () async {
    final projectDir = fixture.seedGitRepo('live-project');
    runGitSync(projectDir.path, ['checkout', '-b', 'feature/local']);

    final cfg = fixture.config(
      projects: ProjectConfig(
        definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path, branch: 'main')},
      ),
    );

    final wired = await fixture.runtime(cfg);

    final definition = branchGuardDefinition();

    await expectLater(
      () => wired.workflowService.start(definition, const {
        'PROJECT': 'alpha',
        'BRANCH': 'feature/local',
      }, origin: const RunOrigin(surface: 'cli')),
      throwsA(
        isA<WorkflowStartPreconditionException>().having(
          (error) => error.message,
          'message',
          allOf([contains('feature/local'), contains('expected "main"')]),
        ),
      ),
    );
  });

  test('workflow start rejects option-shaped BRANCH before git ref lookup', () async {
    final projectDir = fixture.seedGitRepo('local-project');

    final cfg = fixture.config(
      projects: ProjectConfig(
        definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path, branch: 'main')},
      ),
    );

    final wired = await fixture.runtime(cfg);

    final definition = branchGuardDefinition();

    await expectLater(
      () => wired.workflowService.start(definition, const {
        'PROJECT': 'alpha',
        'BRANCH': '--upload-pack=/tmp/pwn',
      }, origin: const RunOrigin(surface: 'cli')),
      throwsArgumentError,
    );
  });

  test('workflow start infers BRANCH from HEAD for local-path projects when branch is omitted', () async {
    final projectDir = fixture.seedGitRepo('live-project');
    runGitSync(projectDir.path, ['checkout', '-b', 'feature/local']);

    final cfg = fixture.config(
      projects: ProjectConfig(
        definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path, branch: '')},
      ),
    );

    final wired = await fixture.runtime(cfg);

    final definition = branchGuardDefinition();

    final run = await wired.workflowService.start(definition, const {
      'PROJECT': 'alpha',
    }, origin: const RunOrigin(surface: 'cli'));
    expect(run.variablesJson['BRANCH'], 'feature/local');
  });

  test('workflow start propagates the configured workflow workspace into created tasks', () async {
    final workflowWorkspaceDir = Directory(p.join(tempDir.path, 'workflow-workspace'))..createSync(recursive: true);
    File(p.join(workflowWorkspaceDir.path, 'AGENTS.md')).writeAsStringSync('CLI workflow workspace rules');

    final cfg = fixture.config(workflow: WorkflowConfig(workspaceDir: workflowWorkspaceDir.path));

    final wired = await fixture.runtime(
      cfg,
      skillIntrospector: FakeSkillIntrospector({
        'claude': {'andthen:review'},
      }),
    );

    final definition = WorkflowDefinition(
      name: 'two-prompt-review',
      description: 'Two prompts in one step',
      steps: const [
        WorkflowStep(
          id: 'review',
          name: 'Review',
          taskType: WorkflowTaskType.agent,
          skill: 'andthen:review',
          prompts: ['Inspect the change set.', 'Re-check the follow-up output.'],
        ),
      ],
    );

    Task? createdTask;
    final sub = wired.eventBus
        .on<TaskStatusChangedEvent>()
        .where((event) => event.newStatus == TaskStatus.queued)
        .listen((event) async {
          createdTask = await wired.taskService.get(event.taskId);
        });

    final run = await wired.workflowService.start(definition, const {}, origin: const RunOrigin(surface: 'cli'));
    await waitFor(() => createdTask != null);
    await sub.cancel();

    expect(createdTask?.agentExecution?.workspaceDir, workflowWorkspaceDir.path);
    await wired.workflowService.cancel(run.id);
  });

  test('configures independent provider capacities without constructing harnesses', () async {
    final capturedByProvider = <String, List<HarnessFactoryConfig>>{};
    final factory = capturingHarnessFactory(capturedByProvider, ['codex', 'claude']);

    final cfg = fixture.config(
      agent: const AgentConfig(provider: 'codex'),
      providers: const ProvidersConfig(
        entries: {
          'codex': ProviderEntry(executable: 'codex', poolSize: 3),
          'claude': ProviderEntry(executable: 'claude', poolSize: 1),
        },
      ),
    );

    final wired = await fixture.runtime(cfg, harnessFactory: factory, providers: {'codex', 'claude'});

    expect(capturedByProvider, isEmpty);
    expect(wired.requireExecutions.primary, isNull);
    expect(wired.requireExecutions.snapshot.providers['codex']!.configured, 3);
    expect(wired.requireExecutions.snapshot.providers['claude']!.configured, 1);
    expect(wired.requireExecutions.snapshot.cachedWorkers, 0);
  });

  test('standalone single-provider wiring creates no primary or worker', () async {
    final captured = <HarnessFactoryConfig>[];
    final factory = HarnessFactory()
      ..register('claude', (config) {
        if (config.cwd != '/') captured.add(config);
        return FakeAgentHarness();
      });

    final cfg = fixture.config(
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
    );

    final wired = await fixture.runtime(cfg, harnessFactory: factory);

    expect(captured, isEmpty);
    expect(wired.requireExecutions.primary, isNull);
    expect(wired.requireExecutions.snapshot.providers['claude']!.configured, 1);
    expect(wired.requireExecutions.snapshot.availableWorkers, 1);
  });

  test('standalone capacity is scoped to referenced providers', () async {
    final capturedByProvider = <String, List<HarnessFactoryConfig>>{};
    final factory = capturingHarnessFactory(capturedByProvider, ['claude', 'goose']);

    final cfg = fixture.config(
      providers: const ProvidersConfig(entries: {'goose': ProviderEntry(executable: 'goose', poolSize: 1)}),
    );

    final wired = await fixture.runtime(cfg, harnessFactory: factory, providers: {'goose'});

    expect(capturedByProvider, isEmpty);
    expect(wired.requireExecutions.snapshot.providers.keys, {'goose'});
    expect(wired.requireExecutions.snapshot.providers['goose']!.configured, 1);
  });

  test('standalone unknown provider fails without default-provider fallback', () async {
    final capturedByProvider = <String, int>{};
    final factory = HarnessFactory()
      ..register('claude', (config) {
        if (config.cwd != '/') {
          capturedByProvider.update('claude', (count) => count + 1, ifAbsent: () => 1);
        }
        return FakeAgentHarness();
      });

    final cfg = fixture.config(
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
    );

    final staging = await fixture.stage(cfg, harnessFactory: factory);

    await expectLater(
      () => staging.completeForExecution({'goose'}),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('Provider "goose"'))),
    );
    expect(capturedByProvider, isEmpty);
  });

  test('standalone built-in provider also requires configured capacity', () async {
    final factory = capturingHarnessFactory(<String, List<HarnessFactoryConfig>>{}, ['claude', 'codex']);
    final cfg = fixture.config(
      providers: const ProvidersConfig(entries: {'claude': ProviderEntry(executable: 'claude', poolSize: 1)}),
    );
    final staging = await fixture.stage(cfg, harnessFactory: factory);

    await expectLater(
      () => staging.completeForExecution({'codex'}),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('Provider "codex"'))),
    );
  });

  test(
    'staging, a project run and a story worktree write no skill into the data directory, the project or the worktree',
    () async {
      const definition = WorkflowDefinition(
        name: 'story-worktrees',
        description: 'Runs one story in a worktree of its own',
        project: 'app',
        gitStrategy: WorkflowGitStrategy(
          worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.auto),
          promotion: 'none',
        ),
        steps: [
          WorkflowStep(
            id: 'stories',
            name: 'Stories',
            taskType: WorkflowTaskType.bash,
            prompts: ['printf \'["first"]\''],
            outputs: {'stories': OutputConfig(format: OutputFormat.json)},
          ),
          WorkflowStep(
            id: 'pipeline',
            name: 'Pipeline',
            mapOver: 'stories',
            maxParallel: 2,
            foreachSteps: ['implement'],
          ),
          WorkflowStep(
            id: 'implement',
            name: 'Implement',
            taskType: WorkflowTaskType.agent,
            prompts: ['Implement {{map.item}}'],
          ),
        ],
      );

      for (final posture in ['standalone', 'serve']) {
        final dataDir = Directory(p.join(tempDir.path, posture))..createSync();
        final postureFixture = HeadlessRuntimeFixture(dataDir);
        final project = postureFixture.seedGitRepo('app');
        final exclude = File(p.join(project.path, '.git', 'info', 'exclude'))
          ..createSync(recursive: true)
          ..writeAsStringSync('# mine\n\noperator-owned');
        final excludeBefore = exclude.readAsBytesSync();
        final agentWorkspace = AgentWorkspace.managed(
          agentId: 'scribe',
          dataDir: dataDir.path,
          ownerWorkspaceDir: p.join(dataDir.path, 'workspace'),
        );
        await WorkspaceService(dataDir: dataDir.path).prepareManagedAgents([agentWorkspace]);
        final config = postureFixture
            .config(
              agent: AgentConfig(
                provider: 'claude',
                definitions: [
                  AgentDefinition(id: 'scribe', description: 'Writes', prompt: '', workspace: agentWorkspace),
                ],
              ),
              credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture-key')}),
              providers: ProvidersConfig(
                entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
              ),
              projects: ProjectConfig(
                definitions: {'app': ProjectDefinition(id: 'app', localPath: project.path, branch: 'main')},
              ),
            )
            .copyWith(gateway: const GatewayConfig(authMode: 'none'));
        final worktrees = <String, List<String>>{};
        final harnessFactory = harnessFactoryFor(
          // Read during the turn: the run removes the worktree when it ends.
          () => _DirectoryReportingHarness((directory) => worktrees[directory] = skillDirectoriesIn(directory)),
        );

        final DartclawRuntime runtime;
        if (posture == 'standalone') {
          runtime = await postureFixture.runtime(config, harnessFactory: harnessFactory, runtimeCwd: project.path);
        } else {
          runtime = await DartclawRuntime.build(
            config,
            dataDir: dataDir.path,
            harnessFactory: harnessFactory,
            taskBackendFactory: (_) => openPreparedTaskBackend(),
            taskBackendIsPrepared: true,
            searchIndexFactory: (_, _, {required withinTransaction}) => InMemoryFullTextIndex(),
            taskRepositoryFactory: (_) => InMemoryTaskRepository(),
            workflowRunRepositoryFactory: (_) => InMemoryWorkflowRunRepository(),
            agentExecutionRepositoryFactory: (_) => InMemoryAgentExecutionRepository(),
            workflowStepExecutionRepositoryFactory: (_) => InMemoryWorkflowStepExecutionRepository(),
            executionRepositoryTransactorFactory: (_) => const InMemoryExecutionRepositoryTransactor(),
            stderrLine: (_) {},
            exitFn: unexpectedExit,
            port: 0,
            resolvedConfigPath: p.join(dataDir.path, 'dartclaw.yaml'),
            messageRedactor: MessageRedactor(),
            resolvedAssets: const ResolvedAssets.embedded(),
            runtimeCwd: project.path,
            environment: {'HOME': p.join(dataDir.path, 'fake-home')},
            providerAuthPreflight: FakeProviderAuthPreflight(),
          );
          addTearDown(runtime.shutdown);
        }
        final started = await runtime.workflowService.start(
          definition,
          const {},
          projectId: 'app',
          origin: const RunOrigin(surface: 'cli'),
        );
        WorkflowRun? run;
        await waitFor(() {
          unawaited(runtime.workflowService.get(started.id).then((current) => run = current));
          return run?.status.terminal ?? false;
        }, timeout: const Duration(seconds: 30));

        expect(run!.status, WorkflowRunStatus.completed, reason: '$posture: ${run!.errorMessage}');
        expect(worktrees, hasLength(1), reason: '$posture: the story runs in one worktree');
        expect(p.split(worktrees.keys.single), containsAllInOrder(['.dartclaw', 'worktrees']), reason: posture);
        expect(
          {
            'data directory': skillDirectoriesIn(dataDir.path),
            'project': skillDirectoriesIn(project.path),
            'worktree': worktrees.values.single,
            'agent workspace': skillDirectoriesIn(agentWorkspace.directory),
          },
          {'data directory': isEmpty, 'project': isEmpty, 'worktree': isEmpty, 'agent workspace': isEmpty},
          reason: posture,
        );
        expect(File(p.join(dataDir.path, '.dartclaw-native-skills')).existsSync(), isFalse, reason: posture);
        expect(exclude.readAsBytesSync(), excludeBefore, reason: posture);
      }
    },
  );

  test('local project fallback resolves against runtime cwd instead of launch cwd', () async {
    final runtimeCwd = fixture.seedGitRepo('runtime-repo', readme: 'runtime\n');
    runGitSync(runtimeCwd.path, ['checkout', '-b', 'runtime-feature']);

    final config = fixture.config();

    await fixture.withWiredRuntime(
      config,
      runtimeCwd: runtimeCwd.path,
      body: (runtime) async {
        final definition = branchGuardDefinition(name: 'local-runtime', projectRequired: false);

        final run = await runtime.workflowService.start(definition, const {
          'PROJECT': '_local',
          'BRANCH': 'runtime-feature',
        }, origin: const RunOrigin(surface: 'cli'));
        expect(run.variablesJson['BRANCH'], 'runtime-feature');
        expect(Directory.current.path, isNot(runtimeCwd.path));
        expect(runtime.projectService.localProject?.localPath, runtimeCwd.path);
      },
    );
  });

  test('an omitted optional PROJECT binds the local repository so workflow git runs', () async {
    final runtimeCwd = fixture.seedGitRepo('omitted-project-repo');

    await fixture.withWiredRuntime(
      fixture.config(),
      runtimeCwd: runtimeCwd.path,
      body: (runtime) async {
        const definition = WorkflowDefinition(
          name: 'omitted-project',
          description: 'Integration-branch workflow started without PROJECT',
          variables: {'PROJECT': WorkflowVariable(required: false, description: 'Target project')},
          project: '{{PROJECT}}',
          gitStrategy: WorkflowGitStrategy(integrationBranch: true, promotion: 'none', publish: false),
          steps: [
            // No agent step creates the shared worktree this bash step would
            // run in, so it fails; the run only needs a step to settle.
            WorkflowStep(
              id: 'noop',
              name: 'Noop',
              taskType: WorkflowTaskType.bash,
              prompts: ['true'],
              onError: OnErrorPolicy.continueWorkflow,
            ),
          ],
        );

        final run = await runtime.workflowService.start(definition, const {}, origin: const RunOrigin(surface: 'cli'));
        expect(run.variablesJson['PROJECT'], '_local');

        WorkflowRun? settled;
        await waitFor(() {
          unawaited(runtime.workflowService.get(run.id).then((current) => settled = current));
          return settled?.status == WorkflowRunStatus.completed;
        });
        final data = settled!.contextJson['data'] as Map<String, dynamic>;
        expect(
          data['_workflow.git.integration_branch'],
          startsWith('dartclaw/workflow/'),
          reason: 'workflow git setup ran against the local repository',
        );
      },
    );
  });

  group('a runtime directory and the data directory', () {
    test('a runtime directory that is the data directory resolves to the workspace directory', () async {
      final config = fixture.config();

      await fixture.withWiredRuntime(
        config,
        runtimeCwd: tempDir.path,
        body: (runtime) async {
          expect(runtime.localRepositoryDir, isNull, reason: 'the workspace is never a project repository');
          expect(runtime.projectService.localProject, isNull, reason: 'no local repository, so no _local project');
        },
      );
    });

    test('a runtime directory inside the data directory resolves to the workspace directory', () async {
      final config = fixture.config();
      final inside = Directory(p.join(tempDir.path, 'logs', 'nested'))..createSync(recursive: true);

      await fixture.withWiredRuntime(
        config,
        runtimeCwd: inside.path,
        body: (runtime) async {
          expect(runtime.localRepositoryDir, isNull, reason: 'the workspace is never a project repository');
          expect(runtime.projectService.localProject, isNull, reason: 'no local repository, so no _local project');
        },
      );
    });

    test('a runtime directory containing the data directory stays the runtime directory', () async {
      final repository = fixture.seedGitRepo('repo-with-data-dir');
      final nested = HeadlessRuntimeFixture(
        Directory(p.join(repository.path, '.dartclaw-example'))..createSync(recursive: true),
      );

      await nested.withWiredRuntime(
        nested.config(),
        runtimeCwd: repository.path,
        body: (runtime) async {
          expect(runtime.projectService.localProject?.localPath, repository.path);
          expect(runtime.localRepositoryDir, repository.path);
        },
      );
    });

    test('a workflow that resolves no project refuses before host Git runs in the workspace', () async {
      final config = fixture.config();
      final marker = p.join(fixture.reposDir.path, 'agent-command-ran');
      armAgentWritableRepository(config.workspaceDir, marker, branch: 'agent-branch');
      final wired = await fixture.runtime(config, runtimeCwd: tempDir.path);

      await expectLater(
        () => wired.workflowService.start(
          branchGuardDefinition(projectRequired: false),
          const {},
          origin: const RunOrigin(surface: 'cli'),
        ),
        throwsA(
          isA<StateError>().having((error) => error.message, 'message', contains('this runtime has no local one')),
        ),
      );
      expect(await wired.taskService.list(), isEmpty);
      expect(File(marker).existsSync(), isFalse);
      expectAgentTrapsLive(config.workspaceDir, marker);
    });

    test('a workflow naming _local refuses before host Git runs in the workspace', () async {
      final config = fixture.config();
      final marker = p.join(fixture.reposDir.path, 'agent-command-ran');
      armAgentWritableRepository(config.workspaceDir, marker, branch: 'agent-branch');
      final wired = await fixture.runtime(config, runtimeCwd: tempDir.path);
      // PROJECT without BRANCH, checked out inline: the shape whose start never asks for a project directory.
      final definition = WorkflowDefinition(
        name: 'inline-local',
        description: 'Edits the project checkout in place',
        variables: const {'PROJECT': WorkflowVariable(required: true, description: 'Target project')},
        gitStrategy: const WorkflowGitStrategy(
          worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.inline),
        ),
        steps: const [
          WorkflowStep(id: 'edit', name: 'Edit', taskType: WorkflowTaskType.agent, prompts: ['Edit the file']),
        ],
      );

      expect(await wired.projectService.get('_local'), isNull);
      expect((await wired.projectService.getAll()).map((project) => project.id), isNot(contains('_local')));
      await expectLater(
        () => wired.workflowService.start(definition, const {
          'PROJECT': '_local',
        }, origin: const RunOrigin(surface: 'cli')),
        throwsA(
          isA<ArgumentError>().having(
            (error) => '${error.message}',
            'message',
            allOf(contains('no local repository'), contains('registered project')),
          ),
        ),
      );
      expect(await wired.taskService.list(), isEmpty);
      expect(File(marker).existsSync(), isFalse);
      expectAgentTrapsLive(config.workspaceDir, marker);
    });
  });

  test('relative runtime cwd is resolved once to an absolute directory', () async {
    final runtimeCwd = fixture.seedGitRepo('relative-runtime-repo', readme: 'runtime\n');

    await fixture.withWiredRuntime(
      fixture.config(),
      runtimeCwd: p.relative(runtimeCwd.path),
      body: (runtime) async {
        expect(runtime.projectService.localProject?.localPath, runtimeCwd.path);
      },
    );
  });

  test('standalone workflow output validation uses runtime cwd as default workspace root', () async {
    final runtimeCwd = fixture.seedGitRepo('runtime-output-root', readme: 'runtime\n');
    File(p.join(runtimeCwd.path, 'docs/specs/demo/prd.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# PRD\n');
    File(p.join(runtimeCwd.path, 'docs/specs/demo/plan.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'stories': [
            {'id': 'S01', 'status': 'pending', 'fis': 'docs/specs/demo/fis/s01.md'},
          ],
        }),
      );
    File(p.join(runtimeCwd.path, 'docs/specs/demo/fis/s01.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# FIS\n');

    final config = fixture.config();

    DartclawRuntime? disposable;
    try {
      final wired = disposable = await fixture.runtime(
        config,
        runtimeCwd: runtimeCwd.path,
        skillIntrospector: FakeSkillIntrospector(
          {
            'claude': {'dartclaw:discover-andthen-plan'},
          },
          pluginsByProvider: const {'claude': PluginState.installed(version: dartclawVersion, enabled: true)},
        ),
        autoDispose: false,
      );

      final definition = WorkflowDefinition(
        name: 'runtime-output-root',
        description: 'Validates output paths against runtime cwd',
        steps: const [
          WorkflowStep(
            id: 'discover-plan-state',
            name: 'Discover Plan State',
            skill: 'dartclaw:discover-andthen-plan',
            prompts: ['discover'],
            outputs: {
              'prd': OutputConfig(),
              'plan': OutputConfig(),
              'story_specs': OutputConfig(format: OutputFormat.json, schema: 'story_specs'),
            },
          ),
        ],
      );
      final completion = Completer<void>();
      String? runId;
      final statusSub = wired.eventBus
          .on<WorkflowRunStatusChangedEvent>()
          .where((event) => runId != null && event.runId == runId && event.newStatus == WorkflowRunStatus.completed)
          .listen((_) {
            if (!completion.isCompleted) {
              completion.complete();
            }
          });
      addTearDown(statusSub.cancel);
      final sub = wired.eventBus
          .on<TaskStatusChangedEvent>()
          .where((event) => event.newStatus == TaskStatus.queued)
          .listen((event) async {
            final session = await wired.sessionService.createSession(type: SessionType.task);
            await wired.taskService.updateFields(event.taskId, sessionId: session.id);
            final execution = await wired.workflowStepExecutionRepository.getByTaskId(event.taskId);
            expect(execution, isNotNull);
            await wired.workflowStepExecutionRepository.update(
              execution!.copyWith(
                structuredOutputJson: jsonEncode({
                  '_envelopeVersion': 1,
                  'outputs': {
                    'prd': 'docs/specs/demo/prd.md',
                    'plan': 'docs/specs/demo/plan.json',
                    'story_specs': {
                      'items': [
                        {'id': 'S01', 'title': 'One', 'dependencies': <String>[], 'spec_path': 'fis/s01.md'},
                      ],
                    },
                  },
                  'step_outcome': {'outcome': 'succeeded', 'reason': ''},
                }),
              ),
            );
            await wired.taskService.transition(event.taskId, TaskStatus.running);
            await wired.taskService.transition(event.taskId, TaskStatus.accepted);
          });
      addTearDown(sub.cancel);
      final run = await wired.workflowService.start(definition, const {}, origin: const RunOrigin(surface: 'cli'));
      runId = run.id;
      final current = await wired.workflowService.get(run.id);
      if (current?.status == WorkflowRunStatus.completed && !completion.isCompleted) {
        completion.complete();
      }

      await completion.future.timeout(const Duration(seconds: 5));
      final completed = await wired.workflowService.get(run.id);
      expect(completed?.status, WorkflowRunStatus.completed);
    } finally {
      await disposable?.shutdown();
    }
  });

  test('standalone worker-leased one-shot teardown records in-flight sibling task as cancelled', () async {
    final runtimeCwd = fixture.seedGitRepo('runtime-cwd', readme: '# runtime\n');
    final heldHarness = FakeAgentHarness();
    final cancelled = Completer<void>();
    final failedRunStatuses = <WorkflowRunStatusChangedEvent>[];
    final taskErrorEvents = <TaskEventCreatedEvent>[];
    final config = fixture.config();
    var disposed = false;

    DartclawRuntime? disposable;
    try {
      final wired = disposable = await fixture.runtime(
        config,
        runtimeCwd: runtimeCwd.path,
        autoDispose: false,
        harnessFactory: HarnessFactory()..register('claude', (_) => heldHarness),
      );
      final taskStatusSub = wired.eventBus
          .on<TaskStatusChangedEvent>()
          .where((event) => event.taskId == 'sibling-one-shot' && event.newStatus == TaskStatus.cancelled)
          .listen((_) {
            if (!cancelled.isCompleted) {
              cancelled.complete();
            }
          });
      addTearDown(taskStatusSub.cancel);
      final runStatusSub = wired.eventBus.on<WorkflowRunStatusChangedEvent>().listen((event) {
        if (event.newStatus == WorkflowRunStatus.failed) {
          failedRunStatuses.add(event);
        }
      });
      addTearDown(runStatusSub.cancel);
      final taskEventSub = wired.eventBus
          .on<TaskEventCreatedEvent>()
          .where((event) => event.taskId == 'sibling-one-shot' && event.kind == TaskEventKind.taskError.name)
          .listen(taskErrorEvents.add);
      addTearDown(taskEventSub.cancel);

      final definition = WorkflowDefinition(
        name: 'approval-hold-with-sibling',
        description: 'Stops in approval while a sibling one-shot is in flight',
        steps: const [
          WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
        ],
      );
      final run = await wired.workflowService.start(definition, const {}, origin: const RunOrigin(surface: 'cli'));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(deadline)) {
        final updated = await wired.workflowService.get(run.id);
        if (updated?.status == WorkflowRunStatus.awaitingApproval) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect((await wired.workflowService.get(run.id))?.status, WorkflowRunStatus.awaitingApproval);

      await wired.taskService.create(
        id: 'sibling-one-shot',
        origin: const RunOrigin(surface: 'cli'),
        title: 'Sibling one-shot',
        description: 'Still running when approval-held standalone run tears down.',
        workflowRunId: run.id,
        stepIndex: 1,
        provider: 'claude',
        agentExecutionId: 'ae-sibling-one-shot',
        configJson: const {'reviewMode': 'auto-accept'},
      );
      final workflowStepExecutions = wired.workflowStepExecutionRepository;
      await workflowStepExecutions.create(
        WorkflowStepExecution(
          taskId: 'sibling-one-shot',
          agentExecutionId: 'ae-sibling-one-shot',
          workflowRunId: run.id,
          stepIndex: 1,
          stepId: 'sibling',
          stepType: WorkflowTaskType.agent.toJson(),
        ),
      );
      await wired.taskService.transition('sibling-one-shot', TaskStatus.queued, trigger: 'workflow');
      unawaited(wired.taskExecutor!.pollOnce());
      try {
        await heldHarness.turnInvoked.timeout(const Duration(seconds: 5));
      } on TimeoutException {
        final task = await wired.taskService.get('sibling-one-shot');
        fail('Sibling workflow harness turn did not run; task=${task?.status.name} config=${task?.configJson}');
      }

      final dispose = wired.shutdown();
      await cancelled.future.timeout(const Duration(seconds: 5));
      expect(heldHarness.cancelCalled, isTrue);
      expect((await wired.taskService.get('sibling-one-shot'))?.status, TaskStatus.cancelled);
      await dispose;
      disposed = true;
      expect(taskErrorEvents, isEmpty);
      expect(failedRunStatuses, isEmpty);
    } finally {
      if (!disposed) {
        await disposable?.shutdown();
      }
    }
  });
}
