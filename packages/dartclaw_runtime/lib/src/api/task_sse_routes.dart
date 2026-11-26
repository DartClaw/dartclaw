import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart'
    show
        AgentExecutionStatusChangedEvent,
        RunnerStateChangedEvent,
        EventBus,
        ProjectService,
        ProjectStatusChangedEvent,
        TaskEventCreatedEvent,
        TaskEventKind,
        TaskStatusChangedEvent,
        TurnWaitStateChangedEvent,
        WorkflowRunStatusChangedEvent;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowService;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../runs/runs_list_query.dart';
import '../task/runner_observer.dart';
import '../task/task_progress_tracker.dart';
import '../task/task_service.dart';
import '../task/tool_call_summary.dart';
import '../templates/task_event_display.dart';
import 'sse_broadcast.dart';

/// Creates a [Router] with the task SSE endpoint.
///
/// `GET /api/tasks/events` streams [TaskStatusChangedEvent],
/// [RunnerStateChangedEvent], [ProjectStatusChangedEvent],
/// [TaskProgressSnapshot] (task_progress), [TaskEventCreatedEvent]
/// (task_event), and workflow run status changes to connected clients via
/// Server-Sent Events.
///
/// The `connected` and `task_status_changed` frames, every
/// `workflow_sidebar_update` frame and `GET /api/tasks/sidebar-state` carry
/// `waitingCount`, the Work group's Waiting on you count over [tasks] and
/// [workflows]. A `workflow_sidebar_update` frame is sent on each run status
/// change when [workflows] is provided, and carries `runId` and `newStatus`.
Router taskSseRoutes(
  TaskService tasks,
  EventBus eventBus, {
  RunnerObserver? observer,
  ProjectService? projects,
  TaskProgressTracker? progressTracker,
  WorkflowService? workflows,
}) {
  final router = Router();
  final waiting = RunsListQuery(tasks: tasks, workflows: workflows);

  router.get('/api/tasks/sidebar-state', (Request request) async {
    final payload = {'waitingCount': await waiting.waitingCount()};
    return Response.ok(jsonEncode(payload), headers: {'Content-Type': 'application/json'});
  });

  router.get('/api/tasks/events', (Request request) async {
    final controller = StreamController<List<int>>();

    // Send initial connected message with the current waiting count and agent snapshot.
    final connectedPayload = <String, dynamic>{'type': 'connected', 'waitingCount': await waiting.waitingCount()};
    if (observer != null) {
      final capacity = observer.capacityStatus;
      connectedPayload['runners'] = {
        'runners': observer.metrics.map((m) => m.toJson()).toList(),
        'capacity': capacity.toJson(),
      };
    }
    if (projects != null) {
      final projectList = await projects.getAll();
      connectedPayload['projects'] = projectList
          .map((p) => {'id': p.id, 'name': p.name, 'status': p.status.name})
          .toList();
    }
    controller.add(sseDataFrame(jsonEncode(connectedPayload)));

    // Subscribe to task status change events.
    final taskSub = eventBus.on<TaskStatusChangedEvent>().listen((event) async {
      final payload = <String, dynamic>{
        'type': 'task_status_changed',
        'taskId': event.taskId,
        'oldStatus': event.oldStatus.name,
        'newStatus': event.newStatus.name,
        'trigger': event.trigger,
        'timestamp': event.timestamp.toIso8601String(),
        'waitingCount': await waiting.waitingCount(),
      };
      final data = jsonEncode(payload);
      if (!controller.isClosed) {
        controller.add(sseDataFrame(data));
      }
    });

    // Subscribe to runner state change events.
    final runnerSub = eventBus.on<RunnerStateChangedEvent>().listen((event) {
      final data = jsonEncode({
        'type': 'runner_state',
        'runnerId': event.runnerId,
        'state': event.state,
        'currentTaskId': event.currentTaskId,
      });
      if (!controller.isClosed) {
        controller.add(sseDataFrame(data));
      }
    });

    // Subscribe to project status change events.
    final projectSub = eventBus.on<ProjectStatusChangedEvent>().listen((event) {
      final data = jsonEncode({
        'type': 'project_status',
        'projectId': event.projectId,
        'oldStatus': event.oldStatus?.name,
        'newStatus': event.newStatus.name,
      });
      if (!controller.isClosed) {
        controller.add(sseDataFrame(data));
      }
    });

    // Subscribe to task progress updates.
    final progressSub = progressTracker?.onProgress.listen((snapshot) {
      final data = jsonEncode(snapshot.toJson());
      if (!controller.isClosed) {
        controller.add(sseDataFrame(data));
      }
    });

    // Forward raw task events for live timeline and dashboard consumers.
    // No throttle — events are low-frequency relative to task_progress.
    final taskEventSub = eventBus.on<TaskEventCreatedEvent>().listen((event) {
      TaskEventKind? kind;
      try {
        kind = TaskEventKind.fromName(event.kind);
      } catch (_) {
        // Unknown kind — forward the event without compact preview fields.
      }
      final data = jsonEncode({
        'type': 'task_event',
        'taskId': event.taskId,
        'eventId': event.eventId,
        'kind': event.kind,
        'details': event.details,
        'timestamp': event.timestamp.toIso8601String(),
        // Dashboard compact preview fields:
        if (kind != null) 'iconClass': compactEventIconClass(kind),
        if (kind != null) 'iconChar': compactEventIconChar(kind),
        if (kind != null) 'text': _compactEventText(kind, event.details),
      });
      if (!controller.isClosed) {
        controller.add(sseDataFrame(data));
      }
    });

    final turnWaitSub = eventBus.on<TurnWaitStateChangedEvent>().listen((event) {
      final data = jsonEncode({
        'type': 'turn_wait_state',
        'session_id': event.sessionId,
        'turn_id': event.turnId,
        'task_id': event.taskId,
        'state': event.state.name,
        'wait_reason': event.waitReason.jsonName,
        'waiting_since': event.waitingSince?.toIso8601String(),
        'stuck_since': event.stuckSince?.toIso8601String(),
        'global_timeout_at': event.globalTimeoutAt?.toIso8601String(),
        'can_cancel': event.canCancel,
      });
      if (!controller.isClosed) {
        controller.add(sseDataFrame(data));
      }
    });

    // The frame keeps its sidebar-era name: the open runs list refreshes on it by `runId`.
    StreamSubscription<WorkflowRunStatusChangedEvent>? workflowStatusSub;
    if (workflows != null) {
      workflowStatusSub = eventBus.on<WorkflowRunStatusChangedEvent>().listen((event) async {
        final data = jsonEncode({
          'type': 'workflow_sidebar_update',
          'runId': event.runId,
          'newStatus': event.newStatus.name,
          'waitingCount': await waiting.waitingCount(),
        });
        if (!controller.isClosed) {
          controller.add(sseDataFrame(data));
        }
      });
    }

    // Clean up on client disconnect.
    controller.onCancel = () {
      taskSub.cancel();
      runnerSub.cancel();
      projectSub.cancel();
      progressSub?.cancel();
      taskEventSub.cancel();
      turnWaitSub.cancel();
      workflowStatusSub?.cancel();
    };

    return sseResponse(controller.stream, headers: eventStreamHeadersNoBuffer);
  });

  router.get('/api/agent-executions/events', (Request request) async {
    final controller = StreamController<List<int>>();
    controller.add(sseDataFrame(jsonEncode({'type': 'connected'})));

    final executionSub = eventBus.on<AgentExecutionStatusChangedEvent>().listen((event) {
      final data = jsonEncode({
        'type': 'agent_execution_status_changed',
        'agentExecutionId': event.agentExecutionId,
        'oldStatus': event.oldStatus,
        'newStatus': event.newStatus,
        'timestamp': event.timestamp.toIso8601String(),
      });
      if (!controller.isClosed) {
        controller.add(sseDataFrame(data));
      }
    });

    controller.onCancel = () => executionSub.cancel();

    return sseResponse(controller.stream);
  });

  return router;
}

