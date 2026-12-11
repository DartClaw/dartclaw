import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show EventBus, KvService, MessageService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show TaskService, bootstrapWorkflowSkills, buildWorkflowSkillPreflightConfig, workflowRoleDefaultsFromConfig;
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        ContextExtractor,
        GateEvaluator,
        StepExecutionContext,
        WorkflowContext,
        WorkflowDefinitionParser,
        WorkflowExecutor,
        WorkflowRun,
        WorkspaceSkillInventory,
        embeddedWorkflowAssets;
import 'package:dartclaw_workflow/testing.dart'
    show FakeProviderAuthPreflight, FakeSkillIntrospector, InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  const bundled = {'dartclaw-validate-workflow'};

  DartclawConfig configWith({required bool containers, ExecutionMode? taskExecution}) =>
      DartclawConfig.defaults().copyWith(
        container: ContainerConfig(enabled: containers),
        tasks: TaskConfig(execution: taskExecution),
      );

  test('steps placed in containers are checked against the bundled skills only', () {
    final config = buildWorkflowSkillPreflightConfig(configWith(containers: true), bundledSkills: bundled);

    expect(config.containerVisibleSkills, bundled);
  });

  test('the stock container skill inventory refuses AndThen built-ins before dispatch', () async {
    final directory = Directory.systemTemp.createTempSync('workflow_container_preflight_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final config = configWith(containers: true);
    await bootstrapWorkflowSkills(config: config, dataDir: directory.path, builtInSkillsSourceDir: null);
    final inventory = WorkspaceSkillInventory.fromDataDir(directory.path);
    expect(inventory.skillNames, contains('dartclaw-validate-workflow'));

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
        skillPreflightConfig: buildWorkflowSkillPreflightConfig(config, bundledSkills: inventory.skillNames.toSet()),
      ),
      dataDir: directory.path,
      roleDefaults: workflowRoleDefaultsFromConfig(config),
    );
    for (final name in ['implement-story', 'implement-prd', 'code-review']) {
      final definition = WorkflowDefinitionParser().parse(embeddedWorkflowAssets['workflows/$name.yaml']!);
      final now = DateTime.now();
      final run = WorkflowRun(
        id: name,
        definitionName: name,
        status: WorkflowRunStatus.running,
        startedAt: now,
        updatedAt: now,
        currentStepIndex: 0,
        definitionJson: definition.toJson(),
      );
      await runs.insert(run);
      final context = WorkflowContext();
      await executor.execute(run, definition, context);

      final failed = (await runs.getById(name))!;
      expect(failed.status, WorkflowRunStatus.failed, reason: name);
      expect(failed.errorMessage, contains('andthen:triage'), reason: name);
      final displayedError = scrubAgentReportedText(failed.errorMessage!);
      expect(displayedError, contains('Missing skills for provider'), reason: name);
      expect(displayedError, contains('tasks.execution: host'), reason: name);
      expect(context['check-gate-probe.exitCode'], isNull, reason: name);
    }
    expect(await tasks.list(), isEmpty);
    expect(introspector.calls, isEmpty);
  });

  test('steps on the host are probed through the provider', () {
    expect(
      buildWorkflowSkillPreflightConfig(configWith(containers: false), bundledSkills: bundled).containerVisibleSkills,
      isNull,
    );
    expect(
      buildWorkflowSkillPreflightConfig(
        configWith(containers: true, taskExecution: ExecutionMode.host),
        bundledSkills: bundled,
      ).containerVisibleSkills,
      isNull,
    );
  });
}
