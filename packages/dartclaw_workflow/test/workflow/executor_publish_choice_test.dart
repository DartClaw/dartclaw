// WorkflowExecutor publish choice: when `gitStrategy.publish.when` is decided, how the host's local-ending statement
// is enforced, and how a run whose choice is `local` ends.
@Tags(['component'])
library;

import 'dart:async';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OnFailurePolicy,
        OutputConfig,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowGitException,
        WorkflowGitLandingResult,
        WorkflowGitPublishResult,
        WorkflowGitStrategy,
        WorkflowPublishStatus,
        WorkflowRun,
        WorkflowStep,
        WorkflowTurnAdapter,
        WorkflowVariable;
import 'package:dartclaw_workflow/src/workflow/workflow_run_repository.dart' show WorkflowRunOwnershipLost;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';

const _integrationBranch = 'dartclaw/workflow/run/integration';

const _discover = WorkflowStep(
  id: 'discover',
  name: 'Discover',
  prompts: ['Discover'],
  outputs: {'run_scope': OutputConfig()},
);
const _build = WorkflowStep(id: 'build', name: 'Build', prompts: ['Build']);
const _ship = WorkflowStep(id: 'ship', name: 'Ship', prompts: ['Ship'], entryGate: 'publish.choice == publish');

void main() {
  final h = WorkflowExecutorHarness();
  late List<String> published;
  late List<({String runId, String projectId, String branch, String baseRef})> landed;
  late List<String> cleanedUp;

  /// Every dispatched step, with the choice the stored run held while the step was running.
  late List<({String stepId, Object? choice})> dispatched;
  late Map<String, Map<String, dynamic>> stepOutputs;

  /// The task status a step ends in, `accepted` for a step not named here.
  late Map<String, TaskStatus> stepEndings;
  late StreamSubscription<TaskStatusChangedEvent> steps;

  setUp(() async {
    await h.setUp();
    published = [];
    landed = [];
    cleanedUp = [];
    dispatched = [];
    stepOutputs = {};
    stepEndings = {};
    steps = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((e) async {
      await Future<void>.delayed(Duration.zero);
      final stepId = (await h.stepIdForTask(e.taskId))!;
      final run = (await h.repository.getById((await h.taskService.get(e.taskId))!.workflowRunId!))!;
      dispatched.add((stepId: stepId, choice: _data(run)['publish.choice']));
      if (stepEndings[stepId] case final status?) {
        await h.completeTaskWithOutcome(e.taskId, finalStatus: status);
      } else {
        await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', outputs: stepOutputs[stepId] ?? const {});
      }
    });
  });
  tearDown(() async {
    await steps.cancel();
    await h.tearDown();
  });

  WorkflowDefinition publishing({
    List<WorkflowStep> steps = const [],
    WorkflowGitStrategy strategy = const WorkflowGitStrategy(publish: true),
  }) => WorkflowDefinition(
    name: 'publish-choice',
    description: 'Publish choice',
    gitStrategy: strategy,
    steps: steps,
    variables: const {'PROJECT': WorkflowVariable(required: false), 'BRANCH': WorkflowVariable(required: false)},
  );

  /// A host that records what it was asked to publish, [land] and clean up.
  WorkflowTurnAdapter host({Future<WorkflowGitLandingResult> Function()? land = _lands}) => standardTurnAdapter(
    integrationBranch: _integrationBranch,
    publishWorkflowBranch:
        ({
          required runId,
          required projectId,
          required branch,
          required pullRequestBase,
          required pushOnly,
          pullRequest,
        }) async {
          published.add(branch);
          return WorkflowGitPublishResult(
            status: WorkflowPublishStatus.success,
            branch: branch,
            remote: 'origin',
            prUrl: '',
          );
        },
    landWorkflowBranch: land == null
        ? null
        : ({required runId, required projectId, required branch, required baseRef, required moveBase}) {
            landed.add((runId: runId, projectId: projectId, branch: branch, baseRef: baseRef));
            return land();
          },
    cleanupWorkflowGit: ({required runId, required projectId, required status, required preserveWorktrees}) async =>
        cleanedUp.add(status),
  );

  Future<WorkflowRun> insert(
    WorkflowDefinition definition, {
    String id = 'run-1',
    Map<String, Object> data = const {},
    Map<String, String> variables = const {},
    WorkflowRunStatus status = WorkflowRunStatus.running,
  }) async {
    final allVariables = {'PROJECT': 'my-project', 'BRANCH': 'main', ...variables};
    final run = h
        .makeRun(definition)
        .copyWith(
          id: id,
          status: status,
          variablesJson: allVariables,
          contextJson: WorkflowContext(data: {...data}, variables: allVariables).toJson(),
        );
    await h.repository.insert(run);
    return run;
  }

  /// Executes [run] from its stored context and position in a fresh executor, as a start, resume or retry does.
  Future<WorkflowRun> execute(WorkflowRun run, {WorkflowTurnAdapter? adapter}) async {
    final running = run.copyWith(status: WorkflowRunStatus.running, errorMessage: null);
    await h.repository.update(running);
    await h
        .makeExecutor(turnAdapter: adapter ?? host())
        .execute(
          running,
          WorkflowDefinition.fromJson(running.definitionJson),
          WorkflowContext.fromJson(running.contextJson),
          startFromStepIndex: running.currentStepIndex,
        );
    return (await h.repository.getById(run.id))!;
  }

  test('publish.choice is recorded once, before the first gate that reads it', () async {
    stepOutputs['discover'] = {'run_scope': 'story'};
    stepEndings['build'] = TaskStatus.cancelled;
    final conditional = publishing(
      steps: [_discover, _build, _ship],
      strategy: const WorkflowGitStrategy(publish: true, publishWhen: 'PUBLISH == true || run_scope == plan'),
    );

    final paused = await execute(await insert(conditional, variables: const {'PUBLISH': 'false'}));

    expect(paused.status, WorkflowRunStatus.paused);
    expect(dispatched, [
      (stepId: 'discover', choice: null),
      (stepId: 'build', choice: 'local'),
    ], reason: 'recorded after the step it reads and before the next step, which has no gate to force it');

    dispatched.clear();
    stepEndings.clear();
    final resumed = await execute(
      paused.copyWith(
        contextJson: {
          ...paused.contextJson,
          'data': {..._data(paused), 'run_scope': 'plan'},
        },
      ),
    );

    expect(resumed.status, WorkflowRunStatus.completed);
    expect(_data(resumed), allOf(containsPair('run_scope', 'plan'), containsPair('publish.choice', 'local')));
    expect(dispatched, [(stepId: 'build', choice: 'local')], reason: 'the gate reads the recorded choice');
    expect(published, isEmpty);

    dispatched.clear();
    final unconditional = await execute(await insert(publishing(steps: [_build, _ship]), id: 'no-when'));

    expect(unconditional.status, WorkflowRunStatus.completed);
    expect(dispatched, [(stepId: 'build', choice: 'publish'), (stepId: 'ship', choice: 'publish')]);
    expect(published, ['main']);

    dispatched.clear();
    final unpublished = await execute(
      await insert(
        publishing(steps: [_build], strategy: const WorkflowGitStrategy()),
        id: 'no-publish',
      ),
    );

    expect(unpublished.status, WorkflowRunStatus.completed);
    expect(dispatched, [(stepId: 'build', choice: null)]);
    expect(_data(unpublished).keys.where((key) => key.startsWith('publish.')), isEmpty);
    expect(published, ['main'], reason: 'only the unconditional run published');
    expect(landed, isEmpty);
  });

  test('a local choice where a local ending is unavailable fails the run before the next step', () async {
    stepOutputs['discover'] = {'run_scope': 'story'};
    final definition = publishing(
      steps: [_discover, _build],
      strategy: const WorkflowGitStrategy(publish: true, publishWhen: 'run_scope == plan'),
    );

    final failed = await execute(await insert(definition, data: const {'publish.local_ending': 'unavailable'}));

    expect(failed.status, WorkflowRunStatus.failed);
    expect(failed.errorMessage, allOf(contains('"my-project"'), contains('can only publish')));
    expect(_data(failed), containsPair('publish.choice', 'local'));
    expect(dispatched.map((step) => step.stepId), ['discover']);

    final retried = await execute(failed);

    expect(retried.status, WorkflowRunStatus.failed);
    expect(retried.errorMessage, failed.errorMessage);
    expect(dispatched.map((step) => step.stepId), ['discover'], reason: 'the recorded choice still rules the run out');
    expect(published, isEmpty);
    expect(landed, isEmpty);
  });

  test('a run that chooses publish runs on where a local ending is unavailable', () async {
    stepOutputs['discover'] = {'run_scope': 'story'};
    final definition = publishing(
      steps: [_discover, _ship],
      strategy: const WorkflowGitStrategy(publish: true, publishWhen: 'publish.local_ending == unavailable'),
    );

    final run = await execute(await insert(definition, data: const {'publish.local_ending': 'unavailable'}));

    expect(run.status, WorkflowRunStatus.completed);
    expect(dispatched.map((step) => step.stepId), ['discover', 'ship']);
    expect(published, ['main']);
  });

  test('a condition whose output never arrives is decided at the gate that reads the choice', () async {
    final definition = publishing(
      steps: [
        _discover.copyWith(entryGate: 'DISCOVER == yes'),
        _build,
        _ship,
      ],
      strategy: const WorkflowGitStrategy(publish: true, publishWhen: 'run_scope isEmpty'),
    );

    final run = await execute(await insert(definition));

    expect(run.status, WorkflowRunStatus.completed);
    expect(dispatched, [(stepId: 'build', choice: null), (stepId: 'ship', choice: 'publish')]);
  });

  test('a condition whose output never arrives is decided at completion when no gate reads the choice', () async {
    final definition = publishing(
      steps: [
        _discover.copyWith(entryGate: 'DISCOVER == yes'),
        _build,
      ],
      strategy: const WorkflowGitStrategy(publish: true, publishWhen: 'run_scope == plan'),
    );

    final run = await execute(await insert(definition));

    expect(run.status, WorkflowRunStatus.completed);
    expect(dispatched, [(stepId: 'build', choice: null)]);
    expect(_data(run), allOf(containsPair('publish.choice', 'local'), containsPair('publish.status', 'local')));
    expect(published, isEmpty);
  });

  test('a condition on an output its step failed to produce fails the run instead of ending it either way', () async {
    stepEndings['discover'] = TaskStatus.failed;
    final definition = publishing(
      steps: [
        _discover.copyWith(onFailure: OnFailurePolicy.continueWorkflow),
        _build,
      ],
      strategy: const WorkflowGitStrategy(integrationBranch: true, publish: true, publishWhen: 'run_scope == plan'),
    );

    final run = await execute(await insert(definition));

    expect(run.status, WorkflowRunStatus.failed);
    expect(run.errorMessage, allOf(contains('"run_scope"'), contains('"discover" failed to produce')));
    expect(dispatched.map((step) => step.stepId), ['discover', 'build']);
    expect(_data(run), isNot(contains('publish.choice')));
    expect(published, isEmpty);
    expect(landed, isEmpty);
  });

  group('ending locally', () {
    const integrating = WorkflowGitStrategy(integrationBranch: true, publish: true, publishWhen: 'PUBLISH == true');

    /// Runs a definition with no steps, so that only its local ending remains.
    Future<WorkflowRun> endLocally(
      String id, {
      WorkflowGitStrategy strategy = integrating,
      WorkflowTurnAdapter? adapter,
    }) async => execute(
      await insert(
        publishing(strategy: strategy),
        id: id,
        variables: const {'PUBLISH': 'false'},
      ),
      adapter: adapter,
    );

    test('a local ending lands the integration branch and completes without publishing', () async {
      final landedRun = await endLocally('landed');

      expect(landedRun.status, WorkflowRunStatus.completed);
      expect(landed, [(runId: 'landed', projectId: 'my-project', branch: _integrationBranch, baseRef: 'main')]);
      expect(_data(landedRun), allOf(containsPair('publish.status', 'local'), containsPair('publish.branch', 'main')));
      expect(_data(landedRun), isNot(contains('publish.local_reason')));
      expect(cleanedUp, ['completed']);

      final keptRun = await endLocally(
        'kept',
        adapter: host(land: () async => const WorkflowGitLandingResult.kept('"main" gained a commit')),
      );

      expect(keptRun.status, WorkflowRunStatus.completed);
      expect(landed, hasLength(2));
      expect(
        _data(keptRun),
        allOf(
          containsPair('publish.status', 'local'),
          containsPair('publish.branch', _integrationBranch),
          containsPair('publish.local_reason', '"main" gained a commit'),
        ),
      );

      final hostlessRun = await endLocally('no-callback', adapter: host(land: null));

      expect(hostlessRun.status, WorkflowRunStatus.completed);
      expect(
        _data(hostlessRun),
        allOf(
          containsPair('publish.status', 'local'),
          containsPair('publish.branch', _integrationBranch),
          containsPair('publish.local_reason', contains('"main"')),
        ),
      );

      final branchlessRun = await endLocally(
        'no-integration',
        strategy: const WorkflowGitStrategy(publish: true, publishWhen: 'PUBLISH == true'),
      );

      expect(branchlessRun.status, WorkflowRunStatus.completed);
      expect(
        _data(branchlessRun),
        allOf(containsPair('publish.status', 'local'), containsPair('publish.branch', 'main')),
      );
      expect(_data(branchlessRun), isNot(contains('publish.local_reason')));
      expect(landed, hasLength(2), reason: 'there is no integration branch to land');

      expect(published, isEmpty);
    });

    test('a landing that throws fails the run and keeps its worktrees', () async {
      final run = await endLocally(
        'throwing',
        adapter: host(land: () async => throw const WorkflowGitException('cannot commit pending changes')),
      );

      expect(run.status, WorkflowRunStatus.failed);
      expect(run.errorMessage, allOf(contains('local ending failed'), contains('cannot commit pending changes')));
      expect(landed, hasLength(1));
      expect(cleanedUp, isEmpty, reason: 'the worktree holds the only copy of the uncommitted work');
      expect(
        _data(run),
        allOf(
          containsPair('publish.status', 'failed'),
          containsPair('publish.branch', _integrationBranch),
          containsPair('publish.error', contains('cannot commit pending changes')),
        ),
      );
      expect(published, isEmpty);
    });

    test('a run cancelled before its ending lands nothing', () async {
      final definition = publishing();
      final run = await insert(
        definition,
        data: const {'publish.choice': 'local', '_workflow.git.integration_branch': _integrationBranch},
      );
      await h.repository.update(run.copyWith(status: WorkflowRunStatus.cancelled));

      await expectLater(
        h.makeExecutor(turnAdapter: host()).execute(run, definition, WorkflowContext.fromJson(run.contextJson)),
        throwsA(isA<WorkflowRunOwnershipLost>()),
      );

      expect(landed, isEmpty);
      expect(published, isEmpty);
      expect((await h.repository.getById(run.id))?.status, WorkflowRunStatus.cancelled);
    });
  });
}

Future<WorkflowGitLandingResult> _lands() async => const WorkflowGitLandingResult.landed();

Map<String, dynamic> _data(WorkflowRun run) =>
    (run.contextJson['data'] as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{};
