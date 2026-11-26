@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show RunMetricsFilter, RunMetricsQuery;
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../../packages/dartclaw_core/test/storage/postgres_live_support.dart';
import '../../tool/seed_visual_profile.dart';

const _pushBackTaskId = '87b864c0-8b04-4003-b189-03d0ea1781ad';
const _gateRunId = '66666666-6666-4666-8666-666666666666';
const _draftTaskId = '157dc0bb-7c00-4a3a-8d26-8a99d4b7aad6';
const _codexTaskId = '43333333-3333-4333-8333-000000000005';

void main() {
  final now = DateTime.utc(2026, 4, 15, 12);
  late String dataDir;

  setUpAll(() async {
    final runner = (await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_cli/src/runner.dart')))!;
    dataDir = p.normalize(p.join(p.dirname(p.fromUri(runner)), '../../../../dev/testing/profiles/visual/data'));
  });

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
      expect(tasks, hasLength(9));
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
            (row.taskId, row.resolution, row.text, row.resolver.kind, row.resolver.surface, row.resolver.id),
        ],
        [
          (
            _pushBackTaskId,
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
        (gateRun.definitionName, gateRun.status, gateRun.variablesJson['PLAN_REVIEW'], gateRun.completedAt),
        ('implement-prd', WorkflowRunStatus.completed, 'true', gateRun.updatedAt),
      );
      expect(await taskRepository.listByWorkflowRunIds([_gateRunId]), isEmpty);
      const gate = 'plan-approval';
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
          (gate, null, null, 1, ReviewFeedbackResolution.approved, '', ReviewResolverKind.channel, 'slack', 'U0VISUAL'),
          (
            gate,
            null,
            null,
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
        final sourcePath = 'workflows/${run.definitionName}.yaml';
        final builtIn = const WorkflowDefinitionParser().parse(
          embeddedWorkflowAssets[sourcePath]!,
          sourcePath: sourcePath,
        );
        expect(definition.toJson(), builtIn.toJson());
        final stepTasks = await taskRepository.listByWorkflowRunIds([run.id]);
        final steps = await stepRepository.listByRunId(run.id);
        final expectedStatuses = switch (run.status) {
          WorkflowRunStatus.completed => [TaskStatus.accepted],
          WorkflowRunStatus.failed => [TaskStatus.accepted, TaskStatus.failed],
          WorkflowRunStatus.awaitingApproval => [TaskStatus.accepted, TaskStatus.accepted],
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
          expect(run.definitionName, 'implement-prd');
          expect(run.variablesJson['PLAN_REVIEW'], 'true');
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
            'Review the plan before any story is implemented: plan-summary.md',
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
      expect(proposer.status, WorkflowRunStatus.completed);
      expect(proposer.variablesJson, {'PROJECT': 'visual-demo'});
      expect(proposer.contextJson.containsKey('_improvement'), isFalse);
      expect(proposals.map((proposal) => proposal.runId), everyElement(proposer.id));
      expect(Uri.parse(proposals[1].url!).host, 'github.com');
      expect(proposals[1].stateRefreshedAt, isNotNull);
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
      final implementStory = runs.singleWhere((run) => run.definitionName == 'implement-story');
      final shipTurn = turns.singleWhere((turn) => turn.taskId == '42222222-2222-4222-8222-000000000010');
      final implementStoryRow = rowsById[implementStory.id]!;
      expect(
        (implementStoryRow.interventions, implementStoryRow.duration, implementStoryRow.tokens),
        (
          0,
          implementStory.completedAt!.difference(implementStory.startedAt),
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

  test('reusing PostgreSQL with a fresh profile directory keeps artifact files reachable', () async {
    final firstDataDir = await Directory.systemTemp.createTemp('dartclaw-visual-seed-');
    addTearDown(() async {
      if (await firstDataDir.exists()) await firstDataDir.delete(recursive: true);
    });
    final source = Directory(p.join(dataDir, 'tasks'));
    for (final artifact in source.listSync(recursive: true).whereType<File>()) {
      final target = File(p.join(firstDataDir.path, 'tasks', p.relative(artifact.path, from: source.path)));
      await target.parent.create(recursive: true);
      await artifact.copy(target.path);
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

  test('a database seeded and shaped by 0.28.1 gains the push-back round, prompt-job runs, gate rounds, turns, status '
      'events and proposals once', () async {
    await withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
      await seedVisualProfile(backend: backend, dataDir: dataDir, now: now);
      final seededEvents = await backend.query('SELECT id, task_id FROM task_events');
      // Back to what 0.28.1 left: its fixtures, no push-back round or gate-rounds run, no turns or task events, no
      // review_feedback or prompt_job_runs table, no improvement tables.
      await backend.execute('DELETE FROM workflow_runs WHERE id = ?', [_gateRunId]);
      await backend.execute('DELETE FROM workflow_runs WHERE id = ?', [visualImprovementProposerRunId]);
      await backend.execute('DELETE FROM task_events');
      await backend.execute('DELETE FROM turns');
      await backend.execute('DELETE FROM tasks WHERE id = ?', [_pushBackTaskId]);
      await backend.execute('DELETE FROM agent_executions WHERE id = ?', [_pushBackTaskId]);
      await backend.execute('DROP TABLE review_feedback');
      await backend.execute('DROP TABLE prompt_job_runs');
      for (final table in ['improvement_proposals', 'improvement_held_patterns', 'improvement_signal_reads']) {
        await backend.execute('DROP TABLE $table');
      }
      final released = await DatabaseTaskRepository(backend).list();
      expect(released, hasLength(8));

      for (var seeding = 0; seeding < 2; seeding++) {
        await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
        await seedVisualProfile(
          backend: backend,
          dataDir: dataDir,
          now: now.add(Duration(days: seeding)),
        );

        final tasks = await DatabaseTaskRepository(backend).list();
        expect(tasks.where((task) => task.id == _pushBackTaskId), hasLength(1), reason: 'seeding $seeding');
        expect(tasks, hasLength(9), reason: 'seeding $seeding');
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
