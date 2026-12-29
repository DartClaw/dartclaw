import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:dartclaw_workflow/testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowTaskType;

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowApprovalRefusal, WorkflowDefinition, WorkflowLoop, WorkflowRun, WorkflowStep, WorkflowVariable;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../guard_audit_test_support.dart';
import 'api_test_helpers.dart';
import 'workflow_test_support.dart';

// ──────────────────────────────────────────────────────────────────────────────
// Test helpers
// ──────────────────────────────────────────────────────────────────────────────

WorkflowDefinition _makeDefinition({
  String name = 'feature-demo',
  Map<String, WorkflowVariable>? variables,
  List<WorkflowStep>? steps,
}) {
  return WorkflowDefinition(
    name: name,
    description: 'Research, specify, implement, review.',
    variables:
        variables ??
        {
          'FEATURE': const WorkflowVariable(required: true, description: 'Feature to implement'),
          'PROJECT': const WorkflowVariable(required: false, description: 'Target project', defaultValue: null),
        },
    steps:
        steps ??
        [
          const WorkflowStep(id: 'research', name: 'Research', prompts: ['Research {{FEATURE}}']),
          const WorkflowStep(id: 'spec', name: 'Write Spec', prompts: ['Write spec for {{FEATURE}}']),
          const WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement {{FEATURE}}']),
        ],
  );
}

WorkflowRun _makeRun({
  String id = 'run-001',
  String definitionName = 'feature-demo',
  WorkflowRunStatus status = WorkflowRunStatus.running,
  int currentStepIndex = 0,
  Map<String, dynamic>? definitionJson,
  Map<String, dynamic>? contextJson,
  RunOrigin origin = RunOrigin.unknown,
}) {
  final now = DateTime.parse('2026-03-24T10:00:00Z');
  return WorkflowRun(
    id: id,
    definitionName: definitionName,
    status: status,
    startedAt: now,
    updatedAt: now,
    variablesJson: const {'FEATURE': 'User pagination'},
    definitionJson: definitionJson ?? _makeDefinition().toJson(),
    currentStepIndex: currentStepIndex,
    contextJson: contextJson ?? const {},
    origin: origin,
  );
}

Task _makeTask({
  required String id,
  required String workflowRunId,
  required int stepIndex,
  TaskStatus status = TaskStatus.accepted,
}) {
  return Task(
    id: id,
    title: 'Step $stepIndex',
    description: 'desc',
    status: status,
    createdAt: DateTime.parse('2026-03-24T10:00:00Z'),
    workflowRunId: workflowRunId,
    stepIndex: stepIndex,
  );
}

