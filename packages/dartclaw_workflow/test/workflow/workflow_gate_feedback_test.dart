import 'package:dartclaw_core/dartclaw_core.dart'
    show ReviewFeedback, ReviewFeedbackResolution, ReviewResolver, ReviewResolverKind;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryExecutionRepositoryTransactor, RecordingReviewFeedbackRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowApprovalResolver, WorkflowApprovalSource, WorkflowContext, WorkflowRun;
import 'package:dartclaw_workflow/src/workflow/workflow_gate_feedback.dart';
import 'package:test/test.dart';

const _web = ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web');

WorkflowRun _run({Map<String, String> variables = const {}, Map<String, dynamic> context = const {}}) {
  final now = DateTime.now();
  return WorkflowRun(
    id: 'run-1',
    definitionName: 'implement-prd',
    status: WorkflowRunStatus.awaitingApproval,
    startedAt: now,
    updatedAt: now,
    variablesJson: variables,
    contextJson: context,
  );
}

ReviewFeedback _row(
  ReviewFeedbackResolution resolution, {
  WorkflowRun? run,
  String? text,
  int? revision,
  ReviewResolver resolver = _web,
  DateTime? at,
}) => workflowGateFeedback(
  run ?? _run(),
  'plan-approval',
  resolution,
  text: text,
  revision: revision,
  resolver: resolver,
  at: at ?? DateTime.now(),
);

void main() {
  group('workflowGateFeedback', () {
    test('a gate row names the run and the step, never a task, and keeps the time in UTC', () {
      final at = DateTime(2026, 11, 26, 14, 5);
      final row = _row(ReviewFeedbackResolution.changesRequested, text: 'Name the rollback', revision: 1, at: at);

      expect(
        (row.runId, row.stepId, row.taskId, row.resolution, row.revision, row.resolver.kind, row.resolver.surface),
        ('run-1', 'plan-approval', null, ReviewFeedbackResolution.changesRequested, 1, ReviewResolverKind.admin, 'web'),
      );
      expect(row.createdAt.isUtc, isTrue);
      expect(row.createdAt, at.toUtc());
      expect(row.id, isNot(_row(ReviewFeedbackResolution.approved).id));
    });

    test('the project is the run variable, else the context variable, trimmed, and none when neither names one', () {
      Object? project(WorkflowRun run) => _row(ReviewFeedbackResolution.approved, run: run).projectId;

      expect(project(_run(variables: {'PROJECT': ' acme '})), 'acme');
      expect(
        project(
          _run(
            context: {
              'variables': {'PROJECT': ' beta '},
            },
          ),
        ),
        'beta',
      );
      expect(
        project(
          _run(
            variables: {'PROJECT': ' '},
            context: {
              'variables': {'PROJECT': 'beta'},
            },
          ),
        ),
        'beta',
      );
      expect(project(_run()), isNull);
    });

    test('text is trimmed, empty when none, and always empty for an approval', () {
      expect(_row(ReviewFeedbackResolution.rejected, text: ' Wrong scope ').text, 'Wrong scope');
      expect(_row(ReviewFeedbackResolution.rejected).text, '');
      expect(_row(ReviewFeedbackResolution.changesRequested, text: 'Add a test\n').text, 'Add a test');
      expect(_row(ReviewFeedbackResolution.approved, text: 'Looks good').text, '');
    });
  });

  test('workflowGateRevision reads the rounds a gate records: a first, a second and none', () {
    expect(workflowGateRevision(WorkflowContext(data: {'plan-approval.approval.revision': 1}), 'plan-approval'), 1);
    expect(workflowGateRevision(WorkflowContext(data: {'plan-approval.approval.revision': 2.0}), 'plan-approval'), 2);
    expect(workflowGateRevision(WorkflowContext(), 'plan-approval'), isNull);
  });

  group('gateReviewResolver', () {
    test('the web is surface web with no sender; a click records its channel, sender and name', () {
      final web = gateReviewResolver(
        const WorkflowApprovalResolver(source: WorkflowApprovalSource.web, kind: ReviewResolverKind.admin),
      );
      final slack = gateReviewResolver(
        const WorkflowApprovalResolver(
          source: WorkflowApprovalSource.button,
          kind: ReviewResolverKind.channel,
          channelType: 'slack',
          senderId: 'U-ADA',
          displayName: 'Ada',
        ),
      );
      final googleChat = gateReviewResolver(
        const WorkflowApprovalResolver(
          source: WorkflowApprovalSource.tool,
          kind: ReviewResolverKind.agent,
          channelType: 'googlechat',
          senderId: 'users/42',
        ),
      );

      expect((web.kind, web.surface, web.id, web.displayName), (ReviewResolverKind.admin, 'web', null, null));
      expect(
        (slack.kind, slack.surface, slack.id, slack.displayName),
        (ReviewResolverKind.channel, 'slack', 'U-ADA', 'Ada'),
      );
      expect(
        (googleChat.kind, googleChat.surface, googleChat.id),
        (ReviewResolverKind.agent, 'googlechat', 'users/42'),
      );
      expect(
        (systemGateResolver.kind, systemGateResolver.surface, systemGateResolver.id),
        (ReviewResolverKind.system, 'system', null),
      );
    });

    test('a chat resolution with no channel type is refused', () {
      expect(
        () => gateReviewResolver(
          const WorkflowApprovalResolver(source: WorkflowApprovalSource.button, kind: ReviewResolverKind.admin),
        ),
        throwsArgumentError,
      );
    });
  });

  group('WorkflowGateFeedback.commit', () {
    late RecordingReviewFeedbackRepository repository;
    late WorkflowGateFeedback writer;
    final row = _row(ReviewFeedbackResolution.approved);

    setUp(() {
      repository = RecordingReviewFeedbackRepository();
      writer = WorkflowGateFeedback(repository, const InMemoryExecutionRepositoryTransactor());
    });

    test('appends the row once the update succeeds', () async {
      expect(await writer.commit(row, () async => true), isTrue);
      expect(repository.appended, [row]);
    });

    test('appends nothing when the update loses to a concurrent writer', () async {
      expect(await writer.commit(row, () async => false), isFalse);
      expect(repository.appended, isEmpty);
    });

    test('rethrows an append that fails', () async {
      repository.failAppends = true;
      await expectLater(writer.commit(row, () async => true), throwsException);
    });
  });
}
