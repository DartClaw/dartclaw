import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show DartclawRuntime;
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OutputConfig,
        OutputFormat,
        WorkflowDefinition,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowLoop,
        WorkflowRun,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowVariable;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'headless_runtime_test_support.dart';

/// Commits a change to `README.md`.
const _commit = "printf 'remediated\\n' > README.md && git commit --no-gpg-sign -q -a -m Remediate";

/// Runs whose steps share one worktree, started from the branch the user's checkout stands on.
void main() {
  late HeadlessRuntimeFixture fixture;
  late String checkout;
  late String bareRepo;
  late String base;
  late InMemoryWorkflowRunRepository workflowRuns;
  late InMemoryTaskRepository tasks;

  setUp(() {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_headless_shared_worktree_test_');
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    fixture = HeadlessRuntimeFixture(tempDir);
    checkout = fixture.seedGitRepo('invocation').path;
    bareRepo = p.join(fixture.reposDir.path, 'remote.git');
    runGitSync(fixture.reposDir.path, ['init', '--bare', '-b', 'main', bareRepo]);
    runGitSync(checkout, ['remote', 'add', 'origin', bareRepo]);
    runGitSync(checkout, ['push', '-u', 'origin', 'main']);
    base = git(checkout, ['rev-parse', 'main']);
    workflowRuns = InMemoryWorkflowRunRepository();
    tasks = InMemoryTaskRepository();
  });

  /// One standalone process in [checkout]; the run and task stores outlive it.
  Future<DartclawRuntime> process() => fixture.runtime(
    fixture.config(
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
    ),
    runtimeCwd: checkout,
    harnessFactory: harnessFactoryFor(() => DiscoveryHarness('story')),
    taskRepository: tasks,
    workflowRunRepository: workflowRuns,
  );

  WorkflowStep agent(String id) =>
      WorkflowStep(id: id, name: id, taskType: WorkflowTaskType.agent, prompts: const ['Go.']);
  WorkflowStep bash(String id, String script) =>
      WorkflowStep(id: id, name: id, taskType: WorkflowTaskType.bash, prompts: [script]);

  /// The Git strategy of the `code-review` starting point: a shared worktree and no integration branch.
  WorkflowDefinition definition(
    List<WorkflowStep> steps, {
    bool integrationBranch = false,
    bool publish = false,
    String? publishWhen,
    List<WorkflowLoop> loops = const [],
  }) => WorkflowDefinition(
    name: 'shared-worktree',
    description: 'Works in one shared worktree',
    variables: const {
      'PROJECT': WorkflowVariable(required: false, description: 'Target project'),
      'BRANCH': WorkflowVariable(required: false, description: 'Branch', defaultValue: ''),
    },
    project: '{{PROJECT}}',
    gitStrategy: WorkflowGitStrategy(
      integrationBranch: integrationBranch,
      promotion: 'none',
      worktree: const WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.shared),
      publish: publish,
      publishWhen: publishWhen,
    ),
    steps: steps,
    loops: loops,
  );

  Future<WorkflowRun> settled(String runId, [WorkflowRunStatus? status]) async {
    WorkflowRun? current;
    await waitFor(() {
      unawaited(workflowRuns.getById(runId).then((run) => current = run));
      return status == null ? current?.status.terminal ?? false : current?.status == status;
    }, timeout: const Duration(seconds: 30));
    return current!;
  }

  Future<WorkflowRun> start(DartclawRuntime runtime, WorkflowDefinition definition) =>
      runtime.workflowService.start(definition, const {}, origin: const RunOrigin(surface: 'cli'));

  /// Runs [definition] to its end in a process that has torn down by the time this returns.
  Future<WorkflowRun> runToEnd(WorkflowDefinition definition) async {
    final runtime = await process();
    final done = await settled((await start(runtime, definition)).id);
    await runtime.shutdown();
    return done;
  }

  Map<String, dynamic> dataOf(WorkflowRun run) => run.contextJson['data'] as Map<String, dynamic>;
  String worktreeOf(WorkflowRun run) => dataOf(run)['open.worktree_path'] as String;
  List<String> ownedBranches() => git(checkout, [
    'for-each-ref',
    '--format=%(refname:short)',
    'refs/heads/dartclaw',
  ]).split('\n').nonNulls.where((branch) => branch.isNotEmpty).toList();

  /// Expects [run]'s commit on the one run-owned branch, its worktree gone and `main` where the user left it.
  String expectWorkKept(WorkflowRun run) {
    final branch = ownedBranches().single;
    expect(branch, startsWith('dartclaw/task-wf-'));
    expect(git(checkout, ['show', '$branch:README.md']), 'remediated');
    expect(Directory(worktreeOf(run)).existsSync(), isFalse);
    expect(git(checkout, ['rev-parse', 'main']), base);
    expect(git(checkout, ['symbolic-ref', '--short', 'HEAD']), 'main');
    expect(File(p.join(checkout, 'README.md')).readAsStringSync(), 'hello\n');
    return branch;
  }

  group('commits made while the user stands on the branch', () {
    test('survive a failed run, whose final revision names them', () async {
      final failed = await runToEnd(definition([agent('open'), bash('remediate', '$_commit && exit 1')]));

      expect(failed.status, WorkflowRunStatus.failed);
      final branch = expectWorkKept(failed);
      expect(dataOf(failed)['open.branch'], branch);
      expect(dataOf(failed)['git.final_revision'], git(checkout, ['rev-parse', branch]));
      expect(dataOf(failed)['git.final_branch'], branch);
    });

    test('survive a cancelled run', () async {
      final runtime = await process();
      final run = await start(
        runtime,
        definition([
          agent('open'),
          bash('remediate', _commit),
          const WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Go on?']),
        ]),
      );
      await settled(run.id, WorkflowRunStatus.awaitingApproval);
      await runtime.workflowService.cancel(run.id);
      await runtime.shutdown();

      final cancelled = await settled(run.id);
      expect(cancelled.status, WorkflowRunStatus.cancelled);
      expectWorkKept(cancelled);
    });

    test('survive a completed run, whose final revision names them', () async {
      final done = await runToEnd(definition([agent('open'), bash('remediate', _commit)]));

      expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
      final branch = expectWorkKept(done);
      expect(dataOf(done)['git.final_revision'], git(checkout, ['rev-parse', branch]));
      expect(dataOf(done)['git.final_branch'], branch);
    });

    test('are named by the error of a review cap', () async {
      final failed = await runToEnd(
        definition(
          [
            agent('open'),
            bash('remediate', _commit),
            const WorkflowStep(
              id: 'review',
              name: 'Review',
              taskType: WorkflowTaskType.bash,
              prompts: ['printf 1'],
              outputs: {'review.gating_findings_count': OutputConfig(format: OutputFormat.text)},
            ),
          ],
          loops: const [
            WorkflowLoop(
              id: 'review-loop',
              steps: ['remediate', 'review'],
              maxIterations: 1,
              exitGate: 'review.gating_findings_count == 0',
            ),
          ],
        ),
      );

      expect(failed.status, WorkflowRunStatus.failed);
      final branch = expectWorkKept(failed);
      expect(failed.errorMessage, contains('The work is on branch "$branch"'));
      expect(dataOf(failed)['git.final_revision'], git(checkout, ['rev-parse', branch]));
    });

    test('are what a run without an integration branch publishes', () async {
      final done = await runToEnd(definition([agent('open'), bash('remediate', _commit)], publish: true));

      expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
      final branch = dataOf(done)['publish.branch'] as String;
      expect(branch, startsWith('dartclaw/task-wf-'));
      expect(git(bareRepo, ['show', '$branch:README.md']), 'remediated');
      expect(git(bareRepo, ['rev-parse', 'main']), base);
      expect(git(checkout, ['rev-parse', 'main']), base);
      expect(ownedBranches(), isEmpty, reason: 'the publish delivered every commit');
    });

    test('stay on their own branch when the run ends locally, with the reason', () async {
      final done = await runToEnd(
        definition([agent('open'), bash('remediate', _commit)], publish: true, publishWhen: 'BRANCH == other'),
      );

      expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
      final data = dataOf(done);
      expect(data['publish.status'], 'local');
      expect(data['publish.branch'], expectWorkKept(done));
      expect(data['publish.local_reason'], contains('"main"'));
    });
  });

  test('a run that committed nothing leaves no branch and records the one it started from', () async {
    final done = await runToEnd(
      definition([agent('open'), bash('check', 'true')], publish: true, publishWhen: 'BRANCH == other'),
    );

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(ownedBranches(), isEmpty);
    expect(dataOf(done)['publish.branch'], 'main');
    expect(dataOf(done), isNot(contains('publish.local_reason')));
    expect(dataOf(done)['git.final_revision'], base);
  });

  for (final (meanwhile, script) in [
    ('', 'true'),
    (
      ' while the user commits to the branch',
      r'git -C "$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")" '
          'commit --no-gpg-sign -q --allow-empty -m Meanwhile',
    ),
  ]) {
    test(
      'a run that neither commits nor publishes$meanwhile names no branch, because cleanup deletes its own',
      () async {
        final done = await runToEnd(definition([agent('open'), bash('check', script)]));

        expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
        expect(git(checkout, ['rev-parse', 'main']), meanwhile.isEmpty ? base : isNot(base));
        expect(ownedBranches(), isEmpty);
        expect(dataOf(done)['git.final_revision'], base);
        expect(dataOf(done), isNot(contains('git.final_branch')));
      },
    );
  }

  for (final commits in [true, false]) {
    final first = commits ? 'named and the user merged' : 'had deleted for want of commits';
    test('a retry that fails before its first step names no branch the first attempt $first', () async {
      final failed = await runToEnd(
        definition([agent('open'), bash('remediate', commits ? '$_commit && exit 1' : 'exit 1')]),
      );
      final branch = dataOf(failed)['git.final_branch'] as String?;
      expect(branch, commits ? isNotNull : isNull);
      if (branch != null) git(checkout, ['merge', '--ff-only', branch]);
      final steps = [
        for (final step in failed.definitionJson['steps'] as List)
          {...step as Map<String, dynamic>, if (step['id'] == 'open') 'skill': 'dartclaw:no-such-skill'},
      ];
      await workflowRuns.update(failed.copyWith(definitionJson: {...failed.definitionJson, 'steps': steps}));

      final runtime = await process();
      await runtime.workflowService.retry(failed.id);
      final again = await settled(failed.id, WorkflowRunStatus.failed);
      await runtime.shutdown();

      expect(again.errorMessage, contains('Plugin check failed'));
      expect(ownedBranches(), isEmpty);
      expect(dataOf(again), isNot(contains('git.final_branch')));
    });
  }

  group('a retry from a new process after cleanup removed the worktree', () {
    late String marker;

    setUp(() => marker = p.join(fixture.tempDir.path, 'fixed'));

    for (final integrationBranch in [false, true]) {
      final strategy = integrationBranch ? 'with' : 'without';

      test('continues at a bash step on the recorded branch, $strategy an integration branch', () async {
        final failed = await runToEnd(
          definition([
            agent('open'),
            bash('remediate', _commit),
            bash('check', "test -e '$marker'"),
          ], integrationBranch: integrationBranch),
        );
        expect(failed.status, WorkflowRunStatus.failed);
        final branch = dataOf(failed)['open.branch'] as String;
        final tip = git(checkout, ['rev-parse', branch]);
        expect(Directory(worktreeOf(failed)).existsSync(), isFalse);

        File(marker).createSync();
        final second = await process();
        await second.workflowService.retry(failed.id);
        final done = await settled(failed.id);
        await second.shutdown();

        expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
        expect(dataOf(done)['check.workdir'], worktreeOf(failed));
        expect(ownedBranches(), [branch]);
        expect(git(checkout, ['rev-parse', branch]), tip);
      });
    }

    test('continues at an agent step on the recorded branch', () async {
      final failed = await runToEnd(
        definition([
          agent('open'),
          bash('remediate', _commit),
          bash('check', "test -e '$marker'"),
          agent('review'),
          bash('after', 'grep -qx remediated README.md'),
        ]),
      );
      final branch = dataOf(failed)['open.branch'] as String;
      File(marker).createSync();
      // Resumes past the bash step, so the agent step is the first to need the worktree.
      final run = (await workflowRuns.getById(failed.id))!;
      await workflowRuns.update(run.copyWith(currentStepIndex: 3));
      final second = await process();
      await second.workflowService.retry(failed.id);
      final done = await settled(failed.id);

      expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
      expect(dataOf(done)['review.branch'], branch);
    });

    test('starts from the base again when the run had committed nothing and its branch is gone', () async {
      final failed = await runToEnd(definition([agent('open'), bash('check', "test -e '$marker'")]));
      expect(ownedBranches(), isEmpty);

      File(marker).createSync();
      final second = await process();
      await second.workflowService.retry(failed.id);
      final done = await settled(failed.id);

      expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
      expect(dataOf(done)['git.final_revision'], base);
    });
  });
}
