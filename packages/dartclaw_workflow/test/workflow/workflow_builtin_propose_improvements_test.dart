import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext, mcpStewardPrincipal;
import 'package:dartclaw_runtime/src/runtime/service_wiring.dart' show publishWorkflowBranchWithProjectAuth;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProjectService;
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'execution_surface_test_support.dart' show executionSurfaceService;
import 'workflow_builtin_test_support.dart';

const _remoteUrl = 'https://github.com/acme/acme.git';
const _prUrl = 'https://github.com/acme/acme/pull/7';

/// Admin feedback of three runs, which no store of this suite holds: the reader's queries have their own live tests.
final class _StubSignals implements ImprovementSignalReader {
  new(this._runById, this._runIds);

  final Future<WorkflowRun?> Function(String id) _runById;
  final List<String> _runIds;

  @override
  Future<WorkflowRun?> callingRun({String? sessionId, String? taskId}) => _runById(taskId!);

  @override
  Future<ImprovementSignalBatch> read({
    required String projectId,
    required DateTime after,
    required DateTime until,
  }) async => (
    signals: [
      for (final id in _runIds)
        ImprovementSignal(
          kind: ImprovementSignalKind.feedback,
          runId: id,
          resolution: 'push_back',
          text: 'Read the skills first',
          at: until,
        ),
    ],
    truncated: false,
  );
}

/// Pushes to the local bare repository standing in for the GitHub remote.
final class _BareRepoPush extends RemotePushService {
  new(this.bareRepo);

  final String bareRepo;
  final List<String> pushed = [];

  @override
  Future<String> workflowPushDestination(Project project) async => _remoteUrl;

  @override
  Future<PushResult> push({
    required Project project,
    required String branch,
    String? sourceRevision,
    String? expectedDestination,
  }) async {
    _git(project.localPath, ['push', '-q', bareRepo, '$sourceRevision:refs/heads/$branch']);
    pushed.add(branch);
    return const PushSuccess();
  }
}

String _git(String dir, List<String> args) {
  final result = Process.runSync('git', args, workingDirectory: dir);
  if (result.exitCode != 0) fail('git ${args.join(' ')} failed in $dir: ${result.stderr}');
  return result.stdout as String;
}

