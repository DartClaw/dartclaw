import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DartclawConfig, ServerConfig, TaskConfig, WorkflowRunStatus;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show TaskService;
import 'package:dartclaw_runtime/src/runtime/service_wiring.dart' show cleanupTrackedWorkflowGit;
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/task_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/workflow_git_support.dart' show workflowRunKeepsWorktree;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show
        FakeProjectService,
        InMemoryTaskRepository,
        InMemoryTemporalKnowledgeGraphService,
        RecordingReviewFeedbackRepository,
        openPreparedTaskBackend;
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
  late String worktreesDir;
  late InMemoryTaskRepository taskRepository;
  late TaskService tasks;
  late InMemoryWorkflowRunRepository runs;
  late WorkflowService workflows;
  late List<LogRecord> warnings;
  late List<String> kept;
  late List<String> keptWorktrees;

  String git(List<String> args, {String? inDirectory}) {
    final result = Process.runSync('git', args, workingDirectory: inDirectory ?? checkout);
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
    worktreesDir = p.join(tempDir.path, 'workspace', '.dartclaw', 'worktrees');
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
    kept = [];
    keptWorktrees = [];
    final sub = Logger.root.onRecord.listen((record) {
      if (record.level >= Level.WARNING) warnings.add(record);
      if (record.level == Level.INFO && record.message.startsWith('Kept workflow branch')) kept.add(record.message);
      if (record.level == Level.INFO && record.message.startsWith('Kept workflow worktree')) {
        keptWorktrees.add(record.message);
      }
    });
    addTearDown(() async {
      Logger.root.level = previousLevel;
      await sub.cancel();
    });
  });

  /// A completed run whose one agent step ran inline on `main` of [path], by default [checkout].
  Future<void> completedInlineRun(String runId, {bool? cleanup, String? base, String? path}) async {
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
        variablesJson: {'BRANCH': ?base},
      ),
    );
    await taskRepository.insert(
      Task(
        id: '$runId-implement',
        title: 'Implement',
        description: 'x',
        createdAt: now,
        workflowRunId: runId,
        worktreeJson: {'path': path ?? checkout, 'branch': 'main', 'createdAt': now.toIso8601String()},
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

  String tip(String branch) => git(['rev-parse', 'refs/heads/$branch']);

  String integrationBranch(String runId) => 'dartclaw/workflow/$runId';
  String storyBranch(String runId) => 'dartclaw/task-$runId-s01';
  String worktreeOf(String branch) => p.join(worktreesDir, branch.replaceAll('/', '-'));

  void commitIn(String directory, String file) {
    File(p.join(directory, file)).writeAsStringSync('$file\n');
    git(['add', file], inDirectory: directory);
    git(['commit', '-m', file, '--no-gpg-sign'], inDirectory: directory);
  }

  /// A finished run whose Story Branch and Integration Branch, each in its own worktree, are ahead of `main`; the
  /// Integration Branch holds the story's commit and one of its own. Returns both tips.
  Future<({String story, String integration})> finishedRun(
    String runId,
    WorkflowRunStatus status, {
    String? base = 'main',
    Map<String, Object?> context = const {},
  }) async {
    final story = storyBranch(runId);
    final integration = integrationBranch(runId);
    git(['worktree', 'add', '-b', story, worktreeOf(story), 'main']);
    commitIn(worktreeOf(story), '$runId-story.txt');
    git(['worktree', 'add', '-b', integration, worktreeOf(integration), story]);
    commitIn(worktreeOf(integration), '$runId-integration.txt');

    const definition = WorkflowDefinition(
      name: 'stories',
      description: 'One story on an integration branch',
      steps: [
        WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Do it']),
      ],
    );
    final now = DateTime.now();
    await runs.insert(
      WorkflowRun(
        id: runId,
        definitionName: definition.name,
        status: status,
        startedAt: now,
        updatedAt: now,
        definitionJson: definition.toJson(),
        variablesJson: {'BRANCH': ?base},
        contextJson: {'data': context},
      ),
    );
    for (final branch in [story, integration]) {
      await taskRepository.insert(
        Task(
          id: '$runId-${branch == story ? 'story' : 'review'}',
          title: 'Step',
          description: 'x',
          createdAt: now,
          workflowRunId: runId,
          worktreeJson: {'path': worktreeOf(branch), 'branch': branch, 'createdAt': now.toIso8601String()},
        ),
      );
    }
    return (story: tip(story), integration: tip(integration));
  }

  /// Pushes [refspec] to a bare `origin`, which also moves the matching remote-tracking ref.
  void push(String refspec) {
    final remote = p.join(tempDir.path, 'origin.git');
    if (!Directory(remote).existsSync()) {
      git(['init', '--bare', remote]);
      git(['remote', 'add', 'origin', remote]);
    }
    git(['push', 'origin', refspec]);
  }

  Map<String, Object?> published(String runId) => {
    'publish.status': 'success',
    'publish.branch': integrationBranch(runId),
  };

  void expectBranchesKept(String runId, ({String story, String integration}) tips) {
    expect(branchExists(storyBranch(runId)), isTrue, reason: 'story branch of $runId');
    expect(branchExists(integrationBranch(runId)), isTrue, reason: 'integration branch of $runId');
    expect(tip(storyBranch(runId)), tips.story);
    expect(tip(integrationBranch(runId)), tips.integration);
    expect(warnings.map((r) => r.message), isEmpty);
  }

  void expectBranchesDeleted(String runId) {
    expect(branchExists(storyBranch(runId)), isFalse, reason: 'story branch of $runId');
    expect(branchExists(integrationBranch(runId)), isFalse, reason: 'integration branch of $runId');
    expect(kept, isEmpty);
    expect(warnings.map((r) => r.message), isEmpty);
  }

  test('a failed or cancelled run keeps branches holding commits its base lacks', () async {
    final failed = await finishedRun('failed', WorkflowRunStatus.failed);
    final cancelled = await finishedRun('cancelled', WorkflowRunStatus.cancelled);
    final branches = [
      for (final runId in ['failed', 'cancelled']) ...[storyBranch(runId), integrationBranch(runId)],
    ];

    await sweep();

    expectBranchesKept('failed', failed);
    expectBranchesKept('cancelled', cancelled);
    for (final branch in branches) {
      expect(Directory(worktreeOf(branch)).existsSync(), isFalse, reason: branch);
      expect(kept.where((message) => message.contains('"$branch"')), [
        allOf(contains('commits that are not on "main"'), contains('no completed publish pushed')),
      ]);
    }
    expect(kept, hasLength(branches.length));
    expect(git(['worktree', 'list', '--porcelain']), isNot(contains(worktreesDir)));

    await sweep();

    expectBranchesKept('failed', failed);
    expectBranchesKept('cancelled', cancelled);
  });

  test('a completed run\'s branches are deleted when its publish pushed their commits', () async {
    await finishedRun('pushed', WorkflowRunStatus.completed, context: published('pushed'));
    push(integrationBranch('pushed'));

    await sweep();

    expectBranchesDeleted('pushed');
    expect(Directory(worktreesDir).listSync(), isEmpty);
  });

  test('a published branch that gained a commit after the push is kept', () async {
    await finishedRun('later', WorkflowRunStatus.completed, context: published('later'));
    push(integrationBranch('later'));
    commitIn(worktreeOf(integrationBranch('later')), 'unpushed.txt');
    final unpushed = tip(integrationBranch('later'));

    await sweep();

    expect(branchExists(integrationBranch('later')), isTrue);
    expect(tip(integrationBranch('later')), unpushed);
    expect(kept, [contains('"${integrationBranch('later')}"')]);
    expect(branchExists(storyBranch('later')), isFalse);
    expect(warnings.map((r) => r.message), isEmpty);
  });

  for (final (name, status, publishStatus) in [
    ('a failed run', WorkflowRunStatus.failed, 'success'),
    ('a cancelled run', WorkflowRunStatus.cancelled, 'success'),
    ('a run that recorded no successful publish', WorkflowRunStatus.completed, 'local'),
  ]) {
    test('$name keeps its branches although origin holds their commits', () async {
      final tips = await finishedRun('run4', status, context: {...published('run4'), 'publish.status': publishStatus});
      push(integrationBranch('run4'));

      await sweep();

      expectBranchesKept('run4', tips);
    });
  }

  test('a landed run\'s branches are deleted', () async {
    await finishedRun(
      'landed',
      WorkflowRunStatus.completed,
      context: {'publish.status': 'local', 'publish.branch': 'main'},
    );
    git(['merge', '--ff-only', integrationBranch('landed')]);

    await sweep();

    expectBranchesDeleted('landed');
    expect(File(p.join(checkout, 'landed-integration.txt')).existsSync(), isTrue);
  });

  for (final base in ['main', 'origin/main']) {
    test('branches whose commits only origin/main holds are deleted for the base $base', () async {
      final tips = await finishedRun('merged', WorkflowRunStatus.failed, base: base);
      push('${integrationBranch('merged')}:main');
      expect(tip('main'), isNot(tips.integration));

      await sweep();

      expectBranchesDeleted('merged');
    });
  }

  test('without a recorded base the checkout\'s HEAD decides', () async {
    await finishedRun('nobase', WorkflowRunStatus.failed, base: null);
    final ahead = await finishedRun('ahead', WorkflowRunStatus.failed, base: null);
    git(['switch', '-c', 'trunk']);
    git(['merge', '--ff-only', integrationBranch('nobase')]);

    await sweep();

    expect(branchExists(storyBranch('nobase')), isFalse);
    expect(branchExists(integrationBranch('nobase')), isFalse);
    expectBranchesKept('ahead', ahead);
  });

  test('without a recorded base a HEAD on the run\'s own branch proves nothing delivered', () async {
    final tips = await finishedRun('own', WorkflowRunStatus.failed, base: null);
    git(['worktree', 'remove', worktreeOf(integrationBranch('own'))]);
    git(['switch', integrationBranch('own')]);

    await sweep();

    expectBranchesKept('own', tips);
    expect(git(['symbolic-ref', '--short', 'HEAD']), integrationBranch('own'));
  });

  test('without a recorded base a HEAD detached on the run\'s commits proves nothing delivered', () async {
    final tips = await finishedRun('detached', WorkflowRunStatus.failed, base: null);
    git(['switch', '--detach', integrationBranch('detached')]);

    await sweep();

    expectBranchesKept('detached', tips);
  });

  test('a base recorded as HEAD does not follow the checkout onto the run\'s commits', () async {
    final tips = await finishedRun('head', WorkflowRunStatus.failed, base: 'HEAD');
    git(['switch', '--detach', integrationBranch('head')]);

    await sweep();

    expectBranchesKept('head', tips);
  });

  test('a kept branch the user checked out stays checked out', () async {
    final tips = await finishedRun('inspect', WorkflowRunStatus.failed);
    await sweep();
    git(['switch', integrationBranch('inspect')]);

    await sweep();

    expectBranchesKept('inspect', tips);
    expect(git(['symbolic-ref', '--short', 'HEAD']), integrationBranch('inspect'));
  });

  test('a base that no longer resolves keeps the branches', () async {
    final tips = await finishedRun('gone', WorkflowRunStatus.failed, base: 'renamed');

    await sweep();

    expectBranchesKept('gone', tips);
  });

  /// Leaves a tracked and an untracked change in the worktree of [runId]'s Integration Branch, and returns its path.
  String leaveUncommitted(String runId) {
    final worktree = worktreeOf(integrationBranch(runId));
    File(p.join(worktree, '$runId-story.txt')).writeAsStringSync('fixed by hand\n');
    File(p.join(worktree, 'notes', 'new.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('only copy\n');
    return worktree;
  }

  void expectUncommittedKept(String runId) {
    final worktree = worktreeOf(integrationBranch(runId));
    expect(File(p.join(worktree, '$runId-story.txt')).readAsStringSync(), 'fixed by hand\n');
    expect(File(p.join(worktree, 'notes', 'new.txt')).readAsStringSync(), 'only copy\n');
    expect(git(['status', '--porcelain', '--untracked-files=all'], inDirectory: worktree).split('\n'), hasLength(2));
  }

  // A retry that is cancelled still carries the failed publish of the attempt before it.
  for (final (status, publishStatus) in [
    (WorkflowRunStatus.failed, null),
    (WorkflowRunStatus.failed, 'success'),
    (WorkflowRunStatus.failed, 'failed'),
    (WorkflowRunStatus.failed, 'held'),
    (WorkflowRunStatus.cancelled, 'failed'),
  ]) {
    test(
      'a ${status.name} run whose publish.status is $publishStatus keeps the worktree with its uncommitted work',
      () async {
        final tips = await finishedRun('stuck', status, context: {'publish.status': ?publishStatus});
        final worktree = leaveUncommitted('stuck');

        await sweep();

        expectUncommittedKept('stuck');
        expectBranchesKept('stuck', tips);
        expect(Directory(worktreeOf(storyBranch('stuck'))).existsSync(), isFalse, reason: 'nothing uncommitted there');
        expect(keptWorktrees, [allOf(contains('"$worktree"'), contains('not committed'))]);

        // With every commit on the base, only the kept worktree still speaks for the branch.
        git(['merge', '--ff-only', integrationBranch('stuck')]);
        await sweep();

        expectUncommittedKept('stuck');
        expect(tip(integrationBranch('stuck')), tips.integration);
        expect(branchExists(storyBranch('stuck')), isFalse);
        expect(warnings.map((r) => r.message), isEmpty);
      },
    );
  }

  test('a failed run loses a worktree with nothing but ignored files', () async {
    final tips = await finishedRun('clean', WorkflowRunStatus.failed);
    File(p.join(checkout, '.git', 'info', 'exclude')).writeAsStringSync('build/\n');
    File(p.join(worktreeOf(integrationBranch('clean')), 'build', 'out.txt')).createSync(recursive: true);

    await sweep();

    expect(Directory(worktreesDir).listSync(), isEmpty);
    expect(keptWorktrees, isEmpty);
    expectBranchesKept('clean', tips);
  });

  for (final (name, status, publishStatus) in [
    ('a run cancelled before any publish', WorkflowRunStatus.cancelled, null),
    ('a run cancelled while its push was held', WorkflowRunStatus.cancelled, 'held'),
    ('a completed run', WorkflowRunStatus.completed, 'local'),
  ]) {
    test('$name loses its worktrees, uncommitted changes included', () async {
      await finishedRun('ended', status, context: {'publish.status': ?publishStatus});
      leaveUncommitted('ended');

      await sweep();

      expect(Directory(worktreesDir).listSync(), isEmpty);
      expect(keptWorktrees, isEmpty);
      expect(warnings.map((r) => r.message), isEmpty);
    });
  }

  test('a failed run keeps a worktree Git cannot read', () async {
    final tips = await finishedRun('broken', WorkflowRunStatus.failed);
    final worktree = worktreeOf(integrationBranch('broken'));
    File(p.join(worktree, '.git')).writeAsStringSync('gitdir: /nowhere\n');
    git(['merge', '--ff-only', integrationBranch('broken')]);

    await sweep();

    expect(File(p.join(worktree, 'broken-integration.txt')).existsSync(), isTrue);
    expect(tip(integrationBranch('broken')), tips.integration);
    expect(keptWorktrees, [contains('"$worktree"')]);
    expect(warnings.map((r) => r.message), isEmpty);
  });

  /// Starts a later process on this checkout whose reaper finds every worktree stale. [store] is its task store, by
  /// default the one that holds the runs.
  Future<void> reap({InMemoryTaskRepository? store}) async {
    final config = DartclawConfig(
      server: ServerConfig(dataDir: tempDir.path),
      tasks: const TaskConfig(worktreeStaleTimeoutHours: 0),
    );
    final eventBus = EventBus();
    final storage = StorageWiring(
      config: config,
      eventBus: eventBus,
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      taskRepositoryFactory: (_) => store ?? taskRepository,
      workflowRunRepositoryFactory: (_) => runs,
      reviewFeedbackRepositoryFactory: (_) => RecordingReviewFeedbackRepository(),
      knowledgeGraphFactory: (_) => InMemoryTemporalKnowledgeGraphService(),
      exitFn: (code) => throw StateError('exit($code)'),
    );
    await storage.wire();
    final wiring = TaskWiring(
      config: config,
      dataDir: tempDir.path,
      runtimeCwd: checkout,
      localRepositoryDir: checkout,
      eventBus: eventBus,
      storage: storage,
    );
    addTearDown(() async {
      await wiring.dispose();
      await storage.dispose();
      await eventBus.dispose();
    });
    // A directory counts as stale once its change time is in the past.
    await Future<void>.delayed(const Duration(milliseconds: 10));

    await wiring.wirePreServer();
  }

  test('the stale reaper of a later process keeps the same worktree and reaps the others', () async {
    await finishedRun('stuck', WorkflowRunStatus.failed);
    leaveUncommitted('stuck');
    await finishedRun('ended', WorkflowRunStatus.cancelled);
    leaveUncommitted('ended');
    // Its push waits for a person, who may take longer than the timeout.
    await finishedRun('waiting', WorkflowRunStatus.awaitingApproval, context: {'publish.status': 'held'});
    leaveUncommitted('waiting');

    await reap();

    expectUncommittedKept('stuck');
    expectUncommittedKept('waiting');
    expect(
      Directory(worktreesDir).listSync().map((entry) => entry.path),
      unorderedEquals([
        worktreeOf(integrationBranch('stuck')),
        for (final branch in [storyBranch('waiting'), integrationBranch('waiting')]) worktreeOf(branch),
      ]),
    );
  });

  test('the stale reaper keeps uncommitted work of a run that another data directory records', () async {
    await finishedRun('elsewhere', WorkflowRunStatus.failed);
    leaveUncommitted('elsewhere');

    await reap(store: InMemoryTaskRepository());

    expectUncommittedKept('elsewhere');
    expect(Directory(worktreesDir).listSync(), hasLength(1), reason: 'nothing uncommitted in the other');
  });

  test('a worktree whose project is gone is kept only for a run that failed', () async {
    await finishedRun('stuck', WorkflowRunStatus.failed);
    await finishedRun('ended', WorkflowRunStatus.cancelled);
    Future<bool> keeps(String runId) async => workflowRunKeepsWorktree(
      worktreeOf(integrationBranch(runId)),
      tasks: await tasks.list(),
      runById: runs.getById,
      projectDirOf: (_) async => null,
    );

    expect(await keeps('stuck'), isTrue);
    expect(await keeps('ended'), isFalse);
  });

  // The default data dir is one per user, so the sweep in this checkout also meets runs from the user's others.
  test('an inline run in another checkout does not delete the branch of that name here', () async {
    final elsewhere = Directory(p.join(tempDir.path, 'elsewhere'))..createSync();
    commitIn(checkout, 'unpushed.txt');
    final main = tip('main');
    git(['switch', '-c', 'feature', 'main~1']);
    await completedInlineRun('foreign', base: 'main', path: elsewhere.path);

    await sweep();

    expect(branchExists('main'), isTrue, reason: 'the user\'s main held the only copy of $main');
  });
}
