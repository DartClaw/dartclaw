import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show TaskService;
import 'package:dartclaw_runtime/src/runtime/service_wiring.dart' show cleanupTrackedWorkflowGit;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProjectService, InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowDefinition, WorkflowGitStrategy, WorkflowRun, WorkflowService, WorkflowStep;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The sweep a zero-server process runs at teardown over every finished run in its task store.
void main() {
  late Directory tempDir;
  late String checkout;
  late InMemoryTaskRepository taskRepository;
  late TaskService tasks;
  late InMemoryWorkflowRunRepository runs;
  late WorkflowService workflows;
  late List<LogRecord> warnings;

  String git(List<String> args) {
    final result = Process.runSync('git', args, workingDirectory: checkout);
    if (result.exitCode != 0) fail('git ${args.join(' ')}: ${result.stderr}');
    return (result.stdout as String).trim();
  }

  bool branchExists(String branch) =>
      Process.runSync('git', [
        'show-ref',
        '--verify',
        '--quiet',
        'refs/heads/$branch',
      ], workingDirectory: checkout).exitCode ==
      0;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_teardown_cleanup_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    checkout = Directory(p.join(tempDir.path, 'repo')).path;
    Directory(checkout).createSync();
    git(['init', '-b', 'main']);
    git(['config', 'user.name', 'Test User']);
    git(['config', 'user.email', 'test@example.com']);
    File(p.join(checkout, 'README.md')).writeAsStringSync('# repo\n');
    git(['add', 'README.md']);
    git(['commit', '-m', 'initial']);

    final eventBus = EventBus();
    taskRepository = InMemoryTaskRepository();
    tasks = TaskService(taskRepository, eventBus: eventBus);
    runs = InMemoryWorkflowRunRepository();
    workflows = WorkflowService.lifecycleOnly(
      repository: runs,
      taskService: tasks,
      messageService: MessageService(baseDir: p.join(tempDir.path, 'sessions')),
      eventBus: eventBus,
      kvService: KvService(filePath: p.join(tempDir.path, 'kv.json')),
      dataDir: tempDir.path,
    );
    addTearDown(() async {
      await workflows.dispose();
      await tasks.dispose();
    });

    warnings = [];
    final previousLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    final sub = Logger.root.onRecord.where((r) => r.level >= Level.WARNING).listen(warnings.add);
    addTearDown(() async {
      Logger.root.level = previousLevel;
      await sub.cancel();
    });
  });

  /// A completed run whose one agent step ran inline in [checkout] on `main`.
  Future<void> completedInlineRun(String runId, {bool? cleanup}) async {
    final definition = WorkflowDefinition(
      name: 'inline',
      description: 'One inline agent step',
      gitStrategy: WorkflowGitStrategy(cleanup: cleanup),
      steps: const [
        WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Do it']),
      ],
    );
    final now = DateTime.now();
    await runs.insert(
      WorkflowRun(
        id: runId,
        definitionName: definition.name,
        status: WorkflowRunStatus.completed,
        startedAt: now,
        updatedAt: now,
        definitionJson: definition.toJson(),
      ),
    );
    await taskRepository.insert(
      Task(
        id: '$runId-implement',
        title: 'Implement',
        description: 'x',
        createdAt: now,
        workflowRunId: runId,
        worktreeJson: {'path': checkout, 'branch': 'main', 'createdAt': now.toIso8601String()},
      ),
    );
  }

  Future<void> sweep() => cleanupTrackedWorkflowGit(
    taskService: tasks,
    workflowService: workflows,
    projectService: FakeProjectService(),
    localFallbackDir: checkout,
  );

  test('a finished run that created no workflow branch is swept without a warning', () async {
    await completedInlineRun('run1');

    await sweep();

    expect(warnings.map((r) => r.message), isEmpty);
  });

  test('a finished run\'s integration branch is still deleted', () async {
    await completedInlineRun('run2');
    git(['branch', 'dartclaw/workflow/run2', 'main']);

    await sweep();

    expect(branchExists('dartclaw/workflow/run2'), isFalse);
    expect(warnings.map((r) => r.message), isEmpty);
  });

  test('a run whose workflow disables cleanup keeps its branch', () async {
    await completedInlineRun('run3', cleanup: false);
    git(['branch', 'dartclaw/workflow/run3', 'main']);

    await sweep();

    expect(branchExists('dartclaw/workflow/run3'), isTrue);
    expect(warnings.map((r) => r.message), isEmpty);
  });
}
