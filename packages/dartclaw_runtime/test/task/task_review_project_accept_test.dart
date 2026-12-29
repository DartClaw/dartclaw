import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:test/test.dart';

import '../helpers/factories.dart';
import 'host_worktree_tamper_fixture.dart';
import 'task_executor_test_support.dart' show fakeProjectServiceFor;
import 'task_review_test_support.dart';

void main() {
  late TaskService tasks;
  late EventBus eventBus;

  setUp(() async {
    eventBus = EventBus();
    tasks = TaskService(InMemoryTaskRepository(), eventBus: eventBus);
  });

  tearDown(() async {
    await eventBus.dispose();
    await tasks.dispose();
  });

  group('project-backed accept', () {
    test('push + PR created → task accepted, PR URL artifact stored', () async {
      final tempDir = await Directory.systemTemp.createTemp('dartclaw_proj_review_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final fixture = await putProjectTaskInReview(tasks, 'task-proj');

      final projectService = fakeProjectServiceFor(
        makeProject(
          id: 'my-app',
          localPath: fixture.projectDir,
          pr: const PrConfig(strategy: PrStrategy.githubPr),
        ),
      );
      final pushService = FakeRemotePushService(result: const PushSuccess());
      final prCreator = FakePrCreator(result: const PrCreated('https://github.com/u/r/pull/42'));
      final worktreeManager = RecordingWorktreeManager();
      final service = TaskReviewService(
        tasks: tasks,
        remotePushService: pushService,
        prCreator: prCreator,
        projectService: projectService,
        worktreeManager: worktreeManager,
        dataDir: tempDir.path,
      );

      final result = await service.review('task-proj', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, const TypeMatcher<ReviewSuccess>());
      expect((await tasks.get('task-proj'))!.status, TaskStatus.accepted);
      final artifacts = await tasks.listArtifacts('task-proj');
      expect(artifacts, isNotEmpty);
      final prArtifact = artifacts.firstWhere((a) => a.kind == ArtifactKind.pr);
      expect(prArtifact.name, 'Pull Request');
      expect(prArtifact.path, 'https://github.com/u/r/pull/42');
      expect(worktreeManager.cleanedTaskIds, contains('task-proj'));
      expect(worktreeManager.forceDeleteBranches, [false]);
      expect(worktreeManager.cleanedProjectIds, contains('my-app'));
    });

    test('accept opens the PR against the project default branch', () async {
      final tempDir = await Directory.systemTemp.createTemp('dartclaw_proj_review_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final fixture = await putProjectTaskInReview(tasks, 'task-proj-base');
      await HostWorktreeTamperFixture.git(fixture.projectDir, ['update-ref', 'refs/remotes/origin/trunk', 'main']);

      final projectService = fakeProjectServiceFor(
        makeProject(
          id: 'my-app',
          localPath: fixture.projectDir,
          defaultBranch: 'trunk',
          pr: const PrConfig(strategy: PrStrategy.githubPr),
        ),
      );
      final prCreator = FakePrCreator(result: const PrCreated('https://github.com/u/r/pull/42'));
      final service = TaskReviewService(
        tasks: tasks,
        remotePushService: FakeRemotePushService(result: const PushSuccess()),
        prCreator: prCreator,
        projectService: projectService,
        worktreeManager: RecordingWorktreeManager(),
        dataDir: tempDir.path,
      );

      final result = await service.review('task-proj-base', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, isA<ReviewSuccess>());
      expect(prCreator.calls.single.base, 'trunk');
    });

    test('branch-only strategy → task accepted, branch name artifact stored', () async {
      final tempDir = await Directory.systemTemp.createTemp('dartclaw_proj_review_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final fixture = await putProjectTaskInReview(tasks, 'task-branch');

      final projectService = fakeProjectServiceFor(
        makeProject(
          id: 'my-app',
          localPath: fixture.projectDir,
          pr: const PrConfig(strategy: PrStrategy.branchOnly),
        ),
      );
      final pushService = FakeRemotePushService(result: const PushSuccess());
      final service = TaskReviewService(
        tasks: tasks,
        remotePushService: pushService,
        projectService: projectService,
        dataDir: tempDir.path,
      );

      final result = await service.review('task-branch', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, const TypeMatcher<ReviewSuccess>());
      final artifacts = await tasks.listArtifacts('task-branch');
      final branchArtifact = artifacts.firstWhere((a) => a.kind == ArtifactKind.pr);
      expect(branchArtifact.name, 'Branch');
      expect(branchArtifact.path, 'dartclaw/task-task-branch');
    });

    test('project-backed accept commits dirty worktree changes before push', () async {
      final tempDir = await Directory.systemTemp.createTemp('dartclaw_proj_review_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final fixture = await putProjectTaskInReview(tasks, 'task-dirty');
      fixture.write('notes/spec-publish.md');

      final projectService = fakeProjectServiceFor(
        makeProject(
          id: 'my-app',
          localPath: fixture.projectDir,
          pr: const PrConfig(strategy: PrStrategy.branchOnly),
        ),
      );
      final pushService = FakeRemotePushService(result: const PushSuccess());
      final calls = <({List<String> arguments, bool noSystemConfig})>[];
      Future<ProcessResult> recordingGit(
        List<String> arguments, {
        String? workingDirectory,
        ProcessEnvironmentPlan plan = const EmptyProcessEnvironmentPlan(),
        bool noSystemConfig = true,
      }) {
        calls.add((arguments: arguments, noSystemConfig: noSystemConfig));
        return runGit(arguments, workingDirectory: workingDirectory, plan: plan, noSystemConfig: noSystemConfig);
      }

      final service = TaskReviewService(
        tasks: tasks,
        remotePushService: pushService,
        projectService: projectService,
        dataDir: tempDir.path,
        processRunner: recordingGit,
      );

      final result = await service.review('task-dirty', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, const TypeMatcher<ReviewSuccess>());
      expect(pushService.callCount, 1);
      final commit = calls.singleWhere((call) => call.arguments.contains('commit'));
      expect(
        commit.arguments,
        containsAll([
          'core.hooksPath=/dev/null',
          '--git-dir=${fixture.adminDir}',
          '--work-tree=${fixture.worktreePath}',
        ]),
      );
      expect(commit.noSystemConfig, isTrue);
      final committed = await HostWorktreeTamperFixture.git(fixture.worktreePath, [
        'show',
        'HEAD:notes/spec-publish.md',
      ]);
      expect(committed.stdout, 'changed\n');
    });

    test('PR creation failure keeps task in review and preserves the worktree', () async {
      final tempDir = await Directory.systemTemp.createTemp('dartclaw_proj_review_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final fixture = await putProjectTaskInReview(tasks, 'task-pr-failure');

      final projectService = fakeProjectServiceFor(
        makeProject(
          id: 'my-app',
          localPath: fixture.projectDir,
          pr: const PrConfig(strategy: PrStrategy.githubPr),
        ),
      );
      final pushService = FakeRemotePushService(result: const PushSuccess());
      final prCreator = FakePrCreator(
        result: const PrCreationFailed(
          error: 'GitHub PR creation failed (HTTP 422)',
          details: 'A pull request already exists for this branch.',
        ),
      );
      final worktreeManager = RecordingWorktreeManager();
      final service = TaskReviewService(
        tasks: tasks,
        remotePushService: pushService,
        prCreator: prCreator,
        projectService: projectService,
        worktreeManager: worktreeManager,
        dataDir: tempDir.path,
      );

      final result = await service.review('task-pr-failure', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, isA<ReviewActionFailed>());
      expect((await tasks.get('task-pr-failure'))!.status, TaskStatus.review);
      expect(worktreeManager.cleanedTaskIds, isEmpty);
      final artifacts = await tasks.listArtifacts('task-pr-failure');
      final prArtifact = artifacts.firstWhere((a) => a.kind == ArtifactKind.pr);
      expect(prArtifact.name, 'PR Creation Error');
    });

    test('push auth failure → task stays in review, error artifact stored', () async {
      final tempDir = await Directory.systemTemp.createTemp('dartclaw_proj_review_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final fixture = await putProjectTaskInReview(tasks, 'task-auth');

      final projectService = fakeProjectServiceFor(makeProject(id: 'my-app', localPath: fixture.projectDir));
      final pushService = FakeRemotePushService(
        result: const PushAuthFailure('Authentication denied. Check credentials.'),
      );
      final worktreeManager = RecordingWorktreeManager();
      final service = TaskReviewService(
        tasks: tasks,
        remotePushService: pushService,
        projectService: projectService,
        worktreeManager: worktreeManager,
        dataDir: tempDir.path,
      );

      final result = await service.review('task-auth', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, const TypeMatcher<ReviewActionFailed>());
      expect((await tasks.get('task-auth'))!.status, TaskStatus.review);
      // Worktree preserved on failure.
      expect(worktreeManager.cleanedTaskIds, isEmpty);
      final artifacts = await tasks.listArtifacts('task-auth');
      expect(artifacts.any((a) => a.kind == ArtifactKind.data && a.name == 'Push Error'), isTrue);
    });

    test('push rejected → task stays in review, error artifact stored', () async {
      final tempDir = await Directory.systemTemp.createTemp('dartclaw_proj_review_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final fixture = await putProjectTaskInReview(tasks, 'task-reject');

      final projectService = fakeProjectServiceFor(makeProject(id: 'my-app', localPath: fixture.projectDir));
      final pushService = FakeRemotePushService(result: const PushRejected('non-fast-forward update rejected'));
      final service = TaskReviewService(
        tasks: tasks,
        remotePushService: pushService,
        projectService: projectService,
        dataDir: tempDir.path,
      );

      final result = await service.review('task-reject', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, const TypeMatcher<ReviewActionFailed>());
      expect((await tasks.get('task-reject'))!.status, TaskStatus.review);
    });

    test('project-backed reject cleans up using the project clone context', () async {
      final fixture = await putProjectTaskInReview(tasks, 'task-reject-cleanup');

      final worktreeManager = RecordingWorktreeManager();
      final service = TaskReviewService(
        tasks: tasks,

        projectService: fakeProjectServiceFor(makeProject(id: 'my-app', localPath: fixture.projectDir)),
        worktreeManager: worktreeManager,
      );

      final result = await service.review(
        'task-reject-cleanup',
        'reject',
        trigger: 'user',
        resolver: webReviewResolver,
      );

      expect(result, const TypeMatcher<ReviewSuccess>());
      expect((await tasks.get('task-reject-cleanup'))!.status, TaskStatus.rejected);
      expect(worktreeManager.cleanedTaskIds, contains('task-reject-cleanup'));
      expect(worktreeManager.forceDeleteBranches, [false]);
      expect(worktreeManager.cleanedProjectIds, contains('my-app'));
    });

    test('_local task accept → existing merge flow (regression)', () async {
      await tasks.create(
        id: 'task-local',
        title: 'Local task',
        description: 'Fix locally.',
        configJson: const {'needsWorktree': true},
        autoStart: true,
        now: DateTime.parse('2026-03-13T10:00:00Z'),
      );
      await tasks.updateFields('task-local', projectId: '_local');
      await tasks.transition('task-local', TaskStatus.running, now: DateTime.parse('2026-03-13T10:05:00Z'));
      await tasks.transition('task-local', TaskStatus.review, now: DateTime.parse('2026-03-13T10:10:00Z'));
      await tasks.updateFields(
        'task-local',
        worktreeJson: const {
          'path': '/tmp/worktree-local',
          'branch': 'dartclaw/task-task-local',
          'createdAt': '2026-03-13T10:00:00.000Z',
        },
      );

      final mergeExecutor = RecordingMergeExecutor(
        result: const MergeSuccess(commitSha: 'abc123', commitMessage: 'task(task-local): Local task'),
      );
      final worktreeManager = RecordingWorktreeManager();
      final service = TaskReviewService(tasks: tasks, mergeExecutor: mergeExecutor, worktreeManager: worktreeManager);

      final result = await service.review('task-local', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, const TypeMatcher<ReviewSuccess>());
      expect(mergeExecutor.callCount, 1);
      expect(worktreeManager.cleanedTaskIds, contains('task-local'));
    });

    test('task without worktreeJson → no push, no merge', () async {
      await tasks.create(
        id: 'task-no-wt',
        title: 'Task without worktree',
        description: 'Research something.',
        autoStart: true,
        now: DateTime.parse('2026-03-13T10:00:00Z'),
      );
      await tasks.updateFields('task-no-wt', projectId: 'my-app');
      await tasks.transition('task-no-wt', TaskStatus.running, now: DateTime.parse('2026-03-13T10:05:00Z'));
      await tasks.transition('task-no-wt', TaskStatus.review, now: DateTime.parse('2026-03-13T10:10:00Z'));

      final pushService = FakeRemotePushService(result: const PushSuccess());
      final service = TaskReviewService(
        tasks: tasks,

        remotePushService: pushService,
        projectService: fakeProjectServiceFor(makeProject(id: 'my-app')),
      );

      final result = await service.review('task-no-wt', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, const TypeMatcher<ReviewSuccess>());
      expect(pushService.callCount, 0);
    });

    test('push infrastructure unavailable → ReviewActionFailed', () async {
      await putProjectTaskInReview(tasks, 'task-no-push');

      final service = TaskReviewService(
        tasks: tasks,

        // No remotePushService or projectService
      );

      final result = await service.review('task-no-push', 'accept', trigger: 'user', resolver: webReviewResolver);

      expect(result, const TypeMatcher<ReviewActionFailed>());
      expect((result as ReviewActionFailed).message, contains('not available'));
      expect((await tasks.get('task-no-push'))!.status, TaskStatus.review);
    });
  });
}
