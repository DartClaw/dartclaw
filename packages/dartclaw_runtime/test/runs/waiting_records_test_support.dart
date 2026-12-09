import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart'
    show EventBus, KvService, MessageService, TaskStatus, WorkflowRunStatusChangedEvent;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun, WorkflowService;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;

/// Real task and workflow services over in-memory repositories, seeded with what waits on the operator and what
/// does not: a standalone task and a workflow child task in review, an `implement-story` run awaiting approval, a
/// running task and a running run. Waiting on you counts 3 over them.
final class WaitingRecords {
  new({EventBus? eventBus}) : eventBus = eventBus ?? EventBus() {
    tasks = TaskService(InMemoryTaskRepository(), eventBus: this.eventBus);
    workflows = WorkflowService.lifecycleOnly(
      repository: runs,
      taskService: tasks,
      messageService: MessageService(baseDir: p.join(_dir.path, 'sessions')),
      eventBus: this.eventBus,
      kvService: KvService(filePath: p.join(_dir.path, 'kv.json')),
      dataDir: _dir.path,
    );
  }

  final EventBus eventBus;
  final runs = InMemoryWorkflowRunRepository();
  late final TaskService tasks;
  late final WorkflowService workflows;
  final _dir = Directory.systemTemp.createTempSync('waiting_records_');

  static const standaloneReview = 'task-review';
  static const childReview = 'child-review';
  static const approvalRun = 'run-approval';

  Future<void> seed() async {
    await run(approvalRun, WorkflowRunStatus.awaitingApproval);
    await run('run-running', WorkflowRunStatus.running);
    await taskIn(standaloneReview, TaskStatus.review);
    await taskIn(childReview, TaskStatus.review, workflowRunId: approvalRun);
    await taskIn('task-running', TaskStatus.running);
  }

  /// Accepts both tasks in review and approves the run, the three resolutions that leave nothing waiting.
  Future<void> resolveAll() async {
    await tasks.transition(standaloneReview, TaskStatus.accepted);
    await tasks.transition(childReview, TaskStatus.accepted);
    await setRunStatus(approvalRun, WorkflowRunStatus.running);
  }

  /// Creates a task and walks it through the lifecycle to [status], one step past running at most, firing each
  /// status change on [eventBus].
  Future<void> taskIn(String id, TaskStatus status, {String? workflowRunId}) async {
    await tasks.create(
      id: id,
      title: 'Task $id',
      description: 'Task $id',
      configJson: const {'needsWorktree': false},
      autoStart: true,
      workflowRunId: workflowRunId,
    );
    await tasks.transition(id, TaskStatus.running);
    if (status != TaskStatus.running) await tasks.transition(id, status);
  }

  Future<void> run(String id, WorkflowRunStatus status) {
    final now = DateTime.now();
    return runs.insert(
      WorkflowRun(id: id, definitionName: 'implement-story', status: status, startedAt: now, updatedAt: now),
    );
  }

  /// Moves a run to [status] in the repository and announces it, as the workflow executor does.
  Future<void> setRunStatus(String id, WorkflowRunStatus status) async {
    final run = (await runs.getById(id))!;
    await runs.update(run.copyWith(status: status, updatedAt: DateTime.now()));
    eventBus.fire(
      WorkflowRunStatusChangedEvent(
        runId: id,
        definitionName: run.definitionName,
        oldStatus: run.status,
        newStatus: status,
        timestamp: DateTime.now(),
      ),
    );
  }

  Future<void> dispose() async {
    await workflows.dispose();
    await tasks.dispose();
    if (_dir.existsSync()) _dir.deleteSync(recursive: true);
  }
}
