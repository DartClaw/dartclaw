import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show ImprovementSignalReader;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show DatabaseWorkflowRunRepository, WorkflowRun;

/// Writes improvement-signal fixtures through the repositories that own each table, with times stored the way
/// production stores them (task and run times local and offset-less).
final class ImprovementFixtures {
  new(this.backend)
    : tasks = DatabaseTaskRepository(backend),
      runs = DatabaseWorkflowRunRepository(backend),
      executions = DatabaseAgentExecutionRepository(backend),
      steps = DatabaseWorkflowStepExecutionRepository(backend),
      events = TaskEventService(backend),
      feedback = ReviewFeedbackRepository(backend),
      proposals = ImprovementProposalRepository(backend);

  final DatabaseBackend backend;
  final DatabaseTaskRepository tasks;
  final DatabaseWorkflowRunRepository runs;
  final DatabaseAgentExecutionRepository executions;
  final DatabaseWorkflowStepExecutionRepository steps;
  final TaskEventService events;
  final ReviewFeedbackRepository feedback;
  final ImprovementProposalRepository proposals;

  ImprovementSignalReader reader() => ImprovementSignalReader(runs, tasks, executions, events, feedback);

  Future<void> run(
    String id, {
    String? project,
    WorkflowRunStatus status = WorkflowRunStatus.completed,
    DateTime? at,
    Map<String, String> variables = const {},
    String? errorMessage,
  }) async {
    final time = (at ?? DateTime.utc(2026, 9, 1)).toLocal();
    await runs.insert(
      WorkflowRun(
        id: id,
        definitionName: 'fixture',
        status: status,
        variablesJson: {'PROJECT': ?project, ...variables},
        startedAt: time.subtract(const Duration(minutes: 5)),
        updatedAt: time,
        completedAt: status.terminal ? time : null,
        errorMessage: errorMessage,
      ),
    );
  }

  /// A task, standalone or the child of [runId] at [stepId], with an agent execution in [sessionId].
  Future<void> task(
    String id, {
    String? project,
    String? runId,
    String stepId = 'implement',
    TaskStatus status = TaskStatus.accepted,
    String? sessionId,
    DateTime? completedAt,
    Map<String, dynamic>? configJson,
  }) async {
    final created = DateTime.utc(2026, 9, 1).toLocal();
    final execution = AgentExecution(id: 'exec-$id', sessionId: sessionId ?? 'session-$id');
    await executions.create(execution);
    await tasks.insert(
      Task(
        id: id,
        title: 'Task $id',
        description: 'Fixture task $id',
        status: status,
        createdAt: created,
        startedAt: created,
        completedAt: completedAt?.toLocal() ?? (status.terminal ? created : null),
        agentExecutionId: execution.id,
        projectId: project,
        workflowRunId: runId,
        stepIndex: runId == null ? null : 0,
        configJson: configJson,
      ),
    );
    if (runId != null) {
      await steps.create(
        WorkflowStepExecution(
          taskId: id,
          agentExecutionId: execution.id,
          workflowRunId: runId,
          stepIndex: 0,
          stepId: stepId,
        ),
      );
    }
  }

  Future<void> event(String id, String taskId, TaskEventKind kind, DateTime at, Map<String, dynamic> details) =>
      events.insert(TaskEvent(id: id, taskId: taskId, timestamp: at.toLocal(), kind: kind, details: details));

  /// An event whose stored details are [details] verbatim, valid JSON or not.
  Future<void> rawEvent(String id, String taskId, TaskEventKind kind, DateTime at, String details) => backend.execute(
    'INSERT INTO task_events (id, task_id, timestamp, kind, details) VALUES (?, ?, ?, ?, ?)',
    [id, taskId, at.toLocal().toIso8601String(), kind.name, details],
  );

  Future<void> row(
    String id, {
    String? taskId,
    String? runId,
    String? project,
    String? stepId,
    ReviewFeedbackResolution resolution = ReviewFeedbackResolution.pushBack,
    ReviewResolverKind kind = ReviewResolverKind.admin,
    String text = '',
    required DateTime at,
  }) => feedback.append(
    ReviewFeedback(
      id: id,
      taskId: taskId,
      runId: runId,
      projectId: project,
      stepId: stepId,
      resolution: resolution,
      text: text,
      resolver: ReviewResolver(kind: kind, surface: kind == ReviewResolverKind.admin ? 'web' : kind.name),
      createdAt: at,
    ),
  );

  /// A completed supply for [runId] read up to [until], so [project]'s watermark is [until].
  Future<void> completedSupply(String runId, String project, DateTime until) async {
    await proposals.recordSupply(
      SignalSupply(runId: runId, projectId: project, readUntil: until, runs: const {}, readAt: until),
    );
    await proposals.completeSupply(runId, until);
  }
}

/// Scenario S01's watermark T and the times after it.
final watermarkT = DateTime.utc(2026, 10, 1);
DateTime afterT(int minutes) => watermarkT.add(Duration(minutes: minutes));

const skillFile = ProposalTarget(kind: ProposalTargetKind.projectFile, value: '.agents/skills/impl/SKILL.md');

