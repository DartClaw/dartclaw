// WorkflowExecutor `source: worktree.head` outputs: the commit the host reads from a settled step's checkout, and
// when it vouches for none.
@Tags(['component'])
library;

import 'dart:async';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Project, ProjectStatus, WorkflowRunStatus;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProjectService;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        GitStatus,
        OutputConfig,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowGitException,
        WorkflowGitPort,
        WorkflowGitPromotionSuccess,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowStep,
        WorkflowTurnAdapter,
        WorkflowVariable;
import 'package:dartclaw_workflow/testing.dart' show FakeGitGateway;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';

const _key = 'review.reviewed_revision';
const _projectDir = '/repos/my-project';
const _worktreeDir = '/worktrees/run-1';
const _review = WorkflowStep(
  id: 'plan-review',
  name: 'Review',
  prompts: ['Review'],
  outputs: {
    'summary': OutputConfig(),
    _key: OutputConfig(source: OutputConfig.sourceWorktreeHead),
  },
);

/// The Git reads of a [FakeGitGateway], with the checkout and project dir each was asked for.
final class _RecordingGit(final FakeGitGateway _git) implements WorkflowGitPort {
  final reads = <({String checkout, String projectDir})>[];
  String? headFailure;

  @override
  Future<String> revParse(String worktreePath, String ref, {required String projectDir}) {
    reads.add((checkout: worktreePath, projectDir: projectDir));
    if (headFailure case final failure?) throw WorkflowGitException(failure);
    return _git.revParse(worktreePath, ref, projectDir: projectDir);
  }

  @override
  Future<GitStatus> status(String worktreePath, {required String projectDir}) {
    reads.add((checkout: worktreePath, projectDir: projectDir));
    return _git.status(worktreePath, projectDir: projectDir);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final h = WorkflowExecutorHarness();
  late FakeGitGateway gateway;
  late _RecordingGit git;
  late String projectHead;
  late String worktreeHead;

  setUp(() async {
    await h.setUp();
    gateway = FakeGitGateway();
    git = _RecordingGit(gateway);
    projectHead = gateway.initWorktree(_projectDir, files: {'a.dart': 'project'});
    worktreeHead = gateway.initWorktree(_worktreeDir, branch: 'story', files: {'a.dart': 'worktree'});
  });
  tearDown(h.tearDown);

  /// Runs [steps] to the end, each settling with [claims] in its envelope and in [worktreePath] when it has one.
  Future<({Map<String, dynamic> outputs, List<String> warnings})> review({
    List<WorkflowStep> steps = const [_review],
    String? worktreePath = _worktreeDir,
    Map<String, String> claims = const {},
    WorkflowGitStrategy? strategy,
    WorkflowTurnAdapter? turnAdapter,
    String? project = '{{PROJECT}}',
    Future<void> Function(String stepId)? beforeSettling,
  }) async {
    final records = <LogRecord>[];
    final log = Logger.root.onRecord.listen(records.add);
    final tasks = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await beforeSettling?.call((await h.stepIdForTask(e.taskId))!);
      if (worktreePath != null) {
        await h.taskService.updateFields(e.taskId, worktreeJson: {'path': worktreePath, 'branch': 'story'});
      }
      await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', outputs: {'summary': 'ok', ...claims});
    });
    final definition = WorkflowDefinition(
      name: 'review',
      description: 'Review',
      project: project,
      gitStrategy: strategy,
      steps: steps,
      variables: const {'PROJECT': WorkflowVariable(required: false), 'BRANCH': WorkflowVariable(required: false)},
    );
    const variables = {'PROJECT': 'my-project', 'BRANCH': 'main'};
    final run = h.makeRun(definition).copyWith(variablesJson: variables);
    await h.repository.insert(run);
    final executor = h.makeExecutor(
      workflowGitPort: git,
      turnAdapter: turnAdapter,
      projectService: FakeProjectService(
        projects: [
          Project(
            id: 'my-project',
            name: 'My Project',
            remoteUrl: '',
            localPath: _projectDir,
            defaultBranch: 'main',
            status: ProjectStatus.ready,
            createdAt: DateTime.parse('2026-01-01T00:00:00Z'),
          ),
        ],
      ),
    );

    await executor.execute(run, definition, WorkflowContext(variables: variables));
    await tasks.cancel();
    await log.cancel();

