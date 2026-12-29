import 'dart:io';

import 'package:args/args.dart';
import 'package:dartclaw_cli/src/commands/config_loader.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show channelReviewResolver, resolveDatabaseDsn, webReviewResolver;
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('config', mandatory: true)
    ..addOption('data-dir');
  try {
    final options = parser.parse(args);
    final configPath = resolveCliConfigPath(configPath: options.option('config'));
    if (!File(configPath).existsSync()) throw FileSystemException('Visual profile config not found', configPath);
    final dataDir = options.option('data-dir');
    final config = loadCliConfig(configPath: configPath, cliOverrides: {'data_dir': ?dataDir});
    final factory = postgresBackendFactory(
      config.database,
      resolveDsn: (database) =>
          resolveDatabaseDsn(database, credentials: CredentialRegistry(credentials: config.credentials)),
    );
    final backend = await factory(config.dartclawDbPath);
    try {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: 'visual profile PostgreSQL');
      await seedVisualProfile(backend: backend, dataDir: config.server.dataDir);
    } finally {
      await backend.close();
    }
  } on Object catch (error) {
    stderr.writeln('Visual profile seed failed: $error');
    exitCode = 1;
  }
}

/// Adds the committed visual fixtures to a prepared [backend].
///
/// Existing fixtures keep their state across launches. Artifact paths follow [dataDir], which must hold the
/// `approval-demo` definition the launcher installs as an instance custom workflow.
Future<void> seedVisualProfile({required DatabaseBackend backend, required String dataDir, DateTime? now}) async {
  final timestamp = now ?? DateTime.now();
  final root = p.normalize(p.absolute(dataDir));
  final repositoryRoot = resolveRepoRoot();
  final executions = DatabaseAgentExecutionRepository(backend);
  final tasks = DatabaseTaskRepository(backend);
  final steps = DatabaseWorkflowStepExecutionRepository(backend);
  final runs = DatabaseWorkflowRunRepository(backend);
  final events = TaskEventService(backend);
  final feedback = ReviewFeedbackRepository(backend);
  final promptJobRuns = PromptJobRunRepository(backend);
  final proposals = ImprovementProposalRepository(backend);
  final turns = TurnTraceService(backend);
  final transactor = DatabaseExecutionRepositoryTransactor(backend);

  Future<void> writeArtifact(_TaskFixture fixture, {DateTime? createdAt}) async {
    final name = fixture.artifact;
    if (name == null) return;
    final path = p.join(root, 'tasks', fixture.id, 'artifacts', name);
    final existing = createdAt == null ? await tasks.getArtifactById(fixture.id) : null;
    if (createdAt == null) {
      if (existing == null ||
          existing.taskId != fixture.id ||
          existing.name != name ||
          existing.kind != ArtifactKind.document) {
        return;
      }
      createdAt = existing.createdAt;
    }
    if (!File(path).existsSync()) throw FileSystemException('Visual profile artifact not found', path);
    if (existing?.path == path) return;
    // PostgreSQL can outlive the launcher's temporary copy of the fixture files.
    if (existing != null) {
      await tasks.deleteArtifact(existing.id);
    }
    await tasks.insertArtifact(
      TaskArtifact(
        id: fixture.id,
        taskId: fixture.id,
        name: name,
        kind: ArtifactKind.document,
        path: path,
        createdAt: createdAt,
      ),
    );
  }

  Future<void> insertTask(
    _TaskFixture fixture,
    DateTime settledAt, {
    ({String runId, WorkflowDefinition definition})? workflow,
  }) async {
    if (await tasks.getById(fixture.id) != null) {
      await writeArtifact(fixture);
      return;
    }
    final startedAt = settledAt.subtract(const Duration(minutes: 1));
    final createdAt = startedAt.subtract(const Duration(seconds: 5));
    final execution = AgentExecution(
      id: fixture.id,
      sessionId: fixture.sessionId,
      startedAt: startedAt,
      completedAt: settledAt,
    );
    WorkflowStepExecution? stepExecution;
    if (workflow != null) {
      final stepIndex = _stepIndex(workflow.definition, fixture.stepId!);
      final step = workflow.definition.steps[stepIndex];
      stepExecution = WorkflowStepExecution(
        taskId: fixture.id,
        agentExecutionId: execution.id,
        workflowRunId: workflow.runId,
        stepIndex: stepIndex,
        stepId: step.id,
        stepType: step.taskType.toJson(),
      );
    }
    final task =
        Task(
              id: fixture.id,
              title: fixture.title,
              description: fixture.description,
              acceptanceCriteria: fixture.acceptanceCriteria,
              configJson: {
                // The fixture writes the stored row directly, bypassing the task service that sets an origin.
                if (fixture.origin != RunOrigin.unknown) 'origin': fixture.origin.toJson(),
              },
              createdBy: fixture.createdBy,
              createdAt: createdAt,
              agentExecutionId: execution.id,
              workflowRunId: stepExecution?.workflowRunId,
              stepIndex: stepExecution?.stepIndex,
            )
            .transition(TaskStatus.queued, now: createdAt)
            .transition(TaskStatus.running, now: startedAt)
            .transition(fixture.status, now: settledAt);

    await executions.create(execution);
    await tasks.insert(task);
    if (stepExecution != null) {
      await steps.create(stepExecution);
    }
    await writeArtifact(fixture, createdAt: settledAt);
  }

  // Its own fixture rather than rows on an existing task: an existing task's fixture is skipped whole, so a database
  // seeded before review rounds were recorded would never gain them.
  Future<void> insertPushBackRound() async {
    const fixture = _pushBackRound;
    if (await tasks.getById(fixture.id) != null) return;
    DateTime ago(int minutes) => timestamp.subtract(Duration(minutes: minutes));
    final (created, started, reviewed, pushedBack, reviewedAgain) = (ago(14), ago(13), ago(9), ago(7), ago(2));
    final execution = AgentExecution(id: fixture.id, sessionId: fixture.sessionId, startedAt: started);
    final task =
        Task(
              id: fixture.id,
              title: fixture.title,
              description: fixture.description,
              createdAt: created.subtract(const Duration(seconds: 5)),
              agentExecutionId: execution.id,
              projectId: _visualProject,
              configJson: const {'pushBackCount': 1},
            )
            .transition(TaskStatus.queued, now: created)
            .transition(TaskStatus.running, now: started)
            .transition(TaskStatus.review, now: reviewed)
            .transition(TaskStatus.running, now: pushedBack)
            .transition(TaskStatus.review, now: reviewedAgain);
    await executions.create(execution);
    await tasks.insert(task);
    for (final (i, (time, kind, details)) in <(DateTime, TaskEventKind, Map<String, dynamic>)>[
      (created, .statusChanged, _statusChange(.draft, .queued, 'user')),
      (started, .statusChanged, _statusChange(.queued, .running, 'system')),
      (reviewed, .statusChanged, _statusChange(.running, .review, 'system')),
      (pushedBack, .pushBack, {'comment': fixture.comment}),
      (pushedBack.add(const Duration(milliseconds: 1)), .statusChanged, _statusChange(.review, .running, 'user')),
      (reviewedAgain, .statusChanged, _statusChange(.running, .review, 'system')),
    ].indexed) {
      await events.insert(
        TaskEvent(id: '${fixture.eventIdPrefix}$i', taskId: fixture.id, timestamp: time, kind: kind, details: details),
      );
    }
    await feedback.append(
      ReviewFeedback(
        id: fixture.feedbackId,
        taskId: fixture.id,
        // The task review writer's resolution reads the task's own project first, which the task carries here.
        projectId: task.projectId,
        resolution: ReviewFeedbackResolution.pushBack,
        text: fixture.comment,
        resolver: webReviewResolver,
        createdAt: pushedBack,
      ),
    );
  }

  // Each record under its own fixed id and existence check, so a database seeded before the record kind existed
  // gains them.
  Future<void> insertPromptJobRuns() async {
    for (final fixture in _promptJobRuns) {
      if (await promptJobRuns.getById(fixture.id) != null) continue;
      final startedAt = timestamp.subtract(fixture.ago);
      await promptJobRuns.insert(
        PromptJobRun(
          id: fixture.id,
          jobId: fixture.jobId,
          startedAt: startedAt,
          endedAt: startedAt.add(fixture.took),
          status: fixture.status,
          sessionId: fixture.sessionId,
          error: fixture.error,
          inputTokens: fixture.tokens.input,
          outputTokens: fixture.tokens.output,
          cacheReadTokens: fixture.tokens.cacheRead,
          cacheWriteTokens: fixture.tokens.cacheWrite,
        ),
      );
    }
  }

  // From the data directory the server loads, so the seeded runs and the listed definition cannot differ.
  WorkflowDefinition approvalDemoDefinition() {
    final path = p.join(root, 'workflows', 'custom', '$_approvalDemo.yaml');
    return const WorkflowDefinitionParser().parse(File(path).readAsStringSync(), sourcePath: path);
  }

  // implement-plan is the one built-in, so the server loads it from the embedded assets; the starting points load from
  // the repository's plugin/workflows/.
  WorkflowDefinition shippedDefinition(String name) {
    if (name == 'implement-plan') {
      final sourcePath = 'workflows/$name.yaml';
      final source = embeddedWorkflowAssets[sourcePath];
      if (source == null) throw StateError('Visual profile workflow asset missing: $sourcePath');
      return const WorkflowDefinitionParser().parse(source, sourcePath: sourcePath);
    }
    final path = p.join(repositoryRoot, 'plugin', 'workflows', '$name.yaml');
    return const WorkflowDefinitionParser().parse(File(path).readAsStringSync(), sourcePath: path);
  }

  // Its own run rather than rows on an existing one: an existing run's fixture is skipped whole, so a database seeded
  // before gate rounds were recorded would never gain them.
  Future<void> insertGateRounds() async {
    const fixture = _gateRounds;
    if (await runs.getById(fixture.id) != null) return;
    final definition = approvalDemoDefinition();
    final gate = definition.steps[_gateIndex(definition)];
    DateTime ago(int minutes) => timestamp.subtract(Duration(minutes: minutes));
    final (started, changesRequested, reopened, approved, completed) = (ago(40), ago(34), ago(32), ago(31), ago(25));
    final gateContext = <String, dynamic>{
      '${gate.id}.status': 'accepted',
      '${gate.id}.approval.status': 'approved',
      '${gate.id}.approval.message': _gateMessage(gate, fixture.plan),
      '${gate.id}.approval.requested_at': reopened.toIso8601String(),
      '${gate.id}.approval.resolved_at': approved.toIso8601String(),
      '${gate.id}.approval.feedback': fixture.changeRequest,
      '${gate.id}.approval.revision': 1,
      '${gate.id}.tokenCount': 0,
    };
    final run = WorkflowRun(
      id: fixture.id,
      definitionName: definition.name,
      status: WorkflowRunStatus.completed,
      definitionJson: definition.toJson(),
      variablesJson: fixture.variables,
      contextJson: {
        ...WorkflowContext(
          data: {'plan.status': 'accepted', 'plan': fixture.plan, ...gateContext, 'record-approval.status': 'success'},
          variables: fixture.variables,
        ).toJson(),
        ...gateContext,
      },
      startedAt: started,
      updatedAt: completed,
      completedAt: completed,
      currentStepIndex: definition.steps.length,
      origin: const RunOrigin(surface: 'web', starter: 'operator'),
    );
    await runs.insert(run);
    for (final (id, resolution, text, resolver, at) in [
      (
        fixture.changesRequestedId,
        ReviewFeedbackResolution.changesRequested,
        fixture.changeRequest,
        webReviewResolver,
        changesRequested,
      ),
      (
        fixture.approvedId,
        ReviewFeedbackResolution.approved,
        '',
        channelReviewResolver(channelType: 'slack', senderId: fixture.approver, adminSenders: const []),
        approved,
      ),
    ]) {
      await feedback.append(
        ReviewFeedback(
          id: id,
          runId: fixture.id,
          projectId: workflowRunProjectId(run),
          stepId: gate.id,
          revision: 1,
          resolution: resolution,
          text: text,
          resolver: resolver,
          createdAt: at,
        ),
      );
    }
  }

  // Each proposal under its own fixed id and existence check. Inside the seed's transaction, so only
  // `insertProposal`: the repository's resolving methods open a transaction of their own.
  Future<void> insertImprovementProposals() async {
    for (final fixture in _improvementProposals) {
      if (await proposals.getProposal(fixture.id) != null) continue;
      final createdAt = timestamp.subtract(fixture.ago);
      DateTime? after(Duration? delay) => delay == null ? null : createdAt.add(delay);
      await proposals.insertProposal(
        ImprovementProposal(
          id: fixture.id,
          projectId: _visualProject,
          runId: visualImprovementProposerRunId,
          pattern: fixture.pattern,
          problem: fixture.problem,
          fix: fixture.fix,
          target: fixture.target,
          citedRuns: [
            for (final (i, (id, kind)) in fixture.cited.indexed)
              CitedRun(
                id: id,
                kind: kind,
                signalAt: createdAt.subtract(Duration(hours: 3 - i)),
              ),
          ],
          evidenceCount: fixture.cited.length,
          kind: fixture.kind,
          url: fixture.url,
          draftBody: fixture.draftBody,
          state: fixture.state,
          remoteStatus: fixture.remoteStatus,
          stateRefreshedAt: after(fixture.refreshedAfter),
          createdAt: createdAt,
          resolvedAt: after(fixture.resolvedAfter),
        ),
      );
    }
  }

  // The completed improvement run the seeded proposals name as their proposer, under its own fixed id and existence
  // check. Its report, in the shape `ImprovementRunCompletion` stores, raises the open proposals and holds one
  // pattern back.
  Future<void> insertImprovementProposerRun() async {
    if (await runs.getById(visualImprovementProposerRunId) != null) return;
    final definition = shippedDefinition('propose-improvements');
    const variables = {'PROJECT': _visualProject};
    final report = <String, Object?>{
      'repeated': false,
      'raised': [
        for (final fixture in _improvementProposals)
          if (fixture.state == ImprovementProposalState.open)
            {
              'proposal_id': fixture.id,
              'pattern': fixture.pattern,
              'target': fixture.target.toJson(),
              'cited_runs': [
                for (final (id, kind) in fixture.cited) {'id': id, 'kind': kind.name},
              ],
              'published': fixture.kind.wireName,
              'url': ?fixture.url,
            },
      ],
      'held_back': [
        {
          'pattern': _heldBackPattern.pattern,
          'target': _heldBackPattern.target.toJson(),
          'count': _heldBackPattern.count,
          'since_rejection': null,
        },
      ],
      'duplicates': const <Object?>[],
      'refused': const <Object?>[],
    };
    final (started, completed) = (
      timestamp.subtract(const Duration(minutes: 70)),
      timestamp.subtract(const Duration(minutes: 64)),
    );
    await runs.insert(
      WorkflowRun(
        id: visualImprovementProposerRunId,
        definitionName: definition.name,
        status: WorkflowRunStatus.completed,
        definitionJson: definition.toJson(),
        variablesJson: variables,
        contextJson: {
          ...WorkflowContext(variables: variables).toJson(),
          workflowImprovementContextKey: report,
        },
        startedAt: started,
        updatedAt: completed,
        completedAt: completed,
        currentStepIndex: definition.steps.length,
        origin: const RunOrigin(surface: 'web', starter: 'operator'),
      ),
    );
  }

  // Rows on tasks that may predate them, so each has its own id and existence check rather than its task fixture's.
  Future<void> insertTurnsAndStatusEvents() async {
    final seeded = [
      for (final fixture in [..._standaloneTasks, for (final workflow in _workflows) ...workflow.tasks])
        (id: fixture.id, sessionId: fixture.sessionId, ownEvents: false),
      (id: _pushBackRound.id, sessionId: _pushBackRound.sessionId, ownEvents: true),
    ];
    for (final (:id, :sessionId, :ownEvents) in seeded) {
      final task = await tasks.getById(id);
      final startedAt = task?.startedAt;
      if (task == null || startedAt == null) throw StateError('Visual profile task $id has no start');
      if (_turnTokens[id] case (:final provider, :final tokens) when await turns.getById(_turnId(id)) == null) {
        await turns.insert(
          TurnTrace(
            id: _turnId(id),
            sessionId: sessionId,
            taskId: id,
            provider: provider,
            startedAt: startedAt.add(const Duration(seconds: 10)),
            endedAt: startedAt.add(const Duration(seconds: 40)),
            inputTokens: tokens.input,
            outputTokens: tokens.output,
            cacheReadTokens: tokens.cacheRead,
            cacheWriteTokens: tokens.cacheWrite,
          ),
        );
      }
      if (ownEvents) continue;
      final existing = {for (final event in await events.listForTask(id)) event.id};
      for (final (eventId, at, details) in [
        ('$id$_runningEventSuffix', startedAt, _statusChange(.queued, .running, 'system')),
        if (task.status == TaskStatus.accepted)
          ('$id$_acceptedEventSuffix', task.completedAt!, _statusChange(.review, .accepted, 'system')),
      ]) {
        if (existing.contains(eventId)) continue;
        await events.insert(TaskEvent(id: eventId, taskId: id, timestamp: at, kind: .statusChanged, details: details));
      }
    }
  }

  await transactor.transaction(() async {
    for (final (i, fixture) in _standaloneTasks.indexed) {
      await insertTask(fixture, timestamp.subtract(Duration(minutes: 20 - i * 3)));
    }
    await insertPushBackRound();
    await insertPromptJobRuns();
    await insertGateRounds();

    for (final (i, fixture) in _workflows.indexed) {
      if (await runs.getById(fixture.id) != null) {
        for (final task in fixture.tasks) {
          await writeArtifact(task);
        }
        continue;
      }
      final definition = fixture.definition == _approvalDemo
          ? approvalDemoDefinition()
          : shippedDefinition(fixture.definition);
      final settledAt = timestamp.subtract(Duration(minutes: 10 - i * 3));
      final run = _workflowRun(fixture, definition, settledAt);
      await runs.insert(run);
      for (final (taskIndex, task) in fixture.tasks.indexed) {
        await insertTask(
          task,
          settledAt.subtract(Duration(minutes: fixture.tasks.length - taskIndex)),
          workflow: (runId: run.id, definition: definition),
        );
      }
    }
    await insertImprovementProposals();
    await insertImprovementProposerRun();
    await insertTurnsAndStatusEvents();
  });
  await _seedReleaseKnowledge(backend);
}

