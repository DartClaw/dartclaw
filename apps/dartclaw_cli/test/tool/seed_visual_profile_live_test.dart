@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness;
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart' show Request;
import 'package:test/test.dart';

import '../../../../packages/dartclaw_core/test/storage/postgres_live_support.dart';
import '../../tool/seed_visual_profile.dart';
import '../helpers/synthetic_runs.dart';

const _pushBackTaskId = '87b864c0-8b04-4003-b189-03d0ea1781ad';
const _gateRunId = '66666666-6666-4666-8666-666666666666';
const _draftTaskId = '157dc0bb-7c00-4a3a-8d26-8a99d4b7aad6';
const _codexTaskId = '43333333-3333-4333-8333-000000000005';
const _stalePullRequestId = '7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a04';

/// The held-back pattern the seeded proposer run's report names, as `ImprovementRunCompletion` writes it.
const _heldBack = {
  'pattern': 'task summary omits the changed files',
  'target': {'kind': 'andthen_skill', 'value': 'andthen:review'},
  'count': 2,
  'since_rejection': null,
};

void main() {
  final now = DateTime.utc(2026, 4, 15, 12);
  late String dataDir;
  late WorkflowDefinition approvalDemo;
  late String repositoryRoot;

  setUpAll(() async {
    final runner = (await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_cli/src/runner.dart')))!;
    repositoryRoot = p.normalize(p.join(p.dirname(p.fromUri(runner)), '../../../..'));
    final profiles = p.join(repositoryRoot, 'dev', 'testing', 'profiles');
    // The data directory as the launcher prepares it: the committed fixtures plus the shared approval-gated workflow.
    final prepared = await Directory.systemTemp.createTemp('dartclaw-visual-data-');
    addTearDown(() => prepared.delete(recursive: true));
    dataDir = prepared.path;
    await _copyDirectory(p.join(profiles, 'visual', 'data'), dataDir);
    final shared = File(p.join(profiles, 'shared-workflows', 'approval-demo.yaml'));
    approvalDemo = const WorkflowDefinitionParser().parse(shared.readAsStringSync(), sourcePath: shared.path);
    final custom = await Directory(p.join(dataDir, 'workflows', 'custom')).create(recursive: true);
    await shared.copy(p.join(custom.path, p.basename(shared.path)));
    initEmbeddedTemplates();
  });
  tearDownAll(resetTemplates);

  // The shipped file a seeded run of [name] must match: implement-plan from the embedded assets, the starting points
  // from plugin/workflows/.
  WorkflowDefinition shippedDefinition(String name) {
    if (name == 'approval-demo') return approvalDemo;
    if (name == 'implement-plan') {
      final sourcePath = 'workflows/$name.yaml';
      return const WorkflowDefinitionParser().parse(embeddedWorkflowAssets[sourcePath]!, sourcePath: sourcePath);
    }
    final path = p.join(repositoryRoot, 'plugin', 'workflows', '$name.yaml');
    return const WorkflowDefinitionParser().parse(File(path).readAsStringSync(), sourcePath: path);
  }

  test('seeds all task and run states and links every committed artifact and task session', () async {
    await withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
      await seedVisualProfile(backend: backend, dataDir: dataDir, now: now);

      final taskRepository = DatabaseTaskRepository(backend);
      final runRepository = DatabaseWorkflowRunRepository(backend);
      final stepRepository = DatabaseWorkflowStepExecutionRepository(backend);
      final executionRepository = DatabaseAgentExecutionRepository(backend);
      final tasks = await taskRepository.list();
      final allRuns = await runRepository.list();
      // The gate-rounds and proposer runs have no step tasks; each is checked on its own below.
      final runs = allRuns.where((run) => run.id != _gateRunId && run.id != visualImprovementProposerRunId).toList();
      final tasksById = {for (final task in tasks) task.id: task};

      expect(
        {for (final task in tasks.where((task) => task.workflowRunId == null)) task.id: task.status},
        {
          '35deacb6-7c33-47db-8dc6-4bf1a2a68dc8': TaskStatus.accepted,
          '157dc0bb-7c00-4a3a-8d26-8a99d4b7aad6': TaskStatus.failed,
          '8e7eeab8-8e32-4f14-8687-0378f4591b2e': TaskStatus.review,
          _pushBackTaskId: TaskStatus.review,
        },
      );
      expect(tasks, hasLength(8));
      final pushBackEvents = await TaskEventService(backend).listForTask(_pushBackTaskId);
      expect(
        [
          for (final event in pushBackEvents)
            event.kind == TaskEventKind.pushBack ? 'pushBack: ${event.details['comment']}' : event.details['newStatus'],
        ],
        ['queued', 'running', 'review', "pushBack: Read the project's skills first", 'running', 'review'],
      );
      final feedbackRows = await ReviewFeedbackRepository(backend).list(const ReviewFeedbackFilter());
      final pushBackRows = await ReviewFeedbackRepository(backend)
          .list(const ReviewFeedbackFilter(taskId: _pushBackTaskId));
      expect(
        [
          for (final row in pushBackRows)
            (
              row.taskId,
              row.projectId,
              row.resolution,
              row.text,
              row.resolver.kind,
              row.resolver.surface,
              row.resolver.id,
            ),
        ],
        [
          (
            _pushBackTaskId,
            'visual-demo',
            ReviewFeedbackResolution.pushBack,
            "Read the project's skills first",
            ReviewResolverKind.admin,
            'web',
            null,
          ),
        ],
      );
      expect(pushBackRows.single.createdAt, pushBackEvents[3].timestamp.toUtc());
      final gateRun = allRuns.singleWhere((run) => run.id == _gateRunId);
      expect(
        (gateRun.definitionName, gateRun.status, gateRun.completedAt),
        ('approval-demo', WorkflowRunStatus.completed, gateRun.updatedAt),
      );
      expect(WorkflowDefinition.fromJson(gateRun.definitionJson).toJson(), approvalDemo.toJson());
      expect(await taskRepository.listByWorkflowRunIds([_gateRunId]), isEmpty);
      const gate = 'plan-approval';
      final gateStep = approvalDemo.steps.singleWhere((step) => step.id == gate);
      expect((gateStep.taskType, gateStep.revise), (WorkflowTaskType.approval, 'plan'));
      expect(
        [
          for (final key in ['status', 'approval.status', 'approval.feedback', 'approval.revision'])
            workflowContextValue(gateRun, '$gate.$key'),
        ],
        ['accepted', 'approved', 'Split the migration into its own story', 1],
      );
      final gateRows = await ReviewFeedbackRepository(backend).list(const ReviewFeedbackFilter(runId: _gateRunId));
      expect(
        [
          for (final row in gateRows)
            (
              row.stepId,
              row.taskId,
              row.projectId,
              row.revision,
              row.resolution,
              row.text,
              row.resolver.kind,
              row.resolver.surface,
              row.resolver.id,
            ),
        ],
        [
          (
            gate,
            null,
            'visual-demo',
            1,
            ReviewFeedbackResolution.approved,
            '',
            ReviewResolverKind.channel,
            'slack',
            'U0VISUAL',
          ),
          (
            gate,
            null,
            'visual-demo',
            1,
            ReviewFeedbackResolution.changesRequested,
            'Split the migration into its own story',
            ReviewResolverKind.admin,
            'web',
            null,
          ),
        ],
      );
      expect(
        gateRows.first.createdAt,
        DateTime.parse(workflowContextValue(gateRun, '$gate.approval.resolved_at') as String).toUtc(),
      );
      expect(feedbackRows.map((row) => row.id), unorderedEquals([...pushBackRows, ...gateRows].map((row) => row.id)));
      final promptJobRuns = await PromptJobRunRepository(backend).list(const PromptJobRunFilter());
      expect(
        [
          for (final run in promptJobRuns)
            (run.jobId, run.status, run.error, run.inputTokens > 0, run.sessionId != null, run.endedAt != null),
        ],
        [
          (
            'test-job',
            PromptJobRunStatus.failed,
            'ScheduleTurnFailureException: Turn failed: provider overloaded, '
                'retry later',
            true,
            true,
            true,
          ),
          ('daily-summary', PromptJobRunStatus.completed, null, true, true, true),
          ('daily-summary', PromptJobRunStatus.completed, null, true, true, true),
        ],
      );
      for (final run in promptJobRuns) {
        expect(run.startedAt.isBefore(run.endedAt!), isTrue, reason: run.id);
        expect(run.endedAt!.isAfter(now), isFalse, reason: run.id);
      }
      expect(
        runs.map((run) => run.status),
        unorderedEquals([WorkflowRunStatus.completed, WorkflowRunStatus.failed, WorkflowRunStatus.awaitingApproval]),
      );

      const slack = RunOrigin(
        surface: 'slack',
        channelType: 'slack',
        recipientId: 'C0VISUAL',
        sessionKey: 'agent:main:group:slack:C0VISUAL',
        senderId: 'U0VISUAL',
      );
      final origins = {
        for (final id in [
          '35deacb6-7c33-47db-8dc6-4bf1a2a68dc8',
          '157dc0bb-7c00-4a3a-8d26-8a99d4b7aad6',
          '8e7eeab8-8e32-4f14-8687-0378f4591b2e',
        ])
          id: (tasksById[id]!.origin, tasksById[id]!.createdBy),
        for (final run in runs) run.status.name: (run.origin, run.origin.starter),
      };
      expect(origins, {
        '35deacb6-7c33-47db-8dc6-4bf1a2a68dc8': (slack, 'U0VISUAL'),
        '157dc0bb-7c00-4a3a-8d26-8a99d4b7aad6': (const RunOrigin(surface: 'mcp'), 'agent'),
        '8e7eeab8-8e32-4f14-8687-0378f4591b2e': (RunOrigin.unknown, null),
        'completed': (const RunOrigin(surface: 'web', starter: 'operator'), 'operator'),
        'failed': (const RunOrigin(surface: 'github', starter: 'github'), 'github'),
        'awaitingApproval': (const RunOrigin(surface: 'cli', starter: 'operator'), 'operator'),
      });
      expect(origins.values.map((origin) => origin.$1.surface).where((s) => s != 'unknown').toSet().length, 5);

      final sessions = await _taskSessions(dataDir);
      expect(sessions.keys, unorderedEquals(tasksById.keys));
      expect(
        (await executionRepository.list()).map((execution) => execution.id),
        unorderedEquals(tasks.map((task) => task.agentExecutionId)),
      );
      for (final task in tasks) {
        final execution = await executionRepository.get(task.agentExecutionId!);
        expect(execution?.sessionId, sessions[task.id]!.id, reason: task.id);
        expect(task.sessionId, execution?.sessionId, reason: task.id);
        expect(task.createdAt.isBefore(task.startedAt!), isTrue, reason: task.id);
        expect(task.startedAt!.isBefore(now), isTrue, reason: task.id);
        if (task.status.terminal) {
          expect(task.completedAt!.isAfter(task.startedAt!), isTrue, reason: task.id);
          expect(task.completedAt!.isAfter(now), isFalse, reason: task.id);
        } else {
          expect(task.completedAt, isNull, reason: task.id);
        }
      }

      final messages = MessageService(baseDir: p.join(dataDir, 'sessions'));
      try {
        for (final task in tasks.where((task) => task.workflowRunId == null)) {
          final first = (await messages.getMessages(task.sessionId!)).first;
          expect(first.content, startsWith('## Task: ${task.title}\n\n${task.description}'));
        }
      } finally {
        await messages.dispose();
      }

      final artifactDirectories = Directory(p.join(dataDir, 'tasks')).listSync().whereType<Directory>();
      final artifactsByTask = <String, List<TaskArtifact>>{};
      for (final task in tasks) {
        artifactsByTask[task.id] = await taskRepository.listArtifactsByTask(task.id);
      }
      expect(
        artifactDirectories.map((directory) => p.basename(directory.path)),
        unorderedEquals(artifactsByTask.entries.where((e) => e.value.isNotEmpty).map((e) => e.key)),
      );
      for (final directory in artifactDirectories) {
        final artifacts = artifactsByTask[p.basename(directory.path)]!;
        final paths = Directory(p.join(directory.path, 'artifacts'))
            .listSync()
            .whereType<File>()
            .map((file) => file.path);
        expect(artifacts.map((artifact) => artifact.path), unorderedEquals(paths));
        for (final artifact in artifacts) {
          expect(artifact.name, p.basename(artifact.path));
          expect(artifact.kind, ArtifactKind.document);
          expect(File(artifact.path).existsSync(), isTrue);
        }
      }

      for (final run in runs) {
        final definition = WorkflowDefinition.fromJson(run.definitionJson);
        expect(run.definitionName, switch (run.status) {
          WorkflowRunStatus.completed => 'implement-plan',
          WorkflowRunStatus.failed => 'code-review',
          _ => 'approval-demo',
        });
        expect(definition.toJson(), shippedDefinition(run.definitionName).toJson());
        final stepTasks = await taskRepository.listByWorkflowRunIds([run.id]);
        final steps = await stepRepository.listByRunId(run.id);
        final expectedStatuses = switch (run.status) {
          WorkflowRunStatus.completed => [TaskStatus.accepted],
          WorkflowRunStatus.failed => [TaskStatus.accepted, TaskStatus.failed],
          WorkflowRunStatus.awaitingApproval => [TaskStatus.accepted],
          _ => fail('Unexpected workflow status ${run.status}'),
        };
        expect(stepTasks.map((task) => task.status), unorderedEquals(expectedStatuses));
        expect(steps.map((step) => step.taskId), unorderedEquals(stepTasks.map((task) => task.id)));
        for (final step in steps) {
          final task = tasksById[step.taskId]!;
          final storedStep = definition.steps[step.stepIndex];
          expect(step.stepId, storedStep.id);
          expect(step.stepType, storedStep.taskType.toJson());
          expect(task.stepIndex, step.stepIndex);
          expect(task.agentExecutionId, step.agentExecutionId);
          expect(task.workflowRunId, step.workflowRunId);
          expect(
            stepStatusFromTask(run, step.stepIndex, task, stepId: step.stepId),
            task.status == TaskStatus.failed ? 'failed' : 'completed',
          );
        }
        expect(run.startedAt.isBefore(run.updatedAt), isTrue);
        expect(run.updatedAt.isAfter(now), isFalse);
        if (run.status.terminal) expect(run.completedAt, run.updatedAt);
        if (run.status == WorkflowRunStatus.failed) expect(run.errorMessage, isNotEmpty);
        if (run.status == WorkflowRunStatus.awaitingApproval) {
          const stepId = 'plan-approval';
          expect(run.completedAt, isNull);
          expect(run.errorMessage, 'approval required: plan-approval');
          final index = run.contextJson['_approval.pending.stepIndex'] as int;
          expect(run.contextJson['_approval.pending.stepId'], stepId);
          expect(run.currentStepIndex, index + 1);
          expect(definition.steps[index].id, stepId);
          expect(definition.steps[index].taskType, WorkflowTaskType.approval);
          expect(steps.map((step) => step.stepIndex), everyElement(lessThan(index)));
          expect(run.contextJson['$stepId.status'], 'pending');
          expect(run.contextJson['$stepId.approval.status'], 'pending');
          expect(run.contextJson['$stepId.tokenCount'], 0);
          expect(run.contextJson['$stepId.approval.requested_at'], run.updatedAt.toIso8601String());
          expect(
            workflowContextValue(run, '$stepId.approval.message'),
            'Review the plan before the run continues: 11 stories in 4 phases, starting with the setup checklist',
          );
        }
      }

      final proposals = await ImprovementProposalRepository(backend).listProposals();
      expect(
        [
          for (final proposal in proposals)
            (
              proposal.projectId,
              proposal.state,
              proposal.kind,
              proposal.target.kind,
              proposal.evidenceCount,
              proposal.runId,
              proposal.url,
              proposal.remoteStatus,
              proposal.resolvedAt != null,
              proposal.draftBody != null,
            ),
        ],
        [
          (
            'visual-demo',
            ImprovementProposalState.open,
            ImprovementProposalKind.issueDraft,
            ProposalTargetKind.andthenSkill,
            3,
            visualImprovementProposerRunId,
            null,
            null,
            false,
            true,
          ),
          (
            'visual-demo',
            ImprovementProposalState.open,
            ImprovementProposalKind.pullRequest,
            ProposalTargetKind.projectFile,
            3,
            visualImprovementProposerRunId,
            'https://github.com/visual-demo/app/pull/43',
            'open',
            false,
            false,
          ),
          (
            'visual-demo',
            ImprovementProposalState.approved,
            ImprovementProposalKind.pullRequest,
            ProposalTargetKind.projectFile,
            3,
            visualImprovementProposerRunId,
            'https://github.com/visual-demo/app/pull/42',
            'merged',
            true,
            false,
          ),
          (
            'visual-demo',
            ImprovementProposalState.rejected,
            ImprovementProposalKind.patchDraft,
            ProposalTargetKind.projectFile,
            3,
            visualImprovementProposerRunId,
            null,
            null,
            true,
            true,
          ),
        ],
      );
      final proposer = allRuns.singleWhere((run) => run.id == visualImprovementProposerRunId);
      expect(proposer.definitionName, 'propose-improvements');
      expect(
        WorkflowDefinition.fromJson(proposer.definitionJson).toJson(),
        shippedDefinition(proposer.definitionName).toJson(),
      );
      expect(proposer.status, WorkflowRunStatus.completed);
      expect(proposer.variablesJson, {'PROJECT': 'visual-demo'});
      expect(proposals.map((proposal) => proposal.runId), everyElement(proposer.id));
      final report = workflowImprovementReport(proposer)!;
      final open = proposals.where((proposal) => proposal.state == ImprovementProposalState.open);
      expect(report, containsPair('repeated', false));
      expect(report['held_back'], [_heldBack]);
      expect([report['duplicates'], report['refused']], everyElement(isEmpty));
      expect(report['raised'], [
        for (final proposal in open)
          {
            'proposal_id': proposal.id,
            'pattern': proposal.pattern,
            'target': proposal.target.toJson(),
            'cited_runs': [
              for (final run in proposal.citedRuns) {'id': run.id, 'kind': run.kind.name},
            ],
            'published': proposal.kind!.wireName,
            'url': ?proposal.url,
          },
      ]);
      final pullRequests = proposals.where((proposal) => proposal.kind == ImprovementProposalKind.pullRequest);
      for (final proposal in pullRequests) {
        expect(Uri.parse(proposal.url!).host, 'github.com', reason: proposal.pattern);
        expect(proposal.stateRefreshedAt, isNotNull, reason: proposal.pattern);
      }
      // The open PR's last refresh predates the run's end, so a load that cannot reach GitHub reads it as stale.
      final stale = proposals.singleWhere((proposal) => proposal.id == _stalePullRequestId);
      expect(stale.stateRefreshedAt!.isBefore(proposer.completedAt!), isTrue);
      final seededRunIds = {
        ...tasksById.keys.where((id) => tasksById[id]!.workflowRunId == null),
        ...allRuns.map((run) => run.id),
      };
      for (final proposal in proposals) {
        expect(proposal.citedRuns, hasLength(3), reason: proposal.pattern);
        expect(proposal.citedRuns.map((run) => run.id), everyElement(isIn(seededRunIds)), reason: proposal.pattern);
        expect(proposal.citedRuns.map((run) => run.id).toSet(), hasLength(3), reason: proposal.pattern);
        expect([proposal.problem, proposal.fix, proposal.target.value], everyElement(isNotEmpty));
        for (final run in proposal.citedRuns) {
          expect(run.kind, allRuns.any((seeded) => seeded.id == run.id) ? CitedRunKind.workflow : CitedRunKind.task);
        }
      }

      final turns = await _turns(backend);
      expect(turns.map((turn) => turn.taskId), unorderedEquals(tasksById.keys.where((id) => id != _draftTaskId)));
      for (final turn in turns) {
        final task = tasksById[turn.taskId]!;
        expect(turn.sessionId, task.sessionId, reason: task.id);
        expect(turn.provider, task.id == _codexTaskId ? 'codex' : 'claude', reason: task.id);
        expect(turn.inputTokens + turn.outputTokens + turn.cacheReadTokens, greaterThan(0), reason: task.id);
        expect(turn.startedAt.isBefore(task.startedAt!), isFalse, reason: task.id);
        expect(turn.endedAt.isAfter(task.completedAt ?? now), isFalse, reason: task.id);
      }
      final taskEvents = TaskEventService(backend);
      final firstRunning = await taskEvents.firstRunningTimes(tasksById.keys);
      expect(firstRunning.keys, unorderedEquals(tasksById.keys));
      for (final task in tasks) {
        final statusEvents = await taskEvents.listForTask(task.id, kind: TaskEventKind.statusChanged);
        final accepted = statusEvents.where((event) => event.details['newStatus'] == TaskStatus.accepted.name);
        if (task.id == _pushBackTaskId) {
          expect(firstRunning[task.id], pushBackEvents[1].timestamp, reason: task.id);
          continue;
        }
        expect(firstRunning[task.id], task.startedAt, reason: task.id);
        expect(
          accepted.map((event) => event.timestamp),
          task.status == TaskStatus.accepted ? [task.completedAt] : isEmpty,
          reason: task.id,
        );
      }

      final metrics = await RunMetricsQuery(
        tasks: taskRepository,
        runs: runRepository,
        promptJobRuns: PromptJobRunRepository(backend),
        taskEvents: taskEvents,
        turns: TurnTraceService(backend),
        feedback: ReviewFeedbackRepository(backend),
        kv: KvService(filePath: p.join(dataDir, 'no-such-kv.json')),
        now: () => now,
      ).run(RunMetricsFilter(since: now.subtract(const Duration(days: 2)), until: now));
      final rowsById = {for (final row in metrics.rows) row.id: row};
      final implementPlan = runs.singleWhere((run) => run.definitionName == 'implement-plan');
      final shipTurn = turns.singleWhere((turn) => turn.taskId == '42222222-2222-4222-8222-000000000010');
      final implementPlanRow = rowsById[implementPlan.id]!;
      expect(
        (implementPlanRow.interventions, implementPlanRow.duration, implementPlanRow.tokens),
        (
          0,
          implementPlan.completedAt!.difference(implementPlan.startedAt),
          (
            input: shipTurn.inputTokens,
            output: shipTurn.outputTokens,
            cacheRead: shipTurn.cacheReadTokens,
            cacheWrite: shipTurn.cacheWriteTokens,
          ),
        ),
      );
      final reviewed = tasks.singleWhere((task) => task.title == 'Review runtime output');
      expect(rowsById[reviewed.id]!.duration, reviewed.completedAt!.difference(reviewed.startedAt!));
      expect(rowsById[reviewed.id]!.duration, greaterThan(Duration.zero));
      expect((rowsById[_draftTaskId]!.tokens, rowsById[_draftTaskId]!.usd), (null, null));
      expect(rowsById[_gateRunId]!.interventions, 1);
      final events = {for (final task in tasks) task.id: await taskEvents.listForTask(task.id)};

      await seedVisualProfile(backend: backend, dataDir: dataDir, now: now.add(const Duration(days: 1)));
      expect(
        [
          for (final proposal in await ImprovementProposalRepository(backend).listProposals())
            (proposal.id, proposal.createdAt),
        ],
        [for (final proposal in proposals) (proposal.id, proposal.createdAt)],
      );
      expect(
        (await taskRepository.list()).map((task) => task.toJson()),
        unorderedEquals(tasks.map((task) => task.toJson())),
      );
      expect(
        (await TaskEventService(backend).listForTask(_pushBackTaskId)).map((event) => event.toJson()),
        pushBackEvents.map((event) => event.toJson()),
      );
      for (final MapEntry(key: id, value: before) in events.entries) {
        expect(
          (await taskEvents.listForTask(id)).map((event) => event.toJson()),
          before.map((event) => event.toJson()),
          reason: id,
        );
      }
      expect((await _turns(backend)).map((turn) => turn.toJson()), unorderedEquals(turns.map((turn) => turn.toJson())));
      expect(
        (await ReviewFeedbackRepository(backend).list(const ReviewFeedbackFilter())).map((row) => row.toJson()),
        feedbackRows.map((row) => row.toJson()),
      );
      expect(
        (await PromptJobRunRepository(backend).list(const PromptJobRunFilter())).map(_promptJobRunFields),
        promptJobRuns.map(_promptJobRunFields),
      );
      expect(
        (await runRepository.list()).map((run) => run.toJson()),
        unorderedEquals(allRuns.map((run) => run.toJson())),
      );
      for (final entry in artifactsByTask.entries) {
        expect(
          (await taskRepository.listArtifactsByTask(entry.key)).map((artifact) => artifact.toJson()),
          unorderedEquals(entry.value.map((artifact) => artifact.toJson())),
        );
      }
    });
  });

  test('seeds release knowledge with labels and keeps the same records across launches', () async {
    await withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
      final kg = TemporalKnowledgeGraphService(backend);
      final store = EvidenceStore(backend);
      final evidenceLocators = [
        EvidenceLocator('git:dartclaw', '1').toString(),
        EvidenceLocator('git:dartclaw', '2').toString(),
      ];

      await seedVisualProfile(backend: backend, dataDir: dataDir, now: now);
      final initialFacts = await kg.timeline(entity: 'release');
      final initialEvidence = [for (final locator in evidenceLocators) await store.recordByLocator(locator)];
      await seedVisualProfile(backend: backend, dataDir: dataDir, now: now.add(const Duration(days: 1)));

      final facts = await kg.timeline(entity: 'release');
      expect(facts.map((fact) => fact.id), orderedEquals(initialFacts.map((fact) => fact.id)));
      expect(
        facts.map((fact) => fact.domains.values),
        unorderedEquals([
          ['eng'],
          ['public', 'sales'],
          <String>[],
        ]),
      );
      final liveRecords = await backend.query('SELECT external_id FROM evidence_records WHERE tombstoned_at IS NULL');
      expect(liveRecords.map((record) => record['external_id']), unorderedEquals(['1', '2']));
      final evidence = [for (final locator in evidenceLocators) (await store.recordByLocator(locator))!];
      expect(evidence.map((record) => record.createdAt), initialEvidence.map((record) => record?.createdAt));
      expect(evidence.map((record) => record.domains.values).toList(), [
        ['eng'],
        <String>[],
      ]);
      expect(evidence.map((record) => record.body), everyElement(contains('release')));

      for (final (name, labels) in [
        ('release', ['domains: [eng, ops]']),
        ('pricing', ['domains: [public]']),
        ('notes', <String>[]),
        ('draft', ['domains: Eng']),
      ]) {
        final wiki = File(p.join(dataDir, 'workspace', 'wiki', '$name.md')).readAsStringSync();
        expect(wiki.split('\n').where((line) => line.startsWith('domains:')), labels);
        expect(wiki, contains('release'));
      }
    });
  });

  test('reusing PostgreSQL with a fresh profile directory keeps artifact files reachable', () async {
    final firstDataDir = await Directory.systemTemp.createTemp('dartclaw-visual-seed-');
    addTearDown(() async {
      if (await firstDataDir.exists()) await firstDataDir.delete(recursive: true);
    });
    for (final name in ['tasks', 'workflows']) {
      await _copyDirectory(p.join(dataDir, name), p.join(firstDataDir.path, name));
    }

    await withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
      await seedVisualProfile(backend: backend, dataDir: firstDataDir.path, now: now);

      final tasks = DatabaseTaskRepository(backend);
      final runs = DatabaseWorkflowRunRepository(backend);
      final firstTasks = await tasks.list();
      final firstRuns = await runs.list();
      final firstArtifacts = [for (final task in firstTasks) ...await tasks.listArtifactsByTask(task.id)];
      expect(firstArtifacts, isNotEmpty);
      final missingArtifact = File(firstArtifacts.first.path);
      await missingArtifact.delete();
      await expectLater(
        seedVisualProfile(backend: backend, dataDir: firstDataDir.path, now: now),
        throwsA(isA<FileSystemException>().having((error) => error.path, 'missing artifact', missingArtifact.path)),
      );
      final artifactsAfterFailure = [for (final task in firstTasks) ...await tasks.listArtifactsByTask(task.id)];
      expect(
        artifactsAfterFailure.map((artifact) => artifact.toJson()),
        unorderedEquals(firstArtifacts.map((artifact) => artifact.toJson())),
      );
      await firstDataDir.delete(recursive: true);
      await seedVisualProfile(backend: backend, dataDir: dataDir, now: now.add(const Duration(days: 1)));

      expect(
        (await tasks.list()).map((task) => task.toJson()),
        unorderedEquals(firstTasks.map((task) => task.toJson())),
      );
      expect((await runs.list()).map((run) => run.toJson()), unorderedEquals(firstRuns.map((run) => run.toJson())));
      final artifacts = [for (final task in firstTasks) ...await tasks.listArtifactsByTask(task.id)];
      expect(
        artifacts.map((artifact) => artifact.toJson()),
        unorderedEquals(
          firstArtifacts.map((artifact) {
            final path = p.join(dataDir, p.relative(artifact.path, from: firstDataDir.path));
            expect(File(path).existsSync(), isTrue);
            return {...artifact.toJson(), 'path': path};
          }),
        ),
      );
    });
  });

  test('upgrade preserves old profile rows and seeds missing Factory Loop fixtures once', () async {
    await withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
      await seedVisualProfile(backend: backend, dataDir: dataDir, now: now);
      final seededEvents = await backend.query('SELECT id, task_id FROM task_events');
      // Re-create the released 0.30 schema with visual profile data from before Factory Loop seeding.
      await backend.execute('DELETE FROM workflow_runs WHERE id = ?', [_gateRunId]);
      await backend.execute('DELETE FROM workflow_runs WHERE id = ?', [visualImprovementProposerRunId]);
      await backend.execute('DELETE FROM task_events');
      await backend.execute('DELETE FROM turns');
      await backend.execute('DELETE FROM tasks WHERE id = ?', [_pushBackTaskId]);
      await backend.execute('DELETE FROM agent_executions WHERE id = ?', [_pushBackTaskId]);
      await backend.execute('''
        TRUNCATE review_feedback, prompt_job_runs, improvement_proposals, improvement_held_patterns,
          improvement_signal_reads
      ''');
      await backend.execute('ALTER TABLE prompt_job_runs DROP COLUMN details');
      await backend.execute('ALTER TABLE kg_facts DROP COLUMN publication_witness');
      final released = await DatabaseTaskRepository(backend).list();
      expect(released, hasLength(7));

      for (var seeding = 0; seeding < 2; seeding++) {
        await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
        await seedVisualProfile(
          backend: backend,
          dataDir: dataDir,
          now: now.add(Duration(days: seeding)),
        );

        final tasks = await DatabaseTaskRepository(backend).list();
        expect(tasks.where((task) => task.id == _pushBackTaskId), hasLength(1), reason: 'seeding $seeding');
        expect(tasks, hasLength(8), reason: 'seeding $seeding');
        expect(
          tasks.where((task) => task.id != _pushBackTaskId).map((task) => task.toJson()),
          unorderedEquals(released.map((task) => task.toJson())),
          reason: 'seeding $seeding',
        );
        expect(await TaskEventService(backend).listForTask(_pushBackTaskId), hasLength(6), reason: 'seeding $seeding');
        final rows = await ReviewFeedbackRepository(backend).list(const ReviewFeedbackFilter());
        expect(
          rows.map((row) => (row.taskId, row.runId, row.resolution)),
          unorderedEquals([
            (_pushBackTaskId, null, ReviewFeedbackResolution.pushBack),
            (null, _gateRunId, ReviewFeedbackResolution.changesRequested),
            (null, _gateRunId, ReviewFeedbackResolution.approved),
          ]),
          reason: 'seeding $seeding',
        );
        expect(
          (await DatabaseWorkflowRunRepository(backend).list()).where((run) => run.id == _gateRunId),
          hasLength(1),
          reason: 'seeding $seeding',
        );
        final promptJobRuns = await PromptJobRunRepository(backend).list(const PromptJobRunFilter());
        expect(promptJobRuns.map((run) => run.jobId), [
          'test-job',
          'daily-summary',
          'daily-summary',
        ], reason: 'seeding $seeding');
        expect(promptJobRuns.map((run) => run.id).toSet(), hasLength(3), reason: 'seeding $seeding');
        expect(
          (await DatabaseWorkflowRunRepository(
            backend,
          ).list()).where((run) => run.id == visualImprovementProposerRunId),
          hasLength(1),
          reason: 'seeding $seeding',
        );
        final proposals = await ImprovementProposalRepository(backend).listProposals();
        expect(proposals.map((proposal) => proposal.state), [
          ImprovementProposalState.open,
          ImprovementProposalState.open,
          ImprovementProposalState.approved,
          ImprovementProposalState.rejected,
        ], reason: 'seeding $seeding');
        expect(
          (await _turns(backend)).map((turn) => turn.taskId),
          unorderedEquals(tasks.map((task) => task.id).where((id) => id != _draftTaskId)),
          reason: 'seeding $seeding',
        );
        expect(
          await backend.query('SELECT id, task_id FROM task_events'),
          unorderedEquals(seededEvents),
          reason: 'seeding $seeding',
        );
      }
    });
  });

  test('a missing seed column fails with PostgreSQL SQLSTATE 42703 and rolls back all writes', () async {
    await withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
      await backend.execute('ALTER TABLE task_artifacts RENAME COLUMN name TO renamed_name');
      try {
        await expectLater(
          seedVisualProfile(backend: backend, dataDir: dataDir, now: now),
          throwsA(isA<StorageQueryException>().having((error) => error.sqlState, 'undefined column', '42703')),
        );
      } finally {
        await backend.execute('ALTER TABLE task_artifacts RENAME COLUMN renamed_name TO name');
      }
      expect(await DatabaseTaskRepository(backend).list(), isEmpty);
      expect(await DatabaseAgentExecutionRepository(backend).list(), isEmpty);
      expect(await DatabaseWorkflowRunRepository(backend).list(), isEmpty);
    });
  });

  test('every seeded kind renders on its page', () async {
    final seededAt = DateTime.now();
    await _withSeededServer(dataDir, seededAt, (server) async {
      final backend = server.backend;
      final tasks = {for (final task in await DatabaseTaskRepository(backend).list()) task.id: task};
      final metricsHtml = await server.get(_customRange(_day(seededAt, -2), seededAt));
      final metrics = _rows(metricsHtml);
      final list = _rows(await server.get('/runs'));

      // The push-back round on the task's timeline, and both feedback rounds as interventions.
      expect(
        _timeline(await server.get('/tasks/$_pushBackTaskId')),
        contains(('Push-back', "Read the project's skills first")),
      );
      expect(metrics['/tasks/$_pushBackTaskId']!.single['Interventions'], '1');
      expect(metrics['/workflows/$_gateRunId']!.single['Interventions'], '1', reason: 'the Slack approval counts no');

      // Origins from five surfaces, and Unknown on the record that predates origins.
      expect(
        {
          for (final id in [
            '35deacb6-7c33-47db-8dc6-4bf1a2a68dc8',
            _draftTaskId,
            '8e7eeab8-8e32-4f14-8687-0378f4591b2e',
          ])
            tasks[id]!.title: list['/tasks/$id']!.single['Origin'],
          for (final id in [
            '22222222-2222-4222-8222-222222222222',
            '33333333-3333-4333-8333-333333333333',
            '11111111-1111-4111-8111-111111111111',
          ])
            id: list['/workflows/$id']!.single['Origin'],
        },
        {
          'Review runtime output': 'Slack',
          'Draft task review': 'MCP',
          'E2E Test Task': 'Unknown',
          '22222222-2222-4222-8222-222222222222': 'Web',
          '33333333-3333-4333-8333-333333333333': 'GitHub',
          '11111111-1111-4111-8111-111111111111': 'CLI',
        },
      );

      // Scheduled runs only with background runs shown.
      expect(list.values.expand((rows) => rows).map((row) => row['kind']), isNot(contains('Scheduled run')));
      final background = _rows(await server.get('/runs?background=1'));
      expect(
        [
          for (final MapEntry(key: href, value: rows) in background.entries)
            for (final row in rows)
              if (row['kind'] == 'Scheduled run') (row['title'], row['Status'], href),
        ],
        unorderedEquals([
          ('daily-summary', 'Completed', '/scheduling'),
          ('daily-summary', 'Completed', '/scheduling'),
          ('test-job', 'Failed', '/scheduling'),
        ]),
      );

      // Turns as tokens, and no reported cost.
      final childTurns = [
        for (final task in tasks.values.where((task) => task.workflowRunId == '22222222-2222-4222-8222-222222222222'))
          ...(await TurnTraceService(backend).query(taskId: task.id)).traces,
      ];
      expect(childTurns, isNotEmpty);
      int sum(int Function(TurnTrace turn) tokens) => childTurns.fold(0, (total, turn) => total + tokens(turn));
      expect(
        metrics['/workflows/22222222-2222-4222-8222-222222222222']!.single['Tokens (in / out / cache)'],
        '${_compact(sum((t) => t.inputTokens))} / ${_compact(sum((t) => t.outputTokens))} / '
        '${_compact(sum((t) => t.cacheReadTokens + t.cacheWriteTokens))}',
      );
      expect(metrics['/tasks/$_draftTaskId']!.single['Tokens (in / out / cache)'], 'n/a (no turns)');
      final withTokens = metrics.values
          .expand((rows) => rows)
          .where((row) => !row['Tokens (in / out / cache)']!.startsWith('n/a'));
      expect(withTokens.length, greaterThan(5));
      expect(withTokens.map((row) => row['Est. USD']), everyElement('not reported'));
      expect(RegExp(r'\$\s*\d').hasMatch(_text(metricsHtml)), isFalse, reason: 'no dollar value');

      // The accepted standalone task's time runs from its seeded move to running to its acceptance.
      const accepted = '35deacb6-7c33-47db-8dc6-4bf1a2a68dc8';
      final firstRunning = (await TaskEventService(backend).firstRunningTimes([accepted]))[accepted]!;
      final span = _runDuration(tasks[accepted]!.completedAt!.difference(firstRunning));
      expect(metrics['/tasks/$accepted']!.single['Start → accepted'], span);
      expect(list['/tasks/$accepted']!.single['Duration'], span);

      // Open, approved and rejected proposals, linked to their proposer run.
      final inbox = await server.get('/improvements');
      expect(inbox, contains('>Needs review (2)</a>'));
      final open = _cards(inbox);
      expect(open.keys, ['proposal-7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a01', 'proposal-$_stalePullRequestId']);
      expect(_text(open.values.first), contains('Target AndThen skill andthen:plan'));
      for (final card in open.values) {
        expect(card, contains('<summary class="chip chip--ref">3 runs</summary>'));
        expect(card, contains('href="/workflows/$visualImprovementProposerRunId"'));
      }

      // The project has no GitHub credential, so the open PR keeps its last known state under the stale banner.
      final staleAt = (await ImprovementProposalRepository(backend).getProposal(_stalePullRequestId))!
          .stateRefreshedAt!;
      expect(
        _text(inbox),
        allOf(
          contains(
            "GitHub can't be reached. PR states are as of ${_refreshTime(staleAt, seededAt)} and may be out of "
            'date.',
          ),
          contains('PR state from GitHub · last refreshed ${_refreshTime(staleAt, seededAt)}'),
        ),
      );
      expect(_text(open['proposal-$_stalePullRequestId']!), contains('PR #43 open (as of ${_clock(staleAt)})'));

      // The proposer run's report, with its held-back pattern, read through the run.
      final proposerRun =
          jsonDecode(await server.get('/api/workflows/runs/$visualImprovementProposerRunId')) as Map<String, dynamic>;
      final report = (proposerRun['contextJson'] as Map<String, dynamic>)['_improvement'] as Map<String, dynamic>;
      expect(report['held_back'], [_heldBack]);
      expect(
        [for (final entry in report['raised'] as List) (entry as Map)['proposal_id']],
        ['7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a01', _stalePullRequestId],
      );
      final resolved = await server.get('/improvements?tab=resolved');
      expect(resolved, contains('>Resolved (2)</a>'));
      final proposals = {
        for (final proposal in await ImprovementProposalRepository(backend).listProposals()) proposal.id: proposal,
      };
      String resolvedOn(String id) => _shortDate(proposals[id]!.resolvedAt!, seededAt);
      final resolvedCards = _cards(resolved).map((id, card) => MapEntry(id, _text(card)));
      expect(resolvedCards.keys, [
        'proposal-7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a02',
        'proposal-7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a03',
      ]);
      expect(
        resolvedCards['proposal-7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a02'],
        allOf(
          contains(' Approved '),
          contains('Resolution PR #42 merged ${resolvedOn('7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a02')}'),
        ),
      );
      expect(
        resolvedCards['proposal-7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a03'],
        allOf(
          contains(' Rejected '),
          contains('Resolution Patch draft dismissed ${resolvedOn('7a1c0f3e-5b2d-4e8a-9c61-0d4f2b7e1a03')}'),
        ),
      );
      for (final page in [inbox, resolved]) {
        expect(page, contains('<span class="t-metric">50%</span>'));
        expect(page, contains('<span>1 approved ÷ 2 resolved</span>'));
      }
    });
  });

  test('seeding again leaves one copy of every kind', () async {
    await withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
      final temp = await Directory.systemTemp.createTemp('dartclaw-visual-copies-');
      addTearDown(() => temp.delete(recursive: true));
      final first = p.join(temp.path, 'first');
      await _copyDirectory(dataDir, first);

      await seedVisualProfile(backend: backend, dataDir: first, now: now);
      final seeded = await _rowCounts(backend);
      await seedVisualProfile(backend: backend, dataDir: first, now: now.add(const Duration(days: 1)));
      final again = await _rowCounts(backend);
      final fresh = p.join(temp.path, 'fresh');
      await _copyDirectory(dataDir, fresh);
      await seedVisualProfile(backend: backend, dataDir: fresh, now: now.add(const Duration(days: 2)));

      expect(again, seeded, reason: 'second seed on the same data directory');
      expect(await _rowCounts(backend), seeded, reason: 'third seed from a fresh copy of the profile data');
      for (final table in ['review_feedback', 'prompt_job_runs', 'improvement_proposals', 'task_events', 'turns']) {
        expect(seeded[table], greaterThan(0), reason: table);
      }
    });
  });

  test('runs list and metrics render within budget at 1,000 runs', () async {
    final seededAt = DateTime.now();
    final from = _day(seededAt, -20);
    await _withSeededServer(
      dataDir,
      seededAt,
      before: (backend) => writeSyntheticRuns(backend, count: 1000, from: from, to: seededAt),
      (server) async {
        final pages = {'/runs': 'runs-count', _customRange(from, seededAt): 'run-metrics-count'};
        final p95 = <String, Duration>{};
        for (final MapEntry(key: path, value: countClass) in pages.entries) {
          final counted = RegExp('class="$countClass[^"]*"[^>]*>[^<]*?(\\d+) runs').firstMatch(await server.get(path));
          expect(int.parse(counted![1]!), greaterThan(1000), reason: path);
          await server.get(path);
          final samples = <Duration>[];
          for (var i = 0; i < 20; i++) {
            final watch = Stopwatch()..start();
            await server.get(path);
            samples.add(watch.elapsed);
          }
          samples.sort();
          p95[path] = samples[18];
        }
        final report = {for (final MapEntry(:key, :value) in p95.entries) key: '${value.inMilliseconds} ms'};
        for (final value in p95.values) {
          expect(value, lessThan(const Duration(milliseconds: 500)), reason: 'p95 $report');
        }
      },
    );
  });
}

