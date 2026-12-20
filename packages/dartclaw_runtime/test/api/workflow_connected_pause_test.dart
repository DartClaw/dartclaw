import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show DartclawRuntime, ResolvedAssets;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../auth/auth_test_support.dart' show FakeConnectionInfo;
import '../runtime/headless_runtime_test_support.dart' show HeadlessRuntimeFixture;

const _deadline = Duration(seconds: 10);

void main() {
  test("pause stops only this run's queued and running children", () async {
    final fixture = await _ConnectedFixture.setUp(poolSize: 4);
    final other = await fixture.start('other', steps: [_agent('other')]);
    final otherWorker = await fixture.workerFor(other.id, 0);
    final run = await fixture.start(
      'held',
      steps: [_agent('first'), _agent('second'), _agent('third')],
      parallel: true,
    );
    await _until(() async => (await fixture.tasks(run.id)).length == 3);
    final queued = (await fixture.tasks(run.id)).first;
    final claim = _Block();
    fixture.taskRepository.beforeClaim[queued.id] = claim;
    addTearDown(claim.release);
    final dispatch = fixture.runtime.taskExecutor!.pollOnce();
    await claim.reached.future.timeout(_deadline);
    final tasks = await fixture.tasks(run.id);
    expect(tasks.singleWhere((task) => task.id == queued.id).status, TaskStatus.queued);
    final workers = [
      for (final task in tasks.where((t) => t.status == TaskStatus.running))
        await fixture.workerForTask(task.id, poll: false),
    ];
    expect(workers, hasLength(2));

    final checkpoint = (await fixture.read(run.id))!;
    final pause = fixture.control(run.id, 'pause');
    final cancelled = Future.wait(workers.map((worker) => worker.cancellation.future));
    expect(
      await Future.any([pause.then((r) => 'pause replied ${r.statusCode}'), cancelled.then((_) => 'both cancelling')]),
      'both cancelling',
    );
    expect((await fixture.read(run.id))!.currentStepIndex, checkpoint.currentStepIndex);
    expect((await fixture.runtime.taskService.get(queued.id))!.status, TaskStatus.cancelled);
    claim.release();
    await dispatch;
    workers.first.finish();
    otherWorker.completeSuccess();
    await fixture.waitForStatus(other.id, WorkflowRunStatus.completed);
    expect(workers.last.hasPendingTurn, isTrue);
    expect((await fixture.control(run.id, 'resume')).statusCode, 409);
    await fixture.runtime.taskExecutor!.pollOnce();
    expect((await fixture.runtime.taskService.get(queued.id))!.status, TaskStatus.cancelled);
    final queuedSession = (await fixture.runtime.taskService.get(queued.id))!.sessionId;
    expect(queuedSession, isNotNull);
    expect(fixture.workers.any((worker) => worker.lastSessionId == queuedSession), isFalse);
    workers.last.finish();
    expect((await pause).statusCode, 200);
  });

  test('resume retries an interrupted parallel member before a skipped sibling', () async {
    final fixture = await _ConnectedFixture.setUp();
    final run = await fixture.start(
      'parallel-with-skip',
      parallel: true,
      steps: [
        _agent('edit'),
        const WorkflowStep(id: 'skip', name: 'Skip', prompts: ['Skip'], entryGate: 'missing == true'),
      ],
    );
    final old = await fixture.workerFor(run.id, 0);
    final oldId = (await fixture.tasks(run.id)).single.id;
    final pause = fixture.control(run.id, 'pause');
    await _expectCancellation(pause, old);
    old.finish();
    expect((await pause).statusCode, 200);
    final held = (await fixture.read(run.id))!;
    expect(held.currentStepIndex, 0);
    expect(workflowContextValue(held, 'step.skip.outcome'), 'skipped');

    expect((await fixture.control(run.id, 'resume')).statusCode, 200);
    final fresh = await fixture.replacement(run.id, excluding: {oldId});
    fresh.completeSuccess();
    await fixture.waitForStatus(run.id, WorkflowRunStatus.completed);
    expect((await fixture.tasks(run.id)).map((task) => task.stepIndex), [0, 0]);
  });

  test('pause waits for a worker starting before its task is claimed', () async {
    final fixture = await _ConnectedFixture.setUp();
    final startup = _Block();
    final teardown = _Block();
    addTearDown(startup.release);
    addTearDown(teardown.release);
    final run = await fixture.start('starting', steps: [_agent('edit')]);
    await _until(() async => (await fixture.tasks(run.id)).isNotEmpty);
    final nextWorker = fixture.workers.length;
    fixture.workerBlocks[nextWorker] = (startup: startup, teardown: teardown);
    final dispatch = fixture.runtime.taskExecutor!.pollOnce();
    await startup.reached.future.timeout(_deadline);
    final pause = fixture.control(run.id, 'pause');
    pause.ignore();
    await _until(() async => (await fixture.tasks(run.id)).single.status == TaskStatus.cancelled);
    await pumpEventQueue();
    final pendingDuringStartup = (await fixture.read(run.id))!.executionStopPending;
    startup.release();
    await teardown.reached.future.timeout(_deadline);
    final pendingDuringTeardown = (await fixture.read(run.id))!.executionStopPending;
    teardown.release();
    await dispatch;

    expect(pendingDuringStartup, isTrue);
    expect(pendingDuringTeardown, isTrue);
    expect((await pause).statusCode, 200);
    expect(fixture.workers[nextWorker].lastSessionId, isNull);
  });

  test('pause reports an uncontained host worker released before checkpoint ownership settles', () async {
    final fixture = await _ConnectedFixture.setUp(contained: false);
    final run = await fixture.start('released', steps: [_agent('edit', output: 'answer')]);
    final worker = await fixture.workerFor(run.id, 0);
    final checkpointWrite = _Block();
    fixture.repository.beforeAdvance[run.id] = checkpointWrite;
    addTearDown(checkpointWrite.release);
    await worker.beginFinalizer();
    worker.finish({'answer': 'old'});
    await checkpointWrite.reached.future.timeout(_deadline);
    await fixture.runtime.taskExecutor!.drain();
    expect(worker.isRootProcessTerminationConfirmed, isTrue);
    final settled = (await fixture.tasks(run.id)).single;
    expect(settled.status, TaskStatus.accepted);
    final taskId = settled.id;
    final deletion = await fixture.runtime.server!.handler(
      Request(
        'DELETE',
        Uri.parse('http://localhost/api/tasks/$taskId'),
        headers: {'host': 'localhost'},
        context: {'shelf.io.connection_info': FakeConnectionInfo('127.0.0.1')},
      ),
    );
    expect(deletion.statusCode, 409);
    expect((await fixture.tasks(run.id)).single.id, taskId);

    final pause = fixture.control(run.id, 'pause');
    await fixture.waitForStatus(run.id, WorkflowRunStatus.paused);
    checkpointWrite.release();
    final response = await pause;
    expect(response.statusCode, 409);
    expect(await response.readAsString(), contains(taskId));
    expect((await fixture.control(run.id, 'resume')).statusCode, 409);
    expect((await fixture.tasks(run.id)).map((task) => task.id), [taskId]);
  });

  test('pause refuses checkout handoff after recovering a run with a prior terminal task', () async {
    final runs = _RunRepository();
    final tasks = _TaskRepository();
    const runId = 'inherited-run';
    const previousTaskId = 'settled-before-restart';
    final startedAt = DateTime.utc(2026, 12, 10);
    final definition = WorkflowDefinition(
      name: 'recovered',
      description: 'Recover a saved workflow',
      steps: [_agent('first'), _agent('second')],
    );
    await runs.insert(
      WorkflowRun(
        id: runId,
        definitionName: definition.name,
        definitionJson: definition.toJson(),
        status: WorkflowRunStatus.running,
        currentStepIndex: 1,
        startedAt: startedAt,
        updatedAt: startedAt,
        origin: const RunOrigin(surface: 'api'),
      ),
    );
    await tasks.insert(
      Task(
        id: previousTaskId,
        title: 'Prior attempt',
        description: 'Completed in the previous runtime',
        createdAt: startedAt,
        completedAt: startedAt,
        status: TaskStatus.accepted,
        workflowRunId: runId,
        stepIndex: 0,
      ),
    );

    final fixture = await _ConnectedFixture.setUp(repository: runs, taskRepository: tasks);
    final worker = await fixture.replacement(runId, excluding: {previousTaskId});
    final pause = fixture.control(runId, 'pause');
    await _expectCancellation(pause, worker);
    worker.finish();
    final refusal = await pause;
    expect(refusal.statusCode, 409);
    expect(await refusal.readAsString(), contains(previousTaskId));
    expect((await fixture.control(runId, 'resume')).statusCode, 409);
    expect((await fixture.read(runId))!.currentStepIndex, 1);
    expect((await fixture.tasks(runId)).map((task) => task.status), [TaskStatus.cancelled, TaskStatus.accepted]);
  });

  test('a held foreach keeps nested entry-gate outcomes out of run context', () async {
    final fixture = await _ConnectedFixture.setUp();
    final run = await fixture.start('foreach-with-skip', steps: _foreachSteps(1, skipFirst: true));
    await fixture.prepareItems(run.id);
    final worker = await fixture.foreachWorker(run.id, 0);
    final pause = fixture.control(run.id, 'pause');
    await _expectCancellation(pause, worker);
    worker.finish();
    expect((await pause).statusCode, 200);

    final held = (await fixture.read(run.id))!;
    expect(held.contextJson['step.skip.outcome'], 'skipped');
    expect(held.contextJson['data'], isNot(contains('step.skip.outcome')));
    final mirror = File(p.join(fixture.data.path, 'workflows', 'runs', run.id, 'context.json'));
    expect(mirror.readAsStringSync(), isNot(contains('step.skip.outcome')));
  });

  test('pause cancels a foreach task whose insert was in flight at the hold', () async {
    final fixture = await _ConnectedFixture.setUp(poolSize: 2);
    final insert = _Block();
    final inserted = Completer<String>();
    fixture.taskRepository.beforeInsert = (task) async {
      if (task.workflowStepExecution?.mapIterationIndex == 1) await insert.wait();
    };
    fixture.taskRepository.afterInsert = (task) {
      if (task.workflowStepExecution?.mapIterationIndex == 1) inserted.complete(task.id);
    };
    addTearDown(insert.release);
    final run = await fixture.start('late-insert', mode: WorkflowGitWorktreeMode.shared, steps: _foreachSteps(2));
    await fixture.prepareItems(run.id);
    await insert.reached.future.timeout(_deadline);
    final first = await fixture.foreachWorker(run.id, 0);
    final firstAborted = Completer<void>();
    fixture.repository.afterUpdate = (candidate, updated) async {
      if (candidate.id == run.id && candidate.executionStopPending && !updated && !firstAborted.isCompleted) {
        firstAborted.complete();
      }
    };

    final pause = fixture.control(run.id, 'pause');
    await _expectCancellation(pause, first);
    first.finish();
    await fixture.runtime.taskExecutor!.drain();
    await firstAborted.future.timeout(_deadline);
    await pumpEventQueue();
    insert.release();
    final lateTaskId = await inserted.future.timeout(_deadline);

    expect((await pause).statusCode, 200);
    final lateTask = (await fixture.tasks(run.id)).singleWhere((task) => task.id == lateTaskId);
    expect(lateTask.status, TaskStatus.cancelled);
  });

  test('pause mirrors the accepted foreach checkpoint without the rejected sibling output', () async {
    final fixture = await _ConnectedFixture.setUp(poolSize: 2);
    final run = await fixture.start('racing-answers', mode: WorkflowGitWorktreeMode.shared, steps: _foreachSteps(2));
    await fixture.prepareItems(run.id);
    final first = await fixture.foreachWorker(run.id, 0);
    final second = await fixture.foreachWorker(run.id, 1);
    await first.beginFinalizer();
    await second.beginFinalizer();

    final afterFirstCommit = _Block();
    final beforeSecondCommit = _Block();
    addTearDown(afterFirstCommit.release);
    addTearDown(beforeSecondCommit.release);
    fixture.repository.afterUpdate = (candidate, updated) async {
      if (updated &&
          candidate.status == WorkflowRunStatus.running &&
          workflowContextValue(candidate, 'edit[0].answer') == 'accepted-first' &&
          !afterFirstCommit.reached.isCompleted) {
        await afterFirstCommit.wait();
      }
    };
    fixture.repository.beforeUpdate = (candidate) async {
      if (workflowContextValue(candidate, 'edit[1].answer') == 'rejected-second' &&
          !beforeSecondCommit.reached.isCompleted) {
        await beforeSecondCommit.wait();
      }
    };
    first.finish({'answer': 'accepted-first'});
    await afterFirstCommit.reached.future.timeout(_deadline);
    second.finish({'answer': 'rejected-second'});
    await fixture.runtime.taskExecutor!.drain();
    await pumpEventQueue();

    final pause = fixture.control(run.id, 'pause');
    await fixture.waitForStatus(run.id, WorkflowRunStatus.paused);
    afterFirstCommit.release();
    final mirror = File(p.join(fixture.data.path, 'workflows', 'runs', run.id, 'context.json'));
    await _until(() async => mirror.readAsStringSync().contains('accepted-first'));
    await beforeSecondCommit.reached.future.timeout(_deadline);
    beforeSecondCommit.release();
    expect((await pause).statusCode, 200);
    final held = (await fixture.read(run.id))!;
    expect(workflowContextValue(held, 'edit[0].answer'), 'accepted-first');
    expect(workflowContextValue(held, 'edit[1].answer'), isNull);
    expect(mirror.readAsStringSync(), isNot(contains('rejected-second')));
  });

  test('pause requests agent cancellation while a parallel Bash step is still running', () async {
    final fixture = await _ConnectedFixture.setUp();
    final ready = File(p.join(fixture.data.path, 'bash-ready'));
    final release = File(p.join(fixture.data.path, 'bash-release'));
    final exited = File(p.join(fixture.data.path, 'bash-exited'));
    addTearDown(() => release.createSync());
    final run = await fixture.start(
      'mixed',
      parallel: true,
      steps: [
        _agent('edit'),
        WorkflowStep(
          id: 'shell',
          name: 'Shell',
          taskType: WorkflowTaskType.bash,
          timeoutSeconds: 20,
          prompts: [
            'touch "${ready.path}"; while [ ! -e "${release.path}" ]; do sleep 0.02; done; touch "${exited.path}"',
          ],
        ),
      ],
    );
    final worker = await fixture.workerFor(run.id, 0);
    await _until(() async => ready.existsSync());

    final pause = fixture.control(run.id, 'pause');
    await worker.cancellation.future.timeout(const Duration(seconds: 5));
    expect((await fixture.tasks(run.id)).single.status, TaskStatus.cancelled);
    expect(exited.existsSync(), isFalse);
    worker.finish();
    release.createSync();
    expect((await pause).statusCode, 200);
    expect(exited.existsSync(), isTrue);
  });

  test('confirmed stop gates pause and resume in both checkouts', () async {
    for (final mode in [WorkflowGitWorktreeMode.inline, WorkflowGitWorktreeMode.shared]) {
      final fixture = await _ConnectedFixture.setUp();
      final run = await fixture.start('held', steps: [_agent('edit')], mode: mode);
      final worker = await fixture.workerFor(run.id, 0);
      final directory = fixture.checkout(worker, mode);
      final marker = File(p.join(directory, 'editing.txt'));
      worker.writeMarker('before hold\n');
      final pause = fixture.control(run.id, 'pause');
      await _expectCancellation(pause, worker);
      expect((await fixture.tasks(run.id)).single.status, TaskStatus.cancelled);
      worker.allowCancelToReturn();
      await worker.stopAcknowledged.future.timeout(_deadline);
      worker.writeMarker('after cancelled row\n');
      final refusal = await fixture.control(run.id, 'resume');
      expect(refusal.statusCode, 409);
      expect(await refusal.readAsString(), contains('Retry'));
      expect((await fixture.read(run.id))!.status, WorkflowRunStatus.paused);
      expect(await fixture.tasks(run.id), hasLength(1));
      expect(worker.hasPendingTurn, isTrue);
      worker.finish();
      expect((await pause).statusCode, 200);
      await fixture.runtime.taskExecutor!.pollOnce();
      expect(await fixture.tasks(run.id), hasLength(1));
      expect(marker.readAsStringSync(), 'before hold\nafter cancelled row\n');
    }
  });

  test('pause preserves a shared worktree bound while the old task is stopping', () async {
    final fixture = await _ConnectedFixture.setUp();
    final run = await fixture.start('held', steps: [_agent('edit')], mode: WorkflowGitWorktreeMode.shared);
    final bindingWrite = _Block();
    fixture.repository.beforeBinding[run.id] = bindingWrite;
    addTearDown(bindingWrite.release);
    await fixture.waitForTasks(run.id, (tasks) => tasks.any((task) => task.status == TaskStatus.running));
    await bindingWrite.reached.future.timeout(_deadline);
    final taskId = (await fixture.tasks(run.id)).single.id;

    final pause = fixture.control(run.id, 'pause');
    await fixture.waitForTasks(run.id, (tasks) => tasks.single.status == TaskStatus.cancelled);
    expect((await fixture.control(run.id, 'resume')).statusCode, 409);
    bindingWrite.release();
    final response = await pause;
    expect(response.statusCode, 200, reason: await response.readAsString());
    final binding = (await fixture.repository.getWorktreeBindings(run.id)).single;
    File(p.join(binding.path, 'editing.txt')).writeAsStringSync('operator edit');

    expect((await fixture.control(run.id, 'resume')).statusCode, 200);
    final replacement = await fixture.replacement(run.id, excluding: {taskId});
    expect(
      fixture.checkout(replacement, WorkflowGitWorktreeMode.shared),
      Directory(binding.path).resolveSymbolicLinksSync(),
    );
    expect(replacement.readMarker(), 'operator edit');
  });

  test('unconfirmed stop reports its task and refuses subsequent resume', () async {
    final fixture = await _ConnectedFixture.setUp(poolSize: 2);
    final run = await fixture.start('held', steps: [_agent('first'), _agent('second')], parallel: true);
    final stopped = await fixture.workerFor(run.id, 0);
    final unconfirmed = await fixture.workerFor(run.id, 1);
    final original = await fixture.tasks(run.id);
    final checkpoint = (await fixture.read(run.id))!;
    final failedTask = original.singleWhere((task) => task.sessionId == unconfirmed.lastSessionId);
    final pause = fixture.control(run.id, 'pause');
    await _expectCancellation(pause, stopped);
    await unconfirmed.cancellation.future.timeout(_deadline);
    stopped.finish();
    unconfirmed.failStop();
    final failure = await pause;
    expect(failure.statusCode, greaterThanOrEqualTo(400));
    expect(await failure.readAsString(), contains(failedTask.id));
    expect(unconfirmed.hasPendingTurn, isTrue);
    final held = (await fixture.read(run.id))!;
    expect(held.status, WorkflowRunStatus.paused);
    expect(held.currentStepIndex, checkpoint.currentStepIndex);
    expect((await fixture.control(run.id, 'resume')).statusCode, 409);
    expect((await fixture.tasks(run.id)).map((task) => task.id), unorderedEquals(original.map((task) => task.id)));
  });

  test('host root exit without containment leaves the saved run unresumable', () async {
    final fixture = await _ConnectedFixture.setUp(contained: false);
    final run = await fixture.start('held', steps: [_agent('edit')]);
    final worker = await fixture.workerFor(run.id, 0);
    final taskId = (await fixture.tasks(run.id)).single.id;
    final pause = fixture.control(run.id, 'pause');
    await _expectCancellation(pause, worker);
    worker.finish();
    final failed = await pause;
    expect(failed.statusCode, 409);
    expect(await failed.readAsString(), contains(taskId));
    expect(worker.isRootProcessTerminationConfirmed, isTrue);
    expect(worker.hasPendingTurn, isFalse);

    final reopened = await _ConnectedFixture.setUp(
      repository: fixture.repository,
      taskRepository: fixture.taskRepository,
    );
    final refusal = await reopened.control(run.id, 'resume');
    expect(refusal.statusCode, 409);
    expect(await refusal.readAsString(), contains('Retry'));
    expect((await reopened.read(run.id))!.status, WorkflowRunStatus.paused);
    expect((await reopened.tasks(run.id)).map((task) => task.id), [taskId]);
  });

  test('resume preserves the checkpoint and edits while discarding racing results', () async {
    for (final mode in [WorkflowGitWorktreeMode.inline, WorkflowGitWorktreeMode.shared]) {
      final fixture = await _ConnectedFixture.setUp();
      final plain = await fixture.start(
        'plain',
        steps: [_agent('edit', output: 'answer')],
        mode: mode,
      );
      final oldPlain = await fixture.workerFor(plain.id, 0);
      await oldPlain.beginFinalizer();
      final checkpointWrite = _Block();
      fixture.repository.beforeAdvance[plain.id] = checkpointWrite;
      addTearDown(checkpointWrite.release);
      oldPlain.finish({'answer': 'old-plain'});
      await checkpointWrite.reached.future.timeout(_deadline);
      final plainPause = fixture.control(plain.id, 'pause');
      await fixture.waitForStatus(plain.id, WorkflowRunStatus.paused);
      checkpointWrite.release();
      expect((await plainPause).statusCode, 200);
      final heldPlain = (await fixture.read(plain.id))!;
      expect(heldPlain.currentStepIndex, 0);
      expect(workflowContextValue(heldPlain, 'answer'), isNull);
      final contextFile = File(p.join(fixture.data.path, 'workflows', 'runs', plain.id, 'context.json'));
      expect(contextFile.readAsStringSync(), isNot(contains('old-plain')));
      final oldPlainId = (await fixture.tasks(plain.id)).single.id;
      expect((await fixture.control(plain.id, 'resume')).statusCode, 200);
      final newPlain = await fixture.replacement(plain.id, excluding: {oldPlainId});
      await newPlain.beginFinalizer();
      newPlain.finish({'answer': 'new-plain'});
      await fixture.waitForStatus(plain.id, WorkflowRunStatus.completed);
      expect(workflowContextValue((await fixture.read(plain.id))!, 'answer'), 'new-plain');

      final run = await fixture.start('foreach', mode: mode, steps: _foreachSteps(1));
      await fixture.prepareItems(run.id);
      final prepId = (await fixture.tasks(run.id)).singleWhere((task) => task.stepIndex == 0).id;
      final settled = await fixture.replacement(run.id, excluding: {prepId});
      await settled.beginFinalizer();
      settled.finish({'answer': 'settled'});
      final firstItemId = (await fixture.tasks(run.id))
          .singleWhere((task) => task.sessionId == settled.lastSessionId)
          .id;
      final old = await fixture.replacement(run.id, excluding: {prepId, firstItemId});
      final checkout = fixture.checkout(old, mode);
      old.writeMarker('partial\n');
      await old.beginFinalizer();
      final before = (await fixture.read(run.id))!;
      final attempts = (await fixture.tasks(run.id)).map((task) => task.id).toSet();
      final pause = fixture.control(run.id, 'pause');
      await _expectCancellation(pause, old);
      old.finish({'answer': 'old-item'});
      expect((await pause).statusCode, 200);
      final held = (await fixture.read(run.id))!;
      expect(held.currentStepIndex, before.currentStepIndex);
      expect(held.executionCursor?.toJson(), before.executionCursor?.toJson());
      expect(held.executionCursor!.completedIndices, [0]);
      expect(workflowContextValue(held, 'results'), isNull);

      final marker = File(p.join(checkout, 'editing.txt'));
      marker.writeAsStringSync('operator\n', mode: FileMode.append);
      expect((await fixture.control(run.id, 'resume')).statusCode, 200);
      final fresh = await fixture.replacement(run.id, excluding: attempts);
      expect(fixture.checkout(fresh, mode), checkout);
      expect(fresh.readMarker(), 'partial\noperator\n');
      await fresh.beginFinalizer();
      fresh.finish({'answer': 'new-item'});
      await fixture.waitForStatus(run.id, WorkflowRunStatus.completed);
      final completed = (await fixture.read(run.id))!;
      expect(workflowContextValue(completed, 'items'), ['first', 'second']);
      final results = workflowContextValue(completed, 'results') as List<dynamic>;
      expect(results.map((item) => ((item as Map<String, dynamic>)['edit'] as Map<String, dynamic>)['answer']), [
        'settled',
        'new-item',
      ]);
      final all = await fixture.tasks(run.id);
      expect(all.where((task) => attempts.contains(task.id)), hasLength(3));
      expect(all.where((task) => !attempts.contains(task.id)), hasLength(1));
    }
  });
}