// === Dashboard compact event view-model helpers ===

/// Brief display text for compact dashboard event preview.
String _compactEventText(TaskEventKind kind, Map<String, dynamic> details) {
  return switch (kind) {
    TaskEventKind.statusChanged => truncate('Status \u2192 ${details['newStatus']?.toString() ?? 'unknown'}', 80),
    TaskEventKind.toolCalled => formatToolEventText(
      details['name']?.toString() ?? '(tool)',
      context: details['context']?.toString(),
      maxLength: 80,
    ),
    TaskEventKind.artifactCreated => truncate(details['name']?.toString() ?? '(artifact)', 80),
    TaskEventKind.structuredOutputFinalizerUsed => truncate(
      'Structured envelope: ${details['outputKey']?.toString() ?? '(output)'}',
      80,
    ),
    TaskEventKind.structuredOutputValidationFailed => truncate(
      'Structured validation failed: ${details['outputKey']?.toString() ?? '(output)'}',
      80,
    ),
    TaskEventKind.structuredOutputInlineUsed => truncate(
      'Structured inline: ${details['outputKey']?.toString() ?? '(output)'}',
      80,
    ),
    TaskEventKind.structuredOutputFallbackUsed => truncate(
      'Structured fallback: ${details['outputKey']?.toString() ?? '(output)'}',
      80,
    ),
    TaskEventKind.pushBack => truncate(details['comment']?.toString() ?? 'Push-back', 80),
    TaskEventKind.tokenUpdate => () {
      final input = (details['inputTokens'] as num?)?.toInt() ?? 0;
      final output = (details['outputTokens'] as num?)?.toInt() ?? 0;
      final total = input + output;
      if (total >= 1000) return '${(total / 1000).toStringAsFixed(1)}K tokens';
      return '$total tokens';
    }(),
    TaskEventKind.taskError => truncate(details['message']?.toString() ?? 'Error', 80),
    TaskEventKind.compaction => truncate('Compaction (trigger: ${details['trigger'] ?? 'auto'})', 80),
  };
}
