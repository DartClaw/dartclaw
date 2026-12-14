import 'package:dartclaw_core/dartclaw_core.dart'
    show FileExecutionStore, ReviewResolver, ReviewResolverKind, RunOrigin;

import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        FileWorkflowRunRepository,
        WorkflowApprovalRequestedEvent,
        WorkflowApprovalResolver,
        WorkflowApprovalSource,
        WorkflowPersistencePorts,
        WorkflowRun,
        WorkflowService,
        TaskStatus,
        workflowFollowUp;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '_support/workflow_builtin_implement_prd_checks.dart';
import 'workflow_builtin_test_support.dart';

const _web = WorkflowApprovalResolver(
  source: WorkflowApprovalSource.web,
  identity: ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web'),
);

void main() {
  final driver = BuiltInWorkflowDriver();
  setUpAll(driver.setUpAll);
  setUp(driver.setUp);
  tearDown(driver.tearDown);

  implementPrdCheckGateTests(driver);

  test('implement-prd integration runs per-story foreach pipeline after merged plan step', () async {
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-prd.yaml',
      variables: {'FEATURE': 'Ship validate step', 'PROJECT': 'demo-project', 'BRANCH': 'main', 'MAX_PARALLEL': '1'},
      responseForStep: (queued) async {
        return switch (queued.stepKey) {
          'discover-plan-state' => StubResponse(
            outputs: ({
              'framework': 'dart',
              'project_root': '/repo/demo',
              'document_locations': {'product': 'PRODUCT.md'},
              'state_protocol': {'state_file': 'docs/STATE.md'},
              'marker': 'PLAN_DISCOVER_MARKER',
            }),
          ),
          'prd' => StubResponse(
            outputs: {'prd': 'docs/specs/test/prd.md', 'prd_source': 'synthesized', 'prd_confidence': 9},
          ),
          // The merged plan step now emits stories + story_specs in one pass.
          'plan' => StubResponse(
            outputs: {
              'plan': 'docs/specs/test/plan.md',
              'plan_source': 'synthesized',
              'stories': {
                'items': [
                  {
                    'id': 'S01',
                    'title': 'Story One',
                    'description': 'First integration story',
                    'acceptance_criteria': ['first passes'],
                    'type': 'coding',
                    'dependencies': <String>[],
                    'key_files': ['lib/a.dart'],
                    'effort': 'small',
                  },
                  {
                    'id': 'S02',
                    'title': 'Story Two',
                    'description': 'Second integration story',
                    'acceptance_criteria': ['second passes'],
                    'type': 'coding',
                    'dependencies': ['S01'],
                    'key_files': ['lib/b.dart'],
                    'effort': 'small',
                  },
                ],
              },
              'story_specs': {
                'items': [
                  {
                    'id': 'S01',
                    'title': 'Story One',
                    'dependencies': <String>[],
                    'spec_path': 'docs/specs/test/fis/s01-story-one.md',
                  },
                  {
                    'id': 'S02',
                    'title': 'Story Two',
                    'dependencies': ['S01'],
                    'spec_path': 'docs/specs/test/fis/s02-story-two.md',
                  },
                ],
              },
            },
          ),
          _ => implementPrdCommonStub(
            queued,
            storyResult: 'STORY_RESULT_${queued.mapIndex == 0 ? 'ALPHA' : 'BETA'}',
            branch: queued.mapIndex == 0 ? 'story-alpha' : 'story-beta',
            worktreePath: '${driver.tempDir.path}/worktrees/${queued.mapIndex == 0 ? 'alpha' : 'beta'}',
            remediationSummary: 'No batch remediation needed',
            diffSummary: 'batch clean',
          ),
        };
      },
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    // PRD is discovered input; merged plan emits stories + story_specs once; foreach runs per story.
    expect(trace.count('prd'), 0);
    expect(trace.count('plan'), 1);
    // The PRD path is passed through to the plan step unchanged.
    expect(trace.descriptionsByStep['plan']!.single, contains('docs/specs/test/prd.md'));
    expect(trace.count('implement'), 2);
    expect(trace.count('quick-review'), 0, reason: 'quick-review is replaced by the per-story review + nested loop');
    expect(trace.count('simplify-code'), 0, reason: 'per-story review follows implementation directly');
    expect(trace.count('review-story'), 2);
    expect(trace.count('plan-review'), 1);

    // Per-story results are aggregated in story_results from the foreach controller outputs.
    final storyResults = trace.context['story_results'] as List<dynamic>;
    expect(storyResults, hasLength(2));
    final r0 = storyResults[0] as Map<String, dynamic>;
    final r1 = storyResults[1] as Map<String, dynamic>;
    expect((r0['implement'] as Map<String, dynamic>)['story_result'], 'STORY_RESULT_ALPHA');
    expect((r1['implement'] as Map<String, dynamic>)['story_result'], 'STORY_RESULT_BETA');
  });

  test('implement-prd runs serial stories in the shared workflow worktree, never inline', () async {
    const story = {
      'id': 'S01',
      'title': 'Story One',
      'dependencies': <String>[],
      'spec_path': 'docs/specs/test/fis/s01-story-one.md',
    };
    final storyWorktreeModes = <String?>[];
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-prd.yaml',
      variables: {
        'FEATURE': 'docs/specs/test/prd.md',
        'PROJECT': 'demo-project',
        'BRANCH': 'main',
        'MAX_PARALLEL': '1',
      },
      responseForStep: (queued) async {
        if (queued.stepKey == 'implement') {
          final git = jsonDecode(queued.task.workflowStepExecution!.gitJson!) as Map<String, dynamic>;
          storyWorktreeModes.add(git['worktree'] as String?);
        }
        return switch (queued.stepKey) {
          'discover-plan-state' => const StubResponse(
            outputs: {
              'framework': 'none',
              'project_root': '/repo/demo',
              'document_locations': {'product': null},
              'state_protocol': {'state_file': null},
              'prd': 'docs/specs/test/prd.md',
              'plan': '',
              'story_specs': {'items': <Map<String, Object?>>[]},
            },
          ),
          'plan' => const StubResponse(
            outputs: {
              'plan': 'docs/specs/test/plan.md',
              'story_specs': {
                'items': [story],
              },
            },
          ),
          _ => implementPrdCommonStub(queued),
        };
      },
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(storyWorktreeModes, ['shared']);
  });

  group('plan review gate', () {
    setUp(() async {
      // The service and turn stubs update separate fields on the same run.
      final store = await FileExecutionStore.open(p.join(driver.tempDir.path, 'execution.json'));
      final previousRepository = driver.harness.repository;
      driver.harness.repository = FileWorkflowRunRepository(store);
      addTearDown(() async {
        driver.harness.repository = previousRepository;
        await store.close();
      });
    });

    const planPath = 'docs/specs/test/plan.md';
    const story = {
      'id': 'S01',
      'title': 'Story One',
      'dependencies': <String>[],
      'spec_path': 'docs/specs/test/fis/s01-story-one.md',
    };

    Future<StubResponse> respond(QueuedStep queued, {required bool planOnDisk}) async => switch (queued.stepKey) {
      'discover-plan-state' => StubResponse(
        outputs: {
          'framework': 'none',
          'project_root': '/repo/demo',
          'document_locations': {'product': null},
          'state_protocol': {'state_file': null},
          'prd': 'docs/specs/test/prd.md',
          'plan': planOnDisk ? planPath : '',
          'story_specs': {
            'items': planOnDisk ? [story] : <Map<String, Object?>>[],
          },
        },
      ),
      'plan' => StubResponse(
        outputs: {
          'plan': planPath,
          'story_specs': {
            'items': [story],
          },
        },
      ),
      _ => implementPrdCommonStub(queued),
    };

    const reviewVars = {
      'FEATURE': 'docs/specs/test/prd.md',
      'PROJECT': 'demo-project',
      'BRANCH': 'main',
      'MAX_PARALLEL': '1',
    };

    Future<void> waitForCompleted(String runId) async {
      for (var i = 0; i < 1000; i++) {
        if ((await driver.harness.repository.getById(runId))?.status == WorkflowRunStatus.completed) return;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      fail('Run $runId did not complete');
    }

    Future<void> waitFor(bool Function() done, String what) async {
      for (var i = 0; i < 500 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final runs = await driver.harness.repository.list();
      expect(
        done(),
        isTrue,
        reason: '$what; runs: ${runs.map((r) => '${r.id} ${r.status.name} ${r.errorMessage}').toList()}',
      );
    }

    WorkflowService serviceOverDriver() {
      final h = driver.harness;
      return WorkflowService(
        repository: h.repository,
        taskService: h.taskService,
        messageService: h.messageService,
        persistencePorts: WorkflowPersistencePorts(
          taskRepository: h.taskRepository,
          agentExecutionRepository: h.agentExecutionRepository,
          workflowStepExecutionRepository: h.workflowStepExecutionRepository,
          executionRepositoryTransactor: h.executionRepositoryTransactor,
        ),
        eventBus: h.eventBus,
        kvService: h.kvService,
        dataDir: driver.tempDir.path,
        turnAdapter: driver.defaultTurnAdapter(),
      );
    }

    Future<
      ({
        WorkflowService service,
        BuiltInStubSession stubs,
        WorkflowRun run,
        List<WorkflowApprovalRequestedEvent> requested,
      })
    >
    startWithReview({required bool planOnDisk, String planReview = 'true'}) async {
      final definition = await driver.loadBuiltIn('implement-prd.yaml');
      driver.ensureProject('demo-project');
      final variables = {...reviewVars, 'PLAN_REVIEW': planReview};
      final stubs = driver.attachStubs(
        definition: definition,
        variables: variables,
        responseForStep: (queued) => respond(queued, planOnDisk: planOnDisk),
      );
      addTearDown(stubs.cancel);
      final service = serviceOverDriver();
      addTearDown(service.dispose);
      final requested = <WorkflowApprovalRequestedEvent>[];
      final sub = driver.harness.eventBus.on<WorkflowApprovalRequestedEvent>().listen(requested.add);
      addTearDown(sub.cancel);
      final run = await service.start(definition, variables, origin: RunOrigin.unknown);
      return (service: service, stubs: stubs, run: run, requested: requested);
    }

    test('without PLAN_REVIEW the gate is one skipped step and the run is unchanged', () async {
      final trace = await driver.executeBuiltInWorkflow(
        workflowFileName: 'implement-prd.yaml',
        variables: reviewVars,
        responseForStep: (queued) => respond(queued, planOnDisk: false),
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.context['step.plan-approval.outcome'], 'skipped');
      expect(trace.queuedStepOrder.take(3), ['discover-plan-state', 'plan', 'implement']);
      expect(trace.descriptionsByStep['plan']!.single, isNot(contains('requested changes')));
    });

    test('PLAN_REVIEW=true pauses after plan with the plan path before any story runs', () async {
      final started = await startWithReview(planOnDisk: false);

      await waitFor(() => started.requested.isNotEmpty, 'the plan gate pauses the run');

      expect(started.requested.single.stepId, 'plan-approval');
      expect(started.requested.single.message, contains('docs/specs/test/plan.md'));
      expect(started.stubs.queuedStepOrder, ['discover-plan-state', 'plan']);
    });

    for (final planOnDisk in [false, true]) {
      test('request changes re-plans from the feedback then approve starts the stories '
          '(${planOnDisk ? 'plan discovered on disk' : 'plan written by the plan step'})', () async {
        final started = await startWithReview(planOnDisk: planOnDisk);
        await waitFor(() => started.requested.length == 1, 'first pause');
        expect(started.stubs.count('plan'), planOnDisk ? 0 : 1, reason: 'a discovered plan skips the plan step');

        await started.service.requestChanges(started.run.id, feedback: 'split story 3', resolver: _web);
        await waitFor(() => started.requested.length == 2, 'the gate returns after the re-plan');

        final plans = started.stubs.descriptionsByStep['plan']!;
        expect(plans.last, contains('split story 3'), reason: 'the plan step re-runs with the feedback');
        expect(started.stubs.count('discover-plan-state'), 1, reason: 'discovery does not re-run');
        expect(started.stubs.count('implement'), 0, reason: 'no story runs before approval');

        await started.service.resume(started.run.id);
        await waitForCompleted(started.run.id);
        expect(started.stubs.count('implement'), 1, reason: 'approve starts story-pipeline');
        expect(started.stubs.count('plan'), planOnDisk ? 1 : 2);
      });
    }

    test('reject at the plan gate cancels the run before any story runs', () async {
      final started = await startWithReview(planOnDisk: false);
      await waitFor(() => started.requested.length == 1, 'first pause');

      await started.service.cancel(started.run.id, feedback: 'wrong plan');

      final stored = (await driver.harness.repository.getById(started.run.id))!;
      expect(stored.status, WorkflowRunStatus.cancelled);
      expect(started.stubs.count('implement'), 0);
    });

    test('under the auto approvals policy the gate approves itself and never requests changes', () async {
      final definition = await driver.loadBuiltIn('implement-prd.yaml');
      driver.ensureProject('demo-project');
      final variables = {...reviewVars, 'PLAN_REVIEW': 'true'};
      final stubs = driver.attachStubs(
        definition: definition,
        variables: variables,
        responseForStep: (queued) => respond(queued, planOnDisk: false),
      );
      addTearDown(stubs.cancel);
      final service = serviceOverDriver();
      addTearDown(service.dispose);

      final run = await service.start(
        definition,
        variables,
        origin: RunOrigin.unknown,
        approvals: WorkflowApprovalPolicy.auto,
      );
      await waitForCompleted(run.id);

      final stored = (await driver.harness.repository.getById(run.id))!;
      final data = stored.contextJson['data'] as Map<String, dynamic>;
      expect(data['plan-approval.approval.status'], 'approved');
      expect(data.containsKey('plan-approval.approval.revision'), isFalse, reason: 'no revision is recorded');
      expect(stored.contextJson.containsKey('_approval.interaction'), isFalse, reason: 'no interaction is issued');
    });
  });

  test('implement-prd integration binds project-aware steps to the workflow PROJECT', () async {
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-prd.yaml',
      variables: {
        'FEATURE': 'Project binding check for plan workflow',
        'PROJECT': 'demo-project',
        'BRANCH': 'main',
        'MAX_PARALLEL': '1',
      },
      responseForStep: (queued) async {
        return switch (queued.stepKey) {
          'discover-plan-state' => StubResponse(
            outputs: ({
              'framework': 'dart',
              'project_root': '/repo/demo-project',
              'document_locations': {'product': 'PRODUCT.md'},
              'state_protocol': {'state_file': 'docs/STATE.md'},
            }),
          ),
          'prd' => StubResponse(
            outputs: {'prd': 'docs/specs/project-bound/prd.md', 'prd_source': 'synthesized', 'prd_confidence': 9},
          ),
          'plan' => StubResponse(
            outputs: {
              'plan': 'docs/specs/project-bound/plan.md',
              'plan_source': 'synthesized',
              'stories': {
                'items': [
                  {
                    'id': 'S01',
                    'title': 'Project Bound Story',
                    'description': 'Verify project propagation',
                    'acceptance_criteria': ['all coding steps use the workflow project'],
                    'type': 'coding',
                    'dependencies': <String>[],
                    'key_files': ['lib/a.dart'],
                    'effort': 'small',
                  },
                ],
              },
              'story_specs': {
                'items': [
                  {
                    'id': 'S01',
                    'title': 'Project Bound Story',
                    'dependencies': <String>[],
                    'spec_path': 'docs/specs/project-bound/fis/s01-project-bound-story.md',
                  },
                ],
              },
            },
          ),
          _ => implementPrdCommonStub(
            queued,
            storyResult: 'PROJECT_BOUND_RESULT',
            branch: 'project-bound-story',
            worktreePath: '${driver.tempDir.path}/worktrees/project-bound-story',
          ),
        };
      },
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.tasksForStep('discover-plan-state').single.projectId, 'demo-project');
    expect(trace.tasksForStep('plan').single.projectId, 'demo-project');
    expect(trace.tasksForStep('plan').single.configJson.containsKey('_continueSessionId'), isFalse);
    expect(trace.tasksForStep('plan').single.configJson.containsKey('_continueProviderSessionId'), isFalse);
    expect(trace.tasksForStep('implement').single.projectId, 'demo-project');
    expect(trace.tasksForStep('plan-review').single.projectId, 'demo-project');
    expect(trace.tasksForStep('plan-review').single.configJson['needsWorktree'], isTrue);
    expect(trace.tasksForStep('update-state'), isEmpty);
  });

  test(
    'implement-prd marks per-story analysis steps as worktree-bound when map parallelism resolves to per-map-item',
    () async {
      final trace = await driver.executeBuiltInWorkflow(
        workflowFileName: 'implement-prd.yaml',
        variables: {
          'FEATURE': 'Per-map-item worktree flag check',
          'PROJECT': 'demo-project',
          'BRANCH': 'main',
          'MAX_PARALLEL': '2',
        },
        responseForStep: (queued) async {
          return switch (queued.stepKey) {
            'discover-plan-state' => StubResponse(
              outputs: ({
                'framework': 'none',
                'project_root': '/repo/demo-project',
                'document_locations': {'product': null},
                'state_protocol': {'type': 'none'},
              }),
            ),
            'prd' => StubResponse(
              outputs: {'prd': 'docs/specs/demo/prd.md', 'prd_source': 'synthesized', 'prd_confidence': 9},
            ),
            'plan' => StubResponse(
              outputs: {
                'plan': 'docs/specs/demo/plan.md',
                'plan_source': 'synthesized',
                'story_specs': {
                  'items': [
                    {
                      'id': 'S01',
                      'title': 'Story One',
                      'spec_path': 'docs/specs/demo/fis/s01-story-one.md',
                      'dependencies': <String>[],
                    },
                    {
                      'id': 'S02',
                      'title': 'Story Two',
                      'spec_path': 'docs/specs/demo/fis/s02-story-two.md',
                      'dependencies': <String>[],
                    },
                  ],
                },
              },
            ),
            _ => implementPrdCommonStub(
              queued,
              branch: 'story-branch-${queued.mapIndex}',
              worktreePath: '${driver.tempDir.path}/worktrees/story-${queued.mapIndex}',
            ),
          };
        },
      );

      final reviewStories = trace.tasksForStep('review-story');
      expect(reviewStories, hasLength(2));
      for (final reviewStory in reviewStories) {
        expect(reviewStory.configJson['needsWorktree'], isTrue);
      }
    },
  );

  test('implement-prd discovery prompt excludes authored feature text', () async {
    const feature = 'FEATURE_SHOULD_NOT_APPEAR_IN_DISCOVERY_PROMPT';
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-prd.yaml',
      variables: {
        'FEATURE': feature,
        'PROJECT': 'demo-project',
        'BRANCH': 'feature/discovery-baseline',
        'MAX_PARALLEL': '1',
      },
      responseForStep: (queued) async {
        return switch (queued.stepKey) {
          'discover-plan-state' => StubResponse(
            outputs: {
              'prd': 'docs/specs/test/prd.md',
              'plan': '',
              'story_specs': {'items': <Map<String, dynamic>>[]},
            },
          ),
          'prd' => StubResponse(outputs: {'prd': '# PRD\n\nDISCOVERY_SCOPE_PRD'}),
          'plan' => StubResponse(
            outputs: {
              'stories': {
                'items': [
                  {
                    'id': 'S01',
                    'title': 'Minimal Story',
                    'description': 'Verify discover prompt scope',
                    'acceptance_criteria': ['discover prompt stays narrow'],
                    'type': 'coding',
                    'dependencies': <String>[],
                    'key_files': ['README.md'],
                    'effort': 'small',
                  },
                ],
              },
              'story_specs': {
                'items': [
                  {
                    'id': 'S01',
                    'title': 'Minimal Story',
                    'dependencies': <String>[],
                    'spec_path': 'docs/specs/discovery/fis/s01-minimal-story.md',
                  },
                ],
              },
            },
          ),
          _ => implementPrdCommonStub(queued, storyResult: 'STORY_RESULT'),
        };
      },
    );

    // discover-plan-state receives FEATURE via workflowVariables so it can
    // fast-path when the input resolves to a pre-authored PRD/plan file.
    final discover = trace.tasksForStep('discover-plan-state').single.description;
    expect(discover, contains("Use the 'dartclaw-discover-andthen-plan' skill."));
    expect(discover, contains(feature));
    expect(discover, isNot(contains('feature/discovery-baseline')));
  });

  test('implement-prd threads authored feature only into discovery', () async {
    const feature = 'Create exactly two thin note stories from this request.';
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-prd.yaml',
      variables: {'FEATURE': feature, 'PROJECT': 'demo-project', 'BRANCH': 'main', 'MAX_PARALLEL': '1'},
      responseForStep: (queued) async {
        return switch (queued.stepKey) {
          'discover-plan-state' => StubResponse(
            outputs: ({
              'framework': 'none',
              'project_root': '/repo/demo-project',
              'document_locations': {'product': null},
              'state_protocol': {'type': 'none'},
            }),
          ),
          'prd' => StubResponse(
            outputs: {'prd': 'docs/specs/demo/prd.md', 'prd_source': 'synthesized', 'prd_confidence': 8},
          ),
          'plan' => StubResponse(
            outputs: {
              'plan': 'docs/specs/demo/plan.md',
              'plan_source': 'synthesized',
              'story_specs': {
                'items': [
                  {
                    'id': 'S01',
                    'title': 'Thin Story',
                    'spec_path': 'docs/specs/demo/fis/s01-thin-story.md',
                    'dependencies': <String>[],
                  },
                ],
              },
            },
          ),
          _ => implementPrdCommonStub(queued, storyResult: 'Implemented the thin story.'),
        };
      },
    );

    final discover = trace.tasksForStep('discover-plan-state').single.description;
    final plan = trace.tasksForStep('plan').single.description;

    // Discovery opts in to FEATURE as a path/context hint. The plan step
    // and all downstream steps must not receive the raw feature string.
    expect(discover, contains(feature));
    expect(plan, isNot(contains(feature)));
    expect(plan, isNot(contains('<FEATURE>')));
  });

  test('implement-prd normalizes relative story spec paths against the emitted plan path', () async {
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-prd.yaml',
      variables: {
        'FEATURE': 'Normalize story spec paths',
        'PROJECT': 'demo-project',
        'BRANCH': 'main',
        'MAX_PARALLEL': '1',
      },
      responseForStep: (queued) async {
        return switch (queued.stepKey) {
          'discover-plan-state' => StubResponse(
            outputs: ({
              'framework': 'none',
              'project_root': '/repo/demo-project',
              'document_locations': {'product': null},
              'state_protocol': {'type': 'none'},
            }),
          ),
          'prd' => StubResponse(
            outputs: {'prd': 'docs/specs/demo/prd.md', 'prd_source': 'synthesized', 'prd_confidence': 9},
          ),
          'plan' => StubResponse(
            outputs: {
              'plan': 'docs/specs/demo/plan.md',
              'plan_source': 'synthesized',
              'story_specs': {
                'items': [
                  {'id': 'S01', 'title': 'Story One', 'spec_path': 'fis/s01-story-one.md', 'dependencies': <String>[]},
                ],
              },
            },
          ),
          _ => implementPrdCommonStub(queued),
        };
      },
    );

    final implementPrompt = trace.tasksForStep('implement').single.description;
    expect(implementPrompt, contains('docs/specs/demo/fis/s01-story-one.md'));
    expect(implementPrompt, isNot(contains('(story 1 of 1):')));
    expectReviewOutputDir(trace.tasksForStep('plan-review').single);
  });

  test(
    'implement-prd integration enters remediation when plan-review finds issues and exits after re-validation',
    () async {
      final trace = await driver.executeBuiltInWorkflow(
        workflowFileName: 'implement-prd.yaml',
        variables: {
          'FEATURE': 'Loop until findings are cleared',
          'PROJECT': 'demo-project',
          'BRANCH': 'main',
          'MAX_PARALLEL': '1',
        },
        responseForStep: (queued) async {
          return switch (queued.stepKey) {
            'discover-plan-state' => StubResponse(
              outputs: ({
                'framework': 'dart',
                'project_root': '/repo/demo',
                'document_locations': {'product': 'PRODUCT.md'},
                'state_protocol': {'state_file': 'docs/STATE.md'},
                'marker': 'PLAN_DISCOVER_LOOP',
              }),
            ),
            'prd' => StubResponse(
              outputs: {'prd': 'docs/specs/loop/prd.md', 'prd_source': 'synthesized', 'prd_confidence': 9},
            ),
            'plan' => StubResponse(
              outputs: {
                'plan': 'docs/specs/loop/plan.md',
                'plan_source': 'synthesized',
                'stories': {
                  'items': [
                    {
                      'id': 'S01',
                      'title': 'Loop Story Alpha',
                      'description': 'First story for remediation loop',
                      'acceptance_criteria': ['alpha passes'],
                      'type': 'coding',
                      'dependencies': <String>[],
                      'key_files': ['lib/a.dart'],
                      'effort': 'small',
                    },
                    {
                      'id': 'S02',
                      'title': 'Loop Story Beta',
                      'description': 'Second story for remediation loop',
                      'acceptance_criteria': ['beta passes'],
                      'type': 'coding',
                      'dependencies': ['S01'],
                      'key_files': ['lib/b.dart'],
                      'effort': 'small',
                    },
                  ],
                },
                'story_specs': {
                  'items': [
                    {
                      'id': 'S01',
                      'title': 'Loop Story Alpha',
                      'dependencies': <String>[],
                      'spec_path': 'docs/specs/loop/fis/s01-loop-alpha.md',
                    },
                    {
                      'id': 'S02',
                      'title': 'Loop Story Beta',
                      'dependencies': ['S01'],
                      'spec_path': 'docs/specs/loop/fis/s02-loop-beta.md',
                    },
                  ],
                },
              },
            ),
            'implement' => StubResponse(
              outputs: {'story_result': 'LOOP_RESULT_${queued.mapIndex == 0 ? 'ALPHA' : 'BETA'}'},
              worktreeJson: {
                'branch': queued.mapIndex == 0 ? 'loop-alpha' : 'loop-beta',
                'path': '${driver.tempDir.path}/worktrees/${queued.mapIndex == 0 ? 'loop-alpha' : 'loop-beta'}',
                'createdAt': DateTime.now().toIso8601String(),
              },
            ),
            // Per-story review reports clean so the story-remediation loop's
            // entry gate skips it; the plan-level loop is what this test drives.
            'review-story' ||
            're-review-story' => StubResponse(outputs: {'findings_count': 0, 'gating_findings_count': 0}),
            'remediate-story' => StubResponse(outputs: {'remediation_summary': 'none'}),
            'plan-review' => StubResponse(
              outputs: {
                ...reviewReportContext(
                  queued.stepKey,
                  stepArtifactsDir: stepArtifactsDirForTask(queued.task),
                  findingsCount: 2,
                ),
                'implementation_summary': 'Batch needs remediation',
                'remediation_plan': 'Fix the lingering review findings',
                'needs_remediation': true,
              },
            ),
            'remediate' => StubResponse(
              outputs: {'remediation_summary': 'Remediated batch findings', 'diff_summary': 'REMEDIATED_DIFF'},
            ),
            're-review' => StubResponse(
              outputs: {
                'remediation_plan': 'No further remediation needed',
                'findings_count': 0,
                'plan-review.findings_count': 0,
                'gating_findings_count': 0,
                'plan-review.gating_findings_count': 0,
              },
            ),
            'architecture-review' || 're-architecture-review' => implementPrdCommonStub(queued),
            'update-state' => StubResponse(outputs: {'state_update_summary': 'updated after remediation'}),
            'ship' => shipStub(queued),
            _ => throw StateError('Unexpected step: ${queued.stepKey}'),
          };
        },
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed);
      expect(trace.count('remediate'), 1);
      expect(trace.count('re-review'), 1);
      expect(trace.count('remediate-architecture'), 0, reason: 'the architecture review found nothing to fix');
      expect(trace.count('re-architecture-review'), 1);
    },
  );

  test('S03: story reviews and the plan review merge into one follow-up draft', () async {
    Map<String, Object?> verdict(String severity, String where) => {
      'pass': true,
      'findings_count': 1,
      'findings': [
        {'severity': severity, 'location': where, 'description': 'problem at $where'},
      ],
      'summary': 's',
    };

    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-prd.yaml',
      variables: {'FEATURE': 'Follow-ups', 'PROJECT': 'demo-project', 'BRANCH': 'main', 'MAX_PARALLEL': '1'},
      responseForStep: (queued) async {
        return switch (queued.stepKey) {
          'discover-plan-state' => StubResponse(
            outputs: {
              'framework': 'none',
              'project_root': '/repo/demo-project',
              'document_locations': {'product': null},
              'state_protocol': {'type': 'none'},
            },
          ),
          'prd' => StubResponse(
            outputs: {'prd': 'docs/specs/demo/prd.md', 'prd_source': 'synthesized', 'prd_confidence': 9},
          ),
          'plan' => StubResponse(
            outputs: {
              'plan': 'docs/specs/demo/plan.md',
              'plan_source': 'synthesized',
              'story_specs': {
                'items': [
                  {
                    'id': 'S01',
                    'title': 'Story One',
                    'spec_path': 'docs/specs/demo/fis/s01-story-one.md',
                    'dependencies': <String>[],
                  },
                  {
                    'id': 'S02',
                    'title': 'Story Two',
                    'spec_path': 'docs/specs/demo/fis/s02-story-two.md',
                    'dependencies': <String>[],
                  },
                ],
              },
            },
          ),
          // Story 1 reviews clean of gating findings; story 2 needs its remediation loop, whose verdicts stay inside the iteration.
          'review-story' => StubResponse(
            outputs: {
              ...reviewReportContext(
                queued.stepKey,
                stepArtifactsDir: stepArtifactsDirForTask(queued.task),
                findingsCount: 1,
                gatingFindingsCount: queued.mapIndex == 0 ? 0 : 1,
              ),
              'verdict': queued.mapIndex == 0 ? verdict('low', 'story1.dart:1') : verdict('high', 'story2.dart:1'),
            },
          ),
          'plan-review' => StubResponse(
            outputs: {
              ...reviewReportContext(
                queued.stepKey,
                stepArtifactsDir: stepArtifactsDirForTask(queued.task),
                findingsCount: 1,
                gatingFindingsCount: 0,
              ),
              'plan-review.verdict': verdict('medium', 'plan.dart:9'),
            },
          ),
          _ => implementPrdCommonStub(
            queued,
            branch: 'story-branch-${queued.mapIndex}',
            worktreePath: '${driver.tempDir.path}/worktrees/story-${queued.mapIndex}',
          ),
        };
      },
    );

    final run = trace.finalRun!;
    expect(run.status, WorkflowRunStatus.completed, reason: run.errorMessage);
    expect(trace.count('remediate-story'), 1);
    final draft = (await driver.harness.taskService.list(status: TaskStatus.draft)).single;
    expect(draft.description, contains('story1.dart:1'));
    expect(draft.description, contains('plan.dart:9'));
    expect(draft.description, isNot(contains('story2.dart')));
    expect(workflowFollowUp(run), (taskId: draft.id, count: 2));
  });

  group('a failed story stops implement-prd before plan-level review', () {
    // S01 reports failed; S02 never depends on it.
    Future<ExecutionTrace> runWithFailedFirstStory({required bool withDependentOfFailed, required int maxParallel}) =>
        driver.executeBuiltInWorkflow(
          workflowFileName: 'implement-prd.yaml',
          variables: {
            'FEATURE': 'Failed story check',
            'PROJECT': 'demo-project',
            'BRANCH': 'main',
            'MAX_PARALLEL': '$maxParallel',
          },
          responseForStep: (queued) async {
            return switch (queued.stepKey) {
              'discover-plan-state' => StubResponse(
                outputs: {'prd': 'docs/specs/demo/prd.md', 'plan': '', 'technical_research': ''},
              ),
              'plan' => StubResponse(
                outputs: {
                  'plan': 'docs/specs/demo/plan.md',
                  'story_specs': {
                    'items': [
                      {'id': 'S01', 'title': 'One', 'spec_path': 'docs/specs/demo/s01.md', 'dependencies': <String>[]},
                      {'id': 'S02', 'title': 'Two', 'spec_path': 'docs/specs/demo/s02.md', 'dependencies': <String>[]},
                      if (withDependentOfFailed)
                        {
                          'id': 'S03',
                          'title': 'Three',
                          'spec_path': 'docs/specs/demo/s03.md',
                          'dependencies': ['S01'],
                        },
                    ],
                  },
                },
              ),
              'implement' when queued.mapIndex == 0 => const StubResponse(
                outputs: {},
                outcome: 'failed',
                reason: 'S01 acceptance checks fail',
              ),
              _ => implementPrdCommonStub(
                queued,
                branch: 'story-${queued.mapIndex}',
                worktreePath: '${driver.tempDir.path}/worktrees/story-${queued.mapIndex}',
              ),
            };
          },
        );

    for (final withDependentOfFailed in [false, true]) {
      test(
        'a serial run starts no other story and fails (dependent of the failed story: $withDependentOfFailed)',
        () async {
          final trace = await runWithFailedFirstStory(withDependentOfFailed: withDependentOfFailed, maxParallel: 1);

          expect(trace.finalRun?.status, WorkflowRunStatus.failed);
          expect(trace.finalRun?.errorMessage, contains("Foreach step 'story-pipeline': 1 iteration(s) failed"));
          expect(trace.count('implement'), 1, reason: 'S02 must not start on the shared checkout S01 left');
          expect(trace.count('plan-review'), 0);
          expect(trace.count('remediate'), 0);
          expect(trace.count('ship'), 0);
        },
      );
    }

    test('a fan-out run with no dependent of the failed story runs the independent story, then fails', () async {
      final trace = await runWithFailedFirstStory(withDependentOfFailed: false, maxParallel: 2);

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains("Foreach step 'story-pipeline': 1 iteration(s) failed"));
      expect(trace.tasksForStep('review-story'), hasLength(1), reason: 'S02 runs its full pipeline');
      expect(trace.count('plan-review'), 0);
      expect(trace.count('remediate'), 0);
      expect(trace.count('ship'), 0);
    });

    test('a fan-out run holds for approval on a story waiting on the failed one', () async {
      final trace = await runWithFailedFirstStory(withDependentOfFailed: true, maxParallel: 2);

      expect(trace.finalRun?.status, WorkflowRunStatus.awaitingApproval);
      expect(trace.tasksForStep('review-story'), hasLength(1), reason: 'S02 runs, S03 never starts');
      expect(trace.count('plan-review'), 0);
      expect(trace.count('ship'), 0);
    });
  });

  // A6: discovery/reuse/resume fast-path matrix. Each row drives the shipped
  // implement-prd graph with a distinct discover-plan-state payload and
  // asserts the resulting prd/plan/implement/plan-review step counts (plus the
  // implement-prompt path where the original test did). One row per original
  // behavioral case; a failing row names its scenario.
  group('implement-prd discovery/reuse/resume matrix', () {
    for (final row in _discoveryMatrix) {
      test('implement-prd ${row.name}', () async {
        final trace = await driver.executeBuiltInWorkflow(
          workflowFileName: 'implement-prd.yaml',
          variables: {'FEATURE': row.feature, 'PROJECT': 'demo-project', 'BRANCH': 'main', 'MAX_PARALLEL': '1'},
          responseForStep: (queued) async {
            switch (queued.stepKey) {
              case 'discover-plan-state':
                return StubResponse(outputs: row.discover);
              case 'prd':
                return StubResponse(
                  outputs: {'prd': 'docs/specs/reused/prd.md', 'prd_source': 'synthesized', 'prd_confidence': 9},
                );
              case 'plan':
                return StubResponse(outputs: row.plan!);
              case 'plan-review':
                return StubResponse(
                  outputs: {
                    ...reviewReportContext(
                      queued.stepKey,
                      stepArtifactsDir: stepArtifactsDirForTask(queued.task),
                      findingsCount: row.planReviewFindings,
                    ),
                  },
                );
              default:
                return implementPrdCommonStub(
                  queued,
                  branch: 'matrix-story',
                  worktreePath: '${driver.tempDir.path}/worktrees/matrix-story',
                  remediationSummary: 'Fixed the reused-plan issue',
                  diffSummary: 'UPDATED_DIFF',
                );
            }
          },
        );

        expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: '${row.name}: run did not complete');
        expect(trace.count('prd'), row.expectPrd, reason: '${row.name}: prd count');
        expect(trace.count('plan'), row.expectPlan, reason: '${row.name}: plan count');
        expect(trace.count('implement'), row.expectImplement, reason: '${row.name}: implement count');
        expect(trace.count('plan-review'), row.expectPlanReview, reason: '${row.name}: plan-review count');
        if (row.expectQuickReview != null) {
          expect(trace.count('quick-review'), row.expectQuickReview, reason: '${row.name}: quick-review count');
        }
        if (row.expectRevisePrd != null) {
          expect(trace.count('revise-prd'), row.expectRevisePrd, reason: '${row.name}: revise-prd count');
        }
        if (row.expectRemediate != null) {
          expect(trace.count('remediate'), row.expectRemediate, reason: '${row.name}: remediate count');
        }
        if (row.expectReReview != null) {
          expect(trace.count('re-review'), row.expectReReview, reason: '${row.name}: re-review count');
        }
        if (row.planDescriptionContains != null) {
          expect(
            trace.descriptionsByStep['plan']!.single,
            contains(row.planDescriptionContains),
            reason: '${row.name}: plan description',
          );
        }
        if (row.implementPromptContains.isNotEmpty || row.implementPromptExcludes.isNotEmpty) {
          final implementPrompt = trace.tasksForStep('implement').single.description;
          for (final fragment in row.implementPromptContains) {
            expect(implementPrompt, contains(fragment), reason: '${row.name}: implement prompt contains $fragment');
          }
          for (final fragment in row.implementPromptExcludes) {
            expect(
              implementPrompt,
              isNot(contains(fragment)),
              reason: '${row.name}: implement prompt excludes $fragment',
            );
          }
        }
      });
    }
  });
}

