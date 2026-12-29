import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show EventBus, KvService, MessageService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show TaskService, buildWorkflowSkillPreflightConfig, dartclawVersion, workflowRoleDefaultsFromConfig;
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        ContextExtractor,
        GateEvaluator,
        StepExecutionContext,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowDefinitionParser,
        WorkflowExecutor,
        PluginState,
        WorkflowRoleDefaults,
        WorkflowRun,
        WorkflowStep,
        checkWorkflowSkillRefs,
        WorkflowTaskType,
        embeddedWorkflowAssets;
import 'package:dartclaw_workflow/testing.dart'
    show FakeProviderAuthPreflight, FakeSkillIntrospector, InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  DartclawConfig configWith({required bool containers, ExecutionMode? taskExecution}) =>
      DartclawConfig.defaults().copyWith(
        container: ContainerConfig(enabled: containers),
        tasks: TaskConfig(execution: taskExecution),
      );

  test('names the dartclaw plugin at the binary version for each harness', () {
    final config = buildWorkflowSkillPreflightConfig(configWith(containers: false));

    expect(config.requiredPlugins.keys, ['dartclaw']);
    final plugin = config.requiredPlugins['dartclaw']!;
    expect(plugin.pluginId, 'dartclaw@dartclaw');
    expect(plugin.version, dartclawVersion);
    expect(plugin.remediesByFamily.keys, unorderedEquals(['claude', 'codex']));

    final claude = plugin.remediesByFamily['claude']!;
    const claudeInstall =
        'claude plugin marketplace add DartClaw/dartclaw@v$dartclawVersion && claude plugin install dartclaw@dartclaw';
    expect(claude.install, claudeInstall);
    expect(claude.update, 'claude plugin marketplace remove dartclaw && $claudeInstall');
    expect(claude.enable, 'claude plugin enable dartclaw@dartclaw');

    final codex = plugin.remediesByFamily['codex']!;
    const codexInstall =
        'codex plugin marketplace add DartClaw/dartclaw@v$dartclawVersion && codex plugin add dartclaw@dartclaw';
    expect(codex.install, codexInstall);
    expect(
      codex.update,
      'codex plugin remove dartclaw@dartclaw && codex plugin marketplace remove dartclaw && $codexInstall',
    );
    expect(codex.enable, 'codex plugin add dartclaw@dartclaw');
  });

  test('every skill directory of the plugin resolves, and no other name does', () async {
    final pluginSkills = Directory(p.join(_repositoryRoot(), 'plugin', 'skills'))
        .listSync()
        .whereType<Directory>()
        .where((directory) => File(p.join(directory.path, 'SKILL.md')).existsSync())
        .map((directory) => p.basename(directory.path))
        .toSet();
    final config = buildWorkflowSkillPreflightConfig(configWith(containers: false));

    expect(
      config.requiredPlugins['dartclaw']!.skills,
      pluginSkills,
      reason: 'a stale generated list: run dart run dev/tools/embed_assets.dart',
    );

    final result = await checkWorkflowSkillRefs(
      definition: WorkflowDefinition(
        name: 'plugin-skills',
        description: 'One step per plugin skill and one unknown name',
        steps: [
          for (final skill in [...pluginSkills, 'no-such-skill'])
            WorkflowStep(id: skill, name: skill, provider: 'claude', skill: 'dartclaw:$skill'),
        ],
      ),
      introspector: FakeSkillIntrospector(
        const {},
        pluginsByProvider: const {'claude': PluginState.installed(version: dartclawVersion, enabled: true)},
      ),
      skillPreflightConfig: config,
      roleDefaults: const WorkflowRoleDefaults(),
    );

    expect(result.probeNotes, isEmpty);
    expect(result.unresolved.map((warning) => warning.stepId), ['no-such-skill']);
  });

  test('names the isolation setting that hides user plugins', () {
    final remedies = buildWorkflowSkillPreflightConfig(configWith(containers: false))
        .requiredPlugins['dartclaw']!
        .remediesByFamily;

    expect(remedies['claude']!.unhide, contains('inherit_user_settings: true'));
    expect(remedies['codex']!.unhide, contains('use_system_codex_home: true'));
  });

  test('container placement refuses every skill of implement-plan before dispatch', () async {
    final directory = Directory.systemTemp.createTempSync('workflow_container_preflight_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final config = configWith(containers: true);
    expect(buildWorkflowSkillPreflightConfig(config).stepsRunInContainer, isTrue);

    final events = EventBus();
    final tasks = TaskService(InMemoryTaskRepository(), eventBus: events);
    final messages = MessageService(baseDir: p.join(directory.path, 'sessions'));
    final kv = KvService(filePath: p.join(directory.path, 'kv.json'));
    addTearDown(() async {
      await tasks.dispose();
      await messages.dispose();
      await kv.dispose();
      await events.dispose();
    });
    final runs = InMemoryWorkflowRunRepository();
    final introspector = FakeSkillIntrospector(const {});
    final executor = WorkflowExecutor(
      executionContext: StepExecutionContext(
        taskService: tasks,
        eventBus: events,
        kvService: kv,
        repository: runs,
        gateEvaluator: GateEvaluator(),
        contextExtractor: ContextExtractor(taskService: tasks, messageService: messages, dataDir: directory.path),
        skillIntrospector: introspector,
        providerAuthPreflight: FakeProviderAuthPreflight(),
        skillPreflightConfig: buildWorkflowSkillPreflightConfig(config),
      ),
      dataDir: directory.path,
      roleDefaults: workflowRoleDefaultsFromConfig(config),
    );
    final definition = WorkflowDefinitionParser().parse(embeddedWorkflowAssets['workflows/implement-plan.yaml']!);
    final now = DateTime.now();
    final run = WorkflowRun(
      id: 'implement-plan',
      definitionName: definition.name,
      status: WorkflowRunStatus.running,
      startedAt: now,
      updatedAt: now,
      currentStepIndex: 0,
      definitionJson: definition.toJson(),
    );
    await runs.insert(run);
    final context = WorkflowContext();
    await executor.execute(run, definition, context);

    final failed = (await runs.getById(run.id))!;
    expect(failed.status, WorkflowRunStatus.failed);
    final skills = definition.steps
        .where((step) => step.taskType == WorkflowTaskType.agent)
        .map((step) => step.skill)
        .nonNulls;
    expect(skills, contains('dartclaw:discover-andthen-plan'));
    for (final skill in skills) {
      expect(failed.errorMessage, contains(skill));
    }
    final displayedError = scrubAgentReportedText(failed.errorMessage!);
    expect(displayedError, contains('Missing skills for provider'));
    expect(displayedError, contains('tasks.execution: host'));
    expect(context['check-gate-probe.exitCode'], isNull);
    expect(await tasks.list(), isEmpty);
    expect(introspector.calls, isEmpty);
    expect(introspector.pluginCalls, isEmpty);
  });

  test('steps on the host are probed through the provider', () {
    expect(buildWorkflowSkillPreflightConfig(configWith(containers: false)).stepsRunInContainer, isFalse);
    expect(
      buildWorkflowSkillPreflightConfig(configWith(containers: true, taskExecution: ExecutionMode.host))
          .stepsRunInContainer,
      isFalse,
    );
  });
}

String _repositoryRoot() {
  var directory = Directory.current;
  while (!Directory(p.join(directory.path, 'plugin', 'skills')).existsSync()) {
    if (directory.parent.path == directory.path) throw StateError('repository root not found');
    directory = directory.parent;
  }
  return directory.path;
}