Future<void> _seedReleaseKnowledge(DatabaseBackend backend) async {
  const source = 'wiki/release.md';
  final createdAt = DateTime.utc(2026, 4, 14);
  final kg = TemporalKnowledgeGraphService(backend);
  final existing = (await kg.timeline(entity: 'release')).where((fact) => fact.source == source);
  final seededFacts = {for (final fact in existing) (fact.predicate, fact.value)};
  final eng = DomainLabels.parse(['eng'], field: 'domains');
  for (final (predicate, value, labels) in [
    ('rollout', 'The release rollout starts on Tuesday.', eng),
    (
      'billing',
      'The release adds a monthly billing option.',
      DomainLabels.parse(['public', 'sales'], field: 'domains'),
    ),
    ('announcement', 'The release announcement needs an editorial review.', DomainLabels.empty),
  ]) {
    if (seededFacts.contains((predicate, value))) continue;
    await kg.addFact(
      entity: 'release',
      predicate: predicate,
      value: value,
      validFrom: createdAt.toIso8601String(),
      source: source,
      domains: labels,
    );
  }

  await EvidenceStore(backend).applyDrop(
    source: 'git:dartclaw',
    mode: EvidenceDropMode.snapshot,
    records: [
      EvidenceRecordInput(
        externalId: '1',
        title: 'Release moved',
        body: 'The release rollout moved to Tuesday to make time for verification.',
        url: 'https://example.com/c/1',
        author: 'kim',
        createdAt: createdAt,
        domains: eng,
      ),
      EvidenceRecordInput(
        externalId: '2',
        body: 'The release announcement draft is ready for review.',
        url: 'https://example.com/c/2',
        author: 'lee',
        createdAt: createdAt,
      ),
    ],
  );
}

