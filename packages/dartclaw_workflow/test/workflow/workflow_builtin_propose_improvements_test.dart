import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowRecordImprovementProposals,
        WorkflowRun,
        WorkflowTurnAdapter,
        WorkflowTurnOutcome,
        workflowImprovementReport;
import 'package:test/test.dart';

import 'workflow_builtin_test_support.dart';

const _proposal = {
  'pattern': 'skills not read first',
  'problem': 'Edits start before the skills are read.',
  'fix': 'Read .agents/skills before the first edit.',
  'target': {'kind': 'project_file', 'value': '.agents/skills/impl/SKILL.md'},
  'cited_run_ids': ['run-a', 'run-w', 'run-b'],
  'content': '# Impl\n\nRead the skills first.\n',
};

void main() {
  final driver = BuiltInWorkflowDriver();
  setUpAll(driver.setUpAll);
  setUp(driver.setUp);
  tearDown(driver.tearDown);

  WorkflowTurnAdapter adapter({WorkflowRecordImprovementProposals? record}) => WorkflowTurnAdapter(
    reserveTurn: (_) => Future.value('turn-1'),
    executeTurn: (sessionId, turnId, messages, {required source}) {},
    waitForOutcome: (sessionId, turnId) async => const WorkflowTurnOutcome(status: 'completed'),
    recordImprovementProposals: record,
  );

  Future<ExecutionTrace> run({
    required WorkflowTurnAdapter turnAdapter,
    StubResponse response = const StubResponse(
      outputs: {
        'proposals': {
          'proposals': [_proposal],
        },
      },
    ),
  }) => driver.executeBuiltInWorkflow(
    workflowFileName: 'propose-improvements.yaml',
    variables: {'PROJECT': 'acme'},
    turnAdapter: turnAdapter,
    responseForStep: (queued) async => switch (queued.stepKey) {
      'propose' => response,
      _ => throw StateError('Unexpected step: ${queued.stepKey}'),
    },
  );

  test('the proposer output reaches the host once and its report is stored with the completed run', () async {
    final calls = <(WorkflowRun, List<Map<String, Object?>>)>[];
    const report = {
      'repeated': false,
      'raised': [
        {'proposal_id': 'p1', 'published': 'pull_request', 'url': 'https://github.com/acme/acme/pull/1'},
      ],
      'held_back': <Object?>[],
      'duplicates': <Object?>[],
      'refused': <Object?>[],
    };
    final trace = await run(
      turnAdapter: adapter(
        record: (run, proposals) async {
          calls.add((run, proposals));
          return report;
        },
      ),
    );

    final finalRun = trace.finalRun!;
    expect(finalRun.status, WorkflowRunStatus.completed, reason: finalRun.errorMessage);
    expect(calls, hasLength(1));
    expect(calls.single.$1.id, finalRun.id);
    expect(calls.single.$2, [_proposal]);
    expect(workflowImprovementReport(finalRun), report);
  });

  test('the proposer task is bound read-only to the project with exactly its two tools', () async {
    final trace = await run(turnAdapter: adapter(record: (run, proposals) async => const {}));

    final task = trace.tasksForStep('propose').single;
    expect(task.projectId, 'acme');
    expect(task.configJson['readOnly'], isTrue);
    expect(task.configJson['allowedTools'], ['file_read', 'improvement_signals']);
  });

  test('an empty proposal list still reaches the host', () async {
    final calls = <List<Map<String, Object?>>>[];
    final trace = await run(
      turnAdapter: adapter(
        record: (run, proposals) async {
          calls.add(proposals);
          return const {};
        },
      ),
      response: const StubResponse(
        outputs: {
          'proposals': {'proposals': <Object?>[]},
        },
      ),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(calls, [isEmpty]);
  });

  test('a failed proposer step never reaches the host', () async {
    var called = false;
    final trace = await run(
      turnAdapter: adapter(
        record: (run, proposals) async {
          called = true;
          return const {};
        },
      ),
      response: const StubResponse(outputs: {}, outcome: 'failed', reason: 'signals unavailable'),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.failed);
    expect(called, isFalse);
    expect(workflowImprovementReport(trace.finalRun!), isNull);
  });

  test('a throwing host fails the run naming the cause, with no report', () async {
    final trace = await run(
      turnAdapter: adapter(record: (run, proposals) async => throw StateError('relation does not exist')),
    );

    final finalRun = trace.finalRun!;
    expect(finalRun.status, WorkflowRunStatus.failed);
    expect(finalRun.errorMessage, startsWith('Improvement intake failed: '));
    expect(finalRun.errorMessage, contains('relation does not exist'));
    expect(workflowImprovementReport(finalRun), isNull);
  });

  test('a runtime with no proposal store fails the run naming the hosted PostgreSQL runtime', () async {
    final trace = await run(turnAdapter: adapter());

    final finalRun = trace.finalRun!;
    expect(finalRun.status, WorkflowRunStatus.failed);
    expect(finalRun.errorMessage, contains('hosted PostgreSQL runtime'));
    expect(workflowImprovementReport(finalRun), isNull);
  });

  test('a definition without the preset never reaches the host', () async {
    var called = false;
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'code-review.yaml',
      variables: {'TARGET': 't', 'BRANCH': 'feature/x', 'PR_NUMBER': '', 'BASE_BRANCH': 'main', 'PROJECT': 'acme'},
      turnAdapter: adapter(
        record: (run, proposals) async {
          called = true;
          return const {};
        },
      ),
      responseForStep: (queued) async => StubResponse(
        outputs: reviewReportContext(
          queued.stepKey,
          stepArtifactsDir: stepArtifactsDirForTask(queued.task),
          findingsCount: 0,
        ),
      ),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(called, isFalse);
  });
}