Future<List<TurnTrace>> _turns(DatabaseBackend backend) async =>
    (await TurnTraceService(backend).query(limit: 500)).traces;

Object _promptJobRunFields(PromptJobRun run) => (
  run.id,
  run.jobId,
  run.startedAt,
  run.endedAt,
  run.status,
  run.sessionId,
  run.error,
  run.inputTokens,
  run.outputTokens,
  run.cacheReadTokens,
  run.cacheWriteTokens,
);

Future<Map<String, Session>> _taskSessions(String dataDir) async {
  final taskSessions = <String, Session>{};
  final baseDir = p.join(dataDir, 'sessions');
  for (final directory in Directory(baseDir).listSync().whereType<Directory>()) {
    final file = File(p.join(directory.path, 'meta.json'));
    if (!file.existsSync()) continue;
    final metadata = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final key = metadata['channelKey'];
    if (key is! String || !key.startsWith('agent:main:task:')) continue;
    final id = SessionKey.parse(key).identifiers;
    final session = Session.fromJson(metadata);
    expect(session.id, p.basename(directory.path));
    expect(session.type, SessionType.task);
    expect(taskSessions, isNot(contains(id)), reason: key);
    taskSessions[id] = session;
  }
  return taskSessions;
}

/// The rows of every table in the task store's schema identity, by table.
Future<Map<String, int>> _rowCounts(DatabaseBackend backend) async => {
  for (final table in SchemaIdentity.tasks.tables)
    table.name: (await backend.query('SELECT COUNT(*)::integer AS n FROM ${table.name}')).single['n']! as int,
};