/// The repository root: the first directory, walking up from the script's location and then from the working directory,
/// that holds `plugin/workflows/`. The script comes first so the seed runs from the package root, the repository root or
/// a profile data directory alike.
String resolveRepoRoot() {
  final starts = [
    if (Platform.script.scheme == 'file') File.fromUri(Platform.script).parent.path,
    Directory.current.path,
  ];
  for (final start in starts) {
    for (var dir = p.absolute(start); ; dir = p.dirname(dir)) {
      if (Directory(p.join(dir, 'plugin', 'workflows')).existsSync()) return dir;
      if (p.dirname(dir) == dir) break;
    }
  }
  throw StateError(
    'Could not resolve the DartClaw repository root (plugin/workflows/) from ${Directory.current.path}.',
  );
}

WorkflowRun _workflowRun(_WorkflowFixture fixture, WorkflowDefinition definition, DateTime settledAt) {
  final approvalIndex = fixture.status == WorkflowRunStatus.awaitingApproval ? _gateIndex(definition) : null;
  final approval = approvalIndex == null ? null : definition.steps[approvalIndex];
  final approvalMeta = <String, dynamic>{
    if (approval != null) ...{
      '${approval.id}.status': 'pending',
      '${approval.id}.approval.status': 'pending',
      '${approval.id}.approval.message': _gateMessage(approval, fixture.context['plan'] as String),
      '${approval.id}.approval.requested_at': settledAt.toIso8601String(),
      '${approval.id}.tokenCount': 0,
    },
  };
  final context = WorkflowContext(data: {...fixture.context, ...approvalMeta}, variables: fixture.variables);
  return WorkflowRun(
    id: fixture.id,
    definitionName: definition.name,
    status: fixture.status,
    definitionJson: definition.toJson(),
    variablesJson: fixture.variables,
    contextJson: {
      ...context.toJson(),
      ...approvalMeta,
      if (approval != null) ...{'_approval.pending.stepId': approval.id, '_approval.pending.stepIndex': approvalIndex},
    },
    startedAt: settledAt.subtract(const Duration(minutes: 8)),
    updatedAt: settledAt,
    completedAt: fixture.status.terminal ? settledAt : null,
    currentStepIndex: switch (fixture.status) {
      WorkflowRunStatus.completed => definition.steps.length,
      WorkflowRunStatus.failed => _stepIndex(definition, fixture.tasks.last.stepId!),
      _ => approvalIndex! + 1,
    },
    errorMessage: approval == null ? fixture.errorMessage : 'approval required: ${approval.id}',
    origin: fixture.origin,
  );
}

