import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show DartclawRuntime, PushResult, PushSuccess, RemotePushService, WorkflowStartPreconditionException;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OutputConfig,
        OutputFormat,
        WorkflowDefinition,
        WorkflowExecutionSurfaceHold,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowLoop,
        WorkflowRun,
        WorkflowService,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowVariable;
import 'package:dartclaw_workflow/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../helpers/fake_github_api.dart';
import '../helpers/github_ssh_remote.dart';
import 'headless_runtime_test_support.dart';

const _remoteUrl = 'https://github.com/acme/app.git';
const _token = 'placeholder-token';
const _credentials = CredentialsConfig(entries: {'github': CredentialEntry.githubToken(token: _token)});
const _shipTitle = 'Add search';
const _shipBody = '## Ship summary\n\nAdds search.';
const _prUrl = 'https://github.com/acme/app/pull/7';

/// Advances the run's integration branch by one commit, from the project checkout a bash step runs in.
const _commitOnIntegrationBranch =
    r'branch=$(git for-each-ref --format="%(refname)" refs/heads/dartclaw) && '
    r'git update-ref "$branch" "$(git commit-tree "$branch^{tree}" -p "$branch" -m "Add search")"';

/// Pushes to the local bare repository standing in for the GitHub remote, so
/// the publish lane's remote-tracking refresh finds the pushed revision.
final class _BareRepoPushService extends RemotePushService {
  new(this.bareRepo);

  final String bareRepo;
  final List<String> pushedBranches = [];

  @override
  Future<String> workflowPushDestination(Project project) async => _remoteUrl;

  @override
  Future<PushResult> push({
    required Project project,
    required String branch,
    String? sourceRevision,
    String? expectedDestination,
  }) async {
    runGitSync(project.localPath, ['push', bareRepo, '${sourceRevision ?? branch}:refs/heads/$branch']);
    pushedBranches.add(branch);
    return const PushSuccess();
  }
}