/// Text that must never reach the proposer: error text, other resolver kinds' text, turns and `errors.md`.
const leakedText = [
  'RUN-ERROR-TEXT',
  'TASK-ERROR-TEXT',
  'CHANNEL-TEXT',
  'AGENT-TEXT',
  'SYSTEM-TEXT',
  'UNKNOWN-TEXT',
  'OLDER-THAN-WATERMARK',
  'BETA-PROJECT-TEXT',
  'TURN-TRANSCRIPT-TEXT',
  'ERRORS-MD-TEXT',
];

/// Scenario S01's project `acme`: five trusted signals after the watermark among every kind that must stay out, a
/// held-back pattern and an open proposal, and improvement run `run-r` whose running step `step-r` is in
/// `session-r`.
Future<void> seedScenarioS01(ImprovementFixtures f) async {
  await f.completedSupply('run-previous', 'acme', watermarkT);
  await f.run('run-r', project: 'acme', status: WorkflowRunStatus.running, at: afterT(30));
  await f.task('step-r', runId: 'run-r', stepId: 'propose', status: TaskStatus.running, sessionId: 'session-r');

  await f.task('task-a', project: 'acme', status: TaskStatus.review);
  await f.row('fb-push-back', taskId: 'task-a', project: 'acme', text: 'Read the skills first', at: afterT(1));
  await f.run('run-w', project: 'acme', at: afterT(9));
  await f.row(
    'fb-gate',
    runId: 'run-w',
    project: 'acme',
    stepId: 'plan-approval',
    resolution: ReviewFeedbackResolution.changesRequested,
    text: 'Split the migration',
    at: afterT(2),
  );
  for (final (i, kind) in [
    ReviewResolverKind.channel,
    ReviewResolverKind.agent,
    ReviewResolverKind.system,
    ReviewResolverKind.unknown,
  ].indexed) {
    await f.row(
      'fb-${kind.name}',
      taskId: 'task-a',
      project: 'acme',
      kind: kind,
      text: '${kind.name.toUpperCase()}-TEXT',
      at: afterT(3 + i),
    );
  }
  await f.run(
    'run-f',
    project: 'acme',
    status: WorkflowRunStatus.failed,
    at: afterT(10),
    errorMessage: 'RUN-ERROR-TEXT',
  );
  await f.task('task-c', runId: 'run-w', stepId: 'implement');
  await f.event('event-c-error', 'task-c', TaskEventKind.taskError, afterT(11), {'message': 'TASK-ERROR-TEXT'});
  await f.task('task-b', project: 'acme', status: TaskStatus.queued);
  await f.event('event-b-failing', 'task-b', TaskEventKind.statusChanged, afterT(12), {
    'oldStatus': 'running',
    'newStatus': 'failed',
    'trigger': 'retry-in-progress',
  });
  await f.event('event-b-retry', 'task-b', TaskEventKind.statusChanged, afterT(12).add(const Duration(seconds: 1)), {
    'oldStatus': 'failed',
    'newStatus': 'queued',
    'trigger': 'retry',
  });

  await f.task('task-d', project: 'acme', status: TaskStatus.rejected);
  await f.row(
    'fb-older',
    taskId: 'task-d',
    project: 'acme',
    resolution: ReviewFeedbackResolution.reject,
    text: 'OLDER-THAN-WATERMARK',
    at: watermarkT.subtract(const Duration(days: 1)),
  );
  await f.row('fb-beta', taskId: 'task-e', project: 'beta', text: 'BETA-PROJECT-TEXT', at: afterT(13));
  await f.backend.execute(
    "INSERT INTO turns (id, session_id, task_id, started_at, ended_at, tool_calls) VALUES ('turn-1', 'session-r', "
    "'task-a', ?, ?, ?)",
    [
      afterT(1).toIso8601String(),
      afterT(1).toIso8601String(),
      jsonEncode(['TURN-TRANSCRIPT-TEXT']),
    ],
  );

  await f.proposals.upsertHeldPattern(
    HeldBackPattern(
      projectId: 'acme',
      pattern: 'skills not read first',
      target: skillFile,
      problem: 'Edits start before the skills are read.',
      citedRuns: [
        CitedRun(id: 'task-old-1', kind: CitedRunKind.task, signalAt: watermarkT.subtract(const Duration(days: 3))),
        CitedRun(id: 'task-old-2', kind: CitedRunKind.task, signalAt: watermarkT.subtract(const Duration(days: 2))),
      ],
      updatedAt: watermarkT,
    ),
  );
  await f.proposals.insertProposal(
    ImprovementProposal(
      id: 'proposal-open',
      projectId: 'acme',
      runId: 'run-previous',
      pattern: 'missing migration test',
      problem: 'Migrations ship without a test.',
      fix: 'Require a migration test in the plan.',
      target: const ProposalTarget(kind: ProposalTargetKind.andthenSkill, value: 'andthen:plan'),
      citedRuns: [
        for (final id in ['x1', 'x2', 'x3']) CitedRun(id: id, kind: CitedRunKind.task, signalAt: watermarkT),
      ],
      evidenceCount: 3,
      createdAt: watermarkT,
    ),
  );
}