int _stepIndex(WorkflowDefinition definition, String stepId) {
  final index = definition.steps.indexWhere((step) => step.id == stepId);
  if (index == -1) throw StateError('Visual profile step ${definition.name}/$stepId is missing');
  return index;
}

/// The approval step of [definition] that can send its run back.
int _gateIndex(WorkflowDefinition definition) {
  final index = definition.steps.indexWhere(
    (step) => step.taskType == WorkflowTaskType.approval && step.revise != null,
  );
  if (index == -1) {
    throw StateError('Visual profile requires an approval step with a revise step in ${definition.name}');
  }
  return index;
}

/// The message [gate] shows for [plan], as the engine resolves its prompt.
String _gateMessage(WorkflowStep gate, String plan) => gate.prompts!.first.replaceAll('{{context.plan}}', plan);

typedef _TaskFixture = ({
  String id,
  String sessionId,
  String title,
  String description,
  TaskStatus status,
  String? stepId,
  String? acceptanceCriteria,
  String? artifact,
  RunOrigin origin,
  String? createdBy,
});

const List<_TaskFixture> _standaloneTasks = [
  (
    id: '35deacb6-7c33-47db-8dc6-4bf1a2a68dc8',
    sessionId: '13fbb8b0-a1f5-4d08-b883-210ee58d4296',
    title: 'Review runtime output',
    description: 'Create a markdown summary of the seeded workspace status.',
    status: TaskStatus.accepted,
    stepId: null,
    acceptanceCriteria: 'Produce a concise markdown document.',
    artifact: 'answer.md',
    origin: RunOrigin(
      surface: 'slack',
      channelType: 'slack',
      recipientId: 'C0VISUAL',
      sessionKey: 'agent:main:group:slack:C0VISUAL',
      senderId: 'U0VISUAL',
    ),
    createdBy: 'U0VISUAL',
  ),
  (
    id: '157dc0bb-7c00-4a3a-8d26-8a99d4b7aad6',
    sessionId: 'cfa9a4f8-c45c-4099-8352-7d3c06337134',
    title: 'Draft task review',
    description: 'Create a task without auto-start to inspect the draft flow.',
    status: TaskStatus.failed,
    stepId: null,
    acceptanceCriteria: 'Should provide a clear way to start the task.',
    artifact: null,
    origin: RunOrigin(surface: 'mcp'),
    createdBy: 'agent',
  ),
  (
    id: '8e7eeab8-8e32-4f14-8687-0378f4591b2e',
    sessionId: 'd546c143-18ad-4f1b-8fdd-c6548af7d54c',
    title: 'E2E Test Task',
    description: 'Summarize the README file and list key features',
    status: TaskStatus.review,
    stepId: null,
    acceptanceCriteria: null,
    artifact: null,
    origin: RunOrigin.unknown,
    createdBy: null,
  ),
];