Future<void> _copyDirectory(String from, String to) async {
  for (final entity in Directory(from).listSync(recursive: true)) {
    if (entity is! File) continue;
    final target = File(p.join(to, p.relative(entity.path, from: from)));
    await target.parent.create(recursive: true);
    await entity.copy(target.path);
  }
}

/// `dartclaw serve` composed over a namespace seeded at [now] from a temporary copy of [profileData], showing the
/// pages the `visual` profile shows. [before] writes more records after the seed and before the server starts.
Future<void> _withSeededServer(
  String profileData,
  DateTime now,
  Future<void> Function(_SeededServer server) body, {
  Future<void> Function(DatabaseBackend backend)? before,
}) => withPostgresBackend((backend, namespace) async {
  await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
  final temp = await Directory.systemTemp.createTemp('dartclaw-visual-render-');
  // The inbox may ask GitHub about a pull request; nothing here may leave the machine.
  final github = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  github.listen((request) async {
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  });
  DartclawRuntime? runtime;
  try {
    final dataDir = p.join(temp.path, 'data');
    await _copyDirectory(profileData, dataDir);
    await seedVisualProfile(backend: backend, dataDir: dataDir, now: now);
    await before?.call(backend);
    runtime = await _buildRuntime(
      namespace,
      dataDir: dataDir,
      configPath: p.join(temp.path, 'dartclaw.yaml'),
      // A path with no repository, so the project's background clone fails locally.
      projectRemote: Uri.file(p.join(temp.path, 'no-such-remote.git')).toString(),
      github: Uri.parse('http://127.0.0.1:${github.port}'),
    );
    await body(_SeededServer(backend, runtime));
  } finally {
    await runtime?.shutdown();
    await github.close(force: true);
    await temp.delete(recursive: true);
  }
});