    final ended = (await h.repository.getById(run.id))!;
    expect(ended.status, WorkflowRunStatus.completed, reason: ended.errorMessage);
    return (
      outputs: Map<String, dynamic>.from(ended.contextJson['data'] as Map),
      warnings: [
        for (final record in records)
          if (record.level >= Level.WARNING && record.message.contains(_key)) record.message,
      ],
    );
  }

  test('worktree.head records the clean checkout HEAD from Git, not the envelope', () async {
    final claimed = gateway.commitRef('elsewhere', {'a.dart': 'claimed'});

    final result = await review(claims: {_key: claimed});

    expect(result.outputs[_key], worktreeHead);
    expect(result.outputs['summary'], 'ok');
    expect(result.warnings, isEmpty);
    expect(git.reads, isNotEmpty);
    expect(git.reads, everyElement((checkout: _worktreeDir, projectDir: _projectDir)));
  });

  test('worktree.head of a step without a worktree reads the project checkout', () async {
    final result = await review(worktreePath: null);

    expect(result.outputs[_key], projectHead);
    expect(git.reads, everyElement((checkout: _projectDir, projectDir: _projectDir)));
  });

  for (final (name, change) in <(String, void Function())>[
    ('a modified tracked file', () => gateway.modifyTracked(_worktreeDir, 'a.dart', 'fix')),
    ('an untracked file', () => gateway.addUntracked(_worktreeDir, 'b.dart')),
  ]) {
    test('worktree.head is empty when the checkout holds $name', () async {
      change();

      final result = await review();

      expect(result.outputs, containsPair(_key, ''));
      expect(result.warnings, [allOf(contains("'plan-review'"), contains('uncommitted changes'))]);
    });
  }

  test('worktree.head replaces an earlier revision with empty when the later checkout is not committed', () async {
    const reReview = WorkflowStep(
      id: 're-review',
      name: 'Re-review',
      prompts: ['Review again'],
      outputs: {
        'first': OutputConfig(),
        _key: OutputConfig(source: OutputConfig.sourceWorktreeHead),
      },
    );
    Object? recordedFirst;

    final result = await review(
      steps: const [_review, reReview],
      claims: {'first': 'ok'},
      beforeSettling: (stepId) async {
        if (stepId != 're-review') return;
        recordedFirst = ((await h.repository.getById('run-1'))!.contextJson['data'] as Map)[_key];
        gateway.modifyTracked(_worktreeDir, 'a.dart', 'uncommitted fix');
      },
    );

    expect(recordedFirst, worktreeHead);
    expect(result.outputs, containsPair(_key, ''));
    expect(result.warnings, [contains("'re-review'")]);
  });

  test('worktree.head stays empty when the promotion after the step commits the pending changes', () async {
    gateway.modifyTracked(_worktreeDir, 'a.dart', 'fix');

    final result = await review(
      strategy: const WorkflowGitStrategy(
        integrationBranch: true,
        worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.perMapItem),
        promotion: 'merge',
        publish: false,
      ),
      turnAdapter: standardTurnAdapter(
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              await gateway.add(_worktreeDir, const [], projectDir: _projectDir, all: true);
              final commit = await gateway.commit(_worktreeDir, projectDir: _projectDir, message: 'sweep');
              return WorkflowGitPromotionSuccess(commitSha: commit.sha);
            },
      ),
    );

    expect(result.outputs['plan-review.promotion'], 'success');
    expect((await gateway.status(_worktreeDir, projectDir: _projectDir)).indexClean, isTrue);
    expect(result.outputs, containsPair(_key, ''));
  });

  test('worktree.head is empty when Git cannot read the checkout', () async {
    git.headFailure = 'Failed to resolve ref HEAD';

    final result = await review();

    expect(result.outputs, containsPair(_key, ''));
    expect(result.warnings, [allOf(contains("'plan-review'"), contains('Failed to resolve ref HEAD'))]);
  });

  test('worktree.head is empty when the step ran in no project checkout', () async {
    final result = await review(worktreePath: null, project: null);

    expect(result.outputs, containsPair(_key, ''));
    expect(result.warnings, [allOf(contains("'plan-review'"), contains('no checkout'))]);
    expect(git.reads, isEmpty);
  });

  test('worktree.head of an inline run writes no key and makes no Git call', () async {
    final result = await review(
      claims: {_key: 'claimed'},
      strategy: const WorkflowGitStrategy(worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.inline)),
    );

    expect(result.outputs, isNot(contains(_key)));
    expect(result.outputs['summary'], 'ok');
    expect(result.warnings, isEmpty);
    expect(git.reads, isEmpty);
  });
}
