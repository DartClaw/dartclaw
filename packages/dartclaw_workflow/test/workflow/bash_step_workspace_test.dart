@Tags(['component'])
library;

import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProjectService;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowContext,
        WorkflowDefinition,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowRun,
        WorkflowSkillPreflightConfig,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowWorktreeBinding;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';

void main() {
  final h = WorkflowExecutorHarness();
  late String projectDir;

  FakeProjectService projects() => FakeProjectService(
    projects: [
      Project(
        id: 'my-project',
        name: 'My Project',
        remoteUrl: '',
        localPath: projectDir,
        defaultBranch: 'main',
        status: ProjectStatus.ready,
        createdAt: DateTime.parse('2026-01-01T00:00:00Z'),
      ),
    ],
  );

  setUp(() async {
    await h.setUp();
    projectDir = p.join(h.tempDir.path, 'project');
    Directory(projectDir).createSync();
    h.executor = h.makeExecutor(projectService: projects());
  });
  tearDown(h.tearDown);

  const variables = {'PROJECT': 'my-project'};

  WorkflowDefinition definition(List<WorkflowStep> steps, {WorkflowGitWorktreeMode? mode}) => WorkflowDefinition(
    name: 'bash-workspace',
    description: 'Bash step workspace',
    project: '{{PROJECT}}',
    gitStrategy: mode == null ? null : WorkflowGitStrategy(worktree: WorkflowGitWorktreeStrategy(mode: mode)),
    steps: steps,
  );

  WorkflowStep bash(String id, String script, {String? workdir}) =>
      WorkflowStep(id: id, name: id, taskType: WorkflowTaskType.bash, prompts: [script], workdir: workdir);

  Future<(WorkflowRun, WorkflowContext)> start(
    WorkflowDefinition workflow, {
    Map<String, dynamic> data = const {},
    List<WorkflowWorktreeBinding> Function(String runId)? bindings,
  }) async {
    final run = h.makeRun(workflow).copyWith(variablesJson: variables);
    await h.repository.insert(run);
    for (final binding in bindings?.call(run.id) ?? const <WorkflowWorktreeBinding>[]) {
      await h.repository.setWorktreeBinding(run.id, binding);
    }
    final context = WorkflowContext(data: Map.of(data), variables: variables);
    await h.executor.execute(run, workflow, context);
    return ((await h.repository.getById(run.id))!, context);
  }

  String real(String path) => Directory(path).resolveSymbolicLinksSync();

  WorkflowWorktreeBinding binding(String runId, String path, {int? mapIterationIndex}) {
    Directory(path).createSync(recursive: true);
    return WorkflowWorktreeBinding(
      key: WorkflowWorktreeBinding.keyFor(runId, mapIterationIndex: mapIterationIndex),
      path: path,
      branch: 'wf-branch',
      workflowRunId: runId,
    );
  }

  group('inline', () {
    test('a bash step runs in the project checkout', () async {
      final (finished, context) = await start(
        definition([bash('check', 'pwd > cwd.txt')], mode: WorkflowGitWorktreeMode.inline),
      );

      expect(finished.status, WorkflowRunStatus.completed, reason: finished.errorMessage);
      expect(File(p.join(projectDir, 'cwd.txt')).readAsStringSync().trim(), real(projectDir));
      expect(context['check.workdir'], p.normalize(projectDir));
    });

    test('a relative workdir resolves against the project checkout', () async {
      Directory(p.join(projectDir, 'tool')).createSync();
      final (finished, _) = await start(
        definition([bash('check', 'pwd > cwd.txt', workdir: 'tool')], mode: WorkflowGitWorktreeMode.inline),
      );

      expect(finished.status, WorkflowRunStatus.completed, reason: finished.errorMessage);
      expect(File(p.join(projectDir, 'tool', 'cwd.txt')).existsSync(), isTrue);
    });

    test('a workdir outside the project checkout is refused', () async {
      final (finished, context) = await start(
        definition([bash('check', 'pwd', workdir: '..')], mode: WorkflowGitWorktreeMode.inline),
      );

      expect(finished.status, WorkflowRunStatus.failed);
      expect(context['check.error'], contains('workdir escapes the step workspace'));
    });
  });

  group('worktree', () {
    test('a bash step runs in the run\'s shared worktree', () async {
      final worktree = p.join(h.tempDir.path, 'worktrees', 'shared');
      final (finished, _) = await start(
        definition([bash('check', 'pwd > cwd.txt')], mode: WorkflowGitWorktreeMode.shared),
        bindings: (runId) => [binding(runId, worktree)],
      );

      expect(finished.status, WorkflowRunStatus.completed, reason: finished.errorMessage);
      expect(File(p.join(worktree, 'cwd.txt')).readAsStringSync().trim(), real(worktree));
      expect(File(p.join(projectDir, 'cwd.txt')).existsSync(), isFalse);
    });

    test('a bash step before the worktree exists fails naming the cause', () async {
      final (finished, context) = await start(definition([bash('check', 'pwd')], mode: WorkflowGitWorktreeMode.shared));

      expect(finished.status, WorkflowRunStatus.failed);
      expect(context['check.exitCode'], -1);
      expect(context['check.error'], contains('worktree'));
      expect(context['check.error'], contains('no earlier agent step'));
    });
  });

  test('a foreach child runs in its own item\'s worktree', () async {
    final worktrees = [
      for (final index in [0, 1]) p.join(h.tempDir.path, 'worktrees', 'item-$index'),
    ];
    final (finished, _) = await start(
      definition([
        const WorkflowStep(
          id: 'items',
          name: 'Items',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          maxParallel: 2,
          foreachSteps: ['check'],
        ),
        bash('check', 'pwd > cwd.txt'),
      ], mode: WorkflowGitWorktreeMode.perMapItem),
      data: {
        'items': ['a', 'b'],
      },
      bindings: (runId) => [
        for (final index in [0, 1]) binding(runId, worktrees[index], mapIterationIndex: index),
      ],
    );

    expect(finished.status, WorkflowRunStatus.completed, reason: finished.errorMessage);
    for (final worktree in worktrees) {
      expect(File(p.join(worktree, 'cwd.txt')).readAsStringSync().trim(), real(worktree));
    }
  });

  test('without a project the bash step keeps the data dir workspace', () async {
    final (finished, context) = await start(
      WorkflowDefinition(name: 'no-project', description: 'No project', steps: [bash('check', 'pwd')]),
    );

    expect(finished.status, WorkflowRunStatus.completed, reason: finished.errorMessage);
    expect(context['check.workdir'], p.join(h.tempDir.path, 'workspace'));
  });

  group('under container isolation', () {
    // The host reports container placement through the preflight config's container skill set.
    setUp(() {
      h.executor = h.makeExecutor(
        projectService: projects(),
        skillPreflightConfig: const WorkflowSkillPreflightConfig(containerVisibleSkills: <String>{}),
      );
    });

    test('a bash step in the project checkout is refused before it runs', () async {
      final (finished, context) = await start(
        definition([bash('check', 'touch ran.txt')], mode: WorkflowGitWorktreeMode.inline),
      );

      expect(finished.status, WorkflowRunStatus.failed);
      expect(File(p.join(projectDir, 'ran.txt')).existsSync(), isFalse);
      expect(context['check.exitCode'], -1);
      expect(context['check.error'], contains('container isolation'));
      expect(context['check.error'], contains(p.normalize(projectDir)));
    });

    test('a bash step in a worktree is refused before it runs', () async {
      final worktree = p.join(h.tempDir.path, 'worktrees', 'shared');
      final (finished, context) = await start(
        definition([bash('check', 'touch ran.txt')], mode: WorkflowGitWorktreeMode.shared),
        bindings: (runId) => [binding(runId, worktree)],
      );

      expect(finished.status, WorkflowRunStatus.failed);
      expect(File(p.join(worktree, 'ran.txt')).existsSync(), isFalse);
      expect(context['check.error'], contains('container isolation'));
    });

    test('a bash step outside any project still runs in the data dir workspace', () async {
      final (finished, context) = await start(
        WorkflowDefinition(name: 'no-project', description: 'No project', steps: [bash('check', 'pwd')]),
      );

      expect(finished.status, WorkflowRunStatus.completed, reason: finished.errorMessage);
      expect(context['check.workdir'], p.join(h.tempDir.path, 'workspace'));
    });
  });
}
