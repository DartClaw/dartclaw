import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_runtime/src/runtime/service_wiring.dart'
    show publishWorkflowBranchWithProjectAuth, workflowPublishNotes;
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowPullRequest,
        WorkflowPullRequestHandoff,
        WorkflowRun,
        readPullRequestHandoff;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _FakeRemotePushService extends RemotePushService {
  final PushResult result;
  int callCount = 0;

  new(this.result);

  @override
  Future<PushResult> push({
    required Project project,
    required String branch,
    String? sourceRevision,
    String? expectedDestination,
  }) async {
    callCount++;
    return result;
  }
}

class _FakePrCreator extends PrCreator {
  final PrCreationResult result;
  final List<({Project project, Task task, String branch, String? notes, WorkflowPullRequest? pullRequest})> calls = [];

  new(this.result);

  @override
  Future<PrCreationResult> create({
    required Project project,
    required Task task,
    required String branch,
    String? notes,
    WorkflowPullRequest? pullRequest,
  }) async {
    calls.add((project: project, task: task, branch: branch, notes: notes, pullRequest: pullRequest));
    return result;
  }
}

void main() {
  late EventBus eventBus;
  late TaskService taskService;
  late Directory tempDir;
  late String projectPath;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('service_wiring_workflow_publish_test_');
    projectPath = p.join(tempDir.path, 'project');
    await _initProjectRepo(projectPath, workflowBranch: 'dartclaw/workflow/run123');
    eventBus = EventBus();
    taskService = TaskService(InMemoryTaskRepository(), eventBus: eventBus);
  });

  tearDown(() async {
    await eventBus.dispose();
    await taskService.dispose();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Project makeProject({PrConfig pr = const PrConfig.defaults()}) => Project(
    id: 'workflow-testing',
    name: 'workflow-testing',
    remoteUrl: 'git@github.com:acme/workflow-testing.git',
    localPath: projectPath,
    defaultBranch: 'main',
    credentialsRef: 'github-main',
    status: ProjectStatus.ready,
    pr: pr,
    createdAt: DateTime.parse('2026-04-15T10:00:00Z'),
  );

  Future<void> putWorkflowTask(String id, String runId, DateTime createdAt) {
    return taskService.create(
      id: id,
      title: 'Workflow task $id',
      description: 'Publish something.',
      configJson: const {'needsWorktree': true},
      workflowRunId: runId,
      autoStart: false,
      now: createdAt,
    );
  }

  group('workflowPublishNotes', () {
    WorkflowRun makeRun({Map<String, dynamic>? data}) => WorkflowRun(
      id: 'run-123',
      definitionName: 'wf',
      status: WorkflowRunStatus.completed,
      startedAt: DateTime.parse('2026-04-15T10:00:00Z'),
      updatedAt: DateTime.parse('2026-04-15T10:05:00Z'),
      contextJson: data == null ? const {} : {'data': data},
    );

    test('surfaces the controller-level blocked reason', () {
      final notes = workflowPublishNotes(
        makeRun(
          data: {
            'step.story-pipeline.outcome': 'blocked',
            'step.story-pipeline.outcome.reason': "Foreach step 'story-pipeline': 1 item(s) blocked (recoverable): S03",
          },
        ),
      );
      expect(notes, contains('S03'));
      expect(notes, contains('story-pipeline'));
    });

    test('scrubs terminal escapes from a persisted blocked reason', () {
      // Reasons persisted before the engine-side sanitizer existed can carry
      // raw escapes; the publish boundary must hold on its own.
      final notes = workflowPublishNotes(
        makeRun(
          data: {
            'step.story-pipeline.outcome': 'blocked',
            'step.story-pipeline.outcome.reason': 'blocked on \x1b[2JS03',
          },
        ),
      );
      expect(notes, contains('S03'));
      expect(notes, isNot(contains('\x1b')));
      expect(notes, isNot(contains('[2J')));
    });

    test('returns null when no step ended blocked', () {
      expect(workflowPublishNotes(makeRun(data: {'step.story-pipeline.outcome': 'succeeded'})), isNull);
    });

    test('returns null for a null run', () {
      expect(workflowPublishNotes(null), isNull);
    });
  });

  group('publishWorkflowBranchWithProjectAuth', () {
    Future<WorkflowGitPublishResult> publish({
      required ProjectService projectService,
      required RemotePushService remotePushService,
      required PrCreator prCreator,
      String? notes,
      WorkflowPullRequest? pullRequest,
    }) => publishWorkflowBranchWithProjectAuth(
      runId: 'run-123',
      projectId: 'workflow-testing',
      branch: 'dartclaw/workflow/run123',
      projectService: projectService,
      taskService: taskService,
      remotePushService: remotePushService,
      prCreator: prCreator,
      notes: notes,
      pullRequest: pullRequest,
    );

    test('successfully creates a PR and persists the PR URL on the latest workflow task', () async {
      await putWorkflowTask('task-1', 'run-123', DateTime.parse('2026-04-15T10:01:00Z'));
      await putWorkflowTask('task-2', 'run-123', DateTime.parse('2026-04-15T10:02:00Z'));

      final projectService = FakeProjectService(
        projects: [makeProject(pr: const PrConfig(strategy: PrStrategy.githubPr))],
        includeLocalProjectInGetAll: false,
        defaultProjectId: 'workflow-testing',
      );
      final pushService = _FakeRemotePushService(const PushSuccess());
      final prCreator = _FakePrCreator(const PrCreated('https://github.com/acme/workflow-testing/pull/42'));

      final result = await publish(
        projectService: projectService,
        remotePushService: pushService,
        prCreator: prCreator,
      );

      expect(result.status, WorkflowPublishStatus.success);
      expect(result.branch, 'dartclaw/workflow/run123');
      expect(result.prUrl, 'https://github.com/acme/workflow-testing/pull/42');
      expect(pushService.callCount, 1);
      expect(prCreator.calls, hasLength(1));
      expect(prCreator.calls.single.task.id, 'task-2');
      final artifacts = await taskService.listArtifacts('task-2');
      expect(artifacts, hasLength(2));
      final branchArtifact = artifacts.singleWhere((artifact) => artifact.kind == ArtifactKind.branch);
      final prArtifact = artifacts.singleWhere((artifact) => artifact.kind == ArtifactKind.pr);
      expect(branchArtifact.name, 'Workflow Branch');
      expect(branchArtifact.path, 'dartclaw/workflow/run123');
      expect(prArtifact.name, 'Workflow Pull Request');
      expect(prArtifact.path, 'https://github.com/acme/workflow-testing/pull/42');
      expect(await workflowPushedBranches(taskService, [await taskService.get('task-2') as Task]), {
        'dartclaw/workflow/run123',
      });
    });

    test('threads the step-authored pull request through to the PR creator', () async {
      await putWorkflowTask('task-1', 'run-123', DateTime.parse('2026-04-15T10:01:00Z'));
      final prCreator = _FakePrCreator(const PrCreated('https://github.com/acme/workflow-testing/pull/44'));
      const pullRequest = WorkflowPullRequest(title: 'Ship feature X', body: '## Ship summary\n\nPRD: -');

      await publish(
        projectService: FakeProjectService(
          projects: [makeProject(pr: const PrConfig(strategy: PrStrategy.githubPr))],
          includeLocalProjectInGetAll: false,
          defaultProjectId: 'workflow-testing',
        ),
        remotePushService: _FakeRemotePushService(const PushSuccess()),
        prCreator: prCreator,
        pullRequest: pullRequest,
      );

      expect(prCreator.calls.single.pullRequest, same(pullRequest));
    });

    for (final scenario in ['working tree changes', 'branch advances', 'branch advances before retry']) {
      test('refuses a stale handoff when the $scenario', () async {
        final prepared = await _git(projectPath, ['rev-parse', 'HEAD']);
        final headSha = (prepared.stdout as String).trim();
        final handoff = File(p.join(tempDir.path, 'pull-request.json'))
          ..writeAsStringSync(
            jsonEncode({
              'schemaVersion': '2',
              'base': 'main',
              'head': 'dartclaw/workflow/run123',
              'headSha': headSha,
              'title': 'Ship feature X',
              'body': '## Ship summary',
              'attachments': [],
            }),
          );
        final pushService = _FakeRemotePushService(const PushSuccess());
        final prCreator = _FakePrCreator(const PrCreationFailed(error: 'PR creation failed', details: 'Retry later'));

        Future<WorkflowGitPublishResult> publishHandoff() async => publish(
          projectService: FakeProjectService(
            projects: [makeProject(pr: const PrConfig(strategy: PrStrategy.githubPr))],
            includeLocalProjectInGetAll: false,
            defaultProjectId: 'workflow-testing',
          ),
          remotePushService: pushService,
          prCreator: prCreator,
          pullRequest: await readPullRequestHandoff(handoff.path),
        );

        final retry = scenario == 'branch advances before retry';
        if (retry) {
          final first = await publishHandoff();
          expect(first.error, contains('PR creation failed'));
        }
        File(p.join(projectPath, 'README.md')).writeAsStringSync('changed after ship\n');
        if (scenario != 'working tree changes') {
          await _expectGit(projectPath, ['commit', '-am', 'advance the branch']);
        }
        final headBeforePublish = await _git(projectPath, ['rev-parse', 'HEAD']);

        final result = await publishHandoff();

        expect(result.status, WorkflowPublishStatus.failed, reason: result.error);
        expect(result.error, contains('regenerate the pull-request handoff'));
        expect(pushService.callCount, retry ? 1 : 0);
        expect(prCreator.calls, hasLength(retry ? 1 : 0));
        expect((await _git(projectPath, ['rev-parse', 'HEAD'])).stdout, headBeforePublish.stdout);
      });
    }

    test('binds the handoff digest into the reviewed candidate and returns the PR warnings', () async {
      await putWorkflowTask('task-1', 'run-123', DateTime.parse('2026-04-15T10:01:00Z'));
      File(p.join(projectPath, '.envrc')).writeAsStringSync('fixture\n');
      await _expectGit(projectPath, ['add', '.envrc']);
      await _expectGit(projectPath, ['commit', '-m', 'prepare handoff']);
      final prepared = await _git(projectPath, ['rev-parse', 'HEAD']);
      final headSha = (prepared.stdout as String).trim();
      final pushService = _FakeRemotePushService(const PushSuccess());
      final prCreator = _FakePrCreator(
        const PrCreated(
          'https://github.com/acme/workflow-testing/pull/45',
          warnings: ['login.png was not uploaded: gh is not installed'],
        ),
      );
      Future<WorkflowGitPublishResult> publishHandoff(String digest, [String? approved]) =>
          publishWorkflowBranchWithProjectAuth(
            runId: 'run-123',
            projectId: 'workflow-testing',
            branch: 'dartclaw/workflow/run123',
            projectService: FakeProjectService(
              projects: [makeProject(pr: const PrConfig(strategy: PrStrategy.githubPr))],
              includeLocalProjectInGetAll: false,
              defaultProjectId: 'workflow-testing',
            ),
            taskService: taskService,
            remotePushService: pushService,
            prCreator: prCreator,
            approvedCandidate: approved,
            pullRequest: WorkflowPullRequest(
              title: 'Ship feature X',
              body: '## Ship summary',
              handoff: WorkflowPullRequestHandoff(
                directory: tempDir.path,
                base: 'main',
                head: 'dartclaw/workflow/run123',
                headSha: headSha,
                attachments: const [],
                digest: digest,
              ),
            ),
          );

      final held = await publishHandoff('handoff-a');
      expect(held.status, WorkflowPublishStatus.held, reason: held.error);
      final changed = await publishHandoff('handoff-b', held.heldCandidate);
      expect(changed.status, WorkflowPublishStatus.held, reason: changed.error);
      expect(changed.heldCandidate, isNot(held.heldCandidate));
      expect(pushService.callCount, 0);

      final released = await publishHandoff('handoff-b', changed.heldCandidate);
      expect(released.status, WorkflowPublishStatus.success, reason: released.error);
      expect(released.warnings, ['login.png was not uploaded: gh is not installed']);
    });

    test('threads blocked-outcome notes through to the PR creator', () async {
      await putWorkflowTask('task-1', 'run-123', DateTime.parse('2026-04-15T10:01:00Z'));

      final projectService = FakeProjectService(
        projects: [makeProject(pr: const PrConfig(strategy: PrStrategy.githubPr))],
        includeLocalProjectInGetAll: false,
        defaultProjectId: 'workflow-testing',
      );
      final pushService = _FakeRemotePushService(const PushSuccess());
      final prCreator = _FakePrCreator(const PrCreated('https://github.com/acme/workflow-testing/pull/43'));

      final result = await publish(
        projectService: projectService,
        remotePushService: pushService,
        prCreator: prCreator,
        notes: "Foreach step 'story-pipeline': 1 item(s) blocked (recoverable): S03",
      );

      expect(result.status, WorkflowPublishStatus.success);
      expect(prCreator.calls.single.notes, contains('S03'));
    });

    test('commits pending workflow branch changes before remote push', () async {
      await putWorkflowTask('task-1', 'run-123', DateTime.parse('2026-04-15T10:01:00Z'));
      File(p.join(projectPath, 'notes', 'summary.md'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('ready\n');

      final projectService = FakeProjectService(
        projects: [makeProject(pr: const PrConfig(strategy: PrStrategy.githubPr))],
        includeLocalProjectInGetAll: false,
        defaultProjectId: 'workflow-testing',
      );
      final pushService = _FakeRemotePushService(const PushSuccess());
      final prCreator = _FakePrCreator(const PrCreated('https://github.com/acme/workflow-testing/pull/42'));

      final result = await publish(
        projectService: projectService,
        remotePushService: pushService,
        prCreator: prCreator,
      );

      expect(result.status, WorkflowPublishStatus.success);
      expect(pushService.callCount, 1);
      final status = await _git(projectPath, ['status', '--porcelain', '--untracked-files=all']);
      expect((status.stdout as String).trim(), isEmpty);
      final log = await _git(projectPath, ['log', '--format=%s', '-1']);
      expect((log.stdout as String).trim(), 'workflow: prepare publish');
      final tree = await _git(projectPath, ['ls-tree', '-r', '--name-only', 'dartclaw/workflow/run123']);
      expect((tree.stdout as String).split('\n'), contains('notes/summary.md'));
    });

    test('push auth failure returns failed status and does not create publish artifacts', () async {
      await putWorkflowTask('task-1', 'run-123', DateTime.parse('2026-04-15T10:01:00Z'));

      final projectService = FakeProjectService(
        projects: [makeProject(pr: const PrConfig(strategy: PrStrategy.githubPr))],
        includeLocalProjectInGetAll: false,
        defaultProjectId: 'workflow-testing',
      );
      final pushService = _FakeRemotePushService(const PushAuthFailure('Authentication denied.'));
      final prCreator = _FakePrCreator(const PrCreated('https://github.com/acme/workflow-testing/pull/42'));

      final result = await publish(
        projectService: projectService,
        remotePushService: pushService,
        prCreator: prCreator,
      );

      expect(result.status, WorkflowPublishStatus.failed);
      expect(result.error, 'Authentication failed: Authentication denied.');
      expect(prCreator.calls, isEmpty);
      expect(await taskService.listArtifacts('task-1'), isEmpty);
    });

    test('PR creation failure returns failed status and persists only the branch artifact', () async {
      await putWorkflowTask('task-1', 'run-123', DateTime.parse('2026-04-15T10:01:00Z'));

      final projectService = FakeProjectService(
        projects: [makeProject(pr: const PrConfig(strategy: PrStrategy.githubPr))],
        includeLocalProjectInGetAll: false,
        defaultProjectId: 'workflow-testing',
      );
      final pushService = _FakeRemotePushService(const PushSuccess());
      final prCreator = _FakePrCreator(
        const PrCreationFailed(
          error: 'GitHub PR creation failed (HTTP 422)',
          details: 'A pull request already exists for this branch.',
        ),
      );

      final result = await publish(
        projectService: projectService,
        remotePushService: pushService,
        prCreator: prCreator,
      );

      expect(result.status, WorkflowPublishStatus.failed);
      expect(result.prUrl, isEmpty);
      expect(result.error, contains('GitHub PR creation failed (HTTP 422)'));
      final artifacts = await taskService.listArtifacts('task-1');
      expect(artifacts, hasLength(1));
      expect(artifacts.single.kind, ArtifactKind.branch);
      expect(artifacts.single.path, 'dartclaw/workflow/run123');
    });
  });
}

Future<void> _initProjectRepo(String path, {required String workflowBranch}) async {
  Directory(path).createSync(recursive: true);
  await _expectGit(path, ['init', '-b', 'main']);
  await _expectGit(path, ['config', 'user.name', 'Workflow Test']);
  await _expectGit(path, ['config', 'user.email', 'workflow@test.local']);
  await _expectGit(path, ['remote', 'add', 'origin', 'git@github.com:acme/workflow-testing.git']);
  File(p.join(path, 'README.md')).writeAsStringSync('base\n');
  await _expectGit(path, ['add', 'README.md']);
  await _expectGit(path, ['commit', '-m', 'initial']);
  await _expectGit(path, ['checkout', '-b', workflowBranch]);
}

Future<ProcessResult> _git(String workingDirectory, List<String> args) {
  return Process.run('git', args, workingDirectory: workingDirectory);
}

Future<void> _expectGit(String workingDirectory, List<String> args) async {
  final result = await _git(workingDirectory, args);
  if (result.exitCode != 0) {
    fail('git ${args.join(' ')} failed: ${result.stderr}');
  }
}