WorkflowStep _agent(String id, {String? output}) =>
    WorkflowStep(id: id, name: id, prompts: [id], outputs: output == null ? null : {output: const OutputConfig()});

List<WorkflowStep> _foreachSteps(int maxParallel, {bool skipFirst = false}) => [
  const WorkflowStep(
    id: 'prepare',
    name: 'Prepare',
    prompts: ['Prepare two items'],
    outputs: {
      'items': OutputConfig(
        format: OutputFormat.json,
        schema: {
          'type': 'array',
          'items': {'type': 'string'},
        },
      ),
    },
  ),
  WorkflowStep(
    id: 'apply',
    name: 'Apply',
    taskType: WorkflowTaskType.foreach,
    mapOver: 'items',
    maxParallel: maxParallel,
    foreachSteps: [if (skipFirst) 'skip', 'edit'],
    outputs: const {'results': OutputConfig()},
  ),
  if (skipFirst) const WorkflowStep(id: 'skip', name: 'Skip', prompts: ['Skip'], entryGate: 'missing == true'),
  const WorkflowStep(id: 'edit', name: 'Edit', prompts: ['Edit {{map.item}}'], outputs: {'answer': OutputConfig()}),
];

Future<void> _expectCancellation(Future<Response> pause, _ControlledHarness worker) async {
  expect(
    await Future.any([
      pause.then((r) => 'pause replied ${r.statusCode}'),
      worker.cancellation.future.then((_) => 'cancelling'),
    ]),
    'cancelling',
  );
}

