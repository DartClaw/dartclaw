// WorkflowExecutor publish recovery: publish failure preservation, publish
// boundary matrix (missing callback/vars/branch, failure, exception), and
// awaitingApproval hold preserves worktree and context evidence.
@Tags(['component'])
library;

import 'package:dartclaw_core/dartclaw_core.dart' show ReviewResolver, ReviewResolverKind;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OnFailurePolicy,
        OutputConfig,
        OutputFormat,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowApprovalRequestedEvent,
        WorkflowApprovalResolver,
        WorkflowApprovalSource,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowExecutionSurfaceHold,
        WorkflowGitException,
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowPullRequest,
        WorkflowGitStrategy,
        WorkflowRun,
        WorkflowService,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowTurnAdapter,
        WorkflowTurnOutcome,
        WorkflowVariable,
        WorkflowWorktreeBinding,
        SessionService,
        workflowApprovedCandidate;
import 'package:dartclaw_workflow/src/workflow/workflow_approval_policy.dart' show workflowApprovalsContextKey;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';
import 'execution_surface_test_support.dart';

void main() {
  executionSurfacePublishTests();
  final h = WorkflowExecutorHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  group('publish failure preserves inspectable recovery state', () {
    // RESTART-IDEMPOTENCY / FR3-AC2: publish failure must not destroy worktree/branch/artifact
    // evidence. The run transitions to failed (not completed), so _cleanupWorkflowGit is not
    // invoked — the run, its context, and any bound worktrees remain readable for recovery.

    test('publish failure transitions run to failed without cleanup of worktree evidence', () async {
      final cleanupCalls = <({bool preserveWorktrees})>[];
      final publishExecutor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          publishWorkflowBranch: ({
            required runId,
            required projectId,
            required branch,
            required pullRequestBase,
            required pushOnly,
            pullRequest,
          }) async => throw const WorkflowGitException('push failed: remote rejected'),
          cleanupWorkflowGit:
              ({required runId, required projectId, required status, required preserveWorktrees}) async {
                cleanupCalls.add((preserveWorktrees: preserveWorktrees));
              },
        ),
      );

      final definition = WorkflowDefinition(
        name: 'publish-fail',
        description: 'Publish failure preservation test',
        gitStrategy: const WorkflowGitStrategy(publish: true),
        steps: const [],
        variables: {'PROJECT': const WorkflowVariable(required: false)},
      );

      final run = WorkflowRun(
        id: 'publish-fail-run',
        definitionName: definition.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        variablesJson: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'},
        definitionJson: definition.toJson(),
        workflowWorktree: const WorkflowWorktreeBinding(
          key: 'publish-fail-run',
          path: '/tmp/worktrees/wf-publish-fail',
          branch: 'dartclaw/workflow/publish-fail/integration',
          workflowRunId: 'publish-fail-run',
        ),
      );
      await h.repository.insert(run);

      await publishExecutor.execute(
        run,
        definition,
        WorkflowContext(variables: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'}),
      );

      final finalRun = await h.repository.getById(run.id);
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));
      expect(finalRun?.errorMessage, contains('push failed'));
      expect(cleanupCalls, isEmpty, reason: 'worktree/artifact evidence must not be cleaned up on publish failure');
    });

    test('publish failure run retains its run id, error message, and inspectable context', () async {
      final publishExecutor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          publishWorkflowBranch: ({
            required runId,
            required projectId,
            required branch,
            required pullRequestBase,
            required pushOnly,
            pullRequest,
          }) async => throw const WorkflowGitException('network unreachable'),
        ),
      );

      final definition = WorkflowDefinition(
        name: 'publish-fail-context',
        description: 'Publish failure context preservation',
        gitStrategy: const WorkflowGitStrategy(publish: true),
        steps: const [],
        variables: {'PROJECT': const WorkflowVariable(required: false)},
      );

      final run = WorkflowRun(
        id: 'publish-fail-ctx-run',
        definitionName: definition.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        variablesJson: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'},
        definitionJson: definition.toJson(),
        contextJson: const {
          'prior-step.status': 'accepted',
          'step.prior-step.outcome': 'succeeded',
          'data': <String, dynamic>{'prior-step.status': 'accepted', 'step.prior-step.outcome': 'succeeded'},
          'variables': <String, dynamic>{},
        },
      );
      await h.repository.insert(run);

      await publishExecutor.execute(
        run,
        definition,
        WorkflowContext(variables: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'}),
      );

      final finalRun = await h.repository.getById(run.id);
      expect(finalRun?.id, equals('publish-fail-ctx-run'));
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));
      expect(finalRun?.errorMessage, contains('network unreachable'));
    });

    test('a failed publish result stays in the failed run context', () async {
      final publishExecutor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          publishWorkflowBranch:
              ({
                required runId,
                required projectId,
                required branch,
                required pullRequestBase,
                required pushOnly,
                pullRequest,
              }) async => WorkflowGitPublishResult(
                status: WorkflowPublishStatus.failed,
                branch: branch,
                remote: 'origin',
                prUrl: '',
                error: 'GitHub PR creation failed (HTTP 422)',
              ),
        ),
      );
      final definition = WorkflowDefinition(
        name: 'publish-fail-result',
        description: 'Publish failure result in context',
        gitStrategy: const WorkflowGitStrategy(publish: true),
        steps: const [],
        variables: {'PROJECT': const WorkflowVariable(required: false)},
      );
      final run = WorkflowRun(
        id: 'publish-fail-result-run',
        definitionName: definition.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        variablesJson: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'},
        definitionJson: definition.toJson(),
      );
      await h.repository.insert(run);

      await publishExecutor.execute(
        run,
        definition,
        WorkflowContext(variables: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'}),
      );

      final finalRun = await h.repository.getById(run.id);
      expect(finalRun?.status, WorkflowRunStatus.failed);
      final data = finalRun!.contextJson['data'] as Map<String, dynamic>;
      expect(data['publish.status'], 'failed');
      expect(data['publish.branch'], 'feature/test');
      expect(data['publish.error'], 'GitHub PR creation failed (HTTP 422)');
    });
  });

  group('publish boundary matrix', () {
    WorkflowDefinition makePublishDef({String? id}) => WorkflowDefinition(
      name: id ?? 'publish-boundary',
      description: 'Publish boundary test',
      gitStrategy: const WorkflowGitStrategy(publish: true),
      steps: const [],
      variables: {'PROJECT': const WorkflowVariable(required: false)},
    );

    Future<WorkflowRun?> runPublish({
      required WorkflowTurnAdapter adapter,
      required Map<String, String> variables,
      String? defId,
    }) async {
      final def = makePublishDef(id: defId);
      final id = 'pb-${defId ?? 'run'}-${DateTime.now().microsecondsSinceEpoch}';
      final run = WorkflowRun(
        id: id,
        definitionName: def.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        variablesJson: variables,
        definitionJson: def.toJson(),
      );
      await h.repository.insert(run);
      final publishExecutor = h.makeExecutor(turnAdapter: adapter);
      await publishExecutor.execute(run, def, WorkflowContext(variables: variables));
      final settled = await h.repository.getById(id);
      // Cleanup keeps the uncommitted work of a run on this record, so no failure may leave it out.
      expect(
        settled?.contextJson['data'],
        allOf(containsPair('publish.status', 'failed'), containsPair('publish.error', isNotEmpty)),
      );
      return settled;
    }

    final baseAdapter = WorkflowTurnAdapter(
      reserveTurn: (_) => Future.value('turn-1'),
      executeTurn: (sessionId, turnId, messages, {required source}) {},
      waitForOutcome: (sessionId, turnId) async => const WorkflowTurnOutcome(status: 'completed'),
    );

    test('missing publishWorkflowBranch callback marks run failed', () async {
      final finalRun = await runPublish(
        adapter: baseAdapter,
        variables: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'},
        defId: 'no-callback',
      );
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));
      expect(finalRun?.errorMessage, contains('publish callback'));
    });

    test('missing PROJECT marks run failed', () async {
      final finalRun = await runPublish(
        adapter: standardTurnAdapter(
          turnId: 't',
          publishWorkflowBranch:
              ({
                required runId,
                required projectId,
                required branch,
                required pullRequestBase,
                required pushOnly,
                pullRequest,
              }) async => WorkflowGitPublishResult(
                status: WorkflowPublishStatus.success,
                branch: branch,
                remote: 'origin',
                prUrl: '',
              ),
        ),
        variables: const {'BRANCH': 'feature/test'},
        defId: 'no-project',
      );
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));
      expect(finalRun?.errorMessage, contains('PROJECT'));
    });

    test('missing BRANCH marks run failed', () async {
      final finalRun = await runPublish(
        adapter: standardTurnAdapter(
          turnId: 't',
          publishWorkflowBranch:
              ({
                required runId,
                required projectId,
                required branch,
                required pullRequestBase,
                required pushOnly,
                pullRequest,
              }) async => WorkflowGitPublishResult(
                status: WorkflowPublishStatus.success,
                branch: branch,
                remote: 'origin',
                prUrl: '',
              ),
        ),
        variables: const {'PROJECT': 'my-project'},
        defId: 'no-branch',
      );
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));
      expect(finalRun?.errorMessage, contains('branch'));
    });

    test('callback returning status=failed marks run failed', () async {
      final finalRun = await runPublish(
        adapter: standardTurnAdapter(
          turnId: 't',
          publishWorkflowBranch:
              ({
                required runId,
                required projectId,
                required branch,
                required pullRequestBase,
                required pushOnly,
                pullRequest,
              }) async => WorkflowGitPublishResult(
                status: WorkflowPublishStatus.failed,
                branch: branch,
                remote: 'origin',
                prUrl: '',
                error: 'remote rejected',
              ),
        ),
        variables: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'},
        defId: 'status-failed',
      );
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));
      expect(finalRun?.errorMessage, contains('remote rejected'));
    });

    test('callback throwing exception marks run failed', () async {
      final finalRun = await runPublish(
        adapter: standardTurnAdapter(
          turnId: 't',
          publishWorkflowBranch: ({
            required runId,
            required projectId,
            required branch,
            required pullRequestBase,
            required pushOnly,
            pullRequest,
          }) async => throw const WorkflowGitException('network unreachable'),
        ),
        variables: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'},
        defId: 'callback-throws',
      );
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));
      expect(finalRun?.errorMessage, contains('network unreachable'));
    });
  });

  group('the end of a run', () {
    const branch = 'feature/test';
    const variables = {'PROJECT': 'my-project', 'BRANCH': branch};
    WorkflowDefinition publishingAfter(String command) => WorkflowDefinition(
      name: 'final-revision',
      description: 'Publishes a branch',
      gitStrategy: const WorkflowGitStrategy(publish: true),
      steps: [
        WorkflowStep(id: 'build', name: 'Build', taskType: WorkflowTaskType.bash, prompts: [command]),
      ],
    );
    final publishing = publishingAfter('true');
    final failing = publishingAfter('exit 7');

    Future<WorkflowRun> endOf(
      WorkflowDefinition definition, {
      required Future<String?> Function(String branch) tip,
      Future<void> Function()? onPublish,
      Future<List<String>> Function()? uncommitted,
      WorkflowPublishStatus status = WorkflowPublishStatus.success,
      String id = 'run-1',
    }) async {
      final run = h
          .makeRun(definition)
          .copyWith(
            id: id,
            variablesJson: variables,
            contextJson: WorkflowContext(variables: variables).toJson(),
          );
      await h.repository.insert(run);
      final adapter = standardTurnAdapter(
        captureWorkflowBranchSha: ({required projectId, required branch}) {
          expect(projectId, 'my-project');
          return tip(branch);
        },
        uncommittedWorktrees: ({required runId, required projectId}) async => await uncommitted?.call() ?? const [],
        publishWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required pullRequestBase,
              required pushOnly,
              pullRequest,
            }) async {
              await onPublish?.call();
              return WorkflowGitPublishResult(
                status: status,
                branch: branch,
                remote: 'origin',
                prUrl: '',
                error: status == WorkflowPublishStatus.failed ? 'cannot commit pending changes' : null,
              );
            },
      );
      await h.makeExecutor(turnAdapter: adapter).execute(run, definition, WorkflowContext(variables: variables));
      return (await h.repository.getById(id))!;
    }

    Map<String, dynamic> data(WorkflowRun run) => run.contextJson['data'] as Map<String, dynamic>;

    test('final revision is recorded after publish and at a failed end', () async {
      var tip = 'a' * 40;
      Future<String?> read(String ref) async => ref == 'refs/heads/$branch' ? tip : null;

      final completed = await endOf(publishing, tip: read, onPublish: () async => tip = 'b' * 40);

      expect(completed.status, WorkflowRunStatus.completed);
      expect(data(completed), containsPair('git.final_revision', 'b' * 40));

      final failed = await endOf(failing, tip: read, id: 'run-2');

      expect(failed.status, WorkflowRunStatus.failed);
      expect(data(failed), containsPair('git.final_revision', 'b' * 40));
    });

    test('an unreadable branch leaves the final revision out and the run error as it was', () async {
      final unknown = await endOf(failing, tip: (_) async => null);
      final throwing = await endOf(
        failing,
        tip: (_) async => throw const WorkflowGitException('git is not there'),
        id: 'run-2',
      );

      for (final run in [unknown, throwing]) {
        expect(run.status, WorkflowRunStatus.failed);
        expect(run.errorMessage, allOf(contains('exited with code 7'), isNot(contains('git is not there'))));
        expect(data(run), isNot(contains('git.final_revision')));
      }
    });

    test('a failed publish names the worktrees that keep uncommitted changes', () async {
      final run = await endOf(
        publishing,
        tip: (_) async => 'a' * 40,
        status: WorkflowPublishStatus.failed,
        uncommitted: () async => ['/wt/one', '/wt/two'],
      );

      expect(
        run.errorMessage,
        'publish failed: cannot commit pending changes. Uncommitted changes are kept in "/wt/one", "/wt/two".',
      );
      expect(data(run), containsPair('publish.error', 'cannot commit pending changes'));

      final unlistable = await endOf(
        publishing,
        tip: (_) async => 'a' * 40,
        status: WorkflowPublishStatus.failed,
        uncommitted: () async => throw const WorkflowGitException('git is not there'),
        id: 'run-2',
      );

      expect(unlistable.errorMessage, 'publish failed: cannot commit pending changes');
    });
  });

  group('a run resumed after its publish was recorded', () {
    const variables = {'PROJECT': 'my-project', 'BRANCH': 'feature/test'};
    const definition = WorkflowDefinition(
      name: 'published',
      description: 'Publishes a branch',
      gitStrategy: WorkflowGitStrategy(publish: true),
      steps: [],
    );

    Future<(WorkflowRun, int)> resume(Map<String, Object?> published) async {
      final context = WorkflowContext(
        data: {'publish.branch': 'feature/test', 'publish.remote': 'origin', ...published},
        variables: variables,
      );
      final run = h.makeRun(definition).copyWith(variablesJson: variables, contextJson: context.toJson());
      await h.repository.insert(run);
      var publishes = 0;
      final executor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          publishWorkflowBranch:
              ({
                required runId,
                required projectId,
                required branch,
                required pullRequestBase,
                required pushOnly,
                pullRequest,
              }) async {
                publishes++;
                return WorkflowGitPublishResult(
                  status: WorkflowPublishStatus.failed,
                  branch: branch,
                  remote: 'origin',
                  prUrl: '',
                  error: 'A pull request already exists',
                );
              },
        ),
      );
      await executor.execute(run, definition, context);
      return ((await h.repository.getById(run.id))!, publishes);
    }

    test('completes with the pull request it opened and publishes nothing again', () async {
      final (run, publishes) = await resume(const {
        'publish.status': 'success',
        'publish.pr_url': 'https://github.com/acme/app/pull/7',
      });

      expect(run.status, WorkflowRunStatus.completed, reason: run.errorMessage);
      expect(publishes, 0);
      expect(
        run.contextJson['data'],
        allOf(
          containsPair('publish.status', 'success'),
          containsPair('publish.pr_url', 'https://github.com/acme/app/pull/7'),
        ),
      );
    });

    for (final published in const [
      {'publish.status': 'success', 'publish.pr_url': ''},
      {'publish.status': 'failed', 'publish.pr_url': 'https://github.com/acme/app/pull/7'},
    ]) {
      test('publishes again when it recorded $published', () async {
        final (run, publishes) = await resume(published);

        expect(publishes, 1);
        expect(run.status, WorkflowRunStatus.failed);
      });
    }
  });

  group('awaitingApproval hold preserves worktree/context evidence', () {
    // APPROVAL-HOLD / FR3-AC5: the approval hold transition does not call
    // _cleanupWorkflowGit, so worktree bindings and context are preserved.

    test('needsInput hold transitions to awaitingApproval without losing prior-step context', () async {
      final approvalRequests = <WorkflowApprovalRequestedEvent>[];
      final evSub = h.eventBus.on<WorkflowApprovalRequestedEvent>().listen(approvalRequests.add);
      final localSessionService = SessionService(baseDir: h.sessionsDir);

      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        final task = await h.taskService.get(e.taskId);
        if (task == null) return;
        final session = await localSessionService.createSession(type: SessionType.task);
        await h.taskService.updateFields(task.id, sessionId: session.id);
        await h.seedStepOutcome(e.taskId, outcome: 'needsInput', reason: 'human decision required');
        await h.completeTask(e.taskId);
      });

      final definition = WorkflowDefinition(
        name: 'hold-preservation',
        description: 'Hold preservation test',
        steps: const [
          WorkflowStep(id: 'review-gate', name: 'Review Gate', prompts: ['Review and approve']),
        ],
      );

      final preContext = WorkflowContext(data: {'prior-impl.status': 'accepted', 'prior-impl.tokenCount': 100});

      final run = WorkflowRun(
        id: 'hold-preservation-run',
        definitionName: definition.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        definitionJson: definition.toJson(),
        contextJson: preContext.toJson(),
      );
      await h.repository.insert(run);

      await h.executor.execute(run, definition, preContext);

      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      await evSub.cancel();

      final finalRun = await h.repository.getById(run.id);
      expect(finalRun?.status, equals(WorkflowRunStatus.awaitingApproval));
      expect(approvalRequests, hasLength(1));
      expect(approvalRequests.first.stepId, equals('review-gate'));
      final data = finalRun?.contextJson['data'] as Map?;
      expect(data?['prior-impl.status'], equals('accepted'));
      expect(data?['prior-impl.tokenCount'], equals(100));
    });
  });

  group('completion path honors gitStrategy.cleanup', () {
    Future<List<bool>> runCompletionAndCaptureCleanup(WorkflowGitStrategy? strategy) async {
      final cleanupCalls = <bool>[];
      final executor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          cleanupWorkflowGit:
              ({required runId, required projectId, required status, required preserveWorktrees}) async {
                cleanupCalls.add(preserveWorktrees);
              },
        ),
      );

      final definition = WorkflowDefinition(
        name: 'cleanup-config',
        description: 'Cleanup config flow',
        gitStrategy: strategy,
        steps: const [],
        variables: {'PROJECT': const WorkflowVariable(required: false)},
      );
      final run = WorkflowRun(
        id: 'cleanup-config-${strategy?.cleanup ?? 'default'}',
        definitionName: definition.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        variablesJson: const {'PROJECT': 'my-project'},
        definitionJson: definition.toJson(),
      );
      await h.repository.insert(run);
      await executor.execute(run, definition, WorkflowContext(variables: const {'PROJECT': 'my-project'}));
      return cleanupCalls;
    }

    test('default (no cleanup block) → preserveWorktrees=false', () async {
      expect(await runCompletionAndCaptureCleanup(null), equals([false]));
    });

    test('cleanup.enabled: true → preserveWorktrees=false', () async {
      expect(await runCompletionAndCaptureCleanup(const WorkflowGitStrategy(cleanup: true)), equals([false]));
    });

    test('cleanup.enabled: false → preserveWorktrees=true', () async {
      expect(await runCompletionAndCaptureCleanup(const WorkflowGitStrategy(cleanup: false)), equals([true]));
    });

    test('malformed persisted definition preserves worktrees', () async {
      final cleanupCalls = <bool>[];
      final executor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          cleanupWorkflowGit:
              ({required runId, required projectId, required status, required preserveWorktrees}) async {
                cleanupCalls.add(preserveWorktrees);
              },
        ),
      );

      const definition = WorkflowDefinition(
        name: 'cleanup-config-malformed',
        description: 'Cleanup config parse failure',
        gitStrategy: WorkflowGitStrategy(cleanup: true),
        steps: [],
        variables: {'PROJECT': WorkflowVariable(required: false)},
      );
      final run = WorkflowRun(
        id: 'cleanup-config-malformed',
        definitionName: definition.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        variablesJson: const {'PROJECT': 'my-project'},
        definitionJson: const {'steps': 'not-a-list'},
      );
      await h.repository.insert(run);

      await executor.execute(run, definition, WorkflowContext(variables: const {'PROJECT': 'my-project'}));

      expect(cleanupCalls, equals([true]));
    });
  });

  group('publish.pullRequest hands the step-authored pull request to publish', () {
    const definition = WorkflowDefinition(
      name: 'publish-authored-pr',
      description: 'Authored pull request publish',
      gitStrategy: WorkflowGitStrategy(publish: true, publishPullRequest: 'pull_request'),
      steps: [],
      variables: {'PROJECT': WorkflowVariable(required: false)},
    );

    Future<(WorkflowRun?, List<WorkflowPullRequest?>)> runWith(
      Map<String, dynamic> data, {
      WorkflowPublishStatus status = WorkflowPublishStatus.success,
      List<String> warnings = const [],
    }) async {
      final received = <WorkflowPullRequest?>[];
      final executor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          publishWorkflowBranch:
              ({
                required runId,
                required projectId,
                required branch,
                required pullRequestBase,
                required pushOnly,
                pullRequest,
              }) async {
                received.add(pullRequest);
                return WorkflowGitPublishResult(
                  status: status,
                  branch: branch,
                  remote: 'origin',
                  prUrl: status == WorkflowPublishStatus.success ? 'https://github.com/u/r/pull/1' : '',
                  warnings: warnings,
                  heldPaths: const ['.mcp.json'],
                  heldCandidate: 'candidate-1',
                );
              },
        ),
      );
      final run = WorkflowRun(
        id: 'publish-authored-pr-run',
        definitionName: definition.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        variablesJson: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'},
        definitionJson: definition.toJson(),
      );
      await h.repository.insert(run);
      await executor.execute(
        run,
        definition,
        WorkflowContext(data: data, variables: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'}),
      );
      return (await h.repository.getById(run.id), received);
    }

    test('passes the named context value as the pull request', () async {
      final (finalRun, received) = await runWith({
        'pull_request': {'title': 'Ship feature X', 'body': 'Why.\n\n## Ship summary\n\nPRD: -'},
      });

      expect(finalRun?.status, WorkflowRunStatus.completed);
      expect(received.single?.title, 'Ship feature X');
      expect(received.single?.body, endsWith('## Ship summary\n\nPRD: -'));
    });

    test('fails the run without publishing when the named value is not a pull request', () async {
      final (finalRun, received) = await runWith({
        'pull_request': {'title': 'Ship feature X', 'body': '  '},
      });

      expect(finalRun?.status, WorkflowRunStatus.failed);
      expect(finalRun?.errorMessage, contains('"pull_request"'));
      expect(received, isEmpty);
    });

    group('from a pull-request.json handoff', () {
      late Directory handoff;
      setUp(() => handoff = Directory.systemTemp.createTempSync('publish_handoff_'));
      tearDown(() => handoff.deleteSync(recursive: true));

      String writeHandoff({Object? schemaVersion = '2'}) {
        File(p.join(handoff.path, 'login.png')).writeAsBytesSync([1, 2, 3]);
        final file = File(p.join(handoff.path, 'pull-request.json'))
          ..writeAsStringSync(
            jsonEncode({
              'schemaVersion': schemaVersion,
              'base': 'main',
              'head': 'feature/test',
              'headSha': 'a' * 40,
              'title': 'Ship feature X',
              'body': '![Login](login.png)\n\n## Ship summary\n\nPRD: -',
              'attachments': [
                {'path': 'login.png', 'alt': 'Login'},
              ],
            }),
          );
        return file.path;
      }

      test('hands publish the validated handoff and records its warnings', () async {
        final (finalRun, received) = await runWith(
          {'pull_request': writeHandoff()},
          warnings: const ['login.png was not uploaded: gh is not installed'],
        );

        expect(finalRun?.status, WorkflowRunStatus.completed);
        expect(received.single?.title, 'Ship feature X');
        expect(received.single?.handoff?.attachments.single.path, 'login.png');
        expect(
          finalRun?.contextJson['data'],
          containsPair('publish.warnings', ['login.png was not uploaded: gh is not installed']),
        );
      });

      test('fails the run without publishing when the handoff is invalid, naming the field', () async {
        final (finalRun, received) = await runWith({'pull_request': writeHandoff(schemaVersion: '1')});

        expect(finalRun?.status, WorkflowRunStatus.failed);
        expect(finalRun?.errorMessage, allOf(contains('"pull_request"'), contains('schemaVersion')));
        expect(received, isEmpty);
      });

      test('a held publish lists the handoff\'s attachments', () async {
        final (finalRun, _) = await runWith({'pull_request': writeHandoff()}, status: WorkflowPublishStatus.held);

        expect(finalRun?.status, WorkflowRunStatus.awaitingApproval);
        final hold = WorkflowExecutionSurfaceHold.read(finalRun!.contextJson)!;
        expect(hold.attachments, ['login.png']);
        expect(hold.message, contains('Pull request attachments: login.png.'));
      });
    });
  });

  group('a handoff producer that hands nothing off fails the run', () {
    /// Runs a publishing workflow whose only step, `close-out`, declares [outputs] and ends [outcome] with [reason].
    Future<({WorkflowRun run, int publishCalls, List<WorkflowApprovalRequestedEvent> approvals})> runProducer({
      required String outcome,
      required String reason,
      Map<String, OutputConfig> outputs = const {
        'handoff': OutputConfig(format: OutputFormat.path, schema: {'type': 'string', 'minLength': 1}),
      },
      WorkflowApprovalPolicy policy = WorkflowApprovalPolicy.manual,
      OnFailurePolicy onFailure = OnFailurePolicy.fail,
    }) async {
      var publishCalls = 0;
      final executor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          publishWorkflowBranch:
              ({
                required runId,
                required projectId,
                required branch,
                required pullRequestBase,
                required pushOnly,
                pullRequest,
              }) async {
                publishCalls++;
                return WorkflowGitPublishResult(
                  status: WorkflowPublishStatus.success,
                  branch: branch,
                  remote: 'origin',
                  prUrl: '',
                );
              },
        ),
      );
      final definition = WorkflowDefinition(
        name: 'publish-handoff',
        description: 'Handoff producer',
        gitStrategy: const WorkflowGitStrategy(publish: true, publishPullRequest: 'handoff'),
        steps: [
          WorkflowStep(
            id: 'close-out',
            name: 'Close Out',
            prompts: const ['Close out the branch'],
            outputs: outputs,
            onFailure: onFailure,
            maxRetries: onFailure == OnFailurePolicy.retry ? 1 : null,
          ),
        ],
        variables: {'PROJECT': const WorkflowVariable(required: false)},
      );
      final approvals = <WorkflowApprovalRequestedEvent>[];
      final approvalSub = h.eventBus.on<WorkflowApprovalRequestedEvent>().listen(approvals.add);
      final taskSub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        event,
      ) async {
        await Future<void>.delayed(Duration.zero);
        await h.seedStepOutcome(event.taskId, outcome: outcome, reason: reason);
        await h.completeTask(event.taskId);
      });
      const variables = {'PROJECT': 'my-project', 'BRANCH': 'feature/test'};
      final context = WorkflowContext(variables: variables);
      final run = WorkflowRun(
        id: 'publish-handoff-run',
        definitionName: definition.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        variablesJson: variables,
        definitionJson: definition.toJson(),
        contextJson: {...context.toJson(), workflowApprovalsContextKey: policy.yamlValue},
      );
      await h.repository.insert(run);
      await executor.execute(run, definition, context);
      await taskSub.cancel();
      await approvalSub.cancel();
      return (run: (await h.repository.getById(run.id))!, publishCalls: publishCalls, approvals: approvals);
    }

    group("the handoff producer's needsInput fails the run under every approval policy", () {
      for (final policy in WorkflowApprovalPolicy.values) {
        for (final onFailure in OnFailurePolicy.values) {
          test('${policy.yamlValue}, onFailure ${onFailure.name}', () async {
            final result = await runProducer(
              outcome: 'needsInput',
              reason: 'S03 is not done',
              policy: policy,
              onFailure: onFailure,
            );

            expect(result.run.status, WorkflowRunStatus.failed);
            expect(result.run.errorMessage, contains('S03 is not done'));
            expect(result.publishCalls, 0);
            expect(result.approvals, isEmpty);
            final data = result.run.contextJson['data'] as Map<String, dynamic>;
            expect(data.keys.where((key) => key.startsWith('_approval.')), isEmpty);
          });
        }
      }

      test('a step that produces another output still holds under manual', () async {
        final result = await runProducer(
          outcome: 'needsInput',
          reason: 'pick a name',
          outputs: const {'summary': OutputConfig(format: OutputFormat.text)},
        );

        expect(result.run.status, WorkflowRunStatus.awaitingApproval);
        expect(result.approvals.single.stepId, 'close-out');
      });
    });

    test('fails without publishing when the handoff producer left no handoff, naming its reason', () async {
      final result = await runProducer(
        outcome: 'succeeded',
        reason: 'nothing to ship',
        outputs: const {'handoff': OutputConfig(format: OutputFormat.path)},
      );

      expect(result.run.status, WorkflowRunStatus.failed);
      expect(result.run.errorMessage, allOf(contains('"close-out"'), contains('nothing to ship')));
      expect(result.publishCalls, 0);
    });
  });

  group('resolving a publish hold keeps the final step status', () {
    const definition = WorkflowDefinition(
      name: 'publish-hold-status',
      description: 'Publish hold resolution',
      gitStrategy: WorkflowGitStrategy(publish: true),
      steps: [
        WorkflowStep(id: 'prepare', name: 'Prepare', taskType: WorkflowTaskType.bash, prompts: ['true']),
      ],
    );
    const variables = {'PROJECT': 'my-project', 'BRANCH': 'feature/test'};

    Future<(WorkflowRun, WorkflowService, List<String?>)> heldRun() async {
      final approvedCandidates = <String?>[];
      final adapter = standardTurnAdapter(
        publishWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required pullRequestBase,
              required pushOnly,
              pullRequest,
            }) async {
              final approved = workflowApprovedCandidate((await h.repository.getById(runId))!.contextJson);
              approvedCandidates.add(approved);
              return WorkflowGitPublishResult(
                status: approved == null ? WorkflowPublishStatus.held : WorkflowPublishStatus.success,
                branch: branch,
                remote: 'origin',
                prUrl: '',
                heldPaths: const ['.mcp.json'],
                heldCandidate: 'candidate-1',
              );
            },
      );
      final context = WorkflowContext(variables: variables);
      final run = h
          .makeRun(definition)
          .copyWith(contextJson: {'_workflow.approvals': 'manual', ...context.toJson()}, variablesJson: variables);
      await h.repository.insert(run);
      await h.makeExecutor(turnAdapter: adapter).execute(run, definition, context);
      final held = (await h.repository.getById(run.id))!;
      expect(held.status, WorkflowRunStatus.awaitingApproval);
      expect(held.contextJson['data'], containsPair('prepare.status', 'success'));
      final service = executionSurfaceService(h, adapter);
      addTearDown(service.dispose);
      return (held, service, approvedCandidates);
    }

    test('approving the reviewed candidate records the approval, not a new step status', () async {
      final (held, service, approvedCandidates) = await heldRun();

      await service.resume(
        held.id,
        resolver: const WorkflowApprovalResolver(
          source: WorkflowApprovalSource.web,
          identity: ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web'),
        ),
        executionSurfaceCandidate: WorkflowExecutionSurfaceHold.read(held.contextJson)!.candidate,
      );
      await waitForExecutionSurfaceStatus(h, WorkflowRunStatus.completed);

      final data = (await h.repository.getById(held.id))!.contextJson['data'] as Map<String, dynamic>;
      expect(data, containsPair('prepare.status', 'success'));
      expect(data, containsPair('prepare.approval.status', 'approved'));
      expect(approvedCandidates, [null, 'candidate-1']);
    });

    test('cancelling the hold records the rejection, not a new step status', () async {
      final (held, service, _) = await heldRun();

      await service.cancel(
        held.id,
        feedback: 'no',
        resolver: const WorkflowApprovalResolver(
          source: WorkflowApprovalSource.web,
          identity: ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web'),
        ),
      );

      final cancelled = (await h.repository.getById(held.id))!;
      expect(cancelled.status, WorkflowRunStatus.cancelled);
      final data = cancelled.contextJson['data'] as Map<String, dynamic>;
      expect(data, containsPair('prepare.status', 'success'));
      expect(data, containsPair('prepare.approval.status', 'rejected'));
    });
  });
}
