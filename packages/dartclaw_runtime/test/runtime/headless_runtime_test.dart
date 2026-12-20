import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart' show OnErrorPolicy, WorkflowTaskType;

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        DartclawRuntime,
        DartclawRuntimeExecutionStack,
        TaskService,
        WorkflowStartPreconditionException,
        bootstrapWorkflowSkills,
        restoreCheckoutBeforeWorkflowBranchDeletion;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OutputConfig,
        OutputFormat,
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

  test('loads built-in skills from source tree without materializing project copies', () async {
    final cfg = fixture.config(
      projects: const ProjectConfig(
        definitions: {
          'alpha': ProjectDefinition(id: 'alpha', remote: 'file:///tmp/alpha.git'),
          'beta': ProjectDefinition(id: 'beta', remote: 'file:///tmp/beta.git'),
        },
      ),
    );

    for (final projectId in ['alpha', 'beta']) {
      Directory(p.join(tempDir.path, 'projects', projectId)).createSync(recursive: true);
    }

    await fixture.runtime(
      cfg,
      skillIntrospector: FakeSkillIntrospector({
        'claude': {'andthen:review'},
      }),
    );

    for (final projectId in ['alpha', 'beta']) {
      final projectSkillDir = p.join(
        tempDir.path,
        'projects',
        projectId,
        '.claude',
        'skills',
        'dartclaw-discover-andthen-spec',
      );
      expect(Directory(projectSkillDir).existsSync(), isFalse);
    }
  });

  test('task worktree native skills remain readable without the host cache', () async {
    final repository = fixture.seedGitRepo('portable-skills');
    const name = 'dartclaw-discover-andthen-spec';
    for (final root in ['.claude', '.agents']) {
      File(p.join(tempDir.path, root, 'skills', name, 'SKILL.md'))
        ..createSync(recursive: true)
        ..writeAsStringSync('# Native skill\n');
    }
    await fixture.withWiredRuntime(
      fixture.config(),
      runtimeCwd: repository.path,
      body: (runtime) async {
        final worktree = await runtime.worktreeManager.create('portable-skills', baseRef: 'main');
        for (final root in ['.claude', '.agents']) {
          Directory(p.join(tempDir.path, root)).renameSync(p.join(tempDir.path, '$root-hidden'));
          expect(File(p.join(worktree.path, root, 'skills', name, 'SKILL.md')).readAsStringSync(), '# Native skill\n');
        }
      },
    );
  });

  test('skill bootstrap does not create remote project clone directories before initialization', () async {
    final builtInSkillsSource = seedDcNativeSkillsSource(p.join(tempDir.path, 'built-in-skills'));
    final cfg = fixture.config(
      projects: ProjectConfig(
        definitions: {'alpha': ProjectDefinition(id: 'alpha', remote: 'file:///tmp/alpha.git')},
      ),
    );

    await bootstrapWorkflowSkills(
      config: cfg,
      dataDir: tempDir.path,
      builtInSkillsSourceDir: builtInSkillsSource.path,
      processRunner: FakeProvisionerProcessRunner().run,
      environment: {'HOME': p.join(tempDir.path, 'fake-home')},
    );

    final cloneDir = Directory(p.join(tempDir.path, 'projects', 'alpha'));
    expect(cloneDir.existsSync(), isFalse);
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

  test('project workflow definition wins over canonical custom definition', () async {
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

    final definition = staging.workflowRegistry.getByName('dup');
    expect(definition?.description, 'Project workflow');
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

    expect(wired.workflowRegistry.getByName('local-only'), isNotNull);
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
      throwsFormatException,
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

  test('standalone wiring provisions DC-native skills before registering shipped workflows', () async {
    final fakeHome = p.join(tempDir.path, 'provision-home');
    seedProviderAndThenSkills(fakeHome);
    final runner = FakeProvisionerProcessRunner();

    final wired = await fixture.runtime(
      fixture.config(),
      runtimeCwd: tempDir.path,
      runWorkflowSkillsBootstrap: true,
      skillProvisionerProcessRunner: runner.run,
      environment: {'HOME': fakeHome},
    );

    expect(
      File(p.join(tempDir.path, '.agents', 'skills', 'dartclaw-discover-andthen-spec', 'SKILL.md')).existsSync(),
      isTrue,
    );
    expect(unexpectedDataDirSkillEntries(tempDir.path), isEmpty);
    final registeredNames = wired.workflowRegistry.listAll().map((workflow) => workflow.name).toSet();
    expect(registeredNames, containsAll(['implement-prd', 'implement-story', 'code-review']));
    expect(runner.calls, isEmpty);
  });

  test('dispose cleans up workflow task worktrees in headless mode', () async {
    final repoDir = fixture.seedGitRepo('repo', readme: '# test\n');
    final workspaceDir = Directory(p.join(tempDir.path, 'workspace'))..createSync(recursive: true);

    final worktreePath = p.join(workspaceDir.path, '.dartclaw', 'worktrees', 'task-1');
    runGitSync(repoDir.path, ['worktree', 'add', worktreePath, '-b', 'dartclaw/task-task-1', 'main']);

    final config = fixture.config(
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
    );

    final tasks = InMemoryTaskRepository();
    await fixture.withWiredRuntime(
      config,
      runtimeCwd: repoDir.path,
      taskRepository: tasks,
      body: (runtime) async {
        expect(runtime.worktreeManager, isNotNull);

        final task = await TaskService(tasks).create(
          id: 'task-1',
          title: 'Cleanup',
          description: 'Cleanup worktree',
          configJson: const {'needsWorktree': true},
          workflowRunId: 'run-123',
        );
        await runtime.taskService.updateFields(
          task.id,
          worktreeJson: {
            'path': worktreePath,
            'branch': 'dartclaw/task-task-1',
            'createdAt': DateTime.parse('2026-01-01T00:00:00Z').toIso8601String(),
          },
        );
      },
    );

    expect(Directory(worktreePath).existsSync(), isFalse);
    final branchResult = Process.runSync('git', [
      'branch',
      '--list',
      'dartclaw/task-task-1',
    ], workingDirectory: repoDir.path);
    expect(branchResult.exitCode, 0);
    expect((branchResult.stdout as String).trim(), isEmpty);
  });

  test('workflow cleanup restores checkout before deleting current workflow branch', () async {
    final repoDir = fixture.seedGitRepo('repo', readme: '# test\n');
    runGitSync(repoDir.path, ['checkout', '-b', 'feat/0.16.5']);
    runGitSync(repoDir.path, ['checkout', '-b', 'dartclaw/workflow/run123/integration']);

    final restoreError = await restoreCheckoutBeforeWorkflowBranchDeletion(
      projectDir: repoDir.path,
      workflowBranches: const {'dartclaw/workflow/run123/integration'},
      restoreRef: 'feat/0.16.5',
    );

    expect(restoreError, isNull);
    final currentBranch = Process.runSync('git', ['branch', '--show-current'], workingDirectory: repoDir.path);
    expect(currentBranch.exitCode, 0);
    expect((currentBranch.stdout as String).trim(), 'feat/0.16.5');
    runGitSync(repoDir.path, ['branch', '--delete', '--force', 'dartclaw/workflow/run123/integration']);
  });

  test('workflow cleanup can restore from remote-tracking branch ref', () async {
    final repoDir = fixture.seedGitRepo('repo', readme: '# test\n');
    runGitSync(repoDir.path, ['update-ref', 'refs/remotes/origin/main', 'HEAD']);
    runGitSync(repoDir.path, ['checkout', '-b', 'dartclaw/workflow/run123/integration']);

    final restoreError = await restoreCheckoutBeforeWorkflowBranchDeletion(
      projectDir: repoDir.path,
      workflowBranches: const {'dartclaw/workflow/run123/integration'},
      restoreRef: 'origin/main',
    );

    expect(restoreError, isNull);
    final currentBranch = Process.runSync('git', ['branch', '--show-current'], workingDirectory: repoDir.path);
    expect(currentBranch.exitCode, 0);
    expect((currentBranch.stdout as String).trim(), isEmpty);
    final head = Process.runSync('git', ['rev-parse', 'HEAD'], workingDirectory: repoDir.path);
    final remoteHead = Process.runSync('git', ['rev-parse', 'origin/main'], workingDirectory: repoDir.path);
    expect(head.exitCode, 0);
    expect(remoteHead.exitCode, 0);
    expect((head.stdout as String).trim(), (remoteHead.stdout as String).trim());
    runGitSync(repoDir.path, ['branch', '--delete', '--force', 'dartclaw/workflow/run123/integration']);
  });

  test('workflow cleanup restores remote-tracking ref exactly when local branch is stale', () async {
    final repoDir = fixture.seedGitRepo('repo', readme: '# local main\n');
    final localMain = Process.runSync('git', ['rev-parse', 'HEAD'], workingDirectory: repoDir.path);
    runGitSync(repoDir.path, ['checkout', '--orphan', 'remote-state']);
    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('# remote main\n');
    runGitSync(repoDir.path, ['add', 'README.md']);
    runGitSync(repoDir.path, ['commit', '-m', 'remote-main']);
    runGitSync(repoDir.path, ['update-ref', 'refs/remotes/origin/main', 'HEAD']);
    final remoteMain = Process.runSync('git', ['rev-parse', 'HEAD'], workingDirectory: repoDir.path);
    runGitSync(repoDir.path, ['checkout', 'main']);
    runGitSync(repoDir.path, ['checkout', '-b', 'dartclaw/workflow/run123/integration']);

    final restoreError = await restoreCheckoutBeforeWorkflowBranchDeletion(
      projectDir: repoDir.path,
      workflowBranches: const {'dartclaw/workflow/run123/integration'},
      restoreRef: 'origin/main',
    );

    expect(restoreError, isNull);
    final currentBranch = Process.runSync('git', ['branch', '--show-current'], workingDirectory: repoDir.path);
    final head = Process.runSync('git', ['rev-parse', 'HEAD'], workingDirectory: repoDir.path);
    expect(currentBranch.exitCode, 0);
    expect((currentBranch.stdout as String).trim(), isEmpty);
    expect(head.exitCode, 0);
    expect((head.stdout as String).trim(), (remoteMain.stdout as String).trim());
    expect((head.stdout as String).trim(), isNot((localMain.stdout as String).trim()));
    runGitSync(repoDir.path, ['branch', '--delete', '--force', 'dartclaw/workflow/run123/integration']);
    runGitSync(repoDir.path, ['branch', '--delete', '--force', 'remote-state']);
  });

  test('workflow cleanup does not switch away from dirty workflow branch', () async {
    final repoDir = fixture.seedGitRepo('repo', readme: '# test\n');
    runGitSync(repoDir.path, ['checkout', '-b', 'feat/0.16.5']);
    runGitSync(repoDir.path, ['checkout', '-b', 'dartclaw/workflow/run123/integration']);
    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('# dirty workflow edit\n');

    final restoreError = await restoreCheckoutBeforeWorkflowBranchDeletion(
      projectDir: repoDir.path,
      workflowBranches: const {'dartclaw/workflow/run123/integration'},
      restoreRef: 'feat/0.16.5',
    );

    expect(restoreError, contains('uncommitted changes'));
    final currentBranch = Process.runSync('git', ['branch', '--show-current'], workingDirectory: repoDir.path);
    expect(currentBranch.exitCode, 0);
    expect((currentBranch.stdout as String).trim(), 'dartclaw/workflow/run123/integration');
    expect(File(p.join(repoDir.path, 'README.md')).readAsStringSync(), '# dirty workflow edit\n');
  });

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
        skillIntrospector: FakeSkillIntrospector({
          'claude': {'dartclaw-discover-andthen-plan'},
        }),
        autoDispose: false,
      );

      final definition = WorkflowDefinition(
        name: 'runtime-output-root',
        description: 'Validates output paths against runtime cwd',
        steps: const [
          WorkflowStep(
            id: 'discover-plan-state',
            name: 'Discover Plan State',
            skill: 'dartclaw-discover-andthen-plan',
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

  test('tracked workflow git cleanup for named projects runs in the project checkout', () async {
    final runtimeCwd = Directory(p.join(fixture.reposDir.path, 'runtime-cwd'))..createSync(recursive: true);
    final projectDir = fixture.seedGitRepo('project-alpha', readme: '# project\n');
    final workspaceDir = Directory(p.join(tempDir.path, 'workspace'))..createSync(recursive: true);

    final worktreePath = p.join(workspaceDir.path, '.dartclaw', 'worktrees', 'task-1');
    runGitSync(projectDir.path, ['worktree', 'add', worktreePath, '-b', 'dartclaw/task-task-1', 'main']);

    final config = fixture.config(
      projects: ProjectConfig(
        definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path)},
      ),
    );

    final tasks = InMemoryTaskRepository();
    await fixture.withWiredRuntime(
      config,
      runtimeCwd: runtimeCwd.path,
      taskRepository: tasks,
      body: (runtime) async {
        final task = await TaskService(tasks).create(
          id: 'task-1',
          title: 'Cleanup',
          description: 'Cleanup worktree',
          configJson: const {'needsWorktree': true},
          projectId: 'alpha',
          workflowRunId: 'run-123',
        );
        await runtime.taskService.updateFields(
          task.id,
          worktreeJson: {
            'path': worktreePath,
            'branch': 'dartclaw/task-task-1',
            'createdAt': DateTime.parse('2026-01-01T00:00:00Z').toIso8601String(),
          },
        );
      },
    );

    expect(Directory(worktreePath).existsSync(), isFalse);
    final projectBranchResult = Process.runSync('git', [
      'branch',
      '--list',
      'dartclaw/task-task-1',
    ], workingDirectory: projectDir.path);
    expect(projectBranchResult.exitCode, 0);
    expect((projectBranchResult.stdout as String).trim(), isEmpty);
  });

  test('tracked workflow git cleanup preserves non-terminal runs for resume', () async {
    final runtimeCwd = Directory(p.join(fixture.reposDir.path, 'runtime-cwd'))..createSync(recursive: true);
    final projectDir = fixture.seedGitRepo('project-alpha', readme: '# project\n');
    final workspaceDir = Directory(p.join(tempDir.path, 'workspace'))..createSync(recursive: true);

    final config = fixture.config(
      projects: ProjectConfig(
        definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path)},
      ),
    );

    String? worktreePath;
    String? workflowBranch;
    await fixture.withWiredRuntime(
      config,
      runtimeCwd: runtimeCwd.path,
      body: (runtime) async {
        final definition = WorkflowDefinition(
          name: 'approval-hold',
          description: 'Stops in a non-terminal approval state',
          variables: const {
            'PROJECT': WorkflowVariable(required: true, description: 'Target project'),
            'BRANCH': WorkflowVariable(required: true, description: 'Requested branch'),
          },
          steps: const [
            WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
          ],
        );

        final run = await runtime.workflowService.start(definition, const {
          'PROJECT': 'alpha',
          'BRANCH': 'main',
        }, origin: const RunOrigin(surface: 'cli'));
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (DateTime.now().isBefore(deadline)) {
          final updated = await runtime.workflowService.get(run.id);
          if (updated?.status == WorkflowRunStatus.awaitingApproval) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect((await runtime.workflowService.get(run.id))?.status, WorkflowRunStatus.awaitingApproval);

        final activeWorkflowBranch = workflowBranch = 'dartclaw/workflow/${run.id.replaceAll('-', '')}/integration';
        const taskBranch = 'dartclaw/task-wf-active';
        final activeWorktreePath = worktreePath = p.join(workspaceDir.path, '.dartclaw', 'worktrees', 'wf-active');
        runGitSync(projectDir.path, ['branch', activeWorkflowBranch, 'main']);
        runGitSync(projectDir.path, ['worktree', 'add', activeWorktreePath, '-b', taskBranch, activeWorkflowBranch]);

        final task = await runtime.taskService.create(
          id: 'active-task',
          origin: const RunOrigin(surface: 'cli'),
          title: 'Active workflow task',
          description: 'Tracks a resumable workflow worktree',
          configJson: const {'needsWorktree': true},
          projectId: 'alpha',
          workflowRunId: run.id,
        );
        await runtime.taskService.updateFields(
          task.id,
          worktreeJson: {
            'path': activeWorktreePath,
            'branch': taskBranch,
            'createdAt': DateTime.parse('2026-01-01T00:00:00Z').toIso8601String(),
          },
        );
      },
    );

    expect(Directory(worktreePath!).existsSync(), isTrue);
    final workflowBranchResult = Process.runSync('git', [
      'branch',
      '--list',
      workflowBranch!,
    ], workingDirectory: projectDir.path);
    expect(workflowBranchResult.exitCode, 0);
    expect((workflowBranchResult.stdout as String).trim(), workflowBranch);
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