final class _SeededServer {
  new(this.backend, this._runtime);

  /// The test's own backend: shutting the runtime down closes the one it was given.
  final DatabaseBackend backend;
  final DartclawRuntime _runtime;

  /// The page body at [path], read whole, after expecting 200.
  Future<String> get(String path) async {
    final response = await _runtime.server!.handler(
      Request('GET', Uri.parse('http://localhost$path'), headers: const {'host': 'localhost'}),
    );
    final body = await response.readAsString();
    expect(response.statusCode, 200, reason: '$path: $body');
    return body;
  }
}

const _injectedDsn = 'postgresql://runtime:VisualSeedSecretX9@injected.invalid/dartclaw';

/// The `visual` profile's pages: its scheduled task job shows tasks, its two prompt jobs and `visual-demo` project
/// are configured, with gateway auth `none` and no channels.
Future<DartclawRuntime> _buildRuntime(
  String namespace, {
  required String dataDir,
  required String configPath,
  required String projectRemote,
  required Uri github,
}) async {
  final uri = Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);
  final dsn = uri.replace(queryParameters: {...uri.queryParameters, 'sslmode': 'disable'}).toString();
  final backend = await PostgresBackend.open(dsn: dsn, poolSize: 3, namespace: namespace);
  const credentials = CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')});
  final config = DartclawConfig(
    agent: const AgentConfig(provider: 'claude'),
    credentials: credentials,
    providers: ProvidersConfig(
      entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
    ),
    gateway: const GatewayConfig(authMode: 'none'),
    database: const DatabaseConfig(url: _injectedDsn, urlEnvVars: ['DARTCLAW_TEST_POSTGRES_URL'], poolSize: 3),
    server: ServerConfig(dataDir: dataDir, claudeExecutable: Platform.resolvedExecutable),
    scheduling: const SchedulingConfig(
      heartbeatEnabled: false,
      jobs: [
        {
          'name': 'daily-summary',
          'schedule': '0 9 * * *',
          'prompt': "Summarize yesterday's key events and tasks.",
          'delivery': 'announce',
        },
        {'name': 'test-job', 'schedule': '0 9 * * *', 'type': 'prompt', 'delivery': 'announce', 'prompt': 'Daily test'},
      ],
      taskDefinitions: [
        ScheduledTaskDefinition(
          id: 'visual-review-seed',
          cronExpression: '0 9 * * 1-5',
          title: 'Visual review seed task',
          description: 'Keep the task system visible for visual validation.',
          autoStart: false,
        ),
      ],
    ),
    projects: ProjectConfig(
      definitions: {'visual-demo': ProjectDefinition(id: 'visual-demo', remote: projectRemote)},
    ),
  );
  File(configPath).writeAsStringSync('# visual seed render probe\n');
  return DartclawRuntime.build(
    config,
    dataDir: dataDir,
    port: 0,
    harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
    taskBackendFactory: (_) async => backend,
    stderrLine: (_) {},
    exitFn: (code) => throw StateError('Unexpected serve exit($code)'),
    resolvedConfigPath: configPath,
    messageRedactor: MessageRedactor(),
    resolvedAssets: const ResolvedAssets.embedded(),
    postgresInterlockFactory: () => PostgresInterlock(key: 1000000 + Random.secure().nextInt(1000000000)),
    providerAuthPreflight: FakeProviderAuthPreflight(),
    prCreator: PrCreator(credentials: credentials, apiBaseUri: github),
  );
}