void main() {
  late InMemoryTaskRepository taskRepo;
  late EventBus eventBus;
  late TaskService tasks;
  late FakeWorkflowService workflows;
  late Handler handler;
  late ApiRouteTestClient api;
  late InMemoryDefinitionSource definitions;
  late Directory tempDir;

  setUp(() async {
    eventBus = EventBus();
    taskRepo = InMemoryTaskRepository();
    tasks = TaskService(taskRepo, eventBus: eventBus);
    tempDir = Directory.systemTemp.createTempSync('wf_routes_test_');

    final def = _makeDefinition();
    definitions = InMemoryDefinitionSource([def]);

    workflows = FakeWorkflowService(taskService: tasks, eventBus: eventBus, dataDir: tempDir.path);
    workflows.recordListCalls = true;
    workflows.startResult = _makeRun();
    workflows.getResult = _makeRun();
    workflows.listResult = [_makeRun()];
    workflows.pauseResult = _makeRun(status: WorkflowRunStatus.paused);
    workflows.resumeResult = _makeRun(status: WorkflowRunStatus.running);

    handler = workflowRoutes(workflows, tasks, definitions, runControl: testRunControl(workflows)).call;
    api = ApiRouteTestClient(handler);
  });

  tearDown(() async {
    // Dispose workflow service first — it calls task list during shutdown.
    await workflows.dispose();
    await tasks.dispose();
    await eventBus.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  // ──────────────────────────────────────────────────────────────────────────
  // POST /api/workflows/run
  // ──────────────────────────────────────────────────────────────────────────

  group('POST /api/workflows/run', () {
    test('creates run with valid definition and variables', () async {
      final body = await api.expectJsonObject(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'User pagination'},
        },
        status: 201,
      );

      expect(body['id'], 'run-001');
      expect(body['status'], 'running');
      expect(workflows.calls, contains('start:feature-demo'));
    });

    test('returns 400 for missing definition field', () async {
      final code = await api.expectJsonErrorCode('POST', '/api/workflows/run', json: {'variables': {}}, status: 400);

      expect(code, 'INVALID_INPUT');
    });

    test('returns 400 when definition field is not a string', () async {
      final code = await api.expectJsonErrorCode('POST', '/api/workflows/run', json: {'definition': 42}, status: 400);

      expect(code, 'INVALID_INPUT');
    });

    test('returns 404 for unknown definition name', () async {
      final code = await api.expectJsonErrorCode(
        'POST',
        '/api/workflows/run',
        json: {'definition': 'does-not-exist', 'variables': {}},
        status: 404,
      );

      expect(code, 'DEFINITION_NOT_FOUND');
    });

    test('returns 400 for missing required variable', () async {
      // FEATURE is required and has no default.
      final body = await api.expectJsonObject(
        'POST',
        '/api/workflows/run',
        json: {'definition': 'feature-demo', 'variables': {}},
        status: 400,
      );

      final error = body['error'] as Map<String, dynamic>;
      expect(error['code'], 'INVALID_INPUT');
      expect((error['details']['missingVariables'] as List), contains('FEATURE'));
    });

    test('returns 400 for invalid JSON body', () async {
      final code = await api.expectJsonErrorCode(
        'POST',
        '/api/workflows/run',
        body: '{ not valid json',
        headers: {'content-type': 'application/json'},
        status: 400,
      );

      expect(code, 'INVALID_INPUT');
    });

    test('returns 400 when variables field is not a map', () async {
      final body = await api.expectJsonObject(
        'POST',
        '/api/workflows/run',
        json: {'definition': 'feature-demo', 'variables': 'not-a-map'},
        status: 400,
      );

      final error = body['error'] as Map<String, dynamic>;
      expect(error['code'], 'INVALID_INPUT');
      expect(error['details']['field'], 'variables');
    });

    test('passes project to service', () async {
      await api.expectResponse(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination'},
          'project': 'my-project',
        },
        status: 201,
      );

      expect(workflows.lastProjectId, 'my-project');
    });

    test('passes allowDirtyLocalPath to the workflow service', () async {
      await api.expectResponse(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination'},
          'allowDirtyLocalPath': true,
        },
        status: 201,
      );

      expect(workflows.lastAllowDirtyLocalPath, isTrue);
    });

    test('passes inline flag to the workflow service (S02)', () async {
      await api.expectResponse(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination'},
          'inline': true,
        },
        status: 201,
      );

      expect(workflows.lastInline, isTrue);
    });

    test('omitting inline preserves the authored strategy (inline defaults to false)', () async {
      await api.expectResponse(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination'},
        },
        status: 201,
      );

      expect(workflows.lastInline, isFalse);
    });

    test('passes approvals policy to the workflow service', () async {
      await api.expectResponse(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination'},
          'approvals': 'auto',
        },
        status: 201,
      );

      expect(workflows.lastApprovals, WorkflowApprovalPolicy.auto);
    });

    test('returns 400 for invalid approvals policy', () async {
      final body = await api.expectJsonObject(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination'},
          'approvals': 'bogus',
        },
        status: 400,
      );

      final error = body['error'] as Map<String, dynamic>;
      expect(error['code'], 'INVALID_INPUT');
      expect(error['details']['field'], 'approvals');
      expect(error['details']['allowedValues'], ['manual', 'auto-on-stall', 'auto']);
      expect(workflows.startCalls, 0);
    });

    test('an inline start the service refuses answers a client error with its message', () async {
      const refusal =
          'Project "alpha" can only publish: DartClaw works in its own clone of the project, where a local ending '
          'would leave the work out of sight. Start the run without --inline and without choosing a local ending.';
      workflows.startError = ArgumentError(refusal);

      final body = await api.expectJsonObject(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination', 'PROJECT': 'alpha'},
          'inline': true,
        },
        status: 400,
      );

      expect(workflows.lastInline, isTrue);
      expect((body['error'] as Map<String, dynamic>)['message'], refusal);
    });

    test('typed workflow start precondition errors return workflow precondition failed', () async {
      workflows.startError = const WorkflowStartPreconditionException('Workflow cannot start until alpha is clean.');

      final code = await api.expectJsonErrorCode(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination'},
        },
        status: 409,
      );

      expect(code, 'WORKFLOW_PRECONDITION_FAILED');
    });

    test('plain StateError during workflow start returns internal error', () async {
      workflows.startError = StateError('Local-path project "alpha" legacy prefix no longer controls status');

      final code = await api.expectJsonErrorCode(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination'},
        },
        status: 500,
      );

      expect(code, 'INTERNAL_ERROR');
    });

    test('optional variable with default can be omitted', () async {
      // PROJECT has no default (null) and is not required — should succeed without it.
      await api.expectResponse(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'feature-demo',
          'variables': {'FEATURE': 'Pagination'},
        },
        status: 201,
      );
    });

    test('definition with default value succeeds when not provided', () async {
      final defWithDefault = WorkflowDefinition(
        name: 'with-defaults',
        description: 'Has optional var with default.',
        variables: {
          'FEATURE': const WorkflowVariable(required: true, description: 'Feature'),
          'MODE': const WorkflowVariable(required: true, description: 'Mode', defaultValue: 'fast'),
        },
        steps: [
          const WorkflowStep(id: 's1', name: 'Step 1', prompts: ['Run {{FEATURE}}']),
        ],
      );
      final src = InMemoryDefinitionSource([defWithDefault]);
      final h = workflowRoutes(workflows, tasks, src, runControl: testRunControl(workflows)).call;
      final localApi = ApiRouteTestClient(h);

      await localApi.expectResponse(
        'POST',
        '/api/workflows/run',
        json: {
          'definition': 'with-defaults',
          'variables': {'FEATURE': 'Search'},
        },
        status: 201,
      );
    });
  });

  // ──────────────────────────────────────────────────────────────────────────
  // GET /api/workflows/runs
  // ──────────────────────────────────────────────────────────────────────────

  group('GET /api/workflows/runs', () {
    test('returns all runs', () async {
      workflows.listResult = [_makeRun(), _makeRun(id: 'run-002')];

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs')));

      expect(response.statusCode, 200);
      final body = decodeList(await response.readAsString());
      expect(body, hasLength(2));
      expect(workflows.calls, contains('list:null:null'));
    });

    test('filters by status query param', () async {
      workflows.listResult = [];

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs?status=running')));

      expect(response.statusCode, 200);
      expect(workflows.calls, contains('list:${WorkflowRunStatus.running}:null'));
    });

    test('filters by definition query param', () async {
      workflows.listResult = [];

      final response = await handler(
        Request('GET', Uri.parse('http://localhost/api/workflows/runs?definition=feature-demo')),
      );

      expect(response.statusCode, 200);
      expect(workflows.calls, contains('list:null:feature-demo'));
    });

    test('returns empty array when no runs', () async {
      workflows.listResult = [];

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs')));

      expect(response.statusCode, 200);
      final body = decodeList(await response.readAsString());
      expect(body, isEmpty);
    });

    test('ignores unknown status query param', () async {
      workflows.listResult = [];

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs?status=unknown')));

      // Unknown status → treated as null filter (no error).
      expect(response.statusCode, 200);
      expect(workflows.calls, contains('list:null:null'));
    });
  });

  // ──────────────────────────────────────────────────────────────────────────
  // GET /api/workflows/runs/<id>
  // ──────────────────────────────────────────────────────────────────────────

  group('run origin', () {
    test('run detail and the run list carry the stored origin', () async {
      const origin = RunOrigin(
        surface: 'googlechat',
        channelType: 'googlechat',
        recipientId: 'spaces/AAA',
        threadId: 'spaces/AAA/threads/T1',
        sessionKey: 'agent:main:group:googlechat:spaces%2FAAA',
        senderId: 'users/42',
      );
      workflows.getResult = _makeRun(origin: origin);
      workflows.listResult = [_makeRun(origin: origin)];

      final detail = decodeObject(
        await (await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')))).readAsString(),
      );
      final list = jsonDecode(
        await (await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs')))).readAsString(),
      ) as List;

      const expected = {
        'surface': 'googlechat',
        'channelType': 'googlechat',
        'recipientId': 'spaces/AAA',
        'threadId': 'spaces/AAA/threads/T1',
        'sessionKey': 'agent:main:group:googlechat:spaces%2FAAA',
        'senderId': 'users/42',
      };
      expect(detail['origin'], expected);
      expect((list.single as Map)['origin'], expected);
    });

    test('a run retained from before origin existed reads as surface unknown with every other field null', () async {
      workflows.getResult = _makeRun();

      final detail = decodeObject(
        await (await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')))).readAsString(),
      );

      expect(detail['origin'], {
        'surface': 'unknown',
        'channelType': null,
        'recipientId': null,
        'threadId': null,
        'sessionKey': null,
        'senderId': null,
      });
    });
  });

  group('GET /api/workflows/runs/<id>', () {
    test('returns enriched run detail with steps', () async {
      workflows.getResult = _makeRun(currentStepIndex: 2);

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      expect(body['id'], 'run-001');
      final steps = body['steps'] as List;
      expect(steps, hasLength(3)); // 3 steps in test definition
      expect(steps[0]['id'], 'research');
      expect(steps[0]['index'], 0);
      expect(body['childTaskIds'], isA<List<dynamic>>());
    });

    test('carries a completed improvement run\'s report under contextJson._improvement', () async {
      const report = {
        'repeated': false,
        'raised': [
          {'proposal_id': 'p1', 'published': 'patch_draft', 'draft_reason': 'held_path'},
        ],
        'held_back': [
          {'pattern': 'flaky retries', 'count': 2},
        ],
        'duplicates': <Object?>[],
        'refused': [
          {'index': 3, 'reason': 'path_not_allowed', 'detail': 'lib/main.dart'},
        ],
      };
      workflows.getResult = _makeRun(status: WorkflowRunStatus.completed, contextJson: const {'_improvement': report});

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));

      expect(response.statusCode, 200);
      expect((decodeObject(await response.readAsString())['contextJson'] as Map)['_improvement'], report);
    });

    test('run detail carries the review evidence keys', () async {
      const evidence = {
        'review.reviewed_revision': '0123456789abcdef0123456789abcdef01234567',
        'git.final_revision': 'fedcba9876543210fedcba9876543210fedcba98',
        'plan-review.review_report_path': '/artifacts/plan-review/review_report.md',
        'architecture-review.review_report_path': '/artifacts/architecture-review/review_report.md',
        'plan-review.findings_count': 4,
        'plan-review.gating_findings_count': 2,
        'architecture-review.findings_count': 7,
        'architecture-review.gating_findings_count': 1,
      };
      workflows.getResult = _makeRun(
        status: WorkflowRunStatus.failed,
        definitionName: 'implement-plan',
        contextJson: const {'data': evidence},
      );

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));

      expect(response.statusCode, 200);
      expect((decodeObject(await response.readAsString())['contextJson'] as Map)['data'], evidence);
    });

    test('returns 404 for non-existent run', () async {
      workflows.getResult = null;

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/no-such-run')));

      expect(response.statusCode, 404);
      expect(await errorCode(response), 'WORKFLOW_RUN_NOT_FOUND');
    });

    test('derives step status from child tasks', () async {
      workflows.getResult = _makeRun(currentStepIndex: 1);

      // Insert tasks for step 0 (completed) and step 1 (running).
      await taskRepo.insert(_makeTask(id: 't-0', workflowRunId: 'run-001', stepIndex: 0, status: TaskStatus.accepted));
      await taskRepo.insert(_makeTask(id: 't-1', workflowRunId: 'run-001', stepIndex: 1, status: TaskStatus.running));

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      final steps = body['steps'] as List;

      expect(steps[0]['status'], 'completed'); // accepted → completed
      expect(steps[0]['taskId'], 't-0');
      expect(steps[1]['status'], 'running');
      expect(steps[1]['taskId'], 't-1');
      expect(steps[2]['status'], 'pending'); // no task yet
      expect(steps[2]['taskId'], isNull);
    });

    test('run detail reports provider, model and effort each executed step recorded', () async {
      workflows.getResult = _makeRun(
        currentStepIndex: 1,
        definitionJson: _makeDefinition(
          steps: const [
            WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Go'], provider: 'claude', model: '@executor'),
            WorkflowStep(
              id: 'review',
              name: 'Review',
              prompts: ['Check'],
              provider: 'claude',
              model: 'claude-opus-5',
              effort: 'low',
            ),
          ],
        ).toJson(),
      );
      await taskRepo.insert(
        Task(
          id: 't-0',
          title: 'Implement',
          description: 'desc',
          status: TaskStatus.accepted,
          createdAt: DateTime.utc(2026),
          workflowRunId: 'run-001',
          stepIndex: 0,
          agentExecution: const AgentExecution(id: 'ae-0', provider: 'codex', model: 'gpt-5.5'),
          configJson: const {'effort': 'high'},
        ),
      );

      final body = await api.expectJsonObject('GET', '/api/workflows/runs/run-001');

      final [executed as Map<String, dynamic>, waiting as Map<String, dynamic>] = body['steps'] as List;
      expect((executed['provider'], executed['model'], executed['effort']), ('codex', 'gpt-5.5', 'high'));
      for (final field in ['provider', 'model', 'effort']) {
        expect(waiting, containsPair(field, null));
      }
    });

    test('pending steps have no taskId', () async {
      workflows.getResult = _makeRun(currentStepIndex: 0, status: WorkflowRunStatus.paused);

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      final steps = body['steps'] as List;
      expect(steps.every((s) => s['taskId'] == null), isTrue);
    });

    test('current step with no task yet shows running if run is running', () async {
      workflows.getResult = _makeRun(currentStepIndex: 1, status: WorkflowRunStatus.running);

      // Only step 0 has a task; step 1 hasn't spawned one yet.
      await taskRepo.insert(_makeTask(id: 't-0', workflowRunId: 'run-001', stepIndex: 0, status: TaskStatus.accepted));

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      final steps = body['steps'] as List;
      expect(steps[1]['status'], 'running'); // current step, no task yet
    });

    test('skipped outcome in run context is surfaced for taskless steps', () async {
      workflows.getResult = _makeRun(
        currentStepIndex: 1,
        status: WorkflowRunStatus.running,
        contextJson: const {'step.research.outcome': 'skipped'},
      );

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      final steps = body['steps'] as List;
      expect(steps[0]['status'], 'skipped');
    });

    test('error policy states expose the failed step and cause without approval', () async {
      for (final status in [WorkflowRunStatus.failed, WorkflowRunStatus.paused, WorkflowRunStatus.completed]) {
        workflows.getResult = _makeRun(
          status: status,
          currentStepIndex: status == WorkflowRunStatus.completed ? 3 : 0,
          contextJson: const {
            'data': {'research.status': 'failed', 'research.error': 'shell exited 7'},
          },
        );
        final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));
        final body = decodeObject(await response.readAsString());
        expect(body['status'], status.name);
        expect(body['isApprovalPaused'], isFalse);
        final steps = body['steps'] as List;
        expect(steps.first['status'], 'failed');
        expect(steps.first['reason'], 'shell exited 7');
      }
    });

    test(
      'accounting stop and error pause keep their persisted cause and nullable usage in status and events',
      () async {
        handler = workflowRoutes(
          workflows,
          tasks,
          definitions,
          runControl: testRunControl(workflows),
          eventBus: eventBus,
        ).call;
        for (final status in [WorkflowRunStatus.failed, WorkflowRunStatus.paused]) {
          final run = WorkflowRun.fromJson(
            _makeRun(
                  status: status,
                  currentStepIndex: 0,
                  contextJson: {
                    'data': {
                      'research.status': status == WorkflowRunStatus.failed ? 'success' : 'failed',
                      'research.tokenCount': null,
                      if (status == WorkflowRunStatus.paused) 'research.error': 'shell exited 7',
                    },
                  },
                )
                .copyWith(
                  errorMessage: status == WorkflowRunStatus.failed
                      ? "Workflow accounting unavailable for step 'research'; token usage is incomplete."
                      : 'shell exited 7',
                  totalTokens: 30,
                  tokenUsageComplete: false,
                )
                .toJson(),
          );
          workflows.getResult = run;
          final detail = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));
          final body = decodeObject(await detail.readAsString());
          expect(body['status'], status.name);
          expect(body['errorMessage'], run.errorMessage);
          expect(body['totalTokens'], 30);
          expect(body['tokenUsageComplete'], isFalse);
          expect(body['isApprovalPaused'], isFalse);
          expect((body['steps'] as List).first['tokenCount'], isNull);

          final events = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001/events')));
          final frame = utf8.decode(await events.read().first);
          final payload = jsonDecode(frame.split('data: ')[1].split('\n').first) as Map<String, dynamic>;
          final connectedRun = payload['run'] as Map<String, dynamic>;
          expect(connectedRun['status'], status.name);
          expect(connectedRun['errorMessage'], run.errorMessage);
          expect(connectedRun['tokenUsageComplete'], isFalse);
          expect((payload['steps'] as List).first['tokenCount'], isNull);
        }
      },
    );

    test('a modeled failed outcome beats an accepted task status', () async {
      workflows.getResult = _makeRun(
        status: WorkflowRunStatus.completed,
        currentStepIndex: 3,
        contextJson: const {
          'data': {'step.research.outcome': 'failed', 'step.research.outcome.reason': 'review failed'},
        },
      );
      await taskRepo.insert(_makeTask(id: 't-0', workflowRunId: 'run-001', stepIndex: 0));
      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));
      final steps = decodeObject(await response.readAsString())['steps'] as List;
      expect(steps.first['status'], 'failed');
      expect(steps.first['reason'], 'review failed');
    });
  });

  // ──────────────────────────────────────────────────────────────────────────
  // POST /api/workflows/runs/<id>/pause
  // ──────────────────────────────────────────────────────────────────────────

  group('POST /api/workflows/runs/<id>/pause', () {
    test('pauses running workflow', () async {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.running);
      workflows.pauseResult = _makeRun(status: WorkflowRunStatus.paused);

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/run-001/pause')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      expect(body['status'], 'paused');
    });

    test('returns 404 for non-existent run', () async {
      workflows.getResult = null;

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/no-such/pause')));

      expect(response.statusCode, 404);
      expect(await errorCode(response), 'WORKFLOW_RUN_NOT_FOUND');
    });

    test('returns 409 for invalid transition', () async {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.running);
      workflows.throwOnPause = true;

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/run-001/pause')));

      expect(response.statusCode, 409);
      expect(await errorCode(response), 'INVALID_TRANSITION');
    });
  });

  // ──────────────────────────────────────────────────────────────────────────
  // POST /api/workflows/runs/<id>/resume
  // ──────────────────────────────────────────────────────────────────────────

  group('POST /api/workflows/runs/<id>/resume', () {
    test('forwards the candidate the operator reviewed', () async {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.awaitingApproval);
      workflows.resumeResult = _makeRun(status: WorkflowRunStatus.running);
      final response = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/workflows/runs/run-001/resume?executionSurfaceCandidate=reviewed'),
        ),
      );
      expect(response.statusCode, 200);
      expect(workflows.lastExecutionSurfaceCandidate, 'reviewed');
    });

    test('resumes paused workflow', () async {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.paused);
      workflows.resumeResult = _makeRun(status: WorkflowRunStatus.running);

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/run-001/resume')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      expect(body['status'], 'running');
    });

    test('returns 404 for non-existent run', () async {
      workflows.getResult = null;

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/no-such/resume')));

      expect(response.statusCode, 404);
      expect(await errorCode(response), 'WORKFLOW_RUN_NOT_FOUND');
    });

    test('returns 409 for invalid transition', () async {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.running);
      workflows.throwOnResume = true;

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/run-001/resume')));

      expect(response.statusCode, 409);
      expect(await errorCode(response), 'INVALID_TRANSITION');
    });
  });

  // ──────────────────────────────────────────────────────────────────────────
  // POST /api/workflows/runs/<id>/cancel
  // ──────────────────────────────────────────────────────────────────────────

  group('POST /api/workflows/runs/<id>/cancel', () {
    test('cancels active workflow', () async {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.running);

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/run-001/cancel')));

      expect(response.statusCode, 204);
      expect(workflows.calls, contains('cancel:run-001'));
    });

    test('returns 404 for non-existent run', () async {
      workflows.getResult = null;

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/no-such/cancel')));

      expect(response.statusCode, 404);
      expect(await errorCode(response), 'WORKFLOW_RUN_NOT_FOUND');
    });

    test('returns 409 for already terminal run', () async {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.completed);

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/run-001/cancel')));

      expect(response.statusCode, 409);
      expect(await errorCode(response), 'INVALID_TRANSITION');
    });
  });

  // ──────────────────────────────────────────────────────────────────────────
  // GET /api/workflows/definitions
  // ──────────────────────────────────────────────────────────────────────────

  group('GET /api/workflows/definitions', () {
    test('returns all definitions as summaries', () async {
      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/definitions')));

      expect(response.statusCode, 200);
      final body = decodeList(await response.readAsString());
      expect(body, hasLength(1));
      final def = body.first as Map<String, dynamic>;
      expect(def['name'], 'feature-demo');
      expect(def['description'], isNotEmpty);
      expect(def['stepCount'], 3);
      expect(def['hasLoops'], false);
    });

    test('summary includes variables with required flag', () async {
      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/definitions')));

      expect(response.statusCode, 200);
      final body = decodeList(await response.readAsString());
      final variables = (body.first as Map<String, dynamic>)['variables'] as Map<String, dynamic>;
      expect(variables['FEATURE']['required'], true);
      expect(variables['PROJECT']['required'], false);
    });

    test('returns empty array when no definitions', () async {
      final h = workflowRoutes(
        workflows,
        tasks,
        InMemoryDefinitionSource([]),
        runControl: testRunControl(workflows),
      ).call;

      final response = await h(Request('GET', Uri.parse('http://localhost/api/workflows/definitions')));

      expect(response.statusCode, 200);
      final body = decodeList(await response.readAsString());
      expect(body, isEmpty);
    });

    test('summary includes hasLoops true when definition has loops', () async {
      final defWithLoop = WorkflowDefinition(
        name: 'loopy',
        description: 'Has loops.',
        steps: [
          const WorkflowStep(id: 's1', name: 'Step 1', prompts: ['Do it']),
        ],
        loops: [
          const WorkflowLoop(id: 'loop1', steps: ['s1'], maxIterations: 3, exitGate: 'done == "yes"'),
        ],
      );
      final src = InMemoryDefinitionSource([defWithLoop]);
      final h = workflowRoutes(workflows, tasks, src, runControl: testRunControl(workflows)).call;

      final response = await h(Request('GET', Uri.parse('http://localhost/api/workflows/definitions')));

      expect(response.statusCode, 200);
      final body = decodeList(await response.readAsString());
      expect((body.first as Map<String, dynamic>)['hasLoops'], true);
    });
  });

  // ──────────────────────────────────────────────────────────────────────────
  // GET /api/workflows/definitions/<name>
  // ──────────────────────────────────────────────────────────────────────────

  group('GET /api/workflows/definitions/<name>', () {
    test('returns authored YAML for known name', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/api/workflows/definitions/feature-demo')),
      );

      expect(response.statusCode, 200);
      expect(response.headers['content-type'], contains('application/yaml'));
      final body = await response.readAsString();
      expect(body, startsWith('name: feature-demo'));
      expect(body, contains('description:'));
      expect(body, contains('steps:'));
    });

    test('authored YAML includes variables and step prompts', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/api/workflows/definitions/feature-demo')),
      );

      expect(response.statusCode, 200);
      final body = await response.readAsString();
      expect(body, contains('variables:'));
      expect(body, contains('FEATURE:'));
      expect(body, contains('prompt:'));
    });

    test('returns 404 for unknown definition name', () async {
      final response = await handler(
        Request('GET', Uri.parse('http://localhost/api/workflows/definitions/does-not-exist')),
      );

      expect(response.statusCode, 404);
      expect(await errorCode(response), 'DEFINITION_NOT_FOUND');
    });

    test('summary listing stays JSON while detail returns YAML', () async {
      final summaryResponse = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/definitions')));
      final detailResponse = await handler(
        Request('GET', Uri.parse('http://localhost/api/workflows/definitions/feature-demo')),
      );

      expect(summaryResponse.statusCode, 200);
      expect(detailResponse.statusCode, 200);

      final summaryList = decodeList(await summaryResponse.readAsString());
      final summaryEntry = summaryList.first as Map<String, dynamic>;
      expect(summaryEntry.containsKey('steps'), isFalse);

      final detail = await detailResponse.readAsString();
      expect(detail, startsWith('name: feature-demo'));
    });
  });

  group('GET /api/workflows/runs/<id>/events', () {
    Future<Map<String, dynamic>> nextPayload(StreamIterator<String> iterator) async {
      final hasFrame = await iterator.moveNext().timeout(const Duration(seconds: 1));
      expect(hasFrame, isTrue);
      final dataLine = iterator.current.trim().split('\n').first;
      expect(dataLine, startsWith('data: '));
      return jsonDecode(dataLine.substring('data: '.length)) as Map<String, dynamic>;
    }

    Future<Map<String, dynamic>> nextPayloadOfType(StreamIterator<String> iterator, String type) async {
      for (var i = 0; i < 20; i++) {
        final payload = await nextPayload(iterator);
        if (payload['type'] == type) {
          return payload;
        }
      }
      fail('Did not receive SSE payload type=$type');
    }

    test('emits map_iteration_completed and map_step_completed payloads for run', () async {
      handler = workflowRoutes(
        workflows,
        tasks,
        definitions,
        runControl: testRunControl(workflows),
        eventBus: eventBus,
      ).call;
      workflows.getResult = _makeRun(id: 'run-001');
      await tasks.create(
        id: 'task-map-step',
        title: 'Map step',
        description: 'desc',
        configJson: const {'needsWorktree': true},
        workflowRunId: 'run-001',
        stepIndex: 0,
      );

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001/events')));
      expect(response.statusCode, 200);
      final iterator = StreamIterator(response.read().transform(utf8.decoder));
      addTearDown(iterator.cancel);

      final connected = await nextPayload(iterator);
      expect(connected['type'], 'connected');

      eventBus.fire(
        MapIterationCompletedEvent(
          runId: 'run-001',
          stepId: 's2',
          iterationIndex: 3,
          totalIterations: 10,
          itemId: 'item-7',
          taskId: 'task-map-step',
          success: true,
          tokenCount: 120,
          timestamp: DateTime.parse('2026-03-24T10:00:00Z'),
        ),
      );
      final mapIteration = await nextPayloadOfType(iterator, 'map_iteration_completed');
      expect(mapIteration['runId'], 'run-001');
      expect(mapIteration['stepId'], 's2');
      expect(mapIteration['iterationIndex'], 3);
      expect(mapIteration['totalIterations'], 10);
      expect(mapIteration['itemId'], 'item-7');
      expect(mapIteration['taskId'], 'task-map-step');
      expect(mapIteration['success'], true);
      expect(mapIteration['tokenCount'], 120);

      eventBus.fire(
        MapStepCompletedEvent(
          runId: 'run-001',
          stepId: 's2',
          stepName: 'fanout',
          totalIterations: 10,
          successCount: 9,
          failureCount: 1,
          cancelledCount: 0,
          totalTokens: 1200,
          timestamp: DateTime.parse('2026-03-24T10:00:01Z'),
        ),
      );
      final mapStep = await nextPayloadOfType(iterator, 'map_step_completed');
      expect(mapStep['runId'], 'run-001');
      expect(mapStep['stepId'], 's2');
      expect(mapStep['stepName'], 'fanout');
      expect(mapStep['totalIterations'], 10);
      expect(mapStep['successCount'], 9);
      expect(mapStep['failureCount'], 1);
      expect(mapStep['cancelledCount'], 0);
      expect(mapStep['totalTokens'], 1200);
    });
  });

  // ──────────────────────────────────────────────────────────────────────────
  // S03 (0.16.1): Approval gate — run detail enrichment and cancel with feedback
  // ──────────────────────────────────────────────────────────────────────────

  group('S03 (0.16.1): approval run detail and cancel feedback', () {
    WorkflowRun makeApprovalPausedRun({String stepId = 'gate'}) {
      final def = WorkflowDefinition(
        name: 'approval-wf',
        description: 'With approval gate.',
        steps: [
          WorkflowStep(id: stepId, name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
          const WorkflowStep(id: 'next', name: 'Next', prompts: ['Continue']),
        ],
        variables: const {},
      );
      final now = DateTime.parse('2026-03-24T10:00:00Z');
      return WorkflowRun(
        id: 'run-approval',
        definitionName: 'approval-wf',
        status: WorkflowRunStatus.paused,
        startedAt: now,
        updatedAt: now,
        currentStepIndex: 1,
        definitionJson: def.toJson(),
        contextJson: {
          'data': <String, dynamic>{},
          'variables': <String, dynamic>{},
          '$stepId.approval.status': 'pending',
          '$stepId.approval.message': 'Approve?',
          '$stepId.approval.requested_at': '2026-03-24T10:00:00.000Z',
          '$stepId.tokenCount': 0,
          '_approval.pending.stepId': stepId,
          '_approval.pending.stepIndex': 0,
        },
      );
    }

    test('GET run detail includes isApprovalPaused=true and pendingApprovalStepId', () async {
      workflows.getResult = makeApprovalPausedRun();

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-approval')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      expect(body['isApprovalPaused'], isTrue);
      expect(body['pendingApprovalStepId'], equals('gate'));
    });

    test('GET run detail includes approval sub-object for approval step', () async {
      workflows.getResult = makeApprovalPausedRun();

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-approval')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      final steps = body['steps'] as List;
      final gateStep = steps.first as Map<String, dynamic>;
      expect(gateStep['type'], equals('approval'));
      expect(gateStep['status'], equals('awaiting_approval'));
      final approval = gateStep['approval'] as Map<String, dynamic>;
      expect(approval['status'], equals('pending'));
      expect(approval['message'], equals('Approve?'));
    });

    test('GET run detail preserves timed_out approval status', () async {
      final timedOut = makeApprovalPausedRun().copyWith(
        status: WorkflowRunStatus.cancelled,
        contextJson: {
          'data': <String, dynamic>{},
          'variables': <String, dynamic>{},
          'gate.status': 'cancelled',
          'gate.approval.status': 'timed_out',
          'gate.approval.message': 'Approve?',
          'gate.approval.cancel_reason': 'timeout',
          'gate.tokenCount': 0,
        },
      );
      workflows.getResult = timedOut;

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-approval')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      final steps = body['steps'] as List;
      final gateStep = steps.first as Map<String, dynamic>;
      expect(gateStep['status'], equals('timed_out'));
      final approval = gateStep['approval'] as Map<String, dynamic>;
      expect(approval['status'], equals('timed_out'));
      expect(approval['cancelReason'], equals('timeout'));
    });

    test('GET run detail projects taskless steps from persisted context data', () async {
      final definition = WorkflowDefinition(
        name: 'release-ui-smoke',
        description: 'Taskless workflow state projection.',
        steps: const [
          WorkflowStep(id: 'prepare', name: 'Prepare', taskType: WorkflowTaskType.bash, prompts: ['prepare']),
          WorkflowStep(id: 'approve', name: 'Approve', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
          WorkflowStep(id: 'finish', name: 'Finish', taskType: WorkflowTaskType.bash, prompts: ['finish']),
        ],
      );
      workflows.getResult = _makeRun(
        status: WorkflowRunStatus.completed,
        currentStepIndex: 3,
        definitionJson: definition.toJson(),
        contextJson: const {
          'data': {
            'prepare.status': 'success',
            'approve.approval.status': 'approved',
            'approve.approval.message': 'Approve?',
            'finish.status': 'success',
          },
        },
      );

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));
      final body = decodeObject(await response.readAsString());
      final steps = body['steps'] as List<dynamic>;

      expect(response.statusCode, 200);
      expect(steps.map((step) => (step as Map<String, dynamic>)['status']), everyElement('completed'));
      expect((steps[1] as Map<String, dynamic>)['approval'], containsPair('message', 'Approve?'));
    });

    test('GET run detail — non-approval run has isApprovalPaused=false', () async {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.running);

      final response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));

      expect(response.statusCode, 200);
      final body = decodeObject(await response.readAsString());
      expect(body['isApprovalPaused'], isFalse);
      expect(body['pendingApprovalStepId'], isNull);
    });

    test('GET run detail carries followUpTaskId only for a run that recorded a follow-up draft', () async {
      workflows.getResult = _makeRun(
        status: WorkflowRunStatus.completed,
        contextJson: {
          '_followUp': {'taskId': 'followup-run-001', 'count': 2},
        },
      );
      var response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));
      expect(decodeObject(await response.readAsString())['followUpTaskId'], 'followup-run-001');

      workflows.getResult = _makeRun(status: WorkflowRunStatus.completed);
      response = await handler(Request('GET', Uri.parse('http://localhost/api/workflows/runs/run-001')));
      expect(decodeObject(await response.readAsString())['followUpTaskId'], isNull);
    });

    test('POST cancel with JSON feedback body passes feedback to service', () async {
      workflows.getResult = makeApprovalPausedRun();

      final response = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/workflows/runs/run-approval/cancel'),
          body: '{"feedback": "Not ready"}',
          headers: {'content-type': 'application/json'},
        ),
      );

      expect(response.statusCode, 204);
      expect(workflows.lastCancelFeedback, equals('Not ready'));
    });

    test('POST cancel without JSON body passes null feedback', () async {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.running);

      final response = await handler(Request('POST', Uri.parse('http://localhost/api/workflows/runs/run-001/cancel')));

      expect(response.statusCode, 204);
      expect(workflows.lastCancelFeedback, isNull);
    });
  });

  group('POST /api/workflows/runs/<id>/request-changes', () {
    late RecordingGuardAuditLogger audit;

    Handler routesWithAudit() {
      audit = RecordingGuardAuditLogger();
      return workflowRoutes(
        workflows,
        tasks,
        definitions,
        runControl: testRunControl(workflows, isAdmin: (_) => false, auditLogger: audit),
      ).call;
    }

    FutureOr<Response> post(Handler routes, String id, Object? body) => routes(
      Request(
        'POST',
        Uri.parse('http://localhost/api/workflows/runs/$id/request-changes'),
        headers: {'content-type': 'application/json'},
        body: body is String ? body : jsonEncode(body),
      ),
    );

    setUp(() {
      workflows.getResult = _makeRun(status: WorkflowRunStatus.awaitingApproval);
      workflows.requestChangesResult = _makeRun(status: WorkflowRunStatus.running);
    });

    test('answers 200 with the run, passes the feedback to the owner and audits one web allow', () async {
      final routes = routesWithAudit();

      final response = await post(routes, 'run-001', {'feedback': 'split story 3'});

      expect(response.statusCode, 200);
      expect(decodeObject(await response.readAsString())['status'], 'running');
      expect(workflows.lastFeedback, 'split story 3');
      expect(workflows.lastResolver?.source.name, 'web');
      final entry = audit.entries.single;
      expect((entry.hook, entry.decision, entry.tool, entry.runId), ('web', 'allow', 'requestChanges', 'run-001'));
      expect(entry.toJson().toString(), isNot(contains('split story 3')), reason: 'the audit never holds the text');
    });

    test('is not admin-gated: an authenticated web caller needs no admin sender', () async {
      final routes = routesWithAudit();

      final response = await post(routes, 'run-001', {'feedback': 'x'});

      expect(response.statusCode, 200, reason: 'isAdmin is false for every sender in this fixture');
    });

    test('blank or missing feedback is 400 INVALID_INPUT and one deny entry each', () async {
      final routes = routesWithAudit();
      workflows.requestChangesRefusal = WorkflowApprovalRefusal.feedbackRequired;

      for (final body in [
        {'feedback': '   '},
        <String, Object?>{},
        {'feedback': 3},
      ]) {
        final response = await post(routes, 'run-001', body);
        expect(response.statusCode, 400, reason: '$body');
        expect(await errorCode(response), 'INVALID_INPUT');
      }
      expect(audit.entries.map((e) => (e.hook, e.decision)), everyElement(('web', 'deny')));
      expect(audit.entries, hasLength(3));
    });

    test('an unknown run is 404 and audited', () async {
      final routes = routesWithAudit();
      workflows.getResult = null;

      final response = await post(routes, 'no-such', {'feedback': 'x'});

      expect(response.statusCode, 404);
      expect(await errorCode(response), 'WORKFLOW_RUN_NOT_FOUND');
      expect(audit.entries.single.decision, 'deny');
    });

    test('a run not pending, a gate without revise and the bound are each 409 INVALID_TRANSITION', () async {
      final routes = routesWithAudit();

      for (final reason in [
        WorkflowApprovalRefusal.notPending,
        WorkflowApprovalRefusal.changesNotOffered,
        WorkflowApprovalRefusal.limitReached,
      ]) {
        workflows.requestChangesRefusal = reason;
        final response = await post(routes, 'run-001', {'feedback': 'x'});
        expect(response.statusCode, 409, reason: reason.name);
        expect(await errorCode(response), 'INVALID_TRANSITION');
      }
      expect(audit.entries.map((e) => e.decision), everyElement('deny'));
      expect(audit.entries, hasLength(3));
    });

    test('resume and cancel still answer as before beside it', () async {
      final routes = routesWithAudit();

      final resume = await routes(Request('POST', Uri.parse('http://localhost/api/workflows/runs/run-001/resume')));
      final cancel = await routes(Request('POST', Uri.parse('http://localhost/api/workflows/runs/run-001/cancel')));

      expect([resume.statusCode, cancel.statusCode], [200, 204]);
    });
  });
}