Map<String, dynamic> _statusChange(TaskStatus from, TaskStatus to, String trigger) => {
  'oldStatus': from.name,
  'newStatus': to.name,
  'trigger': trigger,
};

/// A standalone task on the profile's project in review after one push-back round, with its status events, push-back
/// event and feedback row.
const _pushBackRound = (
  id: '87b864c0-8b04-4003-b189-03d0ea1781ad',
  sessionId: 'cc85b13f-021a-4e56-a859-194e0193bf2a',
  eventIdPrefix: '3c1b3c8f-1409-404b-b09e-2a94446e8c9',
  feedbackId: '5e83af8b-6821-4ee6-86a6-e4e572e7f968',
  title: 'Add retry to sync',
  description: 'Retry a failed workspace sync with backoff before reporting the error.',
  comment: "Read the project's skills first",
);

/// The approval-gated workflow the launcher installs in the data directory.
const _approvalDemo = 'approval-demo';

/// A completed [_approvalDemo] run on the profile's project whose plan gate was sent back once from the web and then
/// approved from Slack, with both gate rows; the approver is `channel` because the profile lists no
/// `governance.admin_senders`.
const _gateRounds = (
  id: '66666666-6666-4666-8666-666666666666',
  variables: {'FEATURE': 'Account recovery', 'PROJECT': _visualProject},
  plan: 'The schema migration as its own story, then recovery by email',
  changeRequest: 'Split the migration into its own story',
  changesRequestedId: '6c0f4a52-2d8e-4b6a-9a51-3f1d7e2b8c01',
  approvedId: '6c0f4a52-2d8e-4b6a-9a51-3f1d7e2b8c02',
  approver: 'U0VISUAL',
);

