import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart';

const _admin = ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web');
const _system = ReviewResolver(kind: ReviewResolverKind.system, surface: 'system');
const _runSpan = Duration(minutes: 25);

/// Writes [count] completed `implement-plan` runs `synthetic-run-<i>`, started evenly from [from] and each finished
/// by [to], in one transaction.
///
/// Each run has one accepted child task `synthetic-task-<i>` with its move to running and its acceptance, two turns
/// and the child's automatic accept, as a real completed run leaves them. The gate change request is on no step of the
/// definition, which has no gate; it gives each run one intervention to count.
Future<void> writeSyntheticRuns(
  DatabaseBackend backend, {
  required int count,
  required DateTime from,
  required DateTime to,
}) async {
  final step = (to.difference(from) - _runSpan) ~/ count;
  if (step.isNegative) throw ArgumentError('$count runs of $_runSpan do not fit between $from and $to');
  const sourcePath = 'workflows/implement-plan.yaml';
  final definition = const WorkflowDefinitionParser().parse(
    embeddedWorkflowAssets[sourcePath]!,
    sourcePath: sourcePath,
  );
  final runs = DatabaseWorkflowRunRepository(backend);
  final tasks = DatabaseTaskRepository(backend);
  final events = TaskEventService(backend);
  final turns = TurnTraceService(backend);
  final feedback = ReviewFeedbackRepository(backend);
  await DatabaseExecutionRepositoryTransactor(backend).transaction(() async {
    for (var i = 0; i < count; i++) {
      final runId = 'synthetic-run-$i';
      final taskId = 'synthetic-task-$i';
      final start = from.add(step * i);
      DateTime at(int minutes) => start.add(Duration(minutes: minutes));
      await runs.insert(
        WorkflowRun(
          id: runId,
          definitionName: definition.name,
          status: WorkflowRunStatus.completed,
          definitionJson: definition.toJson(),
          startedAt: start,
          updatedAt: start.add(_runSpan),
          completedAt: start.add(_runSpan),
        ),
      );
      await tasks.insert(
        Task(
          id: taskId,
          title: 'Task',
          description: '',
          status: TaskStatus.accepted,
          workflowRunId: runId,
          createdAt: at(1),
          startedAt: at(2),
          completedAt: at(20),
        ),
      );
      for (final (n, (time, status)) in [(at(2), TaskStatus.running), (at(20), TaskStatus.accepted)].indexed) {
        await events.insert(
          TaskEvent(
            id: '$taskId-status-$n',
            taskId: taskId,
            timestamp: time,
            kind: TaskEventKind.statusChanged,
            details: {'oldStatus': 'queued', 'newStatus': status.name, 'trigger': 'system'},
          ),
        );
      }
      for (final turn in [0, 1]) {
        await turns.insert(
          TurnTrace(
            id: '$taskId-$turn',
            sessionId: 'synthetic-session-$i',
            taskId: taskId,
            provider: 'claude',
            startedAt: at(3 + turn),
            endedAt: at(3 + turn).add(const Duration(seconds: 30)),
            inputTokens: 1200,
            outputTokens: 300,
            cacheReadTokens: 4000,
            cacheWriteTokens: 200,
          ),
        );
      }
      await feedback.append(
        ReviewFeedback(
          id: '$runId-gate',
          runId: runId,
          stepId: 'gate',
          resolution: ReviewFeedbackResolution.changesRequested,
          resolver: _admin,
          createdAt: at(5),
        ),
      );
      await feedback.append(
        ReviewFeedback(
          id: '$runId-accept',
          taskId: taskId,
          runId: runId,
          resolution: ReviewFeedbackResolution.accept,
          resolver: _system,
          createdAt: at(20),
        ),
      );
    }
  });
}