DateTime _day(DateTime at, int offset) => DateTime(at.year, at.month, at.day + offset);

String _isoDay(DateTime day) => day.toIso8601String().substring(0, 10);

/// The metrics page over whole local days from [from] to [to], as story pages request a custom range.
String _customRange(DateTime from, DateTime to) => '/runs/metrics?range=custom&from=${_isoDay(from)}&to=${_isoDay(to)}';

/// The body rows of a runs or metrics table, keyed by their title link: each row's `kind` chip, `title` and cell
/// texts by `data-label`.
Map<String, List<Map<String, String>>> _rows(String html) {
  final rows = <String, List<Map<String, String>>>{};
  final body = RegExp(r'<tbody>([\s\S]*?)</tbody>').firstMatch(html)![1]!;
  for (final row in RegExp(r'<tr\b[^>]*>([\s\S]*?)</tr>').allMatches(body)) {
    final markup = row[1]!;
    final title = RegExp(r'class="runs-title" href="([^"]*)"[^>]*>([^<]*)<').firstMatch(markup);
    if (title == null) continue;
    rows.putIfAbsent(_unescape(title[1]!), () => []).add({
      'kind': RegExp(r'runs-kind">\s*<span class="chip">([^<]*)<').firstMatch(markup)![1]!,
      'title': _unescape(title[2]!),
      for (final cell in RegExp(r'<td\b[^>]*data-label="([^"]*)"[^>]*>([\s\S]*?)</td>').allMatches(markup))
        _unescape(cell[1]!): _text(cell[2]!),
    });
  }
  return rows;
}