/// Fires of the profile's `daily-summary` and `test-job` prompt jobs, with session ids but no session directories.
const _promptJobRuns = [
  (
    id: 'c7d1c2a0-5b8e-4f4e-9d61-2f0b8a6e1d01',
    jobId: 'daily-summary',
    ago: Duration(hours: 27),
    took: Duration(seconds: 48),
    status: PromptJobRunStatus.completed,
    sessionId: '6f1e9b52-3c47-4d8a-a0b9-7e2d5c8f4a11',
    error: null,
    tokens: (input: 1840, output: 412, cacheRead: 9600, cacheWrite: 1200),
  ),
  (
    id: 'c7d1c2a0-5b8e-4f4e-9d61-2f0b8a6e1d02',
    jobId: 'daily-summary',
    ago: Duration(hours: 3),
    took: Duration(seconds: 52),
    status: PromptJobRunStatus.completed,
    sessionId: '6f1e9b52-3c47-4d8a-a0b9-7e2d5c8f4a11',
    error: null,
    tokens: (input: 1910, output: 388, cacheRead: 10240, cacheWrite: 0),
  ),
  (
    id: 'c7d1c2a0-5b8e-4f4e-9d61-2f0b8a6e1d03',
    jobId: 'test-job',
    ago: Duration(hours: 2),
    took: Duration(seconds: 6),
    status: PromptJobRunStatus.failed,
    sessionId: '8a3d0c7e-91b4-4e2f-b6d5-0c4f7a9e2b22',
    error: 'ScheduleTurnFailureException: Turn failed: provider overloaded, retry later',
    tokens: (input: 120, output: 0, cacheRead: 0, cacheWrite: 0),
  ),
];

String _turnId(String taskId) => '$taskId-turn';
const _runningEventSuffix = '-running';
const _acceptedEventSuffix = '-accepted';

/// One turn per seeded task: none for "Draft task review", so a task without turns renders, and Codex for one
/// code-review step.
const _turnTokens = <String, ({String provider, ({int input, int output, int cacheRead, int cacheWrite}) tokens})>{
  '35deacb6-7c33-47db-8dc6-4bf1a2a68dc8': (
    provider: 'claude',
    tokens: (input: 3200, output: 640, cacheRead: 18400, cacheWrite: 2100),
  ),
  '8e7eeab8-8e32-4f14-8687-0378f4591b2e': (
    provider: 'claude',
    tokens: (input: 2100, output: 380, cacheRead: 9200, cacheWrite: 1400),
  ),
  '87b864c0-8b04-4003-b189-03d0ea1781ad': (
    provider: 'claude',
    tokens: (input: 4800, output: 920, cacheRead: 26400, cacheWrite: 3100),
  ),
  '42222222-2222-4222-8222-000000000010': (
    provider: 'claude',
    tokens: (input: 5600, output: 1240, cacheRead: 31200, cacheWrite: 2800),
  ),
  '43333333-3333-4333-8333-000000000005': (
    provider: 'codex',
    tokens: (input: 7400, output: 1600, cacheRead: 22000, cacheWrite: 0),
  ),
  'c27b0349-b3ef-44ee-b6ae-6fc004c662d0': (
    provider: 'claude',
    tokens: (input: 3900, output: 710, cacheRead: 14800, cacheWrite: 1900),
  ),
  '41111111-1111-4111-8111-000000000010': (
    provider: 'claude',
    tokens: (input: 6200, output: 1480, cacheRead: 35600, cacheWrite: 4200),
  ),
};