void main() {
  late Directory tempDir;
  late HeadlessRuntimeFixture fixture;
  late Directory invocationRepo;
  late String checkout;
  late String bareRepo;
  late WorkflowService workflowRuns;
  late _BareRepoPushService pushService;
  late FakeGitHubApi gitHub;

  String clone(String path, {bool github = false}) {
    runGitSync(fixture.reposDir.path, [
      'clone',
      '--config',
      'user.name=Test User',
      '--config',
      'user.email=test@example.com',
      if (github) ...['--config', 'url.$bareRepo.insteadOf=$_remoteUrl'],
      bareRepo,
      path,
    ]);
    if (github) runGitSync(path, ['remote', 'set-url', 'origin', _remoteUrl]);
    return path;
  }

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_headless_workflow_publish_test_');
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    // Every HTTP client the process creates connects to the fake, so the runtime's own `PrCreator` – the one a
    // standalone run gets with nothing injected – is what these tests exercise, and nothing reaches GitHub.
    gitHub = await FakeGitHubApi.start({
      'GET /repos/acme/app': (status: HttpStatus.ok, body: {'full_name': 'acme/app'}),
      'POST /repos/acme/app/pulls': (status: HttpStatus.created, body: {'html_url': _prUrl, 'number': 7}),
    });
    HttpOverrides.global = gitHub.interceptor;
    addTearDown(() async {
      HttpOverrides.global = null;
      await gitHub.close();
    });
    fixture = HeadlessRuntimeFixture(tempDir);
    invocationRepo = fixture.seedGitRepo('invocation');
    bareRepo = p.join(fixture.reposDir.path, 'remote.git');
    runGitSync(fixture.reposDir.path, ['clone', '--bare', invocationRepo.path, bareRepo]);
    // The clone a remote-backed config project lives in. Every fetch and push
    // publish makes to the GitHub remote lands in the bare repository instead.
    checkout = clone(p.join(tempDir.path, 'projects', 'app'), github: true);
    pushService = _BareRepoPushService(bareRepo);
  });

  /// A config project on the GitHub remote, or with [hasRemote] false a
  /// local-path project on the same checkout, whose configuration may leave out [branch]. An agent step needs
  /// [agentWorkers].
  DartclawConfig configFor({
    required PrStrategy strategy,
    bool hasRemote = true,
    String branch = 'main',
    int agentWorkers = 0,
    bool deleteRemoteBranchOnFailure = false,
    TaskConfig tasks = const TaskConfig(),
  }) => fixture.config(
    providers: ProvidersConfig(
      entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: agentWorkers)},
    ),
    workflow: WorkflowConfig(cleanup: WorkflowCleanupConfig(deleteRemoteBranchOnFailure: deleteRemoteBranchOnFailure)),
    tasks: tasks,
    credentials: _credentials,
    projects: ProjectConfig(
      definitions: {
        'app': ProjectDefinition(
          id: 'app',
          remote: hasRemote ? _remoteUrl : null,
          localPath: hasRemote ? null : checkout,
          branch: branch,
          credentials: 'github',
          pr: PrConfig(strategy: strategy, draft: true),
        ),
      },
    ),
  );

  /// One zero-server process, composed the way `dartclaw workflow run` and
  /// `resume --standalone` compose it: no `PrCreator` is injected. The run and
  /// task stores outlive it, as the standalone file store does across processes.
  /// It runs in [cwd], or in a repository of no project.
  Future<DartclawRuntime> standaloneProcess(
    DartclawConfig config, {
    String? cwd,
    AgentHarness Function() harness = FakeAgentHarness.new,
  }) async {
    final environment = {'HOME': p.join(tempDir.path, 'fake-home')};
    final staging = await DartclawRuntime.stageHeadless(
      config,
      dataDir: tempDir.path,
      environment: environment,
      runtimeCwd: cwd ?? invocationRepo.path,
      harnessFactory: harnessFactoryFor(harness),
      stderrLine: (_) {},
      exitFn: unexpectedExit,
      providerAuthPreflight: FakeProviderAuthPreflight(),
      remotePushServiceOverride: pushService,
    );
    final runtime = await staging.completeForExecution({config.agent.provider});
    workflowRuns = runtime.workflowService;
    addTearDown(runtime.shutdown);
    return runtime;
  }

  WorkflowDefinition definition({bool approvalGate = false, bool changes = true, String? handoffPath}) =>
      WorkflowDefinition(
        name: 'ship-pr',
        description: 'Publishes the pull request a step hands off',
        variables: const {'PROJECT': WorkflowVariable(required: true, description: 'Target project')},
        project: '{{PROJECT}}',
        gitStrategy: const WorkflowGitStrategy(
          integrationBranch: true,
          promotion: 'none',
          publish: true,
          publishPullRequest: 'pull_request',
          worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.inline),
        ),
        steps: [
          // Stands in for the built-ins' steps: it commits a change, then hands publish the pull request in place of
          // opening it.
          WorkflowStep(
            id: 'ship',
            name: 'Ship',
            taskType: WorkflowTaskType.bash,
            prompts: [
              if (handoffPath == null)
                [
                  if (changes) _commitOnIntegrationBranch,
                  "printf '%s' '${jsonEncode({'title': _shipTitle, 'body': _shipBody})}'",
                ].join(' && ')
              else
                "printf '%s' '$handoffPath'",
            ],
            outputs: {
              'pull_request': OutputConfig(format: handoffPath == null ? OutputFormat.json : OutputFormat.path),
            },
          ),
          if (approvalGate)
            const WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Ship it?']),
        ],
      );

  /// Has the checkout's `origin` name acme/app on GitHub, served by the bare repository.
  GitHubSshRemote originOnGitHub() => GitHubSshRemote.install(
    checkout: checkout,
    repository: 'acme/app',
    bareRepo: bareRepo,
    scriptDir: fixture.reposDir,
  );

  /// Makes [checkout] one the user works in, outside the data directory, so a standalone process can run in it.
  void workInOwnCheckout() => checkout = clone(p.join(fixture.reposDir.path, 'app'));

  /// The command of a `ship` stand-in: writes the handoff of the branch [branchCommand] prints for [base] and answers
  /// its path.
  String handoffCommand({required String base, required String branchCommand}) {
    final handoff = p.join(tempDir.path, 'pull-request.json');
    final json = jsonEncode({
      'schemaVersion': '2',
      'base': '%s',
      'head': '%s',
      'headSha': '%s',
      'title': _shipTitle,
      'body': _shipBody.replaceAll('\n', r'\n'),
      'attachments': <Object>[],
    });
    return 'branch=\$($branchCommand)\n'
        "printf '$json' $base \"\$branch\" \"\$(git -C '$checkout' rev-parse \"\$branch\")\" > '$handoff'\n"
        "printf '%s' '$handoff'";
  }

  /// [definition] with `BRANCH` and `BASE_BRANCH`. Its `ship` stand-in writes the handoff for [handoffBase]; with
  /// [handsOff] false the run pushes its branch and hands off no pull request.
  WorkflowDefinition baseDefinition({
    bool handsOff = true,
    bool changes = false,
    String handoffBase = '{{BASE_BRANCH}}',
    String? publishWhen,
  }) {
    return WorkflowDefinition(
      name: 'ship-pr-against-base',
      description: 'Publishes against the Pull-Request Base',
      variables: const {
        'PROJECT': WorkflowVariable(required: true, description: 'Target project'),
        'BRANCH': WorkflowVariable(required: false, description: 'Where the work starts', defaultValue: ''),
        'BASE_BRANCH': WorkflowVariable(required: false, description: 'Pull-request base', defaultValue: ''),
        'PUBLISH': WorkflowVariable(required: false, description: 'Publish choice', defaultValue: 'true'),
      },
      project: '{{PROJECT}}',
      gitStrategy: WorkflowGitStrategy(
        integrationBranch: true,
        promotion: 'none',
        publish: true,
        publishPullRequest: handsOff ? 'pull_request' : null,
        publishWhen: publishWhen,
        worktree: const WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.inline),
      ),
      steps: [
        if (handsOff)
          WorkflowStep(
            id: 'ship',
            name: 'Ship',
            taskType: WorkflowTaskType.bash,
            prompts: [
              handoffCommand(
                base: handoffBase,
                branchCommand:
                    "git -C '$checkout' for-each-ref --format='%(refname:short)' refs/heads/dartclaw/workflow",
              ),
            ],
            outputs: const {'pull_request': OutputConfig(format: OutputFormat.path)},
          )
        else
          WorkflowStep(
            id: 'work',
            name: 'Work',
            taskType: WorkflowTaskType.bash,
            prompts: [changes ? _commitOnIntegrationBranch : 'true'],
          ),
      ],
    );
  }

  /// A process that can run the agent step of [worktreeDefinition].
  Future<DartclawRuntime> agentProcess({
    bool deleteRemoteBranchOnFailure = false,
    TaskConfig tasks = const TaskConfig(),
  }) => standaloneProcess(
    configFor(
      strategy: PrStrategy.githubPr,
      agentWorkers: 1,
      deleteRemoteBranchOnFailure: deleteRemoteBranchOnFailure,
      tasks: tasks,
    ),
    harness: () => DiscoveryHarness('plan'),
  );

  String shipMarker() => p.join(tempDir.path, 'shipped');

  /// Works in a worktree of its own, where `remediate` commits to `README.md` and leaves `pending.txt` uncommitted, and
  /// publishes its branch. With [capped] the reviews' findings never converge, so the run ends at the loop's cap.
  /// Without an [integrationBranch] it works on its `BRANCH`.
  WorkflowDefinition worktreeDefinition({required bool capped, bool integrationBranch = true}) => WorkflowDefinition(
    name: 'remediate-and-publish',
    description: 'Remediates review findings and publishes the branch',
    variables: {
      'PROJECT': const WorkflowVariable(required: true, description: 'Target project'),
      if (!integrationBranch) 'BRANCH': const WorkflowVariable(required: true, description: 'Branch to work on'),
    },
    project: '{{PROJECT}}',
    gitStrategy: WorkflowGitStrategy(
      integrationBranch: integrationBranch,
      promotion: 'none',
      publish: true,
      worktree: const WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.shared),
    ),
    steps: [
      // Bash steps work where the last agent step did, and only an agent step opens a worktree.
      const WorkflowStep(id: 'open', name: 'Open', taskType: WorkflowTaskType.agent, prompts: ['Open the worktree.']),
      const WorkflowStep(
        id: 'remediate',
        name: 'Remediate',
        taskType: WorkflowTaskType.bash,
        prompts: [
          "printf 'remediated\\n' >> README.md && git commit --no-gpg-sign -q -a -m Remediate && "
              "printf 'left uncommitted\\n' > pending.txt",
        ],
      ),
      for (final (review, count) in const [('plan-review', 2), ('architecture-review', 1)])
        WorkflowStep(
          id: review,
          name: review,
          taskType: WorkflowTaskType.bash,
          prompts: ['printf $count'],
          outputs: {'$review.gating_findings_count': const OutputConfig(format: OutputFormat.text)},
        ),
      WorkflowStep(id: 'ship', name: 'Ship', taskType: WorkflowTaskType.bash, prompts: ["touch '${shipMarker()}'"]),
    ],
    loops: [
      if (capped)
        const WorkflowLoop(
          id: 'remediation-loop',
          steps: ['remediate', 'plan-review', 'architecture-review'],
          maxIterations: 3,
          exitGate: 'plan-review.gating_findings_count == 0 && architecture-review.gating_findings_count == 0',
          onMaxIterations: WorkflowLoop.onMaxIterationsFailAndPush,
        ),
    ],
  );

  /// The shape of `implement-plan`: an agent step opens the run's worktree, `implement` commits `result.txt` there only
  /// when it is absent, and `ship` hands off the pull request only where the run publishes.
  WorkflowDefinition implementDefinition() => WorkflowDefinition(
    name: 'implement-and-ship',
    description: 'Implements a change once and ends where its starter chose',
    variables: const {
      'PROJECT': WorkflowVariable(required: true, description: 'Target project'),
      'BRANCH': WorkflowVariable(required: false, description: 'Where the work starts', defaultValue: ''),
      'BASE_BRANCH': WorkflowVariable(required: false, description: 'Pull-request base', defaultValue: ''),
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
      const WorkflowStep(
        id: 'discover',
        name: 'Discover',
        taskType: WorkflowTaskType.agent,
        prompts: ['Report the scope of the run.'],
        outputs: {'run_scope': OutputConfig(format: OutputFormat.text)},
      ),
      const WorkflowStep(
        id: 'implement',
        name: 'Implement',
        taskType: WorkflowTaskType.bash,
        prompts: [
          "test -e result.txt || { printf 'done\\n' > result.txt && git add result.txt && git commit -q -m Implement; }",
        ],
      ),
      WorkflowStep(
        id: 'ship',
        name: 'Ship',
        taskType: WorkflowTaskType.bash,
        entryGate: 'publish.choice == publish',
        prompts: [handoffCommand(base: '{{BASE_BRANCH}}', branchCommand: 'git branch --show-current')],
        outputs: const {'pull_request': OutputConfig(format: OutputFormat.path)},
      ),
    ],
  );

  /// Works through two stories, each in a worktree of its own, and promotes each into the Integration Branch. A story
  /// commits `<story>.txt` and leaves `<story>-pending.txt` for the promotion to commit.
  WorkflowDefinition storiesDefinition() => const WorkflowDefinition(
    name: 'implement-stories',
    description: 'Implements two stories and publishes the branch',
    variables: {'PROJECT': WorkflowVariable(required: true, description: 'Target project')},
    project: '{{PROJECT}}',
    gitStrategy: WorkflowGitStrategy(
      integrationBranch: true,
      promotion: 'merge',
      publish: true,
      worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.perMapItem),
    ),
    steps: [
      WorkflowStep(id: 'start', name: 'Start', taskType: WorkflowTaskType.agent, prompts: ['Open the worktree.']),
      WorkflowStep(
        id: 'plan',
        name: 'Plan',
        taskType: WorkflowTaskType.bash,
        prompts: ['printf \'["one","two"]\''],
        outputs: {'stories': OutputConfig(format: OutputFormat.json)},
      ),
      WorkflowStep(
        id: 'pipeline',
        name: 'Stories',
        taskType: WorkflowTaskType.foreach,
        mapOver: 'stories',
        maxParallel: 1,
        foreachSteps: ['open', 'implement'],
        outputs: {'story_results': OutputConfig()},
      ),
      WorkflowStep(id: 'open', name: 'Open', taskType: WorkflowTaskType.agent, prompts: ['Open the worktree.']),
      WorkflowStep(
        id: 'implement',
        name: 'Implement',
        taskType: WorkflowTaskType.bash,
        prompts: [
          'story={{context.map.item}}; test -e "\$story.txt" || { '
              'printf "done\\n" > "\$story.txt" && git add "\$story.txt" && git commit --no-gpg-sign -q -m "\$story"; }; '
              'printf "left uncommitted\\n" > "\$story-pending.txt"',
        ],
      ),
    ],
  );

  /// Puts `release/1.0`, whose one commit adds [file], on the remote only.
  void pushReleaseBranch({String file = 'release.txt'}) {
    final seed = clone(p.join(fixture.reposDir.path, 'seed'));
    runGitSync(seed, ['checkout', '-b', 'release/1.0']);
    File(p.join(seed, file)).writeAsStringSync('release\n');
    runGitSync(seed, ['add', file]);
    runGitSync(seed, ['commit', '-m', 'Release']);
    runGitSync(seed, ['push', bareRepo, 'release/1.0']);
  }

  String remoteRefs() => runGitSync(bareRepo, ['for-each-ref']).stdout as String;

  bool branchExists(String repository, String branch) => git(repository, ['branch', '--list', branch]).isNotEmpty;

  Map<String, dynamic> pullRequestPayload() =>
      jsonDecode(pullRequestCreations(gitHub).single.body) as Map<String, dynamic>;

  Map<String, dynamic> writtenHandoff() =>
      jsonDecode(File(p.join(tempDir.path, 'pull-request.json')).readAsStringSync()) as Map<String, dynamic>;

  Future<WorkflowRun> start(
    DartclawRuntime runtime,
    WorkflowDefinition definition, [
    Map<String, String> variables = const {},
  ]) => runtime.workflowService.start(definition, {
    'PROJECT': 'app',
    ...variables,
  }, origin: const RunOrigin(surface: 'cli'));

  Future<WorkflowRun> settled(String runId, Set<WorkflowRunStatus> statuses) async {
    WorkflowRun? current;
    await waitFor(() {
      unawaited(workflowRuns.get(runId).then((value) => current = value));
      return current != null && statuses.contains(current!.status);
    }, timeout: const Duration(seconds: 20));
    return current!;
  }

  Future<WorkflowRun> finished(String runId) => settled(runId, {WorkflowRunStatus.completed, WorkflowRunStatus.failed});

  Map<String, dynamic> dataOf(WorkflowRun run) => run.contextJson['data'] as Map<String, dynamic>;

  /// The run completed and opened one pull request, as `ship` wrote it, from [head]: by default the branch the project's
  /// push service pushed.
  void expectShipPullRequest(WorkflowRun done, {String? head}) {
    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    final create = pullRequestCreations(gitHub).single;
    expect(create.host, 'api.github.com');
    expect(create.authorization, 'Bearer $_token');
    final payload = jsonDecode(create.body) as Map<String, dynamic>;
    expect(payload['title'], _shipTitle);
    expect(payload['body'], endsWith(_shipBody));
    expect(payload['draft'], isTrue);
    expect(payload['base'], 'main');
    expect(payload['head'], head ?? pushService.pushedBranches.single);
    expect(dataOf(done)['publish.pr_url'], _prUrl);
  }

  test('a standalone run on a github-pr project opens the pull request ship handed off', () async {
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr));

    final run = await start(runtime, definition());

    expectShipPullRequest(await finished(run.id));
  });

  test('a branch-only project publishes the branch and opens no pull request', () async {
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.branchOnly));

    final run = await start(runtime, definition());
    final done = await finished(run.id);

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(pushService.pushedBranches, hasLength(1));
    expect(pullRequestCreations(gitHub), isEmpty);
    expect(dataOf(done)['publish.pr_url'], isEmpty);
    final branch = pushService.pushedBranches.single;
    expect(
      git(checkout, ['rev-parse', 'refs/remotes/origin/$branch']),
      git(bareRepo, ['rev-parse', 'refs/heads/$branch']),
      reason: 'a standalone publish confirms what the remote holds',
    );
  });

  test("a local-path github-pr project opens the pull request on its origin's repository", () async {
    final remote = originOnGitHub();
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr, hasRemote: false));

    final run = await start(runtime, definition());
    final done = await finished(run.id);

    final branch = dataOf(done)['_workflow.git.integration_branch'] as String;
    expectShipPullRequest(done, head: branch);
    expect(remote.pushes, 1);
    expect(remoteRefs(), contains('refs/heads/$branch'));
  });

  group('a local-path project that configures no branch', () {
    /// Puts the checkout on `feat/plan`, one commit ahead of `main`.
    void workOnPlanBranch() {
      runGitSync(checkout, ['checkout', '-b', 'feat/plan']);
      File(p.join(checkout, 'plan.txt')).writeAsStringSync('done\n');
      runGitSync(checkout, ['add', 'plan.txt']);
      runGitSync(checkout, ['commit', '--no-gpg-sign', '-m', 'Plan']);
    }

    DartclawConfig unbranched({int agentWorkers = 0}) =>
        configFor(strategy: PrStrategy.githubPr, hasRemote: false, branch: '', agentWorkers: agentWorkers);

    /// Publishes from the branch the checkout stands on, and expects its work in a pull request against [base].
    Future<void> expectPublishedAgainst(String base, WorkflowDefinition workflow) async {
      final work = git(checkout, ['rev-parse', 'HEAD']);
      final runtime = await standaloneProcess(unbranched());

      final done = await finished((await start(runtime, workflow)).id);

      expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
      final payload = pullRequestPayload();
      expect(payload['base'], base);
      runGitSync(bareRepo, ['merge-base', '--is-ancestor', work, 'refs/heads/${payload['head']}']);
    }

    test('targets the default branch of origin from a plan branch that is not pushed', () async {
      originOnGitHub();
      workOnPlanBranch();

      await expectPublishedAgainst('main', baseDefinition(handsOff: false));
    });

    test('targets the default branch of origin from a pushed plan branch', () async {
      originOnGitHub();
      workOnPlanBranch();
      runGitSync(checkout, ['push', 'origin', 'feat/plan']);

      await expectPublishedAgainst('main', baseDefinition(handsOff: false));
    });

    test('targets the default branch of origin from the branch a run left at its review cap', () async {
      originOnGitHub();
      final first = await standaloneProcess(unbranched(agentWorkers: 1), harness: () => DiscoveryHarness('plan'));
      final capped = await finished((await start(first, worktreeDefinition(capped: true))).id);
      await first.shutdown();
      expect(dataOf(capped)['publish.status'], 'success', reason: '${capped.errorMessage}');
      runGitSync(checkout, ['checkout', dataOf(capped)['publish.branch'] as String]);

      await expectPublishedAgainst('main', baseDefinition(handsOff: false));
    });

    test('targets the default branch of origin when the workflow declares no BASE_BRANCH', () async {
      originOnGitHub();
      workOnPlanBranch();

      await expectPublishedAgainst('main', definition());
    });

    test('asks origin for its default branch when the checkout records none', () async {
      originOnGitHub();
      runGitSync(bareRepo, ['branch', 'develop', 'main']);
      runGitSync(bareRepo, ['symbolic-ref', 'HEAD', 'refs/heads/develop']);
      runGitSync(checkout, ['remote', 'set-head', 'origin', '--delete']);
      workOnPlanBranch();

      await expectPublishedAgainst('develop', baseDefinition(handsOff: false));
    });

    test('refuses a start that may publish when nothing names a default branch', () async {
      originOnGitHub();
      runGitSync(bareRepo, ['symbolic-ref', 'HEAD', 'refs/heads/unborn']);
      runGitSync(checkout, ['remote', 'set-head', 'origin', '--delete']);
      final runtime = await standaloneProcess(unbranched());

      for (final (workflow, baseAdvice) in [
        (baseDefinition(handsOff: false), contains('BASE_BRANCH')),
        (definition(), isNot(contains('BASE_BRANCH'))),
      ]) {
        await expectLater(
          start(runtime, workflow),
          throwsA(
            isA<WorkflowStartPreconditionException>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('"app"'),
                contains('origin names none'),
                contains('git remote set-head origin'),
                baseAdvice,
              ),
            ),
          ),
        );
      }
      expect(await workflowRuns.list(), isEmpty);

      final local = await start(runtime, baseDefinition(handsOff: false, publishWhen: 'PUBLISH == true'), {
        'PUBLISH': 'false',
      });
      expect((await finished(local.id)).status, WorkflowRunStatus.completed);
      final named = await start(runtime, baseDefinition(handsOff: false, changes: true), {'BASE_BRANCH': 'main'});
      expect((await finished(named.id)).status, WorkflowRunStatus.completed);
      expect(pullRequestPayload()['base'], 'main');
    });
  });

  group('a local-path project without an origin', () {
    late DartclawRuntime runtime;

    setUp(() async {
      workInOwnCheckout();
      runGitSync(checkout, ['remote', 'remove', 'origin']);
      runtime = await standaloneProcess(
        configFor(strategy: PrStrategy.githubPr, hasRemote: false, branch: '', agentWorkers: 1),
        cwd: checkout,
        harness: () => DiscoveryHarness('plan'),
      );
    });

    for (final (label, publish, inline) in [
      ('PUBLISH=false', 'false', false),
      ('--inline', 'auto', true),
      ('--inline and PUBLISH=true', 'true', true),
    ]) {
      test('ends a run locally with $label', () async {
        final run = await runtime.workflowService.start(
          implementDefinition(),
          {'PROJECT': 'app', 'PUBLISH': publish},
          inline: inline,
          origin: const RunOrigin(surface: 'cli'),
        );
        final done = await finished(run.id);

        expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
        expect(dataOf(done)['publish.status'], 'local');
        final branch = dataOf(done)['publish.branch'] as String;
        expect(git(checkout, ['show', '$branch:result.txt']), 'done');
      });
    }

    for (final publish in ['true', 'auto']) {
      test('refuses a start with PUBLISH=$publish', () async {
        await expectLater(
          start(runtime, implementDefinition(), {'PUBLISH': publish}),
          throwsA(
            isA<WorkflowStartPreconditionException>().having(
              (error) => error.message,
              'message',
              allOf(contains('requires an origin remote'), contains('--inline')),
            ),
          ),
        );
        expect(await workflowRuns.list(), isEmpty);
      });
    }
  });

  group('a run on no configured project without an origin', () {
    Future<DartclawRuntime> processInCheckout() {
      workInOwnCheckout();
      runGitSync(checkout, ['remote', 'remove', 'origin']);
      final config = fixture.config(
        providers: ProvidersConfig(
          entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
        ),
      );
      return standaloneProcess(config, cwd: checkout, harness: () => DiscoveryHarness('plan'));
    }

    test('is refused at the start when it may publish', () async {
      final runtime = await processInCheckout();

      for (final publish in ['true', 'auto']) {
        await expectLater(
          start(runtime, implementDefinition(), {'PROJECT': '', 'PUBLISH': publish}),
          throwsA(
            isA<WorkflowStartPreconditionException>().having(
              (error) => error.message,
              'message',
              allOf(contains('requires an origin remote'), contains(p.basename(checkout)), contains('--inline')),
            ),
          ),
        );
      }
      expect(await workflowRuns.list(), isEmpty);
    });

    test('ends locally with PUBLISH=false', () async {
      final runtime = await processInCheckout();

      final run = await start(runtime, implementDefinition(), {'PROJECT': '', 'PUBLISH': 'false'});
      final done = await finished(run.id);

      expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
      expect(dataOf(done)['publish.status'], 'local');
    });
  });

  test('a run on no configured project pushes once and requests no pull request', () async {
    workInOwnCheckout();
    final remote = originOnGitHub();
    final runtime = await standaloneProcess(fixture.config(credentials: _credentials), cwd: checkout);

    final run = await start(runtime, definition(), {'PROJECT': ''});
    final done = await finished(run.id);

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(done.variablesJson['PROJECT'], '_local');
    expect(remote.pushes, 1);
    expect(remoteRefs(), contains('refs/heads/${dataOf(done)['publish.branch']}'));
    expect(gitHub.requests, isEmpty);
    expect(dataOf(done)['publish.pr_url'], isEmpty);
  });

  test('a run on no configured project records the branch it published', () async {
    workInOwnCheckout();
    originOnGitHub();
    final config = fixture.config(
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
      credentials: _credentials,
    );
    final runtime = await standaloneProcess(config, cwd: checkout, harness: () => DiscoveryHarness('plan'));

    final done = await finished((await start(runtime, worktreeDefinition(capped: false), {'PROJECT': ''})).id);

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    final artifacts = [
      for (final task in await runtime.taskService.list()) ...await runtime.taskService.listArtifacts(task.id),
    ].where((artifact) => artifact.kind == ArtifactKind.branch);
    expect(artifacts.map((artifact) => artifact.path), [dataOf(done)['publish.branch']]);
  });

  test('a run that changed nothing completes without a push or a pull request', () async {
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr));

    final run = await start(runtime, definition(changes: false));
    final done = await finished(run.id);

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(dataOf(done)['publish.status'], 'unchanged');
    expect(dataOf(done)['publish.pr_url'], isEmpty);
    expect(pushService.pushedBranches, isEmpty);
    expect(pullRequestCreations(gitHub), isEmpty);
  });

  test('a github-pr project with no remote opens no pull request and fails the publish that promised one', () async {
    runGitSync(checkout, ['remote', 'set-url', 'origin', bareRepo]);
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr, hasRemote: false));

    final run = await start(runtime, definition());
    final done = await finished(run.id);

    expect(pullRequestCreations(gitHub), isEmpty);
    expect(pushService.pushedBranches, isEmpty, reason: 'a project with no remote publishes through its checkout');
    expect(done.status, WorkflowRunStatus.failed);
    expect(dataOf(done)['publish.status'], 'failed');
    expect(dataOf(done)['publish.pr_url'], isEmpty);
    expect(dataOf(done)['publish.error'], contains('pr.strategy github-pr'));
    expect(done.errorMessage, contains('publish failed'));
  });

  test('a second run publishes the work a local ending left and opens one pull request', () async {
    workInOwnCheckout();
    final remote = originOnGitHub();
    final config = configFor(strategy: PrStrategy.githubPr, hasRemote: false, agentWorkers: 1);
    Future<DartclawRuntime> process() =>
        standaloneProcess(config, cwd: checkout, harness: () => DiscoveryHarness('story'));
    final base = git(checkout, ['rev-parse', 'main']);
    final remoteBefore = remoteRefs();

    final first = await process();
    final local = await finished((await start(first, implementDefinition(), {'PUBLISH': 'false'})).id);
    await first.shutdown();

    expect(local.status, WorkflowRunStatus.completed, reason: '${local.errorMessage}');
    expect(dataOf(local)['publish.status'], 'local');
    final localBranch = dataOf(local)['publish.branch'] as String;
    final work = git(checkout, ['rev-parse', localBranch]);
    expect(git(checkout, ['rev-list', '--count', '$base..$localBranch']), '1');
    expect(git(checkout, ['show', '$work:result.txt']), 'done');
    expect(remoteRefs(), remoteBefore);
    expect(remote.pushes, 0);
    expect(pullRequestCreations(gitHub), isEmpty);

    final second = await process();
    final published = await finished(
      (await start(second, implementDefinition(), {'PUBLISH': 'true', 'BRANCH': localBranch})).id,
    );
    await second.shutdown();

    final head = dataOf(published)['publish.branch'] as String;
    expectShipPullRequest(published, head: head);
    expect(remote.pushes, 1);
    runGitSync(bareRepo, ['merge-base', '--is-ancestor', work, 'refs/heads/$head']);
    expect(
      git(bareRepo, ['rev-list', '--count', '$work..refs/heads/$head']),
      '0',
      reason: 'the second run finds the file and commits nothing',
    );
    expect(git(bareRepo, ['rev-parse', 'main']), base);
  });

  test('a run resumed past an approval in a fresh process opens the pull request on publish', () async {
    final config = configFor(strategy: PrStrategy.githubPr);
    final first = await standaloneProcess(config);
    final run = await start(first, definition(approvalGate: true));
    await settled(run.id, {WorkflowRunStatus.awaitingApproval});
    await first.shutdown();
    expect(pullRequestCreations(gitHub), isEmpty);

    final resumed = await standaloneProcess(config);
    await resumed.workflowService.resume(run.id);

    expectShipPullRequest(await finished(run.id));
  });

  test('a fresh standalone process rejects a stale handoff and retries the regenerated file', () async {
    final config = configFor(strategy: PrStrategy.githubPr);
    final file = File(p.join(tempDir.path, 'pull-request.json'));
    void writeHandoff(String branch, String sha) => file.writeAsStringSync(
      jsonEncode({
        'schemaVersion': '2',
        'base': 'main',
        'head': branch,
        'headSha': sha,
        'title': _shipTitle,
        'body': _shipBody,
        'attachments': [],
      }),
    );
    final prepared = git(checkout, ['rev-parse', 'main']);
    writeHandoff('main', prepared);
    final first = await standaloneProcess(config);
    final run = await start(first, definition(approvalGate: true, handoffPath: file.path));
    final held = await settled(run.id, {WorkflowRunStatus.awaitingApproval});
    await first.shutdown();
    final branch = dataOf(held)['_workflow.git.integration_branch'] as String;
    final next =
        (runGitSync(checkout, ['commit-tree', '$prepared^{tree}', '-p', prepared, '-m', 'Advance branch']).stdout
                as String)
            .trim();
    runGitSync(checkout, ['update-ref', 'refs/heads/$branch', next, prepared]);

    final resumed = await standaloneProcess(config);
    await resumed.workflowService.resume(run.id);

    final refused = await finished(run.id);
    expect(refused.status, WorkflowRunStatus.failed);
    expect(refused.errorMessage, contains('regenerate the pull-request handoff'));
    expect(dataOf(refused)['pull_request'], file.path);
    expect(pushService.pushedBranches, isEmpty);
    expect(pullRequestCreations(gitHub), isEmpty);

    writeHandoff(branch, next);
    await resumed.workflowService.retry(run.id);

    expectShipPullRequest(await finished(run.id));
    expect(git(bareRepo, ['rev-parse', 'refs/heads/$branch']), next);
  });

  test("a named pull-request base is the pull request's base and ship's", () async {
    pushReleaseBranch();
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr));

    final run = await start(runtime, baseDefinition(), {'BASE_BRANCH': 'release/1.0'});
    final done = await finished(run.id);

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(writtenHandoff()['base'], 'release/1.0');
    final payload = pullRequestPayload();
    expect(payload['base'], 'release/1.0');
    expect(payload['head'], pushService.pushedBranches.single);
    expect(payload['head'], dataOf(done)['_workflow.git.integration_branch']);
    expect('${dataOf(done)['publish.warnings'] ?? ''}', isNot(contains('base')));
  });

  test('an unnamed pull-request base resolves to the project default branch at start', () async {
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr));

    final run = await start(runtime, baseDefinition());

    expect(run.variablesJson['BASE_BRANCH'], 'main');
    final done = await finished(run.id);
    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(writtenHandoff()['base'], 'main');
    expect(pullRequestPayload()['base'], 'main');
  });

  for (final (variable, malformed) in [
    ('BASE_BRANCH', 'release 1.0'),
    ('BASE_BRANCH', '-x'),
    ('BRANCH', 'feature/#12'),
  ]) {
    test('a malformed $variable "$malformed" refuses the start as a caller error', () async {
      final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr));

      await expectLater(
        start(runtime, baseDefinition(), {variable: malformed}),
        throwsA(
          isA<ArgumentError>().having(
            (error) => error.message,
            'message',
            allOf(contains('workflow $variable '), contains(malformed)),
          ),
        ),
      );
      expect(await workflowRuns.list(), isEmpty);
    });
  }

  for (final hasRemote in [true, false]) {
    test('a pull-request base the remote lacks fails the run before any push '
        '(${hasRemote ? 'remote project' : "checkout's own origin"})', () async {
      runGitSync(checkout, ['branch', 'release/2.0', 'main']);
      runGitSync(checkout, ['update-ref', 'refs/remotes/origin/release/2.0', 'main']);
      final before = remoteRefs();
      final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr, hasRemote: hasRemote));

      final run = await start(runtime, baseDefinition(), {'BASE_BRANCH': 'release/2.0'});
      final done = await finished(run.id);

      expect(done.status, WorkflowRunStatus.failed);
      expect(dataOf(done)['publish.status'], 'failed');
      expect(done.errorMessage, allOf(contains('"release/2.0"'), contains('"origin"')));
      expect(remoteRefs(), before);
      expect(pushService.pushedBranches, isEmpty);
      expect(pullRequestCreations(gitHub), isEmpty);
    });
  }

  test('a handoff naming another base fails the run before any push', () async {
    runGitSync(bareRepo, ['branch', 'develop', 'main']);
    final before = remoteRefs();
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr));

    final run = await start(runtime, baseDefinition(handoffBase: 'develop'));
    final done = await finished(run.id);

    expect(done.status, WorkflowRunStatus.failed);
    expect(done.errorMessage, allOf(contains('"develop"'), contains('"main"')));
    expect(remoteRefs(), before);
    expect(pushService.pushedBranches, isEmpty);
    expect(pullRequestCreations(gitHub), isEmpty);
  });

  test('a push with no pull-request handoff still checks the base', () async {
    final before = remoteRefs();
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr));

    final run = await start(runtime, baseDefinition(handsOff: false), {'BASE_BRANCH': 'release/2.0'});
    final done = await finished(run.id);

    expect(done.status, WorkflowRunStatus.failed);
    expect(done.errorMessage, allOf(contains('"release/2.0"'), contains('"origin"')));
    expect(remoteRefs(), before);
    expect(pushService.pushedBranches, isEmpty);
    expect(pullRequestCreations(gitHub), isEmpty);
  });

  test('a local ending never checks the pull-request base', () async {
    final before = remoteRefs();
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr, hasRemote: false));

    final run = await start(runtime, baseDefinition(publishWhen: 'PUBLISH == true'), {
      'BRANCH': 'main',
      'BASE_BRANCH': 'release/2.0',
      'PUBLISH': 'false',
    });
    final done = await finished(run.id);

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(dataOf(done)['publish.choice'], 'local');
    expect(remoteRefs(), before);
    expect(pushService.pushedBranches, isEmpty);
    expect(pullRequestCreations(gitHub), isEmpty);
  });

  test('the execution-surface check diffs against the pull-request base', () async {
    pushReleaseBranch(file: '.envrc');
    runGitSync(checkout, ['fetch', 'origin', 'release/1.0:release/1.0']);
    final runtime = await standaloneProcess(configFor(strategy: PrStrategy.githubPr));

    final against = await start(runtime, baseDefinition(handsOff: false, changes: true), {
      'BRANCH': 'release/1.0',
      'BASE_BRANCH': 'release/1.0',
    });
    final done = await finished(against.id);
    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    expect(pullRequestPayload()['base'], 'release/1.0');

    final before = remoteRefs();
    final unnamed = await start(runtime, baseDefinition(handsOff: false), {'BRANCH': 'release/1.0'});
    final held = await settled(unnamed.id, {
      WorkflowRunStatus.awaitingApproval,
      WorkflowRunStatus.completed,
      WorkflowRunStatus.failed,
    });
    expect(held.status, WorkflowRunStatus.awaitingApproval, reason: '${held.errorMessage}');
    expect(WorkflowExecutionSurfaceHold.read(held.contextJson)!.paths, contains('.envrc'));
    expect(remoteRefs(), before);
    expect(pullRequestCreations(gitHub), hasLength(1));
  });

  test('a standalone run that chose publishing pushes its branch at the loop cap and opens no pull request', () async {
    final runtime = await agentProcess();

    final run = await start(runtime, worktreeDefinition(capped: true));
    final done = await finished(run.id);

    expect(done.status, WorkflowRunStatus.failed);
    final data = dataOf(done);
    expect(data['publish.choice'], 'publish');
    final branch = data['_workflow.git.integration_branch'] as String;
    expect(
      done.errorMessage,
      allOf(
        contains("'remediation-loop'"),
        contains('3 gating findings'),
        contains('plan-review.gating_findings_count: 2'),
        contains('architecture-review.gating_findings_count: 1'),
        contains('"$branch"'),
        contains('without a pull request'),
      ),
    );
    expect(pushService.pushedBranches, [branch]);
    final pushed = git(bareRepo, ['rev-parse', 'refs/heads/$branch']);
    expect(data['git.final_revision'], pushed);
    expect(
      runGitSync(bareRepo, ['show', '$pushed:pending.txt']).stdout,
      'left uncommitted\n',
      reason: 'the push takes what the steps left uncommitted, and the final revision includes it',
    );
    expect(data['publish.status'], 'success');
    expect(pullRequestCreations(gitHub), isEmpty);
    expect(File(shipMarker()).existsSync(), isFalse, reason: 'no step after the loop runs');
    await expectLater(
      runtime.workflowService.retry(run.id),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('"remediation-loop"'))),
    );

    await runtime.shutdown();

    expect(git(checkout, ['rev-parse', 'refs/heads/$branch']), pushed);
    expect(branchExists(bareRepo, branch), isTrue);
  });

  test('the remote cleanup of a failed run deletes the branch the cap pushed and keeps the local one', () async {
    final runtime = await agentProcess(deleteRemoteBranchOnFailure: true);

    final run = await start(runtime, worktreeDefinition(capped: true));
    final done = await finished(run.id);
    await runtime.shutdown();

    expect(done.status, WorkflowRunStatus.failed);
    final branch = dataOf(done)['_workflow.git.integration_branch'] as String;
    expect(pushService.pushedBranches, [branch]);
    expect(branchExists(bareRepo, branch), isFalse);
    expect(git(checkout, ['rev-parse', 'refs/heads/$branch']), dataOf(done)['git.final_revision']);
  });

  test('the remote cleanup of a failed run leaves a pushed branch the run did not create', () async {
    runGitSync(checkout, ['branch', 'feat/mine', 'main']);
    runGitSync(bareRepo, ['branch', 'feat/mine', 'main']);
    final runtime = await agentProcess(deleteRemoteBranchOnFailure: true);

    final run = await start(runtime, worktreeDefinition(capped: true, integrationBranch: false), {
      'BRANCH': 'feat/mine',
    });
    final done = await finished(run.id);
    await runtime.shutdown();

    expect(done.status, WorkflowRunStatus.failed);
    expect(pushService.pushedBranches, ['feat/mine']);
    expect(branchExists(bareRepo, 'feat/mine'), isTrue);
  });

  test('a promotion between stories that cannot commit keeps the story on disk, and a retry delivers it', () async {
    fixture.breakCommitSigning(checkout);
    final first = await agentProcess();

    final run = await start(first, storiesDefinition());
    final failed = await finished(run.id);
    await first.shutdown();

    expect(failed.status, WorkflowRunStatus.failed);
    expect(dataOf(failed), allOf(containsPair('pipeline[0].promotion', 'failed'), isNot(contains('publish.status'))));
    final worktree = failed.workflowWorktrees.singleWhere((binding) => binding.path.endsWith('-map-0')).path;
    void expectPendingChangeKept() =>
        expect(File(p.join(worktree, 'one-pending.txt')).readAsStringSync(), 'left uncommitted\n');
    expectPendingChangeKept();
    expect(failed.errorMessage, allOf(contains('Uncommitted changes are kept in '), contains('"$worktree"')));

    // The timeout makes the worktree stale at once, so the start's reaper meets it as well as the teardown sweep.
    final second = await agentProcess(tasks: const TaskConfig(worktreeStaleTimeoutHours: 0));
    expectPendingChangeKept();
    runGitSync(checkout, ['config', 'commit.gpgSign', 'false']);
    await second.workflowService.retry(run.id);
    final done = await finished(run.id);

    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    final published = dataOf(done)['publish.branch'] as String;
    for (final story in ['one', 'two']) {
      expect(git(bareRepo, ['show', '$published:$story.txt']), 'done');
      expect(git(bareRepo, ['show', '$published:$story-pending.txt']), 'left uncommitted');
    }
  });

  for (final capped in [false, true]) {
    test('${capped ? 'a push at the loop cap' : 'a publish'} whose commit of pending changes fails keeps them on disk '
        'across processes', () async {
      fixture.breakCommitSigning(checkout);
      final before = remoteRefs();
      final first = await agentProcess();

      final run = await start(first, worktreeDefinition(capped: capped));
      final failed = await finished(run.id);
      await first.shutdown();

      expect(failed.status, WorkflowRunStatus.failed);
      final data = dataOf(failed);
      final worktree = data['open.worktree_path'] as String;
      expect(p.isWithin(p.join(invocationRepo.path, '.dartclaw', 'worktrees'), worktree), isTrue);
      expect(data['remediate.workdir'], worktree);
      void expectPendingChangeKept() =>
          expect(File(p.join(worktree, 'pending.txt')).readAsStringSync(), 'left uncommitted\n');
      expectPendingChangeKept();
      expect(data['publish.status'], 'failed');
      expect(data['publish.error'], contains('Failed to commit workflow worktree changes'));
      expect(failed.errorMessage, contains('Uncommitted changes are kept in "$worktree"'));
      expect(remoteRefs(), before);

      // The timeout makes the worktree stale at once, so the start's reaper meets it as well as the teardown sweep.
      final second = await agentProcess(tasks: const TaskConfig(worktreeStaleTimeoutHours: 0));
      expectPendingChangeKept();
      await second.shutdown();

      expectPendingChangeKept();
      expect(branchExists(checkout, data['_workflow.git.integration_branch'] as String), isTrue);
    });
  }
}

/// The pull-request creations, leaving out the project service's startup auth probe.
Iterable<GitHubApiRequest> pullRequestCreations(FakeGitHubApi gitHub) =>
    gitHub.requests.where((request) => request.method == 'POST' && request.path == '/repos/acme/app/pulls');