final class _ConnectedFixture {
  new(this.runtime, this.repository, this.taskRepository, this.workers, this.workerBlocks, this.project, this.data);

  final DartclawRuntime runtime;
  final _RunRepository repository;
  final _TaskRepository taskRepository;
  final Directory data;
  final List<_ControlledHarness> workers;
  final Map<int, ({_Block startup, _Block teardown})> workerBlocks;
  final Directory project;

  static Future<_ConnectedFixture> setUp({
    int poolSize = 1,
    bool contained = true,
    _RunRepository? repository,
    _TaskRepository? taskRepository,
  }) async {
    final data = Directory.systemTemp.createTempSync('dartclaw_connected_pause_');
    addTearDown(() => data.deleteSync(recursive: true));
    final project = HeadlessRuntimeFixture(data).seedGitRepo('project');
    final workers = <_ControlledHarness>[];
    final workerBlocks = <int, ({_Block startup, _Block teardown})>{};
    final factory = HarnessFactory()
      ..register('claude', (_) {
        final blocks = workerBlocks.remove(workers.length);
        final harness = _ControlledHarness(contained, startup: blocks?.startup, teardown: blocks?.teardown);
        workers.add(harness);
        return harness;
      });
    final runs = repository ?? _RunRepository();
    final tasks = taskRepository ?? _TaskRepository();
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    final config = DartclawConfig(
      agent: const AgentConfig(provider: 'claude'),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture-key')}),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: poolSize)},
      ),
      gateway: const GatewayConfig(authMode: 'none'),
      security: const SecurityConfig(contentGuardEnabled: false),
      server: ServerConfig(
        dataDir: data.path,
        claudeExecutable: Platform.resolvedExecutable,
        maxParallelTurns: poolSize,
      ),
    );
    final runtime = await DartclawRuntime.build(
      config,
      dataDir: data.path,
      harnessFactory: factory,
      taskBackendFactory: (_) => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          indices.putIfAbsent(table, InMemoryFullTextIndex.new),
      taskRepositoryFactory: (_) => tasks,
      workflowRunRepositoryFactory: (_) => runs,
      agentExecutionRepositoryFactory: (_) => InMemoryAgentExecutionRepository(),
      workflowStepExecutionRepositoryFactory: (_) => InMemoryWorkflowStepExecutionRepository(),
      executionRepositoryTransactorFactory: (_) => const InMemoryExecutionRepositoryTransactor(),
      stderrLine: (_) {},
      exitFn: (code) => fail('Unexpected startup exit $code'),
      port: 0,
      resolvedConfigPath: p.join(data.path, 'config.yaml'),
      messageRedactor: MessageRedactor(),
      resolvedAssets: const ResolvedAssets.embedded(),
      runtimeCwd: project.path,
      runWorkflowSkillsBootstrap: false,
      providerAuthPreflight: FakeProviderAuthPreflight(),
    );
    runtime.taskExecutor!.stopPolling();
    addTearDown(() async {
      runtime.taskExecutor!.stopPolling();
      for (final worker in workers) {
        worker.finish();
      }
      await runtime.shutdown();
    });
    return _ConnectedFixture(runtime, runs, tasks, workers, workerBlocks, project, data);
  }

  Future<WorkflowRun> start(
    String name, {
    required List<WorkflowStep> steps,
    WorkflowGitWorktreeMode mode = WorkflowGitWorktreeMode.inline,
    bool parallel = false,
  }) => runtime.workflowService.start(
    WorkflowDefinition(
      name: name,
      description: name,
      project: '_local',
      steps: steps,
      nodes: parallel ? [ParallelGroupNode(stepIds: steps.map((step) => step.id).toList())] : null,
      gitStrategy: WorkflowGitStrategy(
        integrationBranch: mode == WorkflowGitWorktreeMode.shared,
        worktree: WorkflowGitWorktreeStrategy(mode: mode),
        publish: false,
        cleanup: false,
      ),
    ),
    {},
    projectId: '_local',
    origin: const RunOrigin(surface: 'api'),
  );

  Future<Response> control(String runId, String operation) => Future.sync(
    () => runtime.server!.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/workflows/runs/$runId/$operation'),
        headers: {'host': 'localhost'},
        context: {'shelf.io.connection_info': FakeConnectionInfo('127.0.0.1')},
      ),
    ),
  ).timeout(_deadline);

  Future<WorkflowRun?> read(String runId) => repository.getById(runId);

  Future<List<Task>> tasks(String runId) => runtime.taskService.listByWorkflowRunIds([runId]);

  Future<void> waitForStatus(String runId, WorkflowRunStatus status) =>
      _until(() async => (await read(runId))!.status == status);

  Future<void> waitForTasks(String runId, bool Function(List<Task>) ready) => _until(() async {
    await runtime.taskExecutor!.pollOnce();
    return ready(await tasks(runId));
  });

  Future<_ControlledHarness> workerFor(String runId, int stepIndex) async {
    await waitForTasks(runId, (tasks) => tasks.any((task) => task.stepIndex == stepIndex));
    return workerForTask((await tasks(runId)).singleWhere((task) => task.stepIndex == stepIndex).id);
  }

  Future<void> prepareItems(String runId) async {
    final prepare = await workerFor(runId, 0);
    await prepare.beginFinalizer();
    prepare.finish({
      'items': ['first', 'second'],
    });
  }

  Future<_ControlledHarness> foreachWorker(String runId, int index) async {
    bool matches(Task task) => task.workflowStepExecution?.mapIterationIndex == index;
    await waitForTasks(runId, (tasks) => tasks.any(matches));
    return workerForTask((await tasks(runId)).singleWhere(matches).id);
  }

  Future<_ControlledHarness> replacement(String runId, {required Set<String> excluding}) async {
    await waitForTasks(runId, (tasks) => tasks.any((task) => !excluding.contains(task.id)));
    return workerForTask((await tasks(runId)).singleWhere((task) => !excluding.contains(task.id)).id);
  }

  Future<_ControlledHarness> workerForTask(String taskId, {bool poll = true}) async {
    final task = (await runtime.taskService.get(taskId))!;
    await _until(() async {
      if (poll) await runtime.taskExecutor!.pollOnce();
      final current = await runtime.taskService.get(task.id);
      return current?.sessionId != null &&
          workers.any((worker) => worker.lastSessionId == current!.sessionId && worker.hasPendingTurn);
    });
    final current = (await runtime.taskService.get(task.id))!;
    return workers.singleWhere((worker) => worker.lastSessionId == current.sessionId && worker.hasPendingTurn);
  }

  String checkout(_ControlledHarness worker, WorkflowGitWorktreeMode mode) {
    final directory = Directory(worker.lastDirectory!).resolveSymbolicLinksSync();
    if (mode == WorkflowGitWorktreeMode.inline) {
      expect(directory, project.resolveSymbolicLinksSync());
    } else {
      expect(directory, isNot(project.resolveSymbolicLinksSync()));
      expect(File(p.join(directory, '.git')).existsSync(), isTrue);
    }
    expect(File(p.join(directory, 'README.md')).existsSync(), isTrue);
    return directory;
  }
}