typedef _WorkflowFixture = ({
  String id,
  String definition,
  WorkflowRunStatus status,
  Map<String, String> variables,
  Map<String, dynamic> context,
  String? errorMessage,
  RunOrigin origin,
  List<_TaskFixture> tasks,
});

const List<_WorkflowFixture> _workflows = [
  (
    id: '22222222-2222-4222-8222-222222222222',
    definition: 'implement-plan',
    status: WorkflowRunStatus.completed,
    variables: {'FEATURE': 'docs/specs/session-export'},
    context: {
      'discover-plan-state.status': 'accepted',
      'check-gate-probe.status': 'success',
      'story-pipeline.status': 'success',
      'implement.status': 'accepted',
      'fast-check.status': 'success',
      'step.fast-check-fix-loop.outcome': 'skipped',
      'step.fast-check-triage.outcome': 'skipped',
      'step.fast-check-recheck.outcome': 'skipped',
      'plan-review.status': 'accepted',
      'architecture-review.status': 'accepted',
      'step.remediate.outcome': 'skipped',
      'step.remediate-architecture.outcome': 'skipped',
      'step.re-review.outcome': 'skipped',
      'step.re-architecture-review.outcome': 'skipped',
      'full-check.status': 'success',
      'step.full-check-triage.outcome': 'skipped',
      'step.full-check-recheck.outcome': 'skipped',
    },
    errorMessage: null,
    origin: RunOrigin(surface: 'web', starter: 'operator'),
    tasks: [
      (
        id: '42222222-2222-4222-8222-000000000010',
        sessionId: '52222222-2222-4222-8222-222222222222',
        title: 'implement-plan · Ship',
        description: 'Record the completed implement-plan run for session export and summarize what shipped.',
        status: TaskStatus.accepted,
        stepId: 'ship',
        acceptanceCriteria: null,
        artifact: 'session-export-spec.md',
        origin: RunOrigin.unknown,
        createdBy: null,
      ),
    ],
  ),
  (
    id: '33333333-3333-4333-8333-333333333333',
    definition: 'code-review',
    status: WorkflowRunStatus.failed,
    variables: {'TARGET': 'Workflow card spacing'},
    context: {},
    errorMessage: 'Remediate Findings failed: the working tree contains conflicting changes.',
    origin: RunOrigin(surface: 'github', starter: 'github'),
    tasks: [
      (
        id: '43333333-3333-4333-8333-000000000005',
        sessionId: '53333333-3333-4333-8333-333333333333',
        title: 'code-review · Review Code',
        description: 'Review the workflow card spacing and record the findings.',
        status: TaskStatus.accepted,
        stepId: 'review-code',
        acceptanceCriteria: null,
        artifact: 'workflow-card-review.md',
        origin: RunOrigin.unknown,
        createdBy: null,
      ),
      (
        id: 'c27b0349-b3ef-44ee-b6ae-6fc004c662d0',
        sessionId: 'e1d6ace1-6849-4e24-95a6-f857953881d6',
        title: 'code-review · Remediate Findings',
        description: 'Remediate the issues from the workflow card spacing review.',
        status: TaskStatus.failed,
        stepId: 'remediate',
        acceptanceCriteria: null,
        artifact: null,
        origin: RunOrigin.unknown,
        createdBy: null,
      ),
    ],
  ),
  (
    id: '11111111-1111-4111-8111-111111111111',
    definition: _approvalDemo,
    status: WorkflowRunStatus.awaitingApproval,
    variables: {'FEATURE': 'Welcome dashboard'},
    context: {'plan': '11 stories in 4 phases, starting with the setup checklist'},
    errorMessage: null,
    origin: RunOrigin(surface: 'cli', starter: 'operator'),
    tasks: [
      (
        id: '41111111-1111-4111-8111-000000000010',
        sessionId: '51111111-1111-4111-8111-111111111111',
        title: 'approval-demo · Write Plan',
        description: 'Write the implementation plan for the welcome dashboard.',
        status: TaskStatus.accepted,
        stepId: 'plan',
        acceptanceCriteria: null,
        artifact: 'plan-summary.md',
        origin: RunOrigin.unknown,
        createdBy: null,
      ),
    ],
  ),
];

/// The completed `propose-improvements` run every seeded proposal names as its proposer.
const visualImprovementProposerRunId = '77777777-7777-4777-8777-777777777777';

/// The profile's one configured project.
const _visualProject = 'visual-demo';

/// The pattern the proposer run's report holds back, cited by fewer runs than a proposal needs.
const _heldBackPattern = (
  pattern: 'task summary omits the changed files',
  target: ProposalTarget(kind: ProposalTargetKind.andthenSkill, value: 'andthen:review'),
  count: 2,
);

