@Tags(['component'])
library;

import 'package:dartclaw_core/dartclaw_core.dart' show RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowDefinition,
        WorkflowGitPublishResult,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowPublishStatus,
        WorkflowRun,
        WorkflowService,
        WorkflowStartResolution,
        WorkflowVariable,
        isInlineWorkflowRun;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart' show standardTurnAdapter;
import 'workflow_service_test_support.dart';

void main() {
  const variables = {
    'PROJECT': WorkflowVariable(required: false),
    'BRANCH': WorkflowVariable(required: false),
    'PUBLISH': WorkflowVariable(required: false, defaultValue: 'auto'),
  };
  const start = {'PROJECT': 'my-app', 'BRANCH': 'main', 'PUBLISH': 'true'};
  const publishing = WorkflowGitStrategy(publish: true, publishWhen: 'PUBLISH == true');

  late WorkflowServiceTestHarness harness;
  late WorkflowService workflowService;
  late List<String> published;
  setUp(() async {
    harness = WorkflowServiceTestHarness();
    await harness.setUp();
    published = [];
  });
  tearDown(() => harness.tearDown(currentService: workflowService));

  /// A service whose host answers that a run can end locally or not; without an answer it resolves no start.
  WorkflowService serviceWhereLocalEndingIs({bool? available}) => workflowService = harness.lifecycleOnlyService(
    turnAdapter: standardTurnAdapter(
      resolveStartContext: available == null
          ? null
          : (definition, variables, {projectId, allowDirtyLocalPath = false, required mayPublish}) async =>
                WorkflowStartResolution(projectId: variables['PROJECT'], localEndingAvailable: available),
      publishWorkflowBranch:
          ({
            required runId,
            required projectId,
            required branch,
            required pullRequestBase,
            required pushOnly,
            pullRequest,
          }) async {
            published.add(branch);
            return WorkflowGitPublishResult(
              status: WorkflowPublishStatus.success,
              branch: branch,
              remote: 'origin',
              prUrl: '',
            );
          },
    ),
  );

  WorkflowDefinition stepless(WorkflowGitStrategy? strategy) =>
      harness.makeDefinition(steps: const [], variables: variables, gitStrategy: strategy);

  Map<String, dynamic> dataOf(WorkflowRun run) => run.contextJson['data'] as Map<String, dynamic>;

  test('start(inline: true) records a local publish choice and its reason', () async {
    final service = serviceWhereLocalEndingIs(available: true);

    final run = await service.start(stepless(publishing), start, inline: true, origin: RunOrigin.unknown);

    const reason = 'an inline run has no branch to publish from';
    expect(
      dataOf(run),
      allOf(containsPair('publish.choice', 'local'), containsPair('publish.local_reason', reason)),
      reason: 'inline wins over a condition that chooses publish',
    );

    await harness.waitForRunStatus(run.id, WorkflowRunStatus.completed);
    expect(
      dataOf((await harness.repository.getById(run.id))!),
      allOf(
        containsPair('publish.choice', 'local'),
        containsPair('publish.local_reason', reason),
        containsPair('publish.status', 'local'),
        containsPair('publish.branch', 'main'),
      ),
    );
    expect(published, isEmpty);
  });

  test('start(inline: true) is refused where a local ending is unavailable', () async {
    final service = serviceWhereLocalEndingIs(available: false);

    await expectLater(
      service.start(stepless(publishing), start, inline: true, origin: RunOrigin.unknown),
      throwsA(
        isA<ArgumentError>().having(
          (error) => error.message,
          'message',
          allOf(contains('"my-app"'), contains('can only publish')),
        ),
      ),
    );
    expect(await harness.repository.list(), isEmpty);

    final unpublished = await service.start(stepless(null), start, inline: true, origin: RunOrigin.unknown);
    expect((await harness.repository.list()).map((run) => run.id), [
      unpublished.id,
    ], reason: 'a definition with publish off has no ending to refuse');
  });

  test('a definition that declares its own inline worktree still publishes', () async {
    final service = serviceWhereLocalEndingIs(available: true);
    const strategy = WorkflowGitStrategy(
      worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.inline),
      publish: true,
    );

    final run = await service.start(stepless(strategy), start, origin: RunOrigin.unknown);

    expect(isInlineWorkflowRun(run), isTrue);
    expect(dataOf(run), isNot(contains('publish.choice')));

    await harness.waitForRunStatus(run.id, WorkflowRunStatus.completed);
    expect(dataOf((await harness.repository.getById(run.id))!), containsPair('publish.choice', 'publish'));
    expect(published, ['main']);
  });

  test('isInlineWorkflowRun', () async {
    final service = serviceWhereLocalEndingIs(available: true);
    const authored = WorkflowGitStrategy(
      worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.shared),
      publish: true,
    );

    final inline = await service.start(stepless(authored), start, inline: true, origin: RunOrigin.unknown);
    final shared = await service.start(stepless(authored), start, origin: RunOrigin.unknown);
    final withoutStrategy = await service.start(stepless(null), start, origin: RunOrigin.unknown);

    expect(isInlineWorkflowRun((await harness.repository.getById(inline.id))!), isTrue);
    expect(isInlineWorkflowRun((await harness.repository.getById(shared.id))!), isFalse);
    expect(isInlineWorkflowRun((await harness.repository.getById(withoutStrategy.id))!), isFalse);
  });

  test("start records the host's local-ending statement", () async {
    Future<Map<String, dynamic>> startedWhere({
      required bool? available,
      WorkflowGitStrategy strategy = publishing,
    }) async {
      final service = serviceWhereLocalEndingIs(available: available);
      addTearDown(service.dispose);
      return dataOf(await service.start(stepless(strategy), start, origin: RunOrigin.unknown));
    }

    expect(await startedWhere(available: false), containsPair('publish.local_ending', 'unavailable'));
    expect(await startedWhere(available: true), containsPair('publish.local_ending', 'available'));
    expect(await startedWhere(available: null), containsPair('publish.local_ending', 'available'));
    expect(
      await startedWhere(available: false, strategy: const WorkflowGitStrategy(publish: false)),
      isNot(contains('publish.local_ending')),
    );
  });

  /// What a start with [values] tells its host about publishing, per answer to whether the run can end locally.
  Future<({bool localEnding, bool publishOnly})> mayPublish(
    String? when, {
    Map<String, String> values = const {},
    bool publish = true,
    bool inline = false,
  }) async {
    late ({bool localEnding, bool publishOnly}) told;
    final service = workflowService = harness.lifecycleOnlyService(
      turnAdapter: standardTurnAdapter(
        resolveStartContext:
            (definition, variables, {projectId, allowDirtyLocalPath = false, required mayPublish}) async {
              told = (
                localEnding: mayPublish(localEndingAvailable: true),
                publishOnly: mayPublish(localEndingAvailable: false),
              );
              return const WorkflowStartResolution();
            },
      ),
    );
    await service.start(
      stepless(WorkflowGitStrategy(publish: publish, publishWhen: when)),
      values,
      inline: inline,
      origin: RunOrigin.unknown,
    );
    return told;
  }

  const builtInWhen =
      'PUBLISH == true || PUBLISH == auto && run_scope == plan || '
      'PUBLISH == auto && publish.local_ending == unavailable';
  const never = (localEnding: false, publishOnly: false);
  const always = (localEnding: true, publishOnly: true);
  for (final (label, start, expected) in [
    ('publish is off', () => mayPublish(null, publish: false), never),
    ('no condition', () => mayPublish(null), always),
    ('an inline start', () => mayPublish(null, inline: true), never),
    ('PUBLISH=false', () => mayPublish(builtInWhen, values: {'PUBLISH': 'false'}), never),
    ('PUBLISH=true', () => mayPublish(builtInWhen, values: {'PUBLISH': 'true'}), always),
    ('PUBLISH=auto, which waits for a step', () => mayPublish(builtInWhen), always),
    (
      'a condition on the local ending alone',
      () => mayPublish('publish.local_ending == unavailable'),
      (localEnding: false, publishOnly: true),
    ),
    ('a blank BRANCH, which the host fills in', () => mayPublish('BRANCH == main', values: {'BRANCH': ''}), always),
    ('a named BRANCH', () => mayPublish('BRANCH == main', values: {'BRANCH': 'topic'}), never),
  ]) {
    test('a start tells its host whether the run may publish: $label', () async {
      expect(await start(), expected);
    });
  }
}
