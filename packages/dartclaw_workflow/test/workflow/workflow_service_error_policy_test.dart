@Tags(['component'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show FileExecutionStore, RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        FileWorkflowRunRepository,
        WorkflowDefinition,
        WorkflowDefinitionParser,
        WorkflowExecutionCursorNodeType,
        WorkflowLoop,
        WorkflowStep,
        WorkflowTaskType,
        workflowCanRetry;
import 'package:dartclaw_workflow/src/workflow/workflow_view_helpers.dart' show stepStatusFromTask;
import 'package:test/test.dart';

import 'workflow_service_test_support.dart';

void main() {
  final h = WorkflowServiceTestHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  test('parallel retry retains settled success for downstream gate', () async {
    final definition = h.makeDefinition(
      steps: const [
        WorkflowStep(id: 'ok', name: 'OK', taskType: WorkflowTaskType.bash, prompts: ['printf ok'], parallel: true),
        WorkflowStep(id: 'bad', name: 'Bad', taskType: WorkflowTaskType.bash, prompts: ['printf good'], parallel: true),
        WorkflowStep(
          id: 'after',
          name: 'After',
          taskType: WorkflowTaskType.bash,
          prompts: ['printf done'],
          entryGate: 'ok.status == success',
        ),
      ],
    );
    final run = await h.insertRun(
      id: 'parallel-retry',
      definition: definition,
      status: WorkflowRunStatus.failed,
      contextJson: {
        '_parallel.current.stepIds': ['ok', 'bad'],
        '_parallel.failed.stepIds': ['bad'],
        'data': {'ok.status': 'success', 'bad.status': 'failed', 'bad.error': 'old error'},
        'variables': <String, dynamic>{},
      },
      writeContextFile: true,
    );
    final retry = await h.workflowService.retry(run.id);
    final retryData = retry.contextJson['data'] as Map;
    expect(retryData['ok.status'], 'success');
    expect(retryData.containsKey('bad.status'), isFalse);
    expect(retryData.containsKey('bad.error'), isFalse);
    await h.waitForRunStatus(run.id, WorkflowRunStatus.completed);
    final complete = (await h.repository.getById(run.id))!;
    final data = complete.contextJson['data'] as Map;
    expect(data['ok.status'], 'success');
    expect(data['bad.status'], 'success');
    expect(data['after.status'], 'success');
  });

  WorkflowDefinition checkWorkflow(
    Directory checkDir, {
    required String onError,
    String onMaxIterations = WorkflowLoop.onMaxIterationsFail,
  }) => WorkflowDefinitionParser().parse('''
name: recover-exhausted-loop
description: Failed checks prevent publication
steps:
  - id: verify
    name: Verify
    type: loop
    maxIterations: 1
    exitGate: 'check.status == success'
    onMaxIterations: $onMaxIterations
    steps:
      - id: prepare
        name: Prepare
        type: bash
        workdir: ${h.tempDir.path}
        script: 'printf . >> prepared'
      - id: check
        name: Check
        type: bash
        onError: $onError
        workdir: ${checkDir.path}
        script: 'touch verified'
      - id: followup
        name: Follow-up
        type: bash
        entryGate: 'check.status == success'
        workdir: ${checkDir.path}
        script: 'touch followup'
  - id: publish
    name: Publish
    type: bash
    workdir: ${h.tempDir.path}
    script: 'touch published'
''');

  test('an exhausted loop requires a fresh run before the next step can execute', () async {
    final checkDir = Directory('${h.tempDir.path}/check');
    final blockedWorkdir = File(checkDir.path)..createSync();
    final definition = checkWorkflow(checkDir, onError: 'continue');
    final checkpointPath = '${h.tempDir.path}/execution.json';
    final store = await FileExecutionStore.open(checkpointPath);
    h.repository = FileWorkflowRunRepository(store);
    final producer = h.newService();
    late final String runId;
    try {
      final run = await producer.start(definition, {}, origin: RunOrigin.unknown);
      runId = run.id;
      await h.waitForRunStatus(runId, WorkflowRunStatus.failed);
    } finally {
      await producer.dispose();
      await store.close();
    }

    final reopenedStore = await FileExecutionStore.open(checkpointPath);
    addTearDown(reopenedStore.close);
    h.repository = FileWorkflowRunRepository(reopenedStore);
    final service = h.newService();
    addTearDown(service.dispose);
    final failed = (await service.get(runId))!;
    expect(failed.status, WorkflowRunStatus.failed);
    final cursor = failed.executionCursor!;
    expect(cursor.nodeType, WorkflowExecutionCursorNodeType.loop);
    expect(cursor.nodeId, 'verify');
    expect(cursor.iteration, definition.loops.single.maxIterations + 1);
    expect(failed.errorMessage, contains("Loop 'verify' reached max iterations"));
    final context = failed.contextJson['data'] as Map;
    expect(context['check.exitCode'], -1);
    expect(workflowCanRetry(failed), isFalse);
    expect(File('${h.tempDir.path}/published').existsSync(), isFalse);

    await expectLater(
      service.retry(runId),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('start a new run'))),
    );
    expect((await service.get(runId))?.status, WorkflowRunStatus.failed);
    expect(File('${h.tempDir.path}/published').existsSync(), isFalse);

    blockedWorkdir.deleteSync();
    final fresh = await service.start(definition, {}, origin: RunOrigin.unknown);
    await h.waitForRunStatus(fresh.id, WorkflowRunStatus.completed);
    expect(File('${checkDir.path}/verified').existsSync(), isTrue);
    expect(File('${checkDir.path}/followup').existsSync(), isTrue);
    expect(File('${h.tempDir.path}/published').existsSync(), isTrue);
  });

  test('retry refuses a run failed at a fail-and-push loop cap', () async {
    final checkDir = Directory('${h.tempDir.path}/check');
    File(checkDir.path).createSync();
    final definition = checkWorkflow(
      checkDir,
      onError: 'continue',
      onMaxIterations: WorkflowLoop.onMaxIterationsFailAndPush,
    );
    final run = await h.workflowService.start(definition, {}, origin: RunOrigin.unknown);
    await h.waitForRunStatus(run.id, WorkflowRunStatus.failed);
    final failed = (await h.workflowService.get(run.id))!;
    expect(failed.executionCursor?.nodeId, 'verify');
    expect(failed.errorMessage, contains("Loop 'verify' reached max iterations"));
    expect(workflowCanRetry(failed), isFalse);

    await expectLater(
      h.workflowService.retry(run.id),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('start a new run'))),
    );
    await expectLater(
      h.workflowService.resume(run.id),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('failed state'))),
    );
    expect((await h.workflowService.get(run.id))?.status, WorkflowRunStatus.failed);
    expect(File('${h.tempDir.path}/published').existsSync(), isFalse);
  });

  test('retry refuses a legacy exhausted loop even when its saved index points to publish', () async {
    final definition = checkWorkflow(Directory('${h.tempDir.path}/check'), onError: 'continue');
    final run = await h.insertRun(
      id: 'legacy-exhausted-loop',
      definition: definition,
      status: WorkflowRunStatus.failed,
      currentStepIndex: definition.steps.indexWhere((step) => step.id == 'publish'),
      errorMessage: "Loop 'verify' reached max iterations (1). Exit condition not met: check.status == success",
    );
    expect(workflowCanRetry(run), isFalse);
    await expectLater(
      h.workflowService.retry(run.id),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('start a new run'))),
    );
    expect((await h.workflowService.get(run.id))?.status, WorkflowRunStatus.failed);
    expect(File('${h.tempDir.path}/published').existsSync(), isFalse);
  });

  test('retry re-runs an ordinary failed loop step at its checkpoint', () async {
    final checkDir = Directory('${h.tempDir.path}/check');
    final blockedWorkdir = File(checkDir.path)..createSync();
    final definition = checkWorkflow(checkDir, onError: 'fail');
    final run = await h.workflowService.start(definition, {}, origin: RunOrigin.unknown);
    await h.waitForRunStatus(run.id, WorkflowRunStatus.failed);
    final failed = (await h.workflowService.get(run.id))!;
    expect(failed.executionCursor?.stepId, 'check');
    expect(workflowCanRetry(failed), isTrue);
    expect(File('${h.tempDir.path}/published').existsSync(), isFalse);

    blockedWorkdir.deleteSync();
    await h.workflowService.retry(run.id);
    await h.waitForRunStatus(run.id, WorkflowRunStatus.completed);
    expect(File('${h.tempDir.path}/prepared').readAsStringSync(), '.');
    expect(File('${checkDir.path}/verified').existsSync(), isTrue);
    expect(File('${h.tempDir.path}/published').existsSync(), isTrue);
  });

  test('failed runs with missing or malformed definition snapshots cannot retry', () async {
    final definition = h.makeDefinition();
    final run = await h.insertRun(id: 'invalid-snapshot', definition: definition, status: WorkflowRunStatus.failed);
    expect(workflowCanRetry(run), isTrue);
    for (final snapshot in [
      <String, dynamic>{},
      {...definition.toJson(), 'steps': 'broken'},
      {...definition.toJson(), 'loops': 'broken'},
    ]) {
      expect(workflowCanRetry(run.copyWith(definitionJson: snapshot)), isFalse, reason: '$snapshot');
    }
  });

  test('resume projects the retried bash step as running', () async {
    final marker = '${h.tempDir.path}/ready';
    final definition = h.makeDefinition(
      steps: [
        WorkflowStep(id: 'retry', name: 'Retry', taskType: WorkflowTaskType.bash, prompts: ['test -f $marker']),
      ],
    );
    final run = await h.insertRun(
      id: 'paused-error',
      definition: definition,
      status: WorkflowRunStatus.paused,
      contextJson: {
        'data': {'retry.status': 'failed', 'retry.error': 'old error'},
        'variables': <String, dynamic>{},
      },
      errorMessage: 'old error',
      writeContextFile: true,
    );
    File(marker).writeAsStringSync('ready');
    final resumed = await h.workflowService.resume(run.id);
    expect(resumed.status, WorkflowRunStatus.running);
    expect((resumed.contextJson['data'] as Map).containsKey('retry.status'), isFalse);
    expect(stepStatusFromTask(resumed, 0, null, stepId: 'retry'), 'running');
    await h.waitForRunStatus(run.id, WorkflowRunStatus.completed);
  });
}
