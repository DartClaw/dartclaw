import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show DartclawRuntime, PushResult, PushSuccess, RemotePushService;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OutputConfig,
        OutputFormat,
        WorkflowDefinition,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowRun,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowVariable;
import 'package:dartclaw_workflow/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../helpers/fake_github_api.dart';
import 'headless_runtime_test_support.dart';

const _remoteUrl = 'https://github.com/acme/app.git';
const _token = 'placeholder-token';
const _shipTitle = 'Add search';
const _shipBody = '## Ship summary\n\nAdds search.';
const _prUrl = 'https://github.com/acme/app/pull/7';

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
  late InMemoryWorkflowRunRepository workflowRuns;
  late InMemoryTaskRepository tasks;
  late _BareRepoPushService pushService;
  late FakeGitHubApi gitHub;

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
    runGitSync(fixture.reposDir.path, ['init', '--bare', '-b', 'main', bareRepo]);
    final seed = fixture.seedGitRepo('seed');
    runGitSync(seed.path, ['push', bareRepo, 'main']);
    // The clone a remote-backed config project lives in. Every fetch and push
    // publish makes to the GitHub remote lands in the bare repository instead.
    checkout = p.join(tempDir.path, 'projects', 'app');
    runGitSync(fixture.reposDir.path, ['clone', bareRepo, checkout]);
    runGitSync(checkout, ['config', 'user.name', 'Test User']);
    runGitSync(checkout, ['config', 'user.email', 'test@example.com']);
    runGitSync(checkout, ['config', 'url.$bareRepo.insteadOf', _remoteUrl]);
    runGitSync(checkout, ['remote', 'set-url', 'origin', _remoteUrl]);
    workflowRuns = InMemoryWorkflowRunRepository();
    tasks = InMemoryTaskRepository();
    pushService = _BareRepoPushService(bareRepo);
  });

  /// A config project on the GitHub remote, or with [hasRemote] false a
  /// local-path project on the same checkout.
  DartclawConfig configFor({required PrStrategy strategy, bool hasRemote = true}) => fixture.config(
    credentials: const CredentialsConfig(entries: {'github': CredentialEntry.githubToken(token: _token)}),
    projects: ProjectConfig(
      definitions: {
        'app': ProjectDefinition(
          id: 'app',
          remote: hasRemote ? _remoteUrl : null,
          localPath: hasRemote ? null : checkout,
          branch: 'main',
          credentials: 'github',
          pr: PrConfig(strategy: strategy, draft: true),
        ),
      },
    ),
  );

  /// One zero-server process, composed the way `dartclaw workflow run` and
  /// `resume --standalone` compose it: no `PrCreator` is injected. The run and
  /// task stores outlive it, as the standalone file store does across processes.
  Future<DartclawRuntime> standaloneProcess(DartclawConfig config) async {
    final environment = {'HOME': p.join(tempDir.path, 'fake-home')};
    final staging = await DartclawRuntime.stageHeadless(
      config,
      dataDir: tempDir.path,
      runWorkflowSkillsBootstrap: false,
      environment: environment,
      skillProvisionerEnvironment: environment,
      runtimeCwd: invocationRepo.path,
      harnessFactory: harnessFactoryFor(() => FakeAgentHarness()),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      taskRepositoryFactory: (_) => tasks,
      workflowRunRepositoryFactory: (_) => workflowRuns,
      agentExecutionRepositoryFactory: (_) => InMemoryAgentExecutionRepository(),
      workflowStepExecutionRepositoryFactory: (_) => InMemoryWorkflowStepExecutionRepository(),
      executionRepositoryTransactorFactory: (_) => const InMemoryExecutionRepositoryTransactor(),
      stderrLine: (_) {},
      exitFn: unexpectedExit,
      providerAuthPreflight: FakeProviderAuthPreflight(),
      remotePushServiceOverride: pushService,
    );
    final runtime = await staging.completeForExecution({config.agent.provider});
    addTearDown(runtime.shutdown);
    return runtime;
  }

  WorkflowDefinition definition({bool approvalGate = false, String? handoffPath}) => WorkflowDefinition(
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
      // Stands in for the built-ins' `ship` step, which hands publish the pull
      // request in place of opening it.
      WorkflowStep(
        id: 'ship',
        name: 'Ship',
        taskType: WorkflowTaskType.bash,
        prompts: [
          if (handoffPath == null)
            "printf '%s' '${jsonEncode({'title': _shipTitle, 'body': _shipBody})}'"
          else
            "printf '%s' '$handoffPath'",
        ],
        outputs: {'pull_request': OutputConfig(format: handoffPath == null ? OutputFormat.json : OutputFormat.path)},
      ),
      if (approvalGate)
        const WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Ship it?']),
    ],
  );

  Future<WorkflowRun> start(DartclawRuntime runtime, WorkflowDefinition definition) =>
      runtime.workflowService.start(definition, const {'PROJECT': 'app'}, origin: const RunOrigin(surface: 'cli'));

  Future<WorkflowRun> settled(String runId, Set<WorkflowRunStatus> statuses) async {
    WorkflowRun? current;
    await waitFor(() {
      unawaited(workflowRuns.getById(runId).then((value) => current = value));
      return current != null && statuses.contains(current!.status);
    }, timeout: const Duration(seconds: 20));
    return current!;
  }

  Future<WorkflowRun> finished(String runId) => settled(runId, {WorkflowRunStatus.completed, WorkflowRunStatus.failed});

  Map<String, dynamic> dataOf(WorkflowRun run) => run.contextJson['data'] as Map<String, dynamic>;

  void expectShipPullRequest(WorkflowRun done) {
    expect(done.status, WorkflowRunStatus.completed, reason: '${done.errorMessage}');
    final create = pullRequestCreations(gitHub).single;
    expect(create.host, 'api.github.com');
    expect(create.authorization, 'Bearer $_token');
    final payload = jsonDecode(create.body) as Map<String, dynamic>;
    expect(payload['title'], _shipTitle);
    expect(payload['body'], endsWith(_shipBody));
    expect(payload['draft'], isTrue);
    expect(payload['base'], 'main');
    expect(payload['head'], pushService.pushedBranches.single);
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
  });

  test('a github-pr project with no remote opens no pull request and fails the publish that promised one', () async {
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
    final prepared = (runGitSync(checkout, ['rev-parse', 'main']).stdout as String).trim();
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
    expect((runGitSync(bareRepo, ['rev-parse', 'refs/heads/$branch']).stdout as String).trim(), next);
  });
}

/// The pull-request creations, leaving out the project service's startup auth probe.
Iterable<GitHubApiRequest> pullRequestCreations(FakeGitHubApi gitHub) =>
    gitHub.requests.where((request) => request.method == 'POST' && request.path == '/repos/acme/app/pulls');
