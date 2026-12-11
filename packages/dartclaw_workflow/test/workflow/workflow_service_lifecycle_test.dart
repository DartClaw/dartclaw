@Tags(['component'])
library;

import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart' show FileExecutionStore, RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_testing/dartclaw_testing.dart' show flushAsync;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show FileWorkflowRunRepository, WorkflowStep, WorkflowTaskType;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'workflow_service_test_support.dart';

void main() {
  final harness = WorkflowServiceTestHarness();
  setUp(harness.setUp);
  tearDown(harness.tearDown);

  for (final (firstToRelease, label) in [(0, 'previous'), (1, 'resumed')]) {
    test('dispose drains both status watchers when the $label executor cleans up first', () async {
      final store = await FileExecutionStore.open(p.join(harness.tempDir.path, 'execution.json'));
      addTearDown(store.close);
      final controlled = _ControlledStatusRepository(store);
      harness.repository = controlled;
      final service = harness.newService();
      addTearDown(service.dispose);
      addTearDown(() {
        for (final watcher in controlled.watchers) {
          if (!watcher.release.isCompleted) watcher.release.complete();
        }
      });
      final definition = harness.makeDefinition(
        steps: const [
          WorkflowStep(id: 'first', name: 'First review', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
          WorkflowStep(id: 'second', name: 'Second review', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
        ],
      );
      final run = await service.start(definition, {}, origin: RunOrigin.unknown);
      await controlled.watchers.single.cancelling.future;
      await service.resume(run.id);
      await controlled.watchers.last.cancelling.future;

      controlled.watchers[firstToRelease].release.complete();
      final stillRunning = controlled.watchers[1 - firstToRelease];
      await flushAsync();
      var disposed = false;
      final disposal = service.dispose().then((_) => disposed = true);

      await flushAsync();
      expect(disposed, isFalse, reason: 'dispose must wait for the other watcher to finish');
      stillRunning.release.complete();
      await disposal;
      expect(disposed, isTrue);
    });
  }
}

// Holds the external status watcher in asynchronous cleanup until the test releases it.
final class _ControlledStatusRepository extends FileWorkflowRunRepository {
  new(super.store);

  final watchers = <({Completer<void> cancelling, Completer<void> release})>[];

  @override
  Stream<WorkflowRunStatus> watchStatus(String runId) {
    final watcher = (cancelling: Completer<void>(), release: Completer<void>());
    watchers.add(watcher);
    final controller = StreamController<WorkflowRunStatus>(
      onCancel: () {
        watcher.cancelling.complete();
        return watcher.release.future;
      },
    );
    return controller.stream;
  }
}
