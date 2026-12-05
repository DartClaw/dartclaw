import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnRunner;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../execution_coordinator_test_support.dart';
import '../runs/waiting_records_test_support.dart';
import '../turn_runner_test_support.dart';

/// The task stream as an open page sees it: real task and workflow services on in-memory repositories, driven
/// through the router's handler, with every status change announced on the event bus.
void main() {
  late WaitingRecords records;
  late ExecutionCoordinator executions;
  late RunnerObserver observer;

  setUp(() {
    records = WaitingRecords();
    executions = coordinatorForRunners([FakeTurnRunner(), FakeTurnRunner()]);
    observer = RunnerObserver(executions: executions, eventBus: records.eventBus);
  });

  tearDown(() async {
    await observer.dispose();
    await executions.dispose();
    await records.dispose();
    await records.eventBus.dispose();
  });

  Future<StreamIterator<Map<String, dynamic>>> connect() async {
    final handler = taskSseRoutes(
      records.tasks,
      records.eventBus,
      observer: observer,
      workflows: records.workflows,
    ).call;
    final response = await handler(Request('GET', Uri.parse('http://localhost/api/tasks/events')));
    expect(response.statusCode, 200);
    final frames = response
        .read()
        .transform(utf8.decoder)
        .map((frame) => jsonDecode(frame.trim().split('\n').first.substring('data: '.length)) as Map<String, dynamic>);
    final iterator = StreamIterator(frames);
    addTearDown(iterator.cancel);
    return iterator;
  }

  /// Every frame up to and including the next one of [type].
  Future<List<Map<String, dynamic>>> framesThrough(StreamIterator<Map<String, dynamic>> it, String type) async {
    final frames = <Map<String, dynamic>>[];
    while (await it.moveNext().timeout(const Duration(seconds: 2))) {
      frames.add(it.current);
      if (it.current['type'] == type) return frames;
    }
    fail('the stream closed before a $type frame');
  }

  test('S06 the count follows a task entering review, a run awaiting approval and its approval', () async {
    await records.taskIn('first-review', TaskStatus.review);
    await records.run('run-1', WorkflowRunStatus.running);
    final it = await connect();
    final seen = await framesThrough(it, 'connected');
    expect(seen.last['waitingCount'], 1);

    await records.taskIn('second-review', TaskStatus.review);
    final afterTask = await framesThrough(it, 'task_status_changed');
    // The task walks queued → running → review; the review frame is the last of the three.
    while (afterTask.last['newStatus'] != 'review') {
      afterTask.addAll(await framesThrough(it, 'task_status_changed'));
    }
    seen.addAll(afterTask);
    expect(afterTask.last['waitingCount'], 2);

    await records.setRunStatus('run-1', WorkflowRunStatus.awaitingApproval);
    final awaiting = await framesThrough(it, 'workflow_sidebar_update');
    seen.addAll(awaiting);
    expect(awaiting.last, {
      'type': 'workflow_sidebar_update',
      'runId': 'run-1',
      'newStatus': 'awaitingApproval',
      'waitingCount': 3,
    });

    await records.setRunStatus('run-1', WorkflowRunStatus.running);
    final approved = await framesThrough(it, 'workflow_sidebar_update');
    seen.addAll(approved);
    expect(approved.last, {
      'type': 'workflow_sidebar_update',
      'runId': 'run-1',
      'newStatus': 'running',
      'waitingCount': 2,
    });

    const frameKeys = {
      'connected': ['type', 'waitingCount', 'runners'],
      'task_status_changed': ['type', 'taskId', 'oldStatus', 'newStatus', 'trigger', 'timestamp', 'waitingCount'],
      'workflow_sidebar_update': ['type', 'runId', 'newStatus', 'waitingCount'],
    };
    for (final frame in seen) {
      expect(frame.keys, unorderedEquals(frameKeys[frame['type']]!), reason: '${frame['type']}');
    }
  });

  test('the count follows a task interrupted and requeued, and a run paused and resumed', () async {
    await records.run('run-1', WorkflowRunStatus.running);
    final it = await connect();
    expect((await framesThrough(it, 'connected')).last['waitingCount'], 0);

    await records.taskIn('cut-off', TaskStatus.interrupted);
    final interrupted = await framesThrough(it, 'task_status_changed');
    while (interrupted.last['newStatus'] != 'interrupted') {
      interrupted.addAll(await framesThrough(it, 'task_status_changed'));
    }
    expect(interrupted.last['waitingCount'], 1);

    await records.workflows.pause('run-1');
    expect((await framesThrough(it, 'workflow_sidebar_update')).last, {
      'type': 'workflow_sidebar_update',
      'runId': 'run-1',
      'newStatus': 'paused',
      'waitingCount': 2,
    });

    await records.tasks.transition('cut-off', TaskStatus.queued);
    expect((await framesThrough(it, 'task_status_changed')).last, containsPair('waitingCount', 1));

    await records.setRunStatus('run-1', WorkflowRunStatus.running);
    expect((await framesThrough(it, 'workflow_sidebar_update')).last, containsPair('waitingCount', 0));
  });

  test('a step completion and a runner capacity change send no frame', () async {
    final it = await connect();
    await framesThrough(it, 'connected');
    final capacityChanged = observer.capacityChanges.first;

    records.eventBus.fire(
      WorkflowStepCompletedEvent(
        runId: 'run-1',
        stepId: 'step-0',
        stepName: 'Step 0',
        stepIndex: 0,
        totalSteps: 3,
        taskId: 'task-001',
        success: true,
        tokenCount: 100,
        timestamp: DateTime.now(),
      ),
    );
    final lease = await executions.acquire(
      ExecutionRequest(
        surface: ExecutionSurface.task,
        providerId: 'claude',
        policy: const ExecutionPolicy.host(),
        sessionId: 'session-capacity',
        admission: ExecutionAdmission.wait,
      ),
    );
    await capacityChanged;
    await lease!.release();
    // A marker frame after both: anything the two produced would arrive before it.
    await records.taskIn('marker', TaskStatus.running);

    final frames = await framesThrough(it, 'task_status_changed');
    // Runner leases announce runner state; that and the marker are all the stream may carry here.
    expect(frames.map((frame) => frame['type']), everyElement(isIn(['runner_state', 'task_status_changed'])));
  });

  test('without a workflow service a run status change sends no frame, and the count still covers tasks', () async {
    await records.taskIn('in-review', TaskStatus.review);
    final handler = taskSseRoutes(records.tasks, records.eventBus).call;
    final response = await handler(Request('GET', Uri.parse('http://localhost/api/tasks/events')));
    final it = StreamIterator(
      response
          .read()
          .transform(utf8.decoder)
          .map(
            (frame) => jsonDecode(frame.trim().split('\n').first.substring('data: '.length)) as Map<String, dynamic>,
          ),
    );
    addTearDown(it.cancel);
    final connected = await framesThrough(it, 'connected');
    expect(connected.last['waitingCount'], 1);

    await records.run('run-1', WorkflowRunStatus.running);
    await records.setRunStatus('run-1', WorkflowRunStatus.awaitingApproval);
    await records.taskIn('marker', TaskStatus.running);

    final frames = await framesThrough(it, 'task_status_changed');
    expect(frames.map((frame) => frame['type']), everyElement(isNot('workflow_sidebar_update')));
  });
}
