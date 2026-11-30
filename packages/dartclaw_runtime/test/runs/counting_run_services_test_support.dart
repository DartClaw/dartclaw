import 'package:dartclaw_core/dartclaw_core.dart' show Task, TaskStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun, WorkflowService;

/// A real [TaskService] that records the status filter of each [list] call.
final class CountingTaskService extends TaskService {
  new(this.repository, {super.eventBus}) : super(repository);

  final InMemoryTaskRepository repository;

  /// Each [list] call's status filter, `null` for an unfiltered read.
  final listStatuses = <TaskStatus?>[];
  int get listCalls => listStatuses.length;

  @override
  Future<List<Task>> list({TaskStatus? status}) {
    listStatuses.add(status);
    return super.list(status: status);
  }
}

/// A real lifecycle-only [WorkflowService] that records the status filter of each [list] call.
final class CountingWorkflowService extends WorkflowService {
  new({
    required super.repository,
    required super.taskService,
    required super.messageService,
    required super.eventBus,
    required super.kvService,
    required super.dataDir,
  }) : super.lifecycleOnly();

  /// Each [list] call's status filter, `null` for an unfiltered read.
  final listStatuses = <WorkflowRunStatus?>[];
  int get listCalls => listStatuses.length;

  @override
  Future<List<WorkflowRun>> list({WorkflowRunStatus? status, String? definitionName}) {
    listStatuses.add(status);
    return super.list(status: status, definitionName: definitionName);
  }
}
