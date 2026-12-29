import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show ImprovementStartGuard, TaskService, WorkflowStartPreconditionException, workflowRoutes;
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext, mcpStewardPrincipal;
import 'package:dartclaw_runtime/src/mcp/workflow_tools.dart' show WorkflowRunTool;
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OutputConfig,
        WorkflowDefinition,
        WorkflowRun,
        WorkflowService,
        WorkflowStartResolution,
        WorkflowStep,
        WorkflowTurnAdapter,
        WorkflowTurnOutcome,
        WorkflowVariable;
import 'package:dartclaw_workflow/testing.dart' show InMemoryDefinitionSource, InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../api/workflow_test_support.dart' show testRunControl;

const _proposer = WorkflowDefinition(
  name: 'propose-improvements',
  description: 'Propose improvements',
  variables: {
    'PROJECT': WorkflowVariable(required: true, description: 'Project'),
    'SINCE': WorkflowVariable(required: false, description: 'Window start'),
    'UNTIL': WorkflowVariable(required: false, description: 'Window end'),
  },
  project: '{{PROJECT}}',
  steps: [
    WorkflowStep(
      id: 'propose',
      name: 'Propose',
      skill: 'dartclaw:propose-improvements',
      allowedTools: ['file_read', 'improvement_signals'],
      outputs: {'proposals': OutputConfig(schema: 'improvement_proposals')},
    ),
  ],
);