Future<void> _until(Future<bool> Function() ready) async {
  final deadline = DateTime.now().add(_deadline);
  while (!await ready()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for workflow or provider event');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

final class _ControlledHarness extends FakeAgentHarness {
  new(this.ownsAllExecutionProcesses, {_Block? startup, _Block? teardown})
    : _startup = startup,
      _teardown = teardown,
      super(supportsSessionContinuity: true, supportsStructuredOutput: true);

  @override
  final bool ownsAllExecutionProcesses;

  final _Block? _startup;
  final _Block? _teardown;
  final cancellation = Completer<void>();
  final stopAcknowledged = Completer<void>();
  final _stopGate = Completer<void>();

  @override
  Future<void> cancel() async {
    cancelCalled = true;
    if (!cancellation.isCompleted) cancellation.complete();
    await _stopGate.future;
  }

  @override
  Future<void> start() async {
    await _startup?.wait();
    await super.start();
  }

  @override
  Future<void> stop() async {
    if (_teardown case final teardown? when !teardown.reached.isCompleted) await teardown.wait();
    await super.stop();
    if (!stopAcknowledged.isCompleted) stopAcknowledged.complete();
  }

  void allowCancelToReturn() {
    if (!_stopGate.isCompleted) _stopGate.complete();
  }

  Future<void> beginFinalizer() async {
    completeSuccess();
    await turnInvoked.timeout(_deadline);
  }

  void writeMarker(String text) {
    expect(hasPendingTurn, isTrue);
    File(p.join(lastDirectory!, 'editing.txt')).writeAsStringSync(text, mode: FileMode.append);
  }

  String readMarker() => File(p.join(lastDirectory!, 'editing.txt')).readAsStringSync();

  void finish([Map<String, dynamic>? outputs]) {
    completeSuccess(
      outputs == null
          ? null
          : TurnResult(
              structuredOutput: {
                'outputs': outputs,
                'step_outcome': {'outcome': 'succeeded', 'reason': 'completed'},
              },
            ),
    );
    allowCancelToReturn();
  }

  void failStop() => _stopGate.completeError(StateError('Provider did not stop'));
}

final class _Block {
  final reached = Completer<void>();
  final _released = Completer<void>();

  Future<void> wait() {
    reached.complete();
    return _released.future;
  }

  void release() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class _RunRepository extends InMemoryWorkflowRunRepository {
  final beforeAdvance = <String, _Block>{};
  final beforeBinding = <String, _Block>{};
  Future<void> Function(WorkflowRun)? beforeUpdate;
  Future<void> Function(WorkflowRun, bool)? afterUpdate;

  @override
  Future<void> setWorktreeBinding(String runId, WorkflowWorktreeBinding binding) async {
    await beforeBinding.remove(runId)?.wait();
    await super.setWorktreeBinding(runId, binding);
  }

  @override
  Future<bool> update(WorkflowRun run, {WorkflowRunStatus? expectedStatus, DateTime? expectedUpdatedAt}) async {
    if (run.status == WorkflowRunStatus.running && run.currentStepIndex > 0) {
      await beforeAdvance.remove(run.id)?.wait();
    }
    await beforeUpdate?.call(run);
    final updated = await super.update(run, expectedStatus: expectedStatus, expectedUpdatedAt: expectedUpdatedAt);
    await afterUpdate?.call(run, updated);
    return updated;
  }
}

final class _TaskRepository extends InMemoryTaskRepository {
  final beforeClaim = <String, _Block>{};
  Future<void> Function(Task)? beforeInsert;
  void Function(Task)? afterInsert;

  @override
  Future<void> insert(Task task) async {
    await beforeInsert?.call(task);
    await super.insert(task);
    afterInsert?.call(task);
  }

  @override
  Future<bool> updateIfStatus(Task task, {required TaskStatus expectedStatus}) async {
    if (expectedStatus == TaskStatus.queued && task.status == TaskStatus.running) {
      await beforeClaim.remove(task.id)?.wait();
    }
    return super.updateIfStatus(task, expectedStatus: expectedStatus);
  }
}