typedef _ProposalFixture = ({
  String id,
  Duration ago,
  String pattern,
  String problem,
  String fix,
  ProposalTarget target,
  List<(String, CitedRunKind)> cited,
  ImprovementProposalKind kind,
  String? url,
  String? draftBody,
  ImprovementProposalState state,
  String? remoteStatus,
  Duration? refreshedAfter,
  Duration? resolvedAfter,
});

/// One open issue draft, one open pull request last refreshed before the proposer run ended, one approved merged pull
/// request and one rejected patch draft for `visual-demo`, each citing three of the seeded runs. The profile's project
/// has no GitHub credential, so the open pull request renders with its last known state.
const List<_ProposalFixture> _improvementProposals = [
  (
    id: '7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a01',
    ago: Duration(hours: 1),
    pattern: 'plan approved without a migration story',
    problem: 'Plans that change the schema reach approval with the migration folded into a feature story.',
    fix: 'Ask the planner to split every schema change into its own migration story before the plan gate.',
    target: ProposalTarget(kind: ProposalTargetKind.andthenSkill, value: 'andthen:plan'),
    cited: [
      ('66666666-6666-4666-8666-666666666666', CitedRunKind.workflow),
      ('11111111-1111-4111-8111-111111111111', CitedRunKind.workflow),
      ('87b864c0-8b04-4003-b189-03d0ea1781ad', CitedRunKind.task),
    ],
    kind: ImprovementProposalKind.issueDraft,
    url: null,
    draftBody:
        '## Split schema changes into a migration story\n\nThree runs had their plan sent back for a migration '
        'folded into a feature story. Ask `andthen:plan` to give each schema change its own story.',
    state: ImprovementProposalState.open,
    remoteStatus: null,
    refreshedAfter: null,
    resolvedAfter: null,
  ),
  (
    id: '7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a04',
    ago: Duration(minutes: 65),
    pattern: 'story retried without reading the failure',
    problem: 'A failed story is retried with the same prompt, so the retry repeats the mistake that failed it.',
    fix: "Give the implement step the failed attempt's error before it retries the story.",
    target: ProposalTarget(kind: ProposalTargetKind.projectFile, value: 'workflows/implement-plan.yaml'),
    cited: [
      ('22222222-2222-4222-8222-222222222222', CitedRunKind.workflow),
      ('35deacb6-7c33-47db-8dc6-4bf1a2a68dc8', CitedRunKind.task),
      ('8e7eeab8-8e32-4f14-8687-0378f4591b2e', CitedRunKind.task),
    ],
    kind: ImprovementProposalKind.pullRequest,
    url: 'https://github.com/visual-demo/app/pull/43',
    draftBody: null,
    state: ImprovementProposalState.open,
    remoteStatus: 'open',
    refreshedAfter: Duration.zero,
    resolvedAfter: null,
  ),
  (
    id: '7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a02',
    ago: Duration(days: 2),
    pattern: 'skills not read first',
    problem: "The implementer starts editing before it reads the project's skills.",
    fix: 'Open the implement skill with a step that reads `.agents/skills` before the first edit.',
    target: ProposalTarget(kind: ProposalTargetKind.projectFile, value: '.agents/skills/implement/SKILL.md'),
    cited: [
      ('87b864c0-8b04-4003-b189-03d0ea1781ad', CitedRunKind.task),
      ('22222222-2222-4222-8222-222222222222', CitedRunKind.workflow),
      ('157dc0bb-7c00-4a3a-8d26-8a99d4b7aad6', CitedRunKind.task),
    ],
    kind: ImprovementProposalKind.pullRequest,
    url: 'https://github.com/visual-demo/app/pull/42',
    draftBody: null,
    state: ImprovementProposalState.approved,
    remoteStatus: 'merged',
    refreshedAfter: Duration(hours: 20),
    resolvedAfter: Duration(hours: 20),
  ),
  (
    id: '7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a03',
    ago: Duration(days: 4),
    pattern: 'review remediation on a dirty tree',
    problem: 'Remediation steps fail when the working tree already holds conflicting changes.',
    fix: 'Have the code-review workflow check the tree is clean before its remediate step.',
    target: ProposalTarget(kind: ProposalTargetKind.projectFile, value: 'workflows/code-review.yaml'),
    cited: [
      ('33333333-3333-4333-8333-333333333333', CitedRunKind.workflow),
      ('35deacb6-7c33-47db-8dc6-4bf1a2a68dc8', CitedRunKind.task),
      ('8e7eeab8-8e32-4f14-8687-0378f4591b2e', CitedRunKind.task),
    ],
    kind: ImprovementProposalKind.patchDraft,
    url: null,
    draftBody:
        '--- a/workflows/code-review.yaml\n+++ b/workflows/code-review.yaml\n@@\n   - id: remediate\n'
        '+    entryGate: git.clean == true\n',
    state: ImprovementProposalState.rejected,
    remoteStatus: null,
    refreshedAfter: null,
    resolvedAfter: Duration(days: 1),
  ),
];