void main() {
  late InMemoryWorkflowRunRepository runs;
  late ImprovementStartGuard guard;

  setUp(() {
    runs = InMemoryWorkflowRunRepository();
    guard = ImprovementStartGuard(runs, hasProposalStore: true);
  });

  Future<WorkflowRun> active(
    String id, {
    String project = 'acme',
    WorkflowRunStatus status = WorkflowRunStatus.running,
  }) async {
    final now = DateTime.utc(2026, 11, 26);
    final run = WorkflowRun(
      id: id,
      definitionName: 'propose-improvements',
      status: status,
      startedAt: now,
      updatedAt: now,
      completedAt: status.terminal ? now : null,
      variablesJson: {'PROJECT': project},
    );
    await runs.insert(run);
    return run;
  }

  Matcher refusedWith(String text) =>
      throwsA(isA<WorkflowStartPreconditionException>().having((e) => e.message, 'message', contains(text)));

  group('single-flight', () {
    for (final status in [WorkflowRunStatus.running, WorkflowRunStatus.paused, WorkflowRunStatus.awaitingApproval]) {
      test('a ${status.name} improvement run on the project refuses a second start, naming it', () async {
        await active('run-r1', status: status);

        await expectLater(guard.check(_proposer, const {'PROJECT': 'acme'}), refusedWith('run-r1'));
      });
    }

    test('every non-terminal status counts as active', () async {
      for (final status in WorkflowRunStatus.values.where((status) => !status.terminal)) {
        final run = await active('run-${status.name}', status: status);
        await expectLater(guard.check(_proposer, const {'PROJECT': 'acme'}), refusedWith(run.id));
        await runs.update(run.copyWith(status: WorkflowRunStatus.cancelled, completedAt: DateTime.utc(2026, 11, 26)));
      }
    });

    test('the project the start binds to, not a conflicting PROJECT variable, is checked', () async {
      await active('run-r1');

      await expectLater(guard.check(_proposer, const {'PROJECT': 'beta'}, projectId: 'acme'), refusedWith('run-r1'));
    });

    test('an active run on another project, or a terminal one, lets the start through', () async {
      await active('run-beta', project: 'beta');
      await active('run-done', status: WorkflowRunStatus.completed);
      await active('run-failed', status: WorkflowRunStatus.failed);

      await guard.check(_proposer, const {'PROJECT': 'acme'});
    });

    test('a definition without improvement proposals is never checked', () async {
      await active('run-r1');
      const other = WorkflowDefinition(
        name: 'code-review',
        description: 'Review',
        steps: [
          WorkflowStep(id: 'review', name: 'Review', prompts: ['Review']),
        ],
      );

      await guard.check(other, const {'PROJECT': 'acme'});
    });
  });

  group('window and store', () {
    test('a SINCE that is not ISO-8601 is refused, naming the variable', () async {
      await expectLater(guard.check(_proposer, const {'PROJECT': 'acme', 'SINCE': 'yesterday'}), refusedWith('SINCE'));
    });

    test('a SINCE later than UNTIL is refused', () async {
      await expectLater(
        guard.check(_proposer, const {
          'PROJECT': 'acme',
          'SINCE': '2026-11-20T00:00:00Z',
          'UNTIL': '2026-11-10T00:00:00Z',
        }),
        refusedWith('The window must start before it ends'),
      );
    });

    test('an ISO-8601 window and a blank one pass', () async {
      await guard.check(_proposer, const {
        'PROJECT': 'acme',
        'SINCE': '2026-11-01T00:00:00Z',
        'UNTIL': '2026-11-20T00:00:00Z',
      });
      await guard.check(_proposer, const {'PROJECT': 'acme', 'SINCE': '', 'UNTIL': ' '});
    });

    test('a runtime with no proposal store refuses the start, naming the PostgreSQL store', () async {
      await expectLater(
        ImprovementStartGuard(runs, hasProposalStore: false).check(_proposer, const {'PROJECT': 'acme'}),
        refusedWith('PostgreSQL'),
      );
    });
  });

  group('every start path refuses before a run row exists', () {
    late Directory tempDir;
    late EventBus eventBus;
    late TaskService tasks;
    late WorkflowService workflows;
    late Handler handler;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('improvement_start_guard_test_');
      eventBus = EventBus();
      tasks = TaskService(InMemoryTaskRepository(), eventBus: eventBus);
      workflows = WorkflowService.lifecycleOnly(
        repository: runs,
        taskService: tasks,
        messageService: MessageService(baseDir: p.join(tempDir.path, 'sessions')),
        eventBus: eventBus,
        kvService: KvService(filePath: p.join(tempDir.path, 'kv.json')),
        dataDir: tempDir.path,
        turnAdapter: WorkflowTurnAdapter(
          reserveTurn: (_) async => 'turn-1',
          executeTurn: (sessionId, turnId, messages, {required source}) {},
          waitForOutcome: (sessionId, turnId) async => const WorkflowTurnOutcome(status: 'completed'),
          resolveStartContext:
              (definition, variables, {projectId, allowDirtyLocalPath = false, required mayPublish}) async {
                await guard.check(definition, variables);
                return WorkflowStartResolution(projectId: variables['PROJECT']);
              },
        ),
      );
      handler = workflowRoutes(
        workflows,
        tasks,
        InMemoryDefinitionSource([_proposer]),
        runControl: testRunControl(workflows),
      ).call;
    });

    tearDown(() async {
      await workflows.dispose();
      await tasks.dispose();
      await eventBus.dispose();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('the HTTP API answers 409 naming the active run', () async {
      await active('run-r1');

      final response = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/workflows/run'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode({
            'definition': 'propose-improvements',
            'variables': {'PROJECT': 'acme'},
          }),
        ),
      );

      expect(response.statusCode, 409);
      final error = (jsonDecode(await response.readAsString()) as Map<String, dynamic>)['error'] as Map;
      expect(error['code'], 'WORKFLOW_PRECONDITION_FAILED');
      expect(error['message'], contains('run-r1'));
      expect((await runs.list()).map((run) => run.id), ['run-r1']);
    });

    test('the web launch form answers an inline error naming the active run', () async {
      await active('run-r1', status: WorkflowRunStatus.paused);

      final response = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/workflows/run-form'),
          headers: {'content-type': 'application/x-www-form-urlencoded', 'HX-Request': 'true'},
          body: 'definition=propose-improvements&var_PROJECT=acme',
        ),
      );

      expect(response.statusCode, 200);
      final fragment = await response.readAsString();
      expect(fragment, contains('form-error-text'));
      expect(fragment, contains('run-r1'));
      expect((await runs.list()).map((run) => run.id), ['run-r1']);
    });

    test('the workflow_run MCP tool answers precondition_failed naming the active run', () async {
      await active('run-r1', status: WorkflowRunStatus.awaitingApproval);

      final result = await WorkflowRunTool(definitions: InMemoryDefinitionSource([_proposer]), workflows: workflows)
          .callWithContext(const {
            'definition': 'propose-improvements',
            'variables': {'PROJECT': 'acme'},
          }, const McpCallerContext(authorityId: mcpStewardPrincipal, sourceEvent: 'test:improvement'));

      final payload = jsonDecode((result as ToolResultError).message) as Map<String, dynamic>;
      expect(payload['reason'], 'precondition_failed');
      expect(payload['message'], contains('run-r1'));
      expect((await runs.list()).map((run) => run.id), ['run-r1']);
    });
  });
}
