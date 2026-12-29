import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/src/workflow/workflow_skill_preflight.dart' show preflightWorkflowSkillRefs;
import 'package:dartclaw_workflow/testing.dart';
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';

final class _ThrowingSkillIntrospector implements SkillIntrospector {
  final calls = <({String provider, String? executable})>[];

  @override
  Future<Set<String>> listAvailable({
    required String provider,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) async {
    calls.add((provider: provider, executable: executable));
    throw StateError('probe unavailable');
  }

  @override
  Future<PluginState> pluginState({
    required String provider,
    required String pluginId,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) async => throw StateError('plugin list unavailable');
}

/// The `dartclaw:` skills of these tests come from this plugin, with recognisable stand-ins for the remedies.
const _requiredPlugins = {
  'dartclaw': RequiredSkillPlugin(
    pluginId: 'dartclaw@dartclaw',
    version: '0.32.0',
    skills: {'discover-andthen-plan', 'merge-resolve', 'propose-improvements'},
    remediesByFamily: {
      'claude': SkillPluginRemedies(
        install: 'claude-install v0.32.0',
        update: 'claude-update v0.32.0',
        enable: 'claude-enable',
        unhide: 'Set claude-setting',
      ),
      'codex': SkillPluginRemedies(
        install: 'codex-install v0.32.0',
        update: 'codex-update v0.32.0',
        enable: 'codex-enable',
        unhide: 'Set codex-setting',
      ),
    },
  ),
};

const _pluginCheckConfig = WorkflowSkillPreflightConfig(
  defaultProvider: 'claude',
  providerExecutables: {'claude': '/bin/claude', 'codex': '/bin/codex', 'goose': '/bin/goose'},
  requiredPlugins: _requiredPlugins,
);

const _installed = PluginState.installed(version: '0.32.0', enabled: true);

void main() {
  late WorkflowExecutorHarness h;

  setUp(() async {
    h = WorkflowExecutorHarness();
    await h.setUp();
  });

  tearDown(() async {
    await h.tearDown();
  });

  test('bad skill ref loads but fails execution preflight before task dispatch', () async {
    final definition = WorkflowDefinitionParser().parse('''
name: preflight
description: preflight test
steps:
  - id: good
    name: Good
    provider: claude
    skill: andthen:review
  - id: bad
    name: Bad
    provider: claude
    skill: andthn:review
''');
    final report = WorkflowDefinitionValidator().validate(definition);
    expect(report.hasErrors, isFalse);

    final introspector = FakeSkillIntrospector({
      'claude': {'andthen:review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        providerExecutables: {'claude': '/bin/claude'},
        providerOptions: {
          'claude': {'inherit_user_settings': false},
        },
      ),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((
      event,
    ) async {
      await h.completeTask(event.taskId);
    });
    addTearDown(sub.cancel);

    await executor.execute(run, definition, WorkflowContext());

    final failedRun = await h.repository.getById(run.id);
    expect(failedRun?.status, WorkflowRunStatus.failed);
    expect(failedRun?.errorMessage, contains('Missing skills for provider "claude": andthn:review'));
    expect(failedRun?.errorMessage, contains('Available: 1 skills'));
    expect(await h.taskService.list(), isEmpty);
    expect(introspector.calls, [(provider: 'claude', executable: '/bin/claude')]);
    expect(introspector.providerOptionsByProvider['claude'], {'inherit_user_settings': false});
  });

  test('probes each provider once and de-duplicates refs before reporting missing skills', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-multi-provider',
      description: 'preflight multi-provider test',
      steps: [
        WorkflowStep(id: 'one', name: 'One', provider: 'claude', skill: 'andthen:review'),
        WorkflowStep(id: 'two', name: 'Two', provider: 'claude', skill: 'andthen:review'),
        WorkflowStep(id: 'three', name: 'Three', provider: 'codex', skill: 'sample-skill'),
      ],
    );
    final introspector = FakeSkillIntrospector({
      'claude': {'andthen:review'},
      'codex': const <String>{},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        providerExecutables: {'claude': 'claude-a', 'codex': 'codex-a'},
      ),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    await executor.execute(run, definition, WorkflowContext());

    expect(introspector.calls, [
      (provider: 'claude', executable: 'claude-a'),
      (provider: 'codex', executable: 'codex-a'),
    ]);
    expect(await h.taskService.list(), isEmpty);
  });

  test('records probe failures as preflight run failures before task dispatch', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-probe-failure',
      description: 'preflight probe failure test',
      steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'claude', skill: 'andthen:review')],
    );
    final introspector = _ThrowingSkillIntrospector();
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(providerExecutables: {'claude': '/bin/claude'}),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    await executor.execute(run, definition, WorkflowContext());

    final failedRun = await h.repository.getById(run.id);
    expect(failedRun?.status, WorkflowRunStatus.failed);
    expect(
      failedRun?.errorMessage,
      contains('Skill introspection failed for provider "claude" using "/bin/claude": Bad state: probe unavailable'),
    );
    expect(await h.taskService.list(), isEmpty);
    expect(introspector.calls, [(provider: 'claude', executable: '/bin/claude')]);
  });

  test('reports unconfigured providers before issuing an introspection probe', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-unconfigured-provider',
      description: 'preflight unconfigured provider test',
      steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'missing-provider', skill: 'andthen:review')],
    );
    final introspector = FakeSkillIntrospector({
      'missing-provider': {'andthen:review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        defaultProvider: 'claude',
        configuredProviders: {'claude'},
        providerExecutables: {'claude': '/bin/claude'},
      ),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    await executor.execute(run, definition, WorkflowContext());

    final failedRun = await h.repository.getById(run.id);
    expect(failedRun?.status, WorkflowRunStatus.failed);
    expect(failedRun?.errorMessage, contains('provider "missing-provider" is not configured for runtime preflight'));
    expect(await h.taskService.list(), isEmpty);
    expect(introspector.calls, isEmpty);
  });

  group('when workflow steps run in containers', () {
    const containerConfig = WorkflowSkillPreflightConfig(
      providerExecutables: {'claude': '/bin/claude'},
      stepsRunInContainer: true,
      requiredPlugins: _requiredPlugins,
    );

    test('a host-installed plugin skill fails preflight without probing the host', () async {
      final definition = const WorkflowDefinition(
        name: 'preflight-container-plugin',
        description: 'preflight container plugin test',
        steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'claude', skill: 'andthen:review')],
      );
      final introspector = FakeSkillIntrospector({
        'claude': {'andthen:review'},
      });
      final executor = h.makeExecutor(skillIntrospector: introspector, skillPreflightConfig: containerConfig);
      final run = h.makeRun(definition);
      await h.repository.insert(run);

      await executor.execute(run, definition, WorkflowContext());

      final failedRun = await h.repository.getById(run.id);
      expect(failedRun?.status, WorkflowRunStatus.failed);
      expect(failedRun?.errorMessage, contains('Missing skills for provider "claude": andthen:review'));
      expect(failedRun?.errorMessage, contains('run in containers'));
      expect(failedRun?.errorMessage, contains('tasks.execution: host'));
      expect(await h.taskService.list(), isEmpty);
      expect(introspector.calls, isEmpty);
    });

    test('a DartClaw plugin skill fails preflight without probing the host', () async {
      const definition = WorkflowDefinition(
        name: 'preflight-container-dartclaw',
        description: 'preflight container DartClaw skill test',
        steps: [
          WorkflowStep(id: 'discover', name: 'Discover', provider: 'claude', skill: 'dartclaw:discover-andthen-plan'),
        ],
      );
      final introspector = FakeSkillIntrospector(const {}, pluginsByProvider: const {'claude': _installed});
      final auth = FakeProviderAuthPreflight();
      final executor = h.makeExecutor(
        skillIntrospector: introspector,
        skillPreflightConfig: containerConfig,
        providerAuthPreflight: auth,
      );
      final run = h.makeRun(definition);
      await h.repository.insert(run);

      await executor.execute(run, definition, WorkflowContext());

      final failedRun = await h.repository.getById(run.id);
      expect(failedRun?.status, WorkflowRunStatus.failed);
      expect(
        failedRun?.errorMessage,
        allOf(
          contains('dartclaw:discover-andthen-plan'),
          contains('run in containers, which carry no skills'),
          contains('tasks.execution: host'),
        ),
      );
      expect(await h.taskService.list(), isEmpty);
      expect(introspector.calls, isEmpty);
      expect(introspector.pluginCalls, isEmpty);
      expect(auth.probed, isEmpty);
    });

    test('validate --skills reports a host-installed plugin skill as unresolved', () async {
      final definition = const WorkflowDefinition(
        name: 'check-container-plugin',
        description: 'check container plugin test',
        steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'claude', skill: 'andthen:review')],
      );
      final introspector = FakeSkillIntrospector({
        'claude': {'andthen:review'},
      });

      final result = await checkWorkflowSkillRefs(
        definition: definition,
        introspector: introspector,
        skillPreflightConfig: containerConfig,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.unresolved.map((warning) => warning.skill), ['andthen:review']);
      expect(introspector.calls, isEmpty);
    });
  });

  test('uses Codex-visible AndThen skill name after preflight resolves authored ref', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-codex-alias',
      description: 'preflight codex alias test',
      steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'codex', skill: 'andthen:review')],
    );
    final introspector = FakeSkillIntrospector({
      'codex': {'andthen-review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(providerExecutables: {'codex': '/bin/codex'}),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    Task? capturedTask;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((
      event,
    ) async {
      capturedTask = await h.taskService.get(event.taskId);
      await h.completeTask(event.taskId);
    });
    addTearDown(sub.cancel);

    await executor.execute(run, definition, WorkflowContext());

    expect(introspector.calls, [(provider: 'codex', executable: '/bin/codex')]);
    expect(capturedTask?.description, startsWith(r'$andthen-review'));
    expect(capturedTask?.description, isNot(startsWith(r'$andthen:review')));
  });

  test('uses Codex-visible namespace alias for non-AndThen skill refs', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-codex-generic-alias',
      description: 'preflight codex generic alias test',
      steps: [WorkflowStep(id: 'plan', name: 'Plan', provider: 'codex', skill: 'otherframework:plan')],
    );
    final introspector = FakeSkillIntrospector({
      'codex': {'otherframework-plan'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(providerExecutables: {'codex': '/bin/codex'}),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    Task? capturedTask;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((
      event,
    ) async {
      capturedTask = await h.taskService.get(event.taskId);
      await h.completeTask(event.taskId);
    });
    addTearDown(sub.cancel);

    await executor.execute(run, definition, WorkflowContext());

    final finishedRun = await h.repository.getById(run.id);
    expect(finishedRun?.status, isNot(WorkflowRunStatus.failed));
    expect(introspector.calls, [(provider: 'codex', executable: '/bin/codex')]);
    expect(capturedTask?.description, startsWith(r'$otherframework-plan'));
    expect(capturedTask?.description, isNot(startsWith(r'$otherframework:plan')));
  });

  test('reports Codex-visible AndThen skill alias when a preflight skill is missing', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-codex-missing-alias',
      description: 'preflight codex missing alias test',
      steps: [WorkflowStep(id: 'implement', name: 'Implement', provider: 'codex', skill: 'andthen:exec-plan')],
    );
    final introspector = FakeSkillIntrospector({'codex': const <String>{}});
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(providerExecutables: {'codex': '/bin/codex'}),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    await executor.execute(run, definition, WorkflowContext());

    final failedRun = await h.repository.getById(run.id);
    expect(failedRun?.status, WorkflowRunStatus.failed);
    expect(failedRun?.errorMessage, contains('andthen:exec-plan (searched as andthen-exec-plan)'));
    expect(await h.taskService.list(), isEmpty);
    expect(introspector.calls, [(provider: 'codex', executable: '/bin/codex')]);
  });

  test('resolves Codex-visible AndThen skill for a custom provider alias declaring family=codex', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-codex-family-alias',
      description: 'preflight codex family alias test',
      steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'my_agent', skill: 'andthen:review')],
    );
    final introspector = FakeSkillIntrospector({
      'my_agent': {'andthen-review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        providerExecutables: {'my_agent': '/opt/bin/custom-agent'},
        providerOptions: {
          'my_agent': {'family': 'codex'},
        },
      ),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    Task? capturedTask;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((
      event,
    ) async {
      capturedTask = await h.taskService.get(event.taskId);
      await h.completeTask(event.taskId);
    });
    addTearDown(sub.cancel);

    await executor.execute(run, definition, WorkflowContext());

    // The configured family alias must translate `andthen:review` to the
    // Codex-visible `andthen-review` instead of rejecting the workflow.
    final finishedRun = await h.repository.getById(run.id);
    expect(finishedRun?.status, isNot(WorkflowRunStatus.failed));
    expect(introspector.calls, [(provider: 'my_agent', executable: '/opt/bin/custom-agent')]);
    expect(introspector.providerOptionsByProvider['my_agent'], {'family': 'codex'});
    expect(capturedTask?.description, contains('andthen-review'));
    expect(capturedTask?.description, isNot(contains('andthen:review')));
  });

  test('resolves Codex-visible AndThen skill for a custom provider classified by executable name', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-codex-executable-alias',
      description: 'preflight codex executable alias test',
      steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'my_agent', skill: 'andthen:review')],
    );
    final introspector = FakeSkillIntrospector({
      'my_agent': {'andthen-review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      // No `family` option: the codex family must be inferred from the executable name,
      // matching how the introspector probed — preflight must not reject the workflow.
      skillPreflightConfig: const WorkflowSkillPreflightConfig(providerExecutables: {'my_agent': '/opt/bin/codex-cli'}),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    Task? capturedTask;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((
      event,
    ) async {
      capturedTask = await h.taskService.get(event.taskId);
      await h.completeTask(event.taskId);
    });
    addTearDown(sub.cancel);

    await executor.execute(run, definition, WorkflowContext());

    final finishedRun = await h.repository.getById(run.id);
    expect(finishedRun?.status, isNot(WorkflowRunStatus.failed));
    expect(introspector.calls, [(provider: 'my_agent', executable: '/opt/bin/codex-cli')]);
    expect(capturedTask?.description, contains('andthen-review'));
    expect(capturedTask?.description, isNot(contains('andthen:review')));
  });

  test('uses default provider for Codex-visible skill activation when step omits provider', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-default-provider',
      description: 'preflight default provider test',
      steps: [WorkflowStep(id: 'review', name: 'Review', skill: 'andthen:review')],
    );
    final introspector = FakeSkillIntrospector({
      'codex': {'andthen-review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        defaultProvider: 'codex',
        providerExecutables: {'codex': '/bin/codex'},
      ),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    Task? capturedTask;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((
      event,
    ) async {
      capturedTask = await h.taskService.get(event.taskId);
      await h.completeTask(event.taskId);
    });
    addTearDown(sub.cancel);

    await executor.execute(run, definition, WorkflowContext());

    expect(introspector.calls, [(provider: 'codex', executable: '/bin/codex')]);
    expect(capturedTask?.description, startsWith(r'$andthen-review'));
    expect(capturedTask?.provider, 'codex');
  });

  test('uses role-default provider for preflight, activation, and queued task', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-role-default-provider',
      description: 'preflight role default provider test',
      stepDefaults: [StepConfigDefault(match: 'review', provider: '@reviewer')],
      steps: [WorkflowStep(id: 'review', name: 'Review', skill: 'andthen:review')],
    );
    final introspector = FakeSkillIntrospector({
      'codex': {'andthen-review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        defaultProvider: 'claude',
        providerExecutables: {'claude': '/bin/claude', 'codex': '/bin/codex'},
      ),
      roleDefaults: const WorkflowRoleDefaults(reviewer: WorkflowRoleDefault(provider: 'codex')),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    Task? capturedTask;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((
      event,
    ) async {
      capturedTask = await h.taskService.get(event.taskId);
      await h.completeTask(event.taskId);
    });
    addTearDown(sub.cancel);

    await executor.execute(run, definition, WorkflowContext());

    expect(introspector.calls, [(provider: 'codex', executable: '/bin/codex')]);
    expect(capturedTask?.description, startsWith(r'$andthen-review'));
    expect(capturedTask?.provider, 'codex');
  });

  test('uses default provider for foreach iteration task provider', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-foreach-default-provider',
      description: 'preflight foreach default provider test',
      steps: [
        WorkflowStep(
          id: 'pipeline',
          name: 'Pipeline',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          foreachSteps: ['review'],
        ),
        WorkflowStep(id: 'review', name: 'Review', skill: 'andthen:review'),
      ],
    );
    final introspector = FakeSkillIntrospector({
      'codex': {'andthen-review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        defaultProvider: 'codex',
        providerExecutables: {'codex': '/bin/codex'},
      ),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    Task? capturedTask;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((
      event,
    ) async {
      capturedTask = await h.taskService.get(event.taskId);
      await h.completeTask(event.taskId);
    });
    addTearDown(sub.cancel);

    await executor.execute(
      run,
      definition,
      WorkflowContext(
        data: {
          'items': ['one'],
        },
      ),
    );

    expect(introspector.calls, [(provider: 'codex', executable: '/bin/codex')]);
    expect(capturedTask?.description, startsWith(r'$andthen-review'));
    expect(capturedTask?.provider, 'codex');
  });

  test('preflights continued-session skills against the root provider', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-continue-session-provider',
      description: 'preflight continue session provider test',
      steps: [
        WorkflowStep(id: 'implement', name: 'Implement', provider: 'codex', skill: 'andthen:exec-plan'),
        WorkflowStep(
          id: 'review',
          name: 'Review',
          provider: 'claude',
          skill: 'andthen:review',
          continueSession: 'implement',
        ),
      ],
    );
    final introspector = FakeSkillIntrospector({
      'codex': {'andthen-exec-plan', 'andthen-review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        providerExecutables: {'claude': '/bin/claude', 'codex': '/bin/codex'},
      ),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    const rootSessionId = '550e8400-e29b-41d4-a716-446655440111';
    final capturedTasks = <Task>[];
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((
      event,
    ) async {
      final task = await h.taskService.get(event.taskId);
      if (task != null) capturedTasks.add(task);
      if (capturedTasks.length == 1) {
        await h.taskService.updateFields(event.taskId, sessionId: rootSessionId);
      }
      await h.completeTask(event.taskId);
    });
    addTearDown(sub.cancel);

    await executor.execute(run, definition, WorkflowContext());

    expect(introspector.calls, [(provider: 'codex', executable: '/bin/codex')]);
    expect(capturedTasks, hasLength(2));
    expect(capturedTasks.last.description, startsWith(r'$andthen-review'));
    expect(capturedTasks.last.provider, 'codex');
  });

  test('preflights synthetic merge-resolve skill before dispatch', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-merge-resolve',
      description: 'preflight merge resolve test',
      project: 'proj',
      gitStrategy: WorkflowGitStrategy(mergeResolve: MergeResolveConfig(enabled: true)),
      steps: [
        WorkflowStep(id: 'stories', name: 'Stories', mapOver: 'items', maxParallel: 2, foreachSteps: ['implement']),
        WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement {{map.item}}']),
      ],
    );
    final introspector = FakeSkillIntrospector({'codex': const <String>{}});
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        defaultProvider: 'codex',
        providerExecutables: {'codex': '/bin/codex'},
      ),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    await executor.execute(
      run,
      definition,
      WorkflowContext(
        data: {
          'items': ['one'],
        },
      ),
    );

    final failedRun = await h.repository.getById(run.id);
    expect(failedRun?.status, WorkflowRunStatus.failed);
    expect(failedRun?.errorMessage, contains('dartclaw:merge-resolve'));
    expect(await h.taskService.list(), isEmpty);
    expect(introspector.calls, [(provider: 'codex', executable: '/bin/codex')]);
  });

  test('coarse synthetic merge-resolve preflight fails before foreach task dispatch', () async {
    final definition = const WorkflowDefinition(
      name: 'preflight-merge-resolve-not-reachable',
      description: 'preflight merge resolve not reachable test',
      gitStrategy: WorkflowGitStrategy(mergeResolve: MergeResolveConfig(enabled: true)),
      steps: [
        WorkflowStep(id: 'stories', name: 'Stories', mapOver: 'items', foreachSteps: ['review']),
        WorkflowStep(id: 'review', name: 'Review', skill: 'andthen:review'),
      ],
    );
    final introspector = FakeSkillIntrospector({
      'codex': {'andthen-review'},
    });
    final executor = h.makeExecutor(
      skillIntrospector: introspector,
      skillPreflightConfig: const WorkflowSkillPreflightConfig(
        defaultProvider: 'codex',
        providerExecutables: {'codex': '/bin/codex'},
      ),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    await executor.execute(
      run,
      definition,
      WorkflowContext(
        data: {
          'items': ['one'],
        },
      ),
    );

    final failedRun = await h.repository.getById(run.id);
    expect(failedRun?.status, WorkflowRunStatus.failed);
    expect(failedRun?.errorMessage, contains('dartclaw:merge-resolve'));
    expect(await h.taskService.list(), isEmpty);
    expect(introspector.calls, [(provider: 'codex', executable: '/bin/codex')]);
  });

  for (final provider in ['claude', 'codex']) {
    test('preflights and dispatches an un-namespaced skill for $provider', () async {
      final definition = WorkflowDefinition(
        name: 'preflight-plain-$provider',
        description: 'preflight un-namespaced skill test',
        steps: [WorkflowStep(id: 'validate', name: 'Validate', provider: provider, skill: 'sample-skill')],
      );
      final introspector = FakeSkillIntrospector({
        provider: {'sample-skill'},
      });
      final executor = h.makeExecutor(
        skillIntrospector: introspector,
        skillPreflightConfig: WorkflowSkillPreflightConfig(providerExecutables: {provider: '/bin/$provider'}),
      );
      final run = h.makeRun(definition);
      await h.repository.insert(run);

      Task? capturedTask;
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen(
        (event) async {
          capturedTask = await h.taskService.get(event.taskId);
          await h.completeTask(event.taskId);
        },
      );
      addTearDown(sub.cancel);

      await executor.execute(run, definition, WorkflowContext());

      expect(introspector.calls, [(provider: provider, executable: '/bin/$provider')]);
      if (provider == 'codex') {
        expect(capturedTask?.description, startsWith(r'$sample-skill'));
      } else {
        expect(capturedTask?.description, startsWith('/sample-skill'));
      }
      expect(capturedTask?.provider, provider);
    });
  }

  group('plugin check', () {
    const discover = 'dartclaw:discover-andthen-plan';

    WorkflowDefinition definitionWith(List<WorkflowStep> steps, {bool mergeResolve = false}) => WorkflowDefinition(
      name: 'plugin-check',
      description: 'plugin check test',
      project: mergeResolve ? 'proj' : null,
      gitStrategy: mergeResolve ? const WorkflowGitStrategy(mergeResolve: MergeResolveConfig(enabled: true)) : null,
      steps: steps,
    );

    WorkflowStep step(String skill, {String provider = 'claude', String id = 'step'}) =>
        WorkflowStep(id: id, name: id, provider: provider, skill: skill);

    var runs = 0;

    /// Runs [definition] and returns the finished run and the tasks it dispatched.
    Future<(WorkflowRun, List<Task>)> execute(
      WorkflowDefinition definition,
      SkillIntrospector introspector, {
      WorkflowSkillPreflightConfig config = _pluginCheckConfig,
      Map<String, dynamic> data = const {},
    }) async {
      final executor = h.makeExecutor(skillIntrospector: introspector, skillPreflightConfig: config);
      final run = h.makeRun(definition).copyWith(id: 'run-${++runs}');
      await h.repository.insert(run);
      final tasks = <Task>[];
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen(
        (event) async {
          tasks.add((await h.taskService.get(event.taskId))!);
          await h.completeTask(event.taskId);
        },
      );
      await executor.execute(run, definition, WorkflowContext(data: {...data}));
      await sub.cancel();
      return ((await h.repository.getById(run.id))!, tasks);
    }

    void expectRefused((WorkflowRun, List<Task>) result, String error) {
      final (run, tasks) = result;
      expect(run.status, WorkflowRunStatus.failed);
      expect(run.errorMessage, contains(error));
      expect(tasks, isEmpty);
    }

    test('a dartclaw skill fails preflight before any step when its plugin is not installed', () async {
      final introspector = FakeSkillIntrospector({
        'claude': {discover},
      });

      expectRefused(
        await execute(definitionWith([step(discover)]), introspector),
        'Plugin dartclaw@dartclaw is not installed for provider "claude"; 0.32.0 is required. '
        'Run `claude-install v0.32.0`. Needed by: $discover.',
      );
      expect(introspector.calls, isEmpty, reason: 'the plugin check comes before the skill list');
    });

    test('a dartclaw skill fails preflight before any step when the plugin version differs', () async {
      for (final version in ['0.31.0', '0.32.1']) {
        expectRefused(
          await execute(
            definitionWith([step(discover)]),
            FakeSkillIntrospector(const {}, pluginsByProvider: {'claude': .installed(version: version, enabled: true)}),
          ),
          'Plugin dartclaw@dartclaw is $version for provider "claude"; 0.32.0 is required. '
          'Run `claude-update v0.32.0`. Needed by: $discover.',
        );
      }
    });

    test('a dartclaw skill fails preflight before any step when the plugin is disabled', () async {
      for (final provider in ['claude', 'codex']) {
        expectRefused(
          await execute(
            definitionWith([step(discover, provider: provider)]),
            FakeSkillIntrospector(
              const {},
              pluginsByProvider: {provider: const .installed(version: '0.32.0', enabled: false)},
            ),
          ),
          'Plugin dartclaw@dartclaw is disabled for provider "$provider". Run `$provider-enable`. '
          'Needed by: $discover.',
        );
      }
    });

    test('a dartclaw skill fails preflight before any step when the plugin does not load', () async {
      const problem = 'Plugin directory not found at path: /checkout/plugin';
      const introspected = {'claude': PluginState.broken(problem)};
      final definition = definitionWith([step(discover)]);
      const failure = 'Plugin dartclaw@dartclaw does not load on provider "claude" ($problem).';

      expectRefused(
        await execute(definition, FakeSkillIntrospector(const {}, pluginsByProvider: introspected)),
        '$failure Needed by: $discover.',
      );

      final result = await checkWorkflowSkillRefs(
        definition: definition,
        introspector: FakeSkillIntrospector(const {}, pluginsByProvider: introspected),
        skillPreflightConfig: _pluginCheckConfig,
        roleDefaults: const WorkflowRoleDefaults(),
      );
      expect(result.unresolved.single.pluginFailure, failure);
    });

    test('a dartclaw skill fails preflight before any step when settings hide user plugins', () async {
      expectRefused(
        await execute(
          definitionWith([step(discover)]),
          FakeSkillIntrospector(const {}, pluginsByProvider: const {'claude': .hiddenBySettings()}),
        ),
        'Provider "claude" hides user plugins, so plugin dartclaw@dartclaw is not visible. Set claude-setting. '
        'Needed by: $discover.',
      );
    });

    test('a dartclaw skill fails preflight on a provider that loads no plugins', () async {
      final introspector = FakeSkillIntrospector(const {}, pluginsByProvider: const {'goose': _installed});

      expectRefused(
        await execute(definitionWith([step(discover, provider: 'goose')]), introspector),
        'Plugin dartclaw@dartclaw does not load on provider "goose". Run the step on: claude, codex.',
      );
      expect(introspector.pluginCalls, isEmpty);
    });

    test('a plugin state that cannot be read fails preflight before any step', () async {
      expectRefused(
        await execute(definitionWith([step(discover)]), _ThrowingSkillIntrospector()),
        'Plugin check failed for provider "claude" using "/bin/claude": Bad state: plugin list unavailable',
      );
    });

    test('a leftover hyphenated copy never satisfies a dartclaw skill', () async {
      const skill = 'dartclaw:merge-resolve';
      const leftover = {
        'codex': {'dartclaw-merge-resolve'},
      };
      final definition = definitionWith([step(skill, provider: 'codex')]);

      expectRefused(
        await execute(definition, FakeSkillIntrospector(leftover)),
        'Plugin dartclaw@dartclaw is not installed for provider "codex"; 0.32.0 is required. '
        'Run `codex-install v0.32.0`. Needed by: $skill.',
      );

      final (run, tasks) = await execute(
        definition,
        FakeSkillIntrospector(leftover, pluginsByProvider: const {'codex': _installed}),
      );
      expect(run.status, WorkflowRunStatus.completed, reason: run.errorMessage);
      expect(tasks.single.description.split('\n').first, r'$dartclaw:merge-resolve');
    });

    test("the engine's merge resolution requires the plugin", () async {
      expectRefused(
        await execute(
          definitionWith(mergeResolve: true, const [
            WorkflowStep(id: 'stories', name: 'Stories', mapOver: 'items', maxParallel: 2, foreachSteps: ['implement']),
            WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement {{map.item}}']),
          ]),
          FakeSkillIntrospector(const {}),
          data: {
            'items': ['one'],
          },
        ),
        'Plugin dartclaw@dartclaw is not installed for provider "claude"; 0.32.0 is required. '
        'Run `claude-install v0.32.0`. Needed by: dartclaw:merge-resolve.',
      );
    });

    test("the engine's merge resolution requires the plugin on each foreach step's own provider", () async {
      const definition = WorkflowDefinition(
        name: 'plugin-check',
        description: 'plugin check test',
        project: 'proj',
        gitStrategy: WorkflowGitStrategy(mergeResolve: MergeResolveConfig(enabled: true)),
        stepDefaults: [StepConfigDefault(match: '_merge_resolve_fan*', provider: 'codex')],
        steps: [
          WorkflowStep(id: 'stories', name: 'Stories', mapOver: 'items', foreachSteps: ['implement']),
          WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement {{map.item}}']),
          WorkflowStep(id: 'fan', name: 'Fan', mapOver: 'items', foreachSteps: ['polish']),
          WorkflowStep(id: 'polish', name: 'Polish', prompts: ['Polish {{map.item}}']),
        ],
      );
      final introspector = FakeSkillIntrospector(const {}, pluginsByProvider: const {'claude': _installed});

      expectRefused(
        await execute(
          definition,
          introspector,
          data: {
            'items': ['one'],
          },
        ),
        'Plugin dartclaw@dartclaw is not installed for provider "codex"; 0.32.0 is required. '
        'Run `codex-install v0.32.0`. Needed by: dartclaw:merge-resolve.',
      );
      expect(introspector.pluginCalls.map((call) => call.provider), ['claude', 'codex']);
    });

    test('a provider that runs no dartclaw skill is not plugin-checked', () async {
      final introspector = FakeSkillIntrospector(
        {
          'codex': {'andthen:review'},
        },
        pluginsByProvider: const {'claude': _installed},
      );

      final (run, tasks) = await execute(
        definitionWith([step(discover, id: 'discover'), step('andthen:review', provider: 'codex', id: 'review')]),
        introspector,
      );

      expect(run.status, WorkflowRunStatus.completed, reason: run.errorMessage);
      expect(tasks, hasLength(2));
      expect(introspector.pluginCalls, [(provider: 'claude', pluginId: 'dartclaw@dartclaw')]);
      expect(introspector.calls.map((call) => call.provider), ['codex']);
    });

    test("an installed plugin at the binary's version dispatches the dartclaw skill by its namespaced name", () async {
      for (final (provider, sigil) in [('claude', '/'), ('codex', r'$')]) {
        final introspector = FakeSkillIntrospector(const {}, pluginsByProvider: {provider: _installed});

        final (run, tasks) = await execute(definitionWith([step(discover, provider: provider)]), introspector);

        expect(run.status, WorkflowRunStatus.completed, reason: run.errorMessage);
        expect(tasks.single.description.split('\n').first, '$sigil$discover');
        expect(introspector.calls, isEmpty, reason: 'no harness list decides a dartclaw skill');
      }
    });

    test('a dartclaw skill the plugin does not carry fails preflight before any step', () async {
      for (final provider in ['claude', 'codex']) {
        expectRefused(
          await execute(
            definitionWith([
              step(discover, provider: provider, id: 'discover'),
              step('dartclaw:no-such-skill', provider: provider, id: 'first'),
              step('dartclaw:no-such-skill', provider: provider, id: 'second'),
            ]),
            // Listed or not, the binary's own list decides.
            FakeSkillIntrospector(
              {
                provider: {'dartclaw:no-such-skill'},
              },
              pluginsByProvider: {provider: _installed},
            ),
          ),
          'Unknown skill "dartclaw:no-such-skill" in step "first", "second". Plugin dartclaw@dartclaw 0.32.0 has no '
          'such skill. It has: discover-andthen-plan, merge-resolve, propose-improvements.',
        );
      }
    });

    test('a failed plugin check is reported before an unknown skill name', () async {
      final (run, tasks) = await execute(
        definitionWith([step('dartclaw:no-such-skill')]),
        FakeSkillIntrospector(const {}, pluginsByProvider: {'claude': .installed(version: '0.31.0', enabled: true)}),
      );

      expect(run.errorMessage, allOf(contains('Run `claude-update v0.32.0`.'), isNot(contains('no such skill'))));
      expect(tasks, isEmpty);
    });

    test("the engine's merge resolution passes with the plugin in place", () async {
      final introspector = FakeSkillIntrospector(const {}, pluginsByProvider: const {'claude': _installed});

      final result = await preflightWorkflowSkillRefs(
        definition: definitionWith(mergeResolve: true, const [
          WorkflowStep(id: 'stories', name: 'Stories', mapOver: 'items', foreachSteps: ['implement']),
          WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement {{map.item}}']),
        ]),
        introspector: introspector,
        skillPreflightConfig: _pluginCheckConfig,
        roleDefaults: const WorkflowRoleDefaults(),
        context: WorkflowContext(),
      );

      expect(result.visibleSkillFor(provider: 'claude', skill: 'dartclaw:merge-resolve'), 'dartclaw:merge-resolve');
      expect(introspector.pluginCalls, hasLength(1));
    });

    test('validate --skills warns about a dartclaw skill the plugin does not carry', () async {
      final result = await checkWorkflowSkillRefs(
        definition: definitionWith([
          step(discover, id: 'discover'),
          step('dartclaw:no-such-skill', id: 'typo'),
          step('dartclaw:no-such-skill', id: 'codex-typo', provider: 'codex'),
        ]),
        introspector: FakeSkillIntrospector(const {}, pluginsByProvider: {'claude': _installed, 'codex': _installed}),
        skillPreflightConfig: _pluginCheckConfig,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.probeNotes, isEmpty);
      expect(result.unresolved.map((warning) => (warning.stepId, warning.skill, warning.provider)), [
        ('typo', 'dartclaw:no-such-skill', 'claude'),
        ('codex-typo', 'dartclaw:no-such-skill', 'codex'),
      ]);
      expect(
        result.unresolved.map((warning) => warning.pluginFailure),
        everyElement(
          'Plugin dartclaw@dartclaw 0.32.0 has no such skill. '
          'It has: discover-andthen-plan, merge-resolve, propose-improvements.',
        ),
      );
    });

    test('validate --skills reports a failed plugin check as a warning', () async {
      final introspector = FakeSkillIntrospector(
        {
          'claude': {'andthen:review'},
        },
        pluginsByProvider: const {'claude': .installed(version: '0.31.0', enabled: true)},
      );

      final result = await checkWorkflowSkillRefs(
        definition: definitionWith([
          step(discover, id: 'discover'),
          step('dartclaw:propose-improvements', id: 'propose'),
          step('andthen:review', id: 'review'),
        ]),
        introspector: introspector,
        skillPreflightConfig: _pluginCheckConfig,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.probeNotes, isEmpty);
      expect(result.unresolved.map((warning) => (warning.stepId, warning.skill, warning.provider)), [
        ('discover', discover, 'claude'),
        ('propose', 'dartclaw:propose-improvements', 'claude'),
      ]);
      expect(
        result.unresolved.map((warning) => warning.pluginFailure),
        everyElement(
          'Plugin dartclaw@dartclaw is 0.31.0 for provider "claude"; 0.32.0 is required. '
          'Run `claude-update v0.32.0`.',
        ),
      );
      expect(introspector.pluginCalls, hasLength(1));
      expect(await h.taskService.list(), isEmpty);
    });

    test('validate --skills notes a plugin state it cannot read', () async {
      final result = await checkWorkflowSkillRefs(
        definition: definitionWith([step(discover), step('dartclaw:no-such-skill', id: 'typo')]),
        introspector: _ThrowingSkillIntrospector(),
        skillPreflightConfig: _pluginCheckConfig,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.unresolved.map((warning) => warning.stepId), ['typo'], reason: 'an unknown name needs no probe');
      expect(result.probeNotes.single, contains('plugin list unavailable'));
    });
  });

  group('checkWorkflowSkillRefs (validate --skills diagnostic)', () {
    const config = WorkflowSkillPreflightConfig(
      defaultProvider: 'claude',
      configuredProviders: {'claude', 'codex'},
      providerExecutables: {'claude': 'claude', 'codex': 'codex'},
    );

    test('unresolvable ref surfaces as a warning naming step id, skill, and provider', () async {
      const definition = WorkflowDefinition(
        name: 'wf',
        description: 'd',
        steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'claude', skill: 'andthen:reveiw')],
      );
      final result = await checkWorkflowSkillRefs(
        definition: definition,
        introspector: FakeSkillIntrospector({
          'claude': {'andthen:review'},
        }),
        skillPreflightConfig: config,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.probeNotes, isEmpty);
      expect(result.unresolved, hasLength(1));
      expect(result.unresolved.single.stepId, 'review');
      expect(result.unresolved.single.skill, 'andthen:reveiw');
      expect(result.unresolved.single.provider, 'claude');
    });

    test('a ref resolvable via the codex hyphen alias does not warn (translation reused, not re-derived)', () async {
      const definition = WorkflowDefinition(
        name: 'wf',
        description: 'd',
        steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'codex', skill: 'andthen:review')],
      );
      final result = await checkWorkflowSkillRefs(
        definition: definition,
        introspector: FakeSkillIntrospector({
          'codex': {'andthen-review'},
        }),
        skillPreflightConfig: config,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.unresolved, isEmpty);
      expect(result.probeNotes, isEmpty);
    });

    test('probe failure degrades to a note and reports no unresolved refs', () async {
      const definition = WorkflowDefinition(
        name: 'wf',
        description: 'd',
        steps: [WorkflowStep(id: 'review', name: 'Review', provider: 'claude', skill: 'andthen:reveiw')],
      );
      final result = await checkWorkflowSkillRefs(
        definition: definition,
        introspector: _ThrowingSkillIntrospector(),
        skillPreflightConfig: config,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.unresolved, isEmpty);
      expect(result.probeNotes, hasLength(1));
      expect(result.probeNotes.single, contains('provider "claude"'));
    });

    test('non-agent and skill-less steps are ignored', () async {
      const definition = WorkflowDefinition(
        name: 'wf',
        description: 'd',
        steps: [
          WorkflowStep(id: 'plain', name: 'Plain', prompts: ['do it']),
          WorkflowStep(id: 'shell', name: 'Shell', taskType: WorkflowTaskType.bash, prompts: ['echo hi']),
        ],
      );
      final result = await checkWorkflowSkillRefs(
        definition: definition,
        introspector: FakeSkillIntrospector(const {}),
        skillPreflightConfig: config,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.unresolved, isEmpty);
      expect(result.probeNotes, isEmpty);
    });

    test('synthetic merge-resolve skill ref surfaces when the provider cannot see it', () async {
      const definition = WorkflowDefinition(
        name: 'wf',
        description: 'd',
        project: 'proj',
        gitStrategy: WorkflowGitStrategy(mergeResolve: MergeResolveConfig(enabled: true)),
        steps: [
          WorkflowStep(id: 'stories', name: 'Stories', mapOver: 'items', maxParallel: 2, foreachSteps: ['implement']),
          WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement {{map.item}}']),
        ],
      );
      final result = await checkWorkflowSkillRefs(
        definition: definition,
        introspector: FakeSkillIntrospector({
          'claude': {'andthen:review'},
        }),
        skillPreflightConfig: config,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.unresolved, hasLength(1));
      expect(result.unresolved.single.skill, 'dartclaw:merge-resolve');
      expect(result.probeNotes, isEmpty);
    });

    test('synthetic merge-resolve skill ref does not warn when the provider sees it', () async {
      const definition = WorkflowDefinition(
        name: 'wf',
        description: 'd',
        project: 'proj',
        gitStrategy: WorkflowGitStrategy(mergeResolve: MergeResolveConfig(enabled: true)),
        steps: [
          WorkflowStep(id: 'stories', name: 'Stories', mapOver: 'items', maxParallel: 2, foreachSteps: ['implement']),
          WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement {{map.item}}']),
        ],
      );
      final result = await checkWorkflowSkillRefs(
        definition: definition,
        introspector: FakeSkillIntrospector({
          'claude': {'dartclaw:merge-resolve'},
        }),
        skillPreflightConfig: config,
        roleDefaults: const WorkflowRoleDefaults(),
      );

      expect(result.unresolved, isEmpty);
      expect(result.probeNotes, isEmpty);
    });
  });
}
