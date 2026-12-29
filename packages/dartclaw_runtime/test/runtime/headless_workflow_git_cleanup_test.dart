import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show TaskService, restoreCheckoutBeforeWorkflowBranchDeletion;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowDefinition, WorkflowStep, WorkflowTaskType, WorkflowVariable;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'headless_runtime_test_support.dart';

void main() {
  late Directory tempDir;
  late HeadlessRuntimeFixture fixture;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_headless_git_cleanup_test_');
    fixture = HeadlessRuntimeFixture(tempDir);
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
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
}
