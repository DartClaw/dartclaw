import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show DartclawRuntime;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OutputConfig,
        OutputFormat,
        WorkflowDefinition,
        WorkflowGitStrategy,
        WorkflowLoop,
        WorkflowRun,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowVariable;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../helpers/fake_github_api.dart';
import 'headless_runtime_test_support.dart';

/// Changes `README.md` and commits it, then leaves `pending.txt` uncommitted.
const _implement =
    "printf 'implemented\\n' > README.md && git add README.md && git commit --no-gpg-sign -q -m Implement && "
    "printf 'left uncommitted\\n' > pending.txt";

void main() {
  late HeadlessRuntimeFixture fixture;
  late String checkout;
  late String bareRepo;
  late String shipMarker;
  late String base;
  late String remoteRefs;
  late FakeGitHubApi gitHub;
  late List<LogRecord> logs;

  String refs(String directory) => git(directory, ['for-each-ref', '--format=%(refname) %(objectname)']);
  bool branchExists(String branch) => git(checkout, ['branch', '--list', branch]).isNotEmpty;

  setUp(() async {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_headless_local_ending_test_');
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    // Every HTTP client the process creates connects to the fake, so a pull request the runtime opens shows up here.
    gitHub = await FakeGitHubApi.start(const {});
    HttpOverrides.global = gitHub.interceptor;
    addTearDown(() async {
      HttpOverrides.global = null;
      await gitHub.close();
    });
    fixture = HeadlessRuntimeFixture(tempDir);
    shipMarker = p.join(tempDir.path, 'shipped');

    checkout = fixture.seedGitRepo('invocation').path;
    File(p.join(checkout, 'NOTES.md')).writeAsStringSync('notes\n');
    runGitSync(checkout, ['add', 'NOTES.md']);
    runGitSync(checkout, ['commit', '-m', 'notes']);
    // The run can push here, with the runtime's own push service, so an unchanged remote proves it did not.
    bareRepo = p.join(fixture.reposDir.path, 'remote.git');
    runGitSync(fixture.reposDir.path, ['init', '--bare', '-b', 'main', bareRepo]);
    runGitSync(checkout, ['remote', 'add', 'origin', bareRepo]);
    runGitSync(checkout, ['push', '-u', 'origin', 'main']);
    base = git(checkout, ['rev-parse', 'main']);
    remoteRefs = refs(bareRepo);

    logs = [];
    final subscription = Logger.root.onRecord.listen(logs.add);
    addTearDown(subscription.cancel);
  });

  /// The shape of `implement-plan`: discovery reports the run's scope, [implement] works where discovery ran, and
  /// `ship` hands off the pull request only where the run publishes. With [capped], `implement` repeats under a review
  /// that never converges, so the run ends at the loop's cap. Without [discovers] no agent step runs, which is what
  /// checks an inline run's `BRANCH` out.
  WorkflowDefinition definition({String implement = _implement, bool capped = false, bool discovers = true}) =>
      WorkflowDefinition(
        name: 'publish-choice',
        description: 'Implements a change and ends where its starter chose',
        variables: const {
          'PROJECT': WorkflowVariable(required: false, description: 'Target project'),
          'BRANCH': WorkflowVariable(required: false, description: 'Base branch', defaultValue: ''),
          'PUBLISH': WorkflowVariable(required: false, description: 'Publish choice', defaultValue: 'auto'),
        },
        project: '{{PROJECT}}',
        gitStrategy: const WorkflowGitStrategy(
          integrationBranch: true,
          promotion: 'none',
          publish: true,
          publishPullRequest: 'pull_request',
          publishWhen: builtInPublishWhen,
        ),
        steps: [
          if (discovers)
            const WorkflowStep(
              id: 'discover',
              name: 'Discover',
              taskType: WorkflowTaskType.agent,
              prompts: ['Report the scope of the run.'],
              outputs: {'run_scope': OutputConfig(format: OutputFormat.text)},
            ),
          WorkflowStep(id: 'implement', name: 'Implement', taskType: WorkflowTaskType.bash, prompts: [implement]),
          if (capped)
            const WorkflowStep(
              id: 'review',
              name: 'Review',
              taskType: WorkflowTaskType.bash,
              prompts: ['printf 1'],
              outputs: {'review.gating_findings_count': OutputConfig(format: OutputFormat.text)},
            ),
          WorkflowStep(
            id: 'ship',
            name: 'Ship',
            taskType: WorkflowTaskType.bash,
            entryGate: 'publish.choice == publish',
            prompts: ["touch '$shipMarker' && printf '%s' '{\"title\":\"Change\",\"body\":\"Summary\"}'"],
            outputs: const {'pull_request': OutputConfig(format: OutputFormat.json)},
          ),
        ],
        loops: [
          if (capped)
            const WorkflowLoop(
              id: 'review-loop',
              steps: ['implement', 'review'],
              maxIterations: 1,
              exitGate: 'review.gating_findings_count == 0',
              onMaxIterations: WorkflowLoop.onMaxIterationsFailAndPush,
            ),
        ],
      );

  Future<DartclawRuntime> standaloneRuntime({required String runScope}) => fixture.runtime(
    fixture.config(
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
    ),
    runtimeCwd: checkout,
    harnessFactory: harnessFactoryFor(() => DiscoveryHarness(runScope)),
  );

  Future<WorkflowRun> runToEnd(
    DartclawRuntime runtime,
    WorkflowDefinition definition, {
    Map<String, String> variables = const {},
    bool inline = false,
  }) async {
    final started = await runtime.workflowService.start(
      definition,
      variables,
      inline: inline,
      origin: const RunOrigin(surface: 'cli'),
    );
    expect(started.variablesJson['PROJECT'], '_local');
    WorkflowRun? current;
    await waitFor(() {
      unawaited(runtime.workflowService.get(started.id).then((run) => current = run));
      return current?.status.terminal ?? false;
    }, timeout: const Duration(seconds: 30));
    return current!;
  }

  Map<String, dynamic> dataOf(WorkflowRun run) => run.contextJson['data'] as Map<String, dynamic>;

  /// The run's Integration Branch, having checked that it has a worktree of its own.
  String integrationBranchOf(WorkflowRun run) {
    final data = dataOf(run);
    final branch = data['_workflow.git.integration_branch'] as String;
    expect(branch, startsWith('dartclaw/workflow/'));
    expect(data['discover.branch'], branch);
    expect(p.isWithin(p.join(checkout, '.dartclaw', 'worktrees'), data['discover.worktree_path'] as String), isTrue);
    return branch;
  }

  bool worktreeIsGone(WorkflowRun run) =>
      !Directory(dataOf(run)['discover.worktree_path'] as String).existsSync() &&
      git(checkout, ['worktree', 'list']).split('\n').length == 1;

  /// Waits for the run's own cleanup to have decided about [branch]: a run settles before it cleans up.
  Future<void> cleanupKept(String branch) => waitFor(
    () => logs.any(
      (record) =>
          record.level == Level.INFO &&
          record.message.contains('Kept workflow branch "$branch"') &&
          record.message.contains('"main"'),
    ),
    timeout: const Duration(seconds: 20),
  );

  void expectNothingLeftTheMachine(WorkflowRun run) {
    expect(refs(bareRepo), remoteRefs);
    expect(gitHub.requests, isEmpty);
    expect(File(shipMarker).existsSync(), isFalse, reason: 'ship is gated on a publishing run');
    expect(dataOf(run), isNot(contains('pull_request')));
  }

  test('a story run with no publish choice lands on the checked-out branch', () async {
    File(p.join(checkout, 'NOTES.md')).writeAsStringSync('my own edit\n');
    final runtime = await standaloneRuntime(runScope: 'story');

    final done = await runToEnd(runtime, definition());

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    final branch = integrationBranchOf(done);
    expect(dataOf(done)['implement.workdir'], dataOf(done)['discover.worktree_path']);
    expect(git(checkout, ['symbolic-ref', '--short', 'HEAD']), 'main');
    expect(git(checkout, ['show', 'main:README.md']), 'implemented');
    expect(git(checkout, ['show', 'main:pending.txt']), 'left uncommitted');
    expect(git(checkout, ['rev-list', '--count', '$base..main']), '2', reason: 'the step commit and the swept rest');
    expect(git(checkout, ['merge-base', base, 'main']), base);
    expect(File(p.join(checkout, 'README.md')).readAsStringSync(), 'implemented\n');
    expect(File(p.join(checkout, 'NOTES.md')).readAsStringSync(), 'my own edit\n');
    expect(git(checkout, ['diff', '--name-only', 'HEAD']), 'NOTES.md');
    expectNothingLeftTheMachine(done);
    final data = dataOf(done);
    expect(data['publish.local_ending'], 'available');
    expect(data['publish.choice'], 'local');
    expect(data['publish.status'], 'local');
    expect(data['publish.branch'], 'main');
    expect(data, isNot(contains('publish.local_reason')));
    await waitFor(() => worktreeIsGone(done) && !branchExists(branch), timeout: const Duration(seconds: 20));
  });

  test('conflicting uncommitted changes keep the work on the integration branch', () async {
    File(p.join(checkout, 'README.md')).writeAsStringSync('my own edit\n');
    final runtime = await standaloneRuntime(runScope: 'story');

    final done = await runToEnd(runtime, definition());

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    final branch = integrationBranchOf(done);
    await cleanupKept(branch);
    expect(worktreeIsGone(done), isTrue);
    expect(git(checkout, ['symbolic-ref', '--short', 'HEAD']), 'main');
    expect(git(checkout, ['rev-parse', 'main']), base);
    expect(File(p.join(checkout, 'README.md')).readAsStringSync(), 'my own edit\n');
    expect(git(checkout, ['stash', 'list']), isEmpty);
    expect(git(checkout, ['show', '$branch:README.md']), 'implemented');
    expect(git(checkout, ['show', '$branch:pending.txt']), 'left uncommitted');
    expectNothingLeftTheMachine(done);
    final data = dataOf(done);
    expect(data['publish.choice'], 'local');
    expect(data['publish.status'], 'local');
    expect(data['publish.branch'], branch);
    expect(
      data['publish.local_reason'],
      allOf(contains('"main"'), contains('local changes'), contains('README.md')),
      reason: 'the reason names the base and the conflicting uncommitted changes',
    );
  });

  test('an inline run ends locally whatever the choice', () async {
    final runtime = await standaloneRuntime(runScope: 'plan');

    final done = await runToEnd(runtime, definition(), variables: const {'PUBLISH': 'true'}, inline: true);

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    final data = dataOf(done);
    expect(data['run_scope'], 'plan');
    expect(data['implement.workdir'], checkout);
    expect(git(checkout, ['symbolic-ref', '--short', 'HEAD']), 'main');
    expect(git(checkout, ['branch', '--list', 'dartclaw/*']), isEmpty);
    expect(git(checkout, ['show', 'main:README.md']), 'implemented');
    expectNothingLeftTheMachine(done);
    expect(data['publish.choice'], 'local');
    expect(data['publish.status'], 'local');
    expect(data['publish.branch'], 'main');
    expect(data['publish.local_reason'], 'an inline run has no branch to publish from');
  });

  test('an inline run records the branch its checkout stands on, not the one it was started for', () async {
    runGitSync(checkout, ['switch', '-c', 'feat']);
    final runtime = await standaloneRuntime(runScope: 'plan');

    final done = await runToEnd(
      runtime,
      definition(discovers: false),
      variables: const {'BRANCH': 'main'},
      inline: true,
    );

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(git(checkout, ['show', 'feat:README.md']), 'implemented');
    expect(git(checkout, ['rev-parse', 'main']), base);
    final data = dataOf(done);
    expect(data['publish.branch'], 'feat');
    expect(data['publish.local_reason'], 'an inline run has no branch to publish from');
    expect(data['git.final_revision'], git(checkout, ['rev-parse', 'feat']));
  });

  test('an inline run on a detached HEAD records no branch and says so', () async {
    runGitSync(checkout, ['switch', '--detach', 'main']);
    final runtime = await standaloneRuntime(runScope: 'plan');

    final done = await runToEnd(
      runtime,
      definition(discovers: false),
      variables: const {'BRANCH': 'main'},
      inline: true,
    );

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(git(checkout, ['show', 'HEAD:README.md']), 'implemented');
    final data = dataOf(done);
    expect(data['publish.status'], 'local');
    expect(data, isNot(contains('publish.branch')));
    expect(data['publish.local_reason'], contains('detached HEAD'));
    expect(data, isNot(contains('git.final_revision')));
  });

  test('an inline run that fails at its review cap names the branch its checkout stands on', () async {
    runGitSync(checkout, ['switch', '-c', 'feat']);
    final runtime = await standaloneRuntime(runScope: 'plan');

    final failed = await runToEnd(
      runtime,
      definition(implement: '$_implement && rm pending.txt', capped: true, discovers: false),
      variables: const {'BRANCH': 'main'},
      inline: true,
    );

    expect(failed.status, WorkflowRunStatus.failed);
    expect(failed.errorMessage, contains('The work is on branch "feat"'));
    expect(dataOf(failed)['git.final_revision'], git(checkout, ['rev-parse', 'feat']));
  });

  test('a failed run with nothing uncommitted keeps its integration branch and no worktree', () async {
    final runtime = await standaloneRuntime(runScope: 'story');

    final failed = await runToEnd(runtime, definition(implement: '$_implement && rm pending.txt && exit 1'));

    expect(failed.status, WorkflowRunStatus.failed);
    expect(failed.errorMessage, allOf(contains('implement'), isNot(contains('Uncommitted changes'))));
    final branch = integrationBranchOf(failed);
    await cleanupKept(branch);
    void expectWorkKept() {
      expect(worktreeIsGone(failed), isTrue);
      expect(git(checkout, ['show', '$branch:README.md']), 'implemented');
      expect(git(checkout, ['rev-list', '--count', '$base..$branch']), '1');
      expect(git(checkout, ['rev-parse', 'main']), base);
    }

    expectWorkKept();

    await runtime.shutdown();

    expectWorkKept();
    expect(refs(bareRepo), remoteRefs);
    expect(logs.where((record) => record.level >= Level.WARNING && record.loggerName == 'DartclawRuntime'), isEmpty);
  });

  test('a run that ends locally at its review cap keeps its uncommitted changes on disk after teardown', () async {
    final runtime = await standaloneRuntime(runScope: 'story');

    final failed = await runToEnd(runtime, definition(capped: true));
    await runtime.shutdown();

    expect(failed.status, WorkflowRunStatus.failed);
    final branch = integrationBranchOf(failed);
    final data = dataOf(failed);
    final worktree = data['discover.worktree_path'] as String;
    expect(File(p.join(worktree, 'pending.txt')).readAsStringSync(), 'left uncommitted\n');
    expect(git(checkout, ['show', '$branch:README.md']), 'implemented');
    expect(data['publish.choice'], 'local');
    expect(data, isNot(contains('publish.status')));
    expect(
      failed.errorMessage,
      allOf(contains("'review-loop'"), contains('Uncommitted changes are kept in "$worktree"')),
    );
    expectNothingLeftTheMachine(failed);
  });

  test('a landing whose commit of pending changes fails keeps them on disk after teardown', () async {
    fixture.breakCommitSigning(checkout);
    final runtime = await standaloneRuntime(runScope: 'story');

    final failed = await runToEnd(runtime, definition());
    await runtime.shutdown();

    expect(failed.status, WorkflowRunStatus.failed);
    final branch = integrationBranchOf(failed);
    final data = dataOf(failed);
    final worktree = data['discover.worktree_path'] as String;
    expect(File(p.join(worktree, 'pending.txt')).readAsStringSync(), 'left uncommitted\n');
    expect(git(checkout, ['show', '$branch:README.md']), 'implemented');
    expect(git(checkout, ['rev-parse', 'main']), base);
    expect(data['publish.choice'], 'local');
    expect(data['publish.status'], 'failed');
    expect(data['publish.error'], contains('Failed to commit workflow worktree changes'));
    expect(failed.errorMessage, contains('Uncommitted changes are kept in "$worktree"'));
    expectNothingLeftTheMachine(failed);
  });
}