class _DiscoveryRow {
  final String name;
  final String feature;
  final Map<String, Object?> discover;
  final Map<String, Object?>? plan;
  final int planReviewFindings;
  final int expectPrd;
  final int expectPlan;
  final int expectImplement;
  final int expectPlanReview;
  final int? expectQuickReview;
  final int? expectRevisePrd;
  final int? expectRemediate;
  final int? expectReReview;
  final String? planDescriptionContains;
  final List<String> implementPromptContains;
  final List<String> implementPromptExcludes;

  const new({
    required this.name,
    required this.feature,
    required this.discover,
    this.plan,
    this.planReviewFindings = 0,
    required this.expectPrd,
    required this.expectPlan,
    required this.expectImplement,
    required this.expectPlanReview,
    this.expectQuickReview,
    this.expectRevisePrd,
    this.expectRemediate,
    this.expectReReview,
    this.planDescriptionContains,
    this.implementPromptContains = const [],
    this.implementPromptExcludes = const [],
  });
}

final List<_DiscoveryRow> _discoveryMatrix = [
  // reuses-PRD: an active PRD is reused as the flat handoff for the plan step.
  _DiscoveryRow(
    name: 'reuses an active PRD as the flat handoff for the plan step',
    feature: 'Reuse an existing PRD only',
    discover: {
      'prd': 'docs/specs/reused/prd.md',
      'plan': '',
      'story_specs': {'items': <Map<String, dynamic>>[]},
    },
    plan: {
      'plan': 'docs/specs/reused/plan.md',
      'story_specs': {
        'items': [
          {
            'id': 'S01',
            'title': 'Planned Story',
            'spec_path': 'docs/specs/reused/fis/s01-planned-story.md',
            'dependencies': <String>[],
          },
        ],
      },
    },
    expectPrd: 0,
    expectPlan: 1,
    expectImplement: 1,
    expectPlanReview: 1,
    planDescriptionContains: 'docs/specs/reused/prd.md',
  ),
  // replans-empty-catalog: a markdown plan with an empty discovered story
  // catalog cannot prove every story is terminal, so the discovery skill emits
  // an empty `plan` (S01 final-payload contract) and the plan step re-runs.
  _DiscoveryRow(
    name: 'replans when an empty discovered story catalog is unproven',
    feature: 'Recover a reused plan without a discovered story catalog',
    discover: {
      'prd': 'docs/specs/reused/prd.md',
      // Unproven non-JSON plan: the skill blanks `plan` itself (no engine
      // normalization), so the entryGate fires on the empty value.
      'plan': '',
      'story_specs': {'items': <Map<String, dynamic>>[]},
    },
    plan: {
      'plan': 'docs/specs/reused/plan.md',
      'story_specs': {
        'items': [
          {
            'id': 'S01',
            'title': 'Recovered Story',
            'spec_path': 'docs/specs/reused/fis/s01-recovered-story.md',
            'dependencies': <String>[],
          },
        ],
      },
    },
    expectPrd: 0,
    expectPlan: 1,
    expectImplement: 1,
    expectPlanReview: 1,
  ),
  // resumes-all-closed: an empty discovered story catalog over a JSON plan
  // means all stories are closed; no plan/story work runs, only plan-review.
  _DiscoveryRow(
    name: 'resumes all-closed plans without replanning or story work',
    feature: 'Resume a completed plan',
    discover: {
      'prd': 'docs/specs/closed/prd.md',
      'plan': 'docs/specs/closed/plan.json',
      'story_specs': {'items': <Map<String, dynamic>>[]},
    },
    expectPrd: 0,
    expectPlan: 0,
    expectImplement: 0,
    expectPlanReview: 1,
    expectQuickReview: 0,
  ),
  // uses-PRD-when-only-plan: only an active plan path was discovered, but its
  // empty story catalog is unproven over a non-JSON plan, so the skill blanks
  // `plan` (S01 final-payload contract) and the markdown plan re-plans.
  _DiscoveryRow(
    name: 'uses the required PRD path when only an active plan path was discovered',
    feature: 'Recover a discovered plan path without an active PRD',
    discover: {
      'prd': 'docs/specs/test/prd.md',
      'plan': '',
      'story_specs': {'items': <Map<String, dynamic>>[]},
    },
    plan: {
      'plan': 'docs/specs/reused/plan.md',
      'story_specs': {
        'items': [
          {
            'id': 'S01',
            'title': 'Recovered Story',
            'spec_path': 'docs/specs/reused/fis/s01-recovered-story.md',
            'dependencies': <String>[],
          },
        ],
      },
    },
    expectPrd: 0,
    expectPlan: 1,
    expectImplement: 1,
    expectPlanReview: 1,
  ),
  // reuses-executable-plan: a reused plan with an active story catalog is
  // executed directly; the plan step does not re-run.
  _DiscoveryRow(
    name: 'reuses an executable plan with discovered PRD fallback',
    feature: 'Repair a missing PRD while reusing an executable plan',
    discover: {
      'prd': 'docs/specs/test/prd.md',
      'plan': 'docs/specs/reused/plan.md',
      'story_specs': {
        'items': [
          {
            'id': 'S01',
            'title': 'Existing Story',
            'spec_path': 'docs/specs/reused/fis/s01-existing-story.md',
            'dependencies': <String>[],
          },
        ],
      },
    },
    expectPrd: 0,
    expectPlan: 0,
    expectImplement: 1,
    expectPlanReview: 1,
  ),
  // normalizes-reused-paths: relative reused-plan story spec paths are resolved
  // against the discovered plan path before the implement prompt is rendered.
  _DiscoveryRow(
    name: 'normalizes reused-plan story spec paths against the discovered plan path',
    feature: 'Normalize reused-plan story spec paths',
    discover: {
      'prd': 'docs/specs/reused/prd.md',
      'plan': 'docs/specs/reused/plan.md',
      'story_specs': {
        'items': [
          {
            'id': 'S01',
            'title': 'Relative Story',
            'spec_path': 'fis/s01-relative-story.md',
            'dependencies': <String>[],
          },
        ],
      },
    },
    expectPrd: 0,
    expectPlan: 0,
    expectImplement: 1,
    expectPlanReview: 1,
    implementPromptContains: ['docs/specs/reused/fis/s01-relative-story.md'],
    implementPromptExcludes: ['(story 1 of 1):'],
  ),
  // resume-emits-open-only: on resume the discovery skill omits done/skipped
  // stories (S01 ownership), so the catalog it emits carries only the open
  // story. The engine maps over exactly the emitted catalog — it no longer
  // re-filters by status (ADR-041) — so the single open story flows into
  // implement.
  _DiscoveryRow(
    name: 'implements exactly the open story catalog discovery emits on resume',
    feature: 'Resume a partially completed plan',
    discover: {
      'prd': 'docs/specs/resume/prd.md',
      'plan': 'docs/specs/resume/plan.json',
      'story_specs': {
        'items': [
          {
            'id': 'S03',
            'title': 'Open Story',
            'spec_path': 'docs/specs/resume/fis/s03-open-story.md',
            'dependencies': <String>[],
            'status': 'pending',
          },
        ],
      },
    },
    expectPrd: 0,
    expectPlan: 0,
    expectImplement: 1,
    expectPlanReview: 1,
    implementPromptContains: ['docs/specs/resume/fis/s03-open-story.md'],
  ),
  // runs-plan-review-on-reused: a reused plan still runs the full plan-review
  // and enters remediation when review finds issues.
  _DiscoveryRow(
    name: 'still runs plan-review when the plan was reused from disk',
    feature: 'Execute a pre-authored plan',
    discover: {
      'prd': 'docs/specs/reused/prd.md',
      'plan': 'docs/specs/reused/plan.md',
      'story_specs': {
        'items': [
          {
            'id': 'S01',
            'title': 'Existing Story',
            'dependencies': <String>[],
            'spec_path': 'docs/specs/reused/fis/s01-existing-story.md',
          },
        ],
      },
    },
    planReviewFindings: 1,
    expectPrd: 0,
    expectPlan: 0,
    expectImplement: 1,
    expectPlanReview: 1,
    expectRevisePrd: 0,
    expectRemediate: 1,
    expectReReview: 1,
  ),
];