/// A task detail timeline's entries as (label, detail).
List<(String, String?)> _timeline(String html) => [
  for (final event in RegExp(
    r'<div class="tl-event-label">([\s\S]*?)</div>\s*(?:<div class="tl-event-detail">([\s\S]*?)</div>)?',
  ).allMatches(html))
    (_text(event[1]!), event[2] == null ? null : _text(event[2]!)),
];

/// The inbox's proposal cards, markup by DOM id, in page order.
Map<String, String> _cards(String html) => {
  for (final card in RegExp(
    r'<article class="card improvements-proposal" id="([^"]*)">([\s\S]*?)</article>',
  ).allMatches(html))
    card[1]!: card[2]!,
};

String _text(String markup) =>
    _unescape(markup.replaceAll(RegExp(r'<[^>]+>'), ' ')).replaceAll(RegExp(r'\s+'), ' ').trim();

String _unescape(String text) => text
    .replaceAll('&#39;', "'")
    .replaceAll('&#x27;', "'")
    .replaceAll('&quot;', '"')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&middot;', '·')
    .replaceAll('&rarr;', '→')
    .replaceAll('&divide;', '÷')
    .replaceAll('&amp;', '&');

/// A token count as the metrics page writes it: `5.6K`, `1.2M`.
String _compact(int n) => n >= 1000000
    ? '${(n / 1000000).toStringAsFixed(1)}M'
    : n >= 1000
    ? '${(n / 1000).toStringAsFixed(1)}K'
    : '$n';

