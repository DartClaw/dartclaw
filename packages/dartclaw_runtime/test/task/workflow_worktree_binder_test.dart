import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/task/host_worktree_git.dart';
import 'package:dartclaw_runtime/src/task/workflow_worktree_binder.dart';
import 'package:dartclaw_runtime/src/task/worktree_manager.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowRun, WorkflowRunRepository, WorkflowWorktreeBinding;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('WorkflowWorktreeBinder', () {
    test('keeps full workflow run ID as the binding key', () async {
      final binder = _binder();
      final task = _workflowTask(
        workflowRunId: '3a711b3b-9bda-4523-8829-826b0019f205',
        git: const {'worktree': 'shared'},
      );

      expect(await binder.workflowOwnedWorktreeKey(task), '3a711b3b-9bda-4523-8829-826b0019f205');
    });

    test('uses a short stable token for shared worktree task IDs', () async {
      final binder = _binder();
      final task = _workflowTask(
        workflowRunId: '3a711b3b-9bda-4523-8829-826b0019f205',
        git: const {'worktree': 'shared'},
      );

      expect(await binder.workflowOwnedWorktreeTaskId(task), 'wf-72461246f28aea5c');
    });

    test('uses a short stable token for per-map-item worktree task IDs', () async {
      final binder = _binder();
      final task = _workflowTask(
        workflowRunId: '3a711b3b-9bda-4523-8829-826b0019f205',
        git: const {'worktree': 'per-map-item'},
        mapIterationIndex: 0,
      );

      expect(await binder.workflowOwnedWorktreeKey(task), '3a711b3b-9bda-4523-8829-826b0019f205:map:0');
      expect(await binder.workflowOwnedWorktreeTaskId(task), 'wf-72461246f28aea5c-map-0');
    });

    group('inline workflow checkout git config policy', () {
      late Directory tempDir;
      late Project project;
      late File sentinel;

      setUp(() async {
        tempDir = Directory.systemTemp.createTempSync('binder_nosystem_');
        final repoPath = p.join(tempDir.path, 'repo');
        Directory(repoPath).createSync(recursive: true);
        sentinel = File(p.join(tempDir.path, 'sentinel.txt'));

        Future<void> git(List<String> args) async {
          final result = await Process.run('git', args, workingDirectory: repoPath);
          expect(result.exitCode, 0, reason: '${args.join(' ')}: ${result.stderr}');
        }

        await git(['init', '-b', 'main']);
        await git(['config', 'user.name', 'Test']);
        await git(['config', 'user.email', 'test@example.com']);
        File(p.join(repoPath, 'README.md')).writeAsStringSync('#');
        await git(['add', '.']);
        await git(['commit', '-m', 'initial', '--no-gpg-sign']);
        await git(['branch', 'feature']);

        // post-checkout dumps what the git child observed; "unset" when the
        // spawn left system git config in band.
        final hookPath = p.join(repoPath, '.git', 'hooks', 'post-checkout');
        File(hookPath)
            .writeAsStringSync('#!/bin/sh\nprintf "%s" "\${GIT_CONFIG_NOSYSTEM:-unset}" > "${sentinel.path}"\n');
        await Process.run('chmod', ['+x', hookPath]);

        project = Project(
          id: 'proj-a',
          name: 'Project A',
          remoteUrl: '',
          localPath: repoPath,
          defaultBranch: 'main',
          status: ProjectStatus.ready,
          createdAt: DateTime.now(),
        );
      });

      tearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      test('workflow-orchestrated checkout neutralizes system git config', () async {
        final task = _workflowTask(workflowRunId: 'run-1', git: const {'worktree': 'inline'});

        expect(await _binder().ensureInlineWorkflowBranchCheckedOut(task, project, 'feature'), isTrue);

        expect(sentinel.readAsStringSync(), '1');
      });

      test('non-workflow checkout leaves system git config in band', () async {
        final task = Task(
          id: 'task-plain',
          title: 'Plain task',
          description: 'Plain task',
          createdAt: DateTime.parse('2026-05-05T12:00:00Z'),
        );

        expect(await _binder().ensureInlineWorkflowBranchCheckedOut(task, project, 'feature'), isTrue);

        expect(sentinel.readAsStringSync(), 'unset');
      });
    });

    group('a hydrated binding', () {
      const runId = '3a711b3b-9bda-4523-8829-826b0019f205';
      const taskId = 'wf-72461246f28aea5c';
      const integration = 'dartclaw/workflow/3a711b3b9bda45238829826b0019f205';
      late Directory tempDir;
      late String repo;
      late InMemoryWorkflowRunRepository runs;
      late WorkflowWorktreeBinder binder;

      String git(List<String> args, {String? inDirectory}) {
        final result = Process.runSync('git', args, workingDirectory: inDirectory ?? repo);
        if (result.exitCode != 0) fail('git ${args.join(' ')}: ${result.stderr}');
        return (result.stdout as String).trim();
      }

      setUp(() async {
        tempDir = Directory.systemTemp.createTempSync('binder_recreate_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        repo = p.join(tempDir.path, 'repo');
        Directory(repo).createSync();
        git(['init', '-b', 'main']);
        git(['config', 'user.name', 'Test']);
        git(['config', 'user.email', 'test@example.com']);
        git(['commit', '--allow-empty', '--no-gpg-sign', '-m', 'initial']);
        git(['branch', integration]);
        runs = InMemoryWorkflowRunRepository();
        final now = DateTime.now();
        await runs.insert(
          WorkflowRun(
            id: runId,
            definitionName: 'shared',
            status: WorkflowRunStatus.running,
            startedAt: now,
            updatedAt: now,
          ),
        );
        binder = _binder(
          worktreeManager: WorktreeManager(dataDir: tempDir.path, projectDir: repo),
          runs: runs,
        );
      });

      /// Hydrates the shared worktree on a branch one commit ahead of `main`, as a finished step left it.
      WorkflowWorktreeBinding hydrated({String branch = 'dartclaw/task-$taskId'}) {
        final path = p.join(tempDir.path, 'worktrees', taskId);
        git(['worktree', 'add', '-B', branch, path, 'main']);
        git(['commit', '--allow-empty', '--no-gpg-sign', '-m', 'step'], inDirectory: path);
        final binding = WorkflowWorktreeBinding(key: runId, path: path, branch: branch, workflowRunId: runId);
        binder.hydrate(binding);
        return binding;
      }

      Future<WorktreeInfo> resolve({String baseRef = 'main'}) => binder.resolveWorkflowSharedWorktree(
        _workflowTask(workflowRunId: runId, git: const {'worktree': 'shared'}),
        workflowWorktreeKey: runId,
        workflowWorktreeTaskId: taskId,
        project: null,
        createBranch: false,
        baseRef: baseRef,
      );

      test('whose directory is gone is created again on the branch it records', () async {
        final binding = hydrated();
        final tip = git(['rev-parse', binding.branch]);
        git(['worktree', 'remove', binding.path]);

        final info = await resolve();

        expect((info.path, info.branch), (binding.path, binding.branch));
        expect(git(['symbolic-ref', '--short', 'HEAD'], inDirectory: info.path), binding.branch);
        expect(git(['rev-parse', 'HEAD'], inDirectory: info.path), tip);
        expect((await runs.getWorktreeBindings(runId)).single.branch, binding.branch);
        expect(await resolve(), same(info));
      });

      test('being created again keeps a later request waiting until its files are there', () async {
        final binding = hydrated();
        git(['worktree', 'remove', binding.path]);
        final manager = _PausingWorktreeManager(dataDir: tempDir.path, projectDir: repo, path: binding.path);
        binder = _binder(worktreeManager: manager, runs: runs)..hydrate(binding);

        final first = resolve();
        await manager.directoryMade.future;
        var restored = false;
        final second = binder.restore(binding, project: null, baseRef: 'main').whenComplete(() => restored = true);
        await pumpEventQueue();
        expect(restored, isFalse);

        manager.finish.complete();
        expect(await second, (await first).path);
        expect(manager.creations, 1);
      });

      test('whose directory and branch are gone starts from the base ref again', () async {
        final binding = hydrated();
        git(['worktree', 'remove', binding.path]);
        git(['branch', '-D', binding.branch]);

        final info = await resolve();

        expect(git(['rev-parse', 'HEAD'], inDirectory: info.path), git(['rev-parse', 'main']));
        expect(git(['symbolic-ref', '--short', 'HEAD'], inDirectory: info.path), info.branch);
      });

      test('whose directory was tampered with is left for host Git to refuse', () async {
        final binding = hydrated();
        final gitFile = File(p.join(binding.path, '.git'))..writeAsStringSync('gitdir: /tmp/elsewhere\n');

        final info = await resolve();

        expect(info.path, binding.path);
        expect(gitFile.readAsStringSync(), 'gitdir: /tmp/elsewhere\n');
        await expectLater(
          runHostWorktreeGit(['status'], projectDir: repo, worktreePath: info.path),
          throwsA(isA<TamperedWorktreeException>()),
        );
      });

      test('replaced by a symbolic link is left for host Git to refuse', () async {
        final binding = hydrated();
        git(['worktree', 'remove', binding.path]);
        Link(binding.path).createSync(p.join(tempDir.path, 'nowhere'));

        final info = await resolve();

        expect(Link(info.path).targetSync(), p.join(tempDir.path, 'nowhere'));
        await expectLater(
          runHostWorktreeGit(['status'], projectDir: repo, worktreePath: info.path),
          throwsA(isA<TamperedWorktreeException>()),
        );
      });

      test('does not move an integration branch that is checked out elsewhere to another branch', () async {
        final binding = hydrated(branch: integration);
        git(['worktree', 'remove', binding.path]);
        git(['switch', integration]);

        await expectLater(
          resolve(baseRef: integration),
          throwsA(isA<WorktreeException>().having((e) => e.gitStderr, 'gitStderr', contains(integration))),
        );
      });
    });

    test('failed worktree creation does not leak an unhandled waiter error', () async {
      final unhandledErrors = <Object>[];
      await runZonedGuarded<Future<void>>(() async {
        final binder = _binder(worktreeManager: _ThrowingWorktreeManager());
        final task = _workflowTask(
          workflowRunId: '3a711b3b-9bda-4523-8829-826b0019f205',
          git: const {'worktree': 'per-map-item'},
          mapIterationIndex: 7,
        );

        await expectLater(
          () => binder.resolveWorkflowSharedWorktree(
            task,
            workflowWorktreeKey: '3a711b3b-9bda-4523-8829-826b0019f205:map:7',
            workflowWorktreeTaskId: 'wf-72461246f28aea5c-map-7',
            project: null,
            createBranch: true,
            baseRef: 'dartclaw/workflow/3a711b3b9bda45238829826b0019f205/integration',
          ),
          throwsA(isA<WorktreeException>()),
        );
        await Future<void>.delayed(Duration.zero);
      }, (error, _) => unhandledErrors.add(error));

      expect(unhandledErrors, isEmpty);
    });
  });
}