void main() {
  final driver = BuiltInWorkflowDriver();
  late String project;
  late String worktree;
  late _BareRepoPush push;
  late List<Map<String, dynamic>> pullRequests;

  setUp(() async {
    await driver.setUp();
    driver.ensureProject('acme');
    project = driver.projectDirectory('acme').path;
    worktree = p.join(driver.tempDir.path, 'worktree');
    final bareRepo = p.join(driver.tempDir.path, 'remote.git');
    _git(driver.tempDir.path, ['init', '-q', '--bare', '-b', 'main', bareRepo]);
    for (final (key, value) in [
      ('user.name', 'Test User'),
      ('user.email', 'test@example.com'),
      ('commit.gpgsign', 'false'),
      ('url.$bareRepo.insteadOf', _remoteUrl),
    ]) {
      _git(project, ['config', key, value]);
    }
    _git(project, ['remote', 'add', 'origin', _remoteUrl]);
    _git(project, ['push', '-q', 'origin', 'main']);
    push = _BareRepoPush(bareRepo);
    pullRequests = [];
  });
  tearDown(driver.tearDown);

  /// The production publish path on a `github-pr` project, with only the push and the GitHub call replaced.
  WorkflowTurnAdapter adapter() => WorkflowTurnAdapter(
    reserveTurn: (_) => Future.value('turn-1'),
    executeTurn: (sessionId, turnId, messages, {required source}) {},
    waitForOutcome: (sessionId, turnId) async => const WorkflowTurnOutcome(status: 'completed'),
    initializeWorkflowGit: ({required runId, required projectId, required baseRef, required perMapItem}) async {
      final branch = 'dartclaw/workflow/$runId';
      // A resumed run initializes again.
      if (!Directory(worktree).existsSync()) _git(project, ['worktree', 'add', '-q', '-b', branch, worktree, 'main']);
      return WorkflowGitIntegrationBranchResult(integrationBranch: branch);
    },
    publishWorkflowBranch:
        ({
          required runId,
          required projectId,
          required branch,
          required pullRequestBase,
          required pushOnly,
          pullRequest,
        }) async => publishWorkflowBranchWithProjectAuth(
          runId: runId,
          projectId: projectId,
          branch: branch,
          pullRequestBase: pullRequestBase,
          pushOnly: pushOnly,
          projectService: FakeProjectService(
            projects: [
              Project(
                id: 'acme',
                name: 'acme',
                remoteUrl: _remoteUrl,
                localPath: project,
                defaultBranch: 'main',
                credentialsRef: 'github',
                status: ProjectStatus.ready,
                pr: const PrConfig(strategy: PrStrategy.githubPr),
                createdAt: DateTime.utc(2026),
              ),
            ],
          ),
          taskService: driver.harness.taskService,
          remotePushService: push,
          prCreator: PrCreator(
            credentials: const CredentialsConfig(
              entries: {'github': CredentialEntry.githubToken(token: 'placeholder-token')},
            ),
            apiRunner: (method, uri, {required headers, body}) async {
              expect((method, uri.path), ('POST', '/repos/acme/acme/pulls'));
              pullRequests.add(jsonDecode(body!) as Map<String, dynamic>);
              return (statusCode: 201, body: jsonEncode({'html_url': _prUrl, 'number': 7}));
            },
          ),
          pullRequest: pullRequest,
          approvedCandidate: workflowApprovedCandidate((await driver.harness.repository.getById(runId))!.contextJson),
        ),
  );

  /// What the skill asks of the agent: read the signals through the real tool, edit [file] when at least three runs
  /// share the correction, and answer with outputs that cite only the runs the tool returned.
  Future<StubResponse> propose(QueuedStep queued, {required List<String> signalRuns, required String file}) async {
    final runId = queued.task.workflowRunId!;
    final tool = ImprovementSignalsTool(
      signals: _StubSignals((_) => driver.harness.repository.getById(runId), signalRuns),
    );
    final result = await tool.callWithContext(
      const {},
      McpCallerContext(authorityId: mcpStewardPrincipal, sourceEvent: 'test', taskId: queued.task.id),
    );
    final answer = jsonDecode((result as ToolResultText).content) as Map<String, dynamic>;
    expect(answer['project'], 'acme');
    final runs = [for (final signal in answer['signals'] as List) (signal as Map)['run_id'] as String];
    final worktreeJson = {
      'path': worktree,
      'branch': 'dartclaw/workflow/$runId',
      'createdAt': DateTime.now().toIso8601String(),
    };
    if (runs.toSet().length < 3) {
      return StubResponse(
        outputs: const {
          'pull_request': {'title': 'No change', 'body': 'Nothing recurs.'},
          'summary': 'Nothing recurs, so no file changed.',
          'skill_suggestions': '',
        },
        worktreeJson: worktreeJson,
      );
    }
    File(p.join(worktree, file))
      ..createSync(recursive: true)
      ..writeAsStringSync('Read the skills first.\n');
    return StubResponse(
      outputs: {
        'pull_request': {
          'title': 'Read the skills before the first edit',
          'body': '## $file\n\nEdits start before the skills are read. Runs: ${runs.join(', ')}.',
        },
        'summary': 'Changed $file.',
        'skill_suggestions': 'andthen:plan: ask for a migration story.',
      },
      worktreeJson: worktreeJson,
    );
  }

  /// The run once it ends or, unless [approved], waits for an approval.
  Future<WorkflowRun> settled(WorkflowService service, String id, {bool approved = false}) async {
    for (var i = 0; i < 1000; i++) {
      final run = (await service.get(id))!;
      if (run.status.terminal || run.status == WorkflowRunStatus.awaitingApproval && !approved) return run;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('Run $id did not settle: ${(await service.get(id))?.toJson()}');
  }

  /// Runs the shipped definition until it settles or asks for an approval.
  Future<({WorkflowService service, WorkflowRun run, List<QueuedTaskRecord> tasks})> run({
    required List<String> signalRuns,
    String file = '.agents/skills/implement/SKILL.md',
  }) async {
    final definition = await driver.loadBuiltIn('propose-improvements.yaml');
    const variables = {'PROJECT': 'acme'};
    final stubs = driver.attachStubs(
      definition: definition,
      context: WorkflowContext(variables: variables),
      responseForStep: (queued) => propose(queued, signalRuns: signalRuns, file: file),
    );
    addTearDown(stubs.cancel);
    final service = executionSurfaceService(driver.harness, adapter());
    addTearDown(service.dispose);
    final started = await service.start(definition, variables, origin: RunOrigin.unknown);
    return (service: service, run: await settled(service, started.id), tasks: stubs.queuedTasks);
  }

  Map<String, dynamic> dataOf(WorkflowRun run) => run.contextJson['data'] as Map<String, dynamic>;

  void expectPullRequest(WorkflowRun done, {required String file}) {
    expect(done.status, WorkflowRunStatus.completed, reason: done.errorMessage);
    final branch = push.pushed.single;
    expect(_git(push.bareRepo, ['diff', '--name-only', 'main', branch]).trim(), file);
    final request = pullRequests.single;
    expect((request['head'], request['base']), (branch, 'main'));
    expect(request['title'], 'Read the skills before the first edit');
    expect(request['body'], allOf([contains(file), contains('run-a'), contains('run-b'), contains('run-c')]));
    expect(dataOf(done)['publish.pr_url'], _prUrl);
    expect(dataOf(done)['skill_suggestions'], contains('andthen:plan'));
  }

  test(
    'the step reads the signals, edits a project file, and publish opens one pull request citing the runs',
    () async {
      const file = '.agents/skills/implement/SKILL.md';
      final result = await run(signalRuns: ['run-a', 'run-b', 'run-c'], file: file);

      expectPullRequest(result.run, file: file);
      final task = result.tasks.single;
      expect(task.projectId, 'acme');
      expect(task.configJson['readOnly'], isNot(isTrue));
      expect(task.configJson['allowedTools'], ['file_read', 'file_write', 'file_edit', 'improvement_signals']);
    },
  );

  for (final file in ['workflows/build.yaml', '.claude/skills/implement/SKILL.md']) {
    test('an edit to $file waits for a person before anything is pushed', () async {
      final result = await run(signalRuns: ['run-a', 'run-b', 'run-c'], file: file);

      expect(result.run.status, WorkflowRunStatus.awaitingApproval, reason: result.run.errorMessage);
      final hold = WorkflowExecutionSurfaceHold.read(result.run.contextJson)!;
      expect(hold.paths, [file]);
      expect([...push.pushed, ...pullRequests], isEmpty);

      await result.service.resume(
        result.run.id,
        resolver: const WorkflowApprovalResolver(
          source: WorkflowApprovalSource.web,
          identity: ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web'),
        ),
        executionSurfaceCandidate: hold.candidate,
      );

      expectPullRequest(await settled(result.service, result.run.id, approved: true), file: file);
      expect(result.tasks, hasLength(1), reason: 'approving publishes the reviewed edit without a second turn');
    });
  }

  test('when nothing recurs the run completes with its summary, no push and no pull request', () async {
    final result = await run(signalRuns: ['run-a', 'run-b']);

    expect(result.run.status, WorkflowRunStatus.completed, reason: result.run.errorMessage);
    expect(dataOf(result.run)['summary'], 'Nothing recurs, so no file changed.');
    expect(dataOf(result.run)['publish.status'], 'unchanged');
    expect(dataOf(result.run)['publish.pr_url'], isEmpty);
    expect([...push.pushed, ...pullRequests], isEmpty);
  });
}