/// A span as both run pages write it: `1h 5m`, `14m`, `2m 30s`, `45s`.
String _runDuration(Duration span) {
  final (hours, minutes, seconds) = (span.inHours, span.inMinutes % 60, span.inSeconds % 60);
  if (hours > 0) return '${hours}h ${minutes}m';
  if (minutes > 0) return seconds == 0 ? '${minutes}m' : '${minutes}m ${seconds}s';
  return '${seconds}s';
}

/// `HH:mm`, server-local, as the inbox writes a refresh time.
String _clock(DateTime at) {
  final local = at.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
}

/// A refresh time as the inbox writes it: `HH:mm`, with the date before it when it is not on [now]'s day.
String _refreshTime(DateTime at, DateTime now) {
  final (local, today) = (at.toLocal(), now.toLocal());
  final sameDay = local.year == today.year && local.month == today.month && local.day == today.day;
  return sameDay ? _clock(at) : '${_shortDate(at, now)} ${_clock(at)}';
}

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// A date as the inbox writes it: `24 Nov`, with the year only outside [now]'s.
String _shortDate(DateTime at, DateTime now) {
  final local = at.toLocal();
  final day = '${local.day} ${_months[local.month - 1]}';
  return local.year == now.year ? day : '$day ${local.year}';
}