WorkflowWorktreeBinder _binder({WorktreeManager? worktreeManager, WorkflowRunRepository? runs}) =>
    WorkflowWorktreeBinder(
      worktreeManager: worktreeManager,
      workflowRunRepository: runs,
      failTask: (_, {required errorSummary, required kind, required retryable}) async {},
    );

/// Stops where `git worktree add` has made the directory and not yet filled it.
final class _PausingWorktreeManager extends WorktreeManager {
  final String path;
  final directoryMade = Completer<void>();
  final finish = Completer<void>();
  int creations = 0;

  new({required super.dataDir, required super.projectDir, required this.path});

  @override
  Future<WorktreeInfo> create(
    String taskId, {
    String? baseRef,
    Project? project,
    bool createBranch = true,
    bool ownBranchWhenHeld = true,
    Map<String, dynamic>? existingWorktreeJson,
  }) async {
    creations++;
    Directory(path).createSync(recursive: true);
    directoryMade.complete();
    await finish.future;
    return WorktreeInfo(path: path, branch: baseRef!, createdAt: DateTime.now());
  }
}

final class _ThrowingWorktreeManager extends WorktreeManager {
  new() : super(dataDir: '/tmp', projectDir: '/tmp');

  @override
  Future<WorktreeInfo> create(
    String taskId, {
    String? baseRef,
    Project? project,
    bool createBranch = true,
    bool ownBranchWhenHeld = true,
    Map<String, dynamic>? existingWorktreeJson,
  }) async {
    throw WorktreeException('Failed to create worktree at /tmp/$taskId', gitStderr: 'fatal: invalid reference');
  }
}

Task _workflowTask({required String workflowRunId, required Map<String, dynamic> git, int? mapIterationIndex}) => Task(
  id: 'task-1',
  title: 'Workflow task',
  description: 'Workflow task',
  createdAt: DateTime.parse('2026-05-05T12:00:00Z'),
  workflowStepExecution: WorkflowStepExecution(
    taskId: 'task-1',
    agentExecutionId: 'ae-task-1',
    workflowRunId: workflowRunId,
    stepIndex: 0,
    stepId: 'implement',
    stepType: 'coding',
    gitJson: jsonEncode(git),
    mapIterationIndex: mapIterationIndex,
  ),
);
