import 'dart:async' show Completer, StreamSubscription, TimeoutException, Timer, unawaited;
import 'dart:collection' show Queue;
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';

import 'workflow_definition.dart';
import 'workflow_run.dart';
import 'workflow_run_repository.dart' show WorkflowRunRepository, WorkflowRunOwnershipLost, WorkflowRunOwnership;

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'approval_step_runner.dart' as approval_step_runner;
import 'aggregate_step_runner.dart' as aggregate_step_runner;
import 'bash_step_runner.dart' as bash_step_runner;
import 'context_extractor.dart';
import 'dependency_graph.dart';
import 'execution_envelope_schema.dart';
import 'follow_up_draft.dart';
import 'gate_evaluator.dart';
import 'improvement_proposals.dart';
import 'map_context.dart';
import 'map_step_context.dart';
import 'missing_artifact_failure.dart';
import 'workflow_cleanup_policy.dart';
import 'skill_prompt_builder.dart';
import '../skills/provider_auth_preflight.dart';
import 'skill_introspector.dart';
import 'step_config_policy.dart' as step_config_policy;
import 'step_config_resolver.dart';
import 'step_retry_policy.dart';
import 'step_outcome_normalizer.dart' as step_outcome_normalizer;
import 'built_in_workflow_workspace.dart';
import 'workflow_context.dart';
import 'workflow_output_contract.dart';
import 'workflow_publish_choice.dart';
import 'workflow_execution_surface_hold.dart';
import 'workflow_context_persistence.dart';
import 'workflow_approval_interaction.dart' show workflowApprovalInteractionContextKey, workflowRevisionContextKey;
import 'workflow_approval_policy.dart';
import 'workflow_failure.dart';
import 'workflow_artifact_committer.dart' as workflow_artifact_committer;
import 'workflow_budget_monitor.dart' as workflow_budget_monitor;
import 'workflow_git_lifecycle.dart' as workflow_git_lifecycle;
import 'workflow_git_port.dart';
import 'workflow_run_paths.dart';
import 'workflow_runner_types.dart';
import 'workflow_task_factory.dart' as workflow_task_factory;
import 'workflow_skill_preflight.dart';
import 'workflow_step_effective_outputs.dart';
import 'workflow_template_engine.dart';
import 'merge_resolve_attempt_artifact.dart';
import 'workflow_task_config.dart';
import 'promotion_coordinator.dart';
import 'workflow_turn_adapter.dart';
export 'workflow_runner_types.dart';
part 'step_dispatcher.dart';
part 'parallel_group_and_step_outcome_runner.dart';
part 'loop_step_runner.dart';
part 'iteration_dispatch_engine.dart';
part 'foreach_iteration_runner.dart';
part 'workflow_executor_helpers.dart';
part 'workflow_executor_task_wait.dart';
part 'workflow_executor_node_helpers.dart';
part 'workflow_executor_session_helpers.dart';
part 'workflow_executor_run_lifecycle.dart';
part 'merge_resolve_coordinator.dart';

class WorkflowExecutor {
  static final _log = Logger('WorkflowExecutor');
  final StepExecutionContext _executionContext;
  final WorkflowTaskService _taskService;
  final EventBus _eventBus;
  final KvService _kvService;
  final WorkflowRunRepository _repository;
  final GateEvaluator _gateEvaluator;
  final ContextExtractor _contextExtractor;
  final WorkflowTemplateEngine _templateEngine;
  final WorkflowGitPort? _workflowGitPort;
  final SkillPromptBuilder _skillPromptBuilder;
  final WorkflowTurnAdapter? _turnAdapter;
  final SkillIntrospector? _skillIntrospector;
  final ProviderAuthPreflight? _providerAuthPreflight;
  final WorkflowSkillPreflightConfig _skillPreflightConfig;
  final TaskRepository? _taskRepository;
  final WorkflowStepExecutionRepository? _workflowStepExecutionRepository;
  final String _dataDir;
  final Uuid _uuid;
  final WorkflowRoleDefaults _roleDefaults;
  final String? Function(RunOrigin origin)? _workRefusal;
  WorkflowSkillPreflightResult _skillPreflightResult = WorkflowSkillPreflightResult.empty;
  final Map<String, String>? _hostEnvironment;
  final List<String> _bashStepEnvAllowlist;
  final List<String> _bashStepExtraStripPatterns;
  final ProjectService? _projectService;
  final String? _defaultWorkspaceRoot;
  final Duration _serializeRemainingSettleTimeout;
  String? _workflowWorkspaceDirCache;
  final _approvalTimers = <String, Timer>{};
  final _checkpointLock = _WorkflowCheckpointLock();
  final _inputConfigCache = Expando<Map<String, Map<String, OutputConfig>>>('workflowInputConfigCache');
  factory({
    required StepExecutionContext executionContext,
    StepPromptConfiguration? promptConfiguration,
    required String dataDir,
    WorkflowRoleDefaults? roleDefaults,
    BashStepPolicy bashStepPolicy = const BashStepPolicy(),
    Duration serializeRemainingSettleTimeout = const Duration(seconds: 30),
    Uuid? uuid,
    String? Function(RunOrigin origin)? workRefusal,
  }) {
    final effectivePromptConfiguration = promptConfiguration ?? StepPromptConfiguration();
    final effectiveRoleDefaults = roleDefaults ?? const WorkflowRoleDefaults();
    final effectiveUuid = uuid ?? const Uuid();
    return WorkflowExecutor._internal(
      executionContext: executionContext,
      promptConfiguration: effectivePromptConfiguration,
      dataDir: dataDir,
      roleDefaults: effectiveRoleDefaults,
      bashStepPolicy: bashStepPolicy,
      serializeRemainingSettleTimeout: serializeRemainingSettleTimeout,
      uuid: effectiveUuid,
      workRefusal: workRefusal,
    );
  }

  new _internal({
    required StepExecutionContext executionContext,
    required StepPromptConfiguration promptConfiguration,
    required String dataDir,
    required WorkflowRoleDefaults roleDefaults,
    BashStepPolicy bashStepPolicy = const BashStepPolicy(),
    required Duration serializeRemainingSettleTimeout,
    required Uuid uuid,
    required String? Function(RunOrigin origin)? workRefusal,
  }) : _executionContext = executionContext.configured(
         dataDir: dataDir,
         promptConfiguration: promptConfiguration,
         roleDefaults: roleDefaults,
         bashStepPolicy: bashStepPolicy,
         uuid: uuid,
       ),
       _taskService = executionContext.taskService,
       _eventBus = executionContext.eventBus,
       _kvService = executionContext.kvService,
       _repository = executionContext.repository,
       _gateEvaluator = executionContext.gateEvaluator,
       _contextExtractor = executionContext.contextExtractor,
       _templateEngine = promptConfiguration.templateEngine,
       _workflowGitPort = executionContext.workflowGitPort,
       _skillPromptBuilder = promptConfiguration.skillPromptBuilder,
       _turnAdapter = executionContext.turnAdapter,
       _skillIntrospector = executionContext.skillIntrospector,
       _providerAuthPreflight = executionContext.providerAuthPreflight,
       _skillPreflightConfig = executionContext.skillPreflightConfig,
       _taskRepository = executionContext.taskRepository,
       _workflowStepExecutionRepository = executionContext.workflowStepExecutionRepository,
       _dataDir = dataDir,
       _roleDefaults = roleDefaults,
       _hostEnvironment = bashStepPolicy.hostEnvironment,
       _bashStepEnvAllowlist = List.unmodifiable(bashStepPolicy.envAllowlist),
       _bashStepExtraStripPatterns = List.unmodifiable(bashStepPolicy.extraStripPatterns),
       _projectService = executionContext.projectService,
       _defaultWorkspaceRoot = executionContext.defaultWorkspaceRoot,
       _serializeRemainingSettleTimeout = serializeRemainingSettleTimeout,
       _uuid = uuid,
       _workRefusal = workRefusal;

  void _logRun(WorkflowRun run, String msg, {Level level = Level.FINE}) {
    _log.log(level, "Workflow '${run.id}': $msg");
  }

  OnErrorPolicy _errorPolicyFor(StepOutcome result) =>
      result.executionError ? (result.step.onError ?? OnErrorPolicy.fail) : OnErrorPolicy.fail;

  Future<void> execute(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowContext context, {
    int startFromStepIndex = 0,
    WorkflowExecutionCursor? startCursor,
    bool Function()? isCancelled,
  }) async {
    if (_workRefusal?.call(run.origin) case final refusal?) {
      await _failRun(run, refusal);
      return;
    }
    // A retried run has no final revision until it ends again.
    context
      ..remove(workflowFinalRevisionKey)
      ..remove(workflowFinalBranchKey);
    final runtimeArtifactsDir = await _initializeRuntimeArtifactsDir(run.id);
    context.mergeSystemVariables({'workflow.runtime_artifacts_dir': runtimeArtifactsDir});
    final hadPendingAccounting = run.contextJson['_accounting.pendingTaskId'] is String;
    if (hadPendingAccounting) {
      final reconciled = await _reconcilePendingAccounting(run, context);
      if (reconciled == null) return;
      run = reconciled;
      final checked = await _budgetPreflight(run, definition);
      if (checked == null) return;
      run = checked;
    }
    final resumeCursor = startCursor ?? (hadPendingAccounting ? run.executionCursor : null);
    final effectiveStartStepIndex =
        resumeCursor?.stepIndex ?? (hadPendingAccounting ? run.currentStepIndex : startFromStepIndex);
    _log.info("Workflow '${definition.name}' (${run.id}) executing from step $effectiveStartStepIndex");
    final nodes = definition.nodes;
    final stepById = {for (final step in definition.steps) step.id: step};
    final stepIndexById = {
      for (var index = 0; index < definition.steps.length; index++) definition.steps[index].id: index,
    };
    final loopById = {for (final loop in definition.loops) loop.id: loop};
    final totalSteps = definition.steps.length;
    // A run persisted before the map controller was removed re-normalizes its
    // retired controller into whichever node its `parallel` flag selects. Any of
    // them would send the controller's own prompt once instead of fanning out,
    // so refuse the run rather than silently executing a different workflow.
    final retiredController = definition.steps.where((step) => step.isMapStep && !step.isForeachController).firstOrNull;
    if (retiredController != null) {
      await _failRun(
        run,
        'Step "${retiredController.id}" declares "map_over" but no per-item steps. The single-step map controller '
        'was removed; declare the per-item sub-pipeline with "foreach_steps" (or a nested "steps:" block).',
      );
      return;
    }
    final gitInitError = await _initializeWorkflowGit(run, definition, context);
    if (gitInitError != null) {
      await _failRun(run, gitInitError);
      return;
    }
    // Git initialization persisted the run's integration branch; a failing write of the older [run] would drop it.
    run = await _repository.getById(run.id) ?? run;
    try {
      _skillPreflightResult = WorkflowSkillPreflightResult.empty;
      _skillPreflightResult = await preflightWorkflowSkillRefs(
        definition: definition,
        introspector: _skillIntrospector,
        skillPreflightConfig: _skillPreflightConfig,
        roleDefaults: _roleDefaults,
        context: context,
        providerAuthPreflight: _providerAuthPreflight,
      );
    } on WorkflowPreflightException catch (e) {
      final failure = _failRun(run, e.message);
      await failure;
      return;
    }
    // Resolve the active workspace root when the workflow emits story_specs so
    // path validation can enforce existence when a root is available. A missing
    // root no longer fails the run: the generic validator falls back to
    // containment-only and skips existence (ADR-041 §Open edge case).
    final activeWorkspaceRoot = _emitsStorySpecs(definition)
        ? await _resolveActiveWorkspaceRoot(run, definition, context)
        : null;
    var activeCursor = resumeCursor;
    var nodeIndex = resumeCursor != null
        ? _nodeIndexForCursor(nodes, stepIndexById, resumeCursor)
        : _nodeIndexForStepIndex(nodes, stepIndexById, effectiveStartStepIndex);
    try {
      while (nodeIndex < nodes.length) {
        final node = nodes[nodeIndex];
        if (isCancelled?.call() ?? false) {
          _log.info("Workflow '${run.id}' cancelled before node ${node.type}");
          return;
        }
        final settledRun = await _settlePublishChoice(
          run,
          definition,
          context,
          force: node.stepIds.any((id) => stepById[id]?.entryGate?.contains(workflowPublishChoiceKey) ?? false),
        );
        if (settledRun == null) return;
        run = settledRun;
        switch (node) {
          case LoopNode(loopId: final loopId):
            final loop = loopById[loopId];
            if (loop == null) {
              await _failRun(run, 'Normalized loop "$loopId" is missing from the definition snapshot.');
              return;
            }
            final loopCursor = switch (activeCursor) {
              WorkflowExecutionCursor(nodeType: WorkflowExecutionCursorNodeType.loop, nodeId: final cursorLoopId)
                  when cursorLoopId == loop.id =>
                activeCursor,
              _ => null,
            };
            final loopResult = await _executeLoop(
              run,
              definition,
              loop,
              context,
              activeWorkspaceRoot: activeWorkspaceRoot,
              isCancelled: isCancelled,
              startFromIteration: loopCursor?.iteration ?? 1,
              startFromStepId: loopCursor?.stepId,
              onRunUpdated: (updated) => run = updated,
            );
            if (loopResult.halted) return;
            activeCursor = null;
            final nextStepIndex = nodeIndex + 1 < nodes.length
                ? _firstStepIndexForNode(nodes[nodeIndex + 1], stepIndexById)
                : definition.steps.length;
            run = run.copyWith(currentStepIndex: nextStepIndex, updatedAt: DateTime.now());
            await _repository.updateOwned(run);
            nodeIndex++;
          case ParallelGroupNode(stepIds: final fullGroupStepIds):
            final fullGroup = fullGroupStepIds.map((stepId) => stepById[stepId]).nonNulls.toList(growable: false);
            if (fullGroup.isEmpty) {
              await _failRun(run, 'Normalized parallel group is empty.');
              return;
            }
            final groupStartStepIndex = stepIndexById[fullGroup.first.id]!;
            final failedStepIdsRaw = run.contextJson['_parallel.failed.stepIds'];
            final resumeFailedIds = failedStepIdsRaw is List
                ? Set<String>.from(failedStepIdsRaw.cast<String>())
                : <String>{};
            final isParallelResume = resumeFailedIds.isNotEmpty;
            var group = isParallelResume
                ? fullGroup.where((step) => resumeFailedIds.contains(step.id)).toList()
                : fullGroup;
            if (isParallelResume) {
              _logRun(
                run,
                'resuming parallel group — '
                're-running ${group.length} failed step(s): '
                '${group.map((step) => step.id).join(', ')}',
              );
            }
            run = await _recoverParallelUsage(run);
            final settled = await _restoreParallelMembers(run, group);
            final filteredGroup = <WorkflowStep>[];
            for (final groupStep in group) {
              if (settled.containsKey(groupStep.id)) {
                filteredGroup.add(groupStep);
                continue;
              }
              final groupStepIndex = stepIndexById[groupStep.id];
              if (groupStepIndex == null) {
                await _failRun(run, 'Normalized parallel group references missing step "${groupStep.id}".');
                return;
              }
              final skippedRun = await _skipDueToEntryGate(
                run,
                groupStep,
                groupStepIndex,
                context,
                checkpointStepIndex: groupStartStepIndex,
              );
              if (skippedRun != null) {
                run = skippedRun;
                continue;
              }
              filteredGroup.add(groupStep);
            }
            group = filteredGroup;
            if (group.isEmpty) {
              run = run.copyWith(currentStepIndex: groupStartStepIndex + fullGroup.length, updatedAt: DateTime.now());
              await _persistRunAndContext(run);
              nodeIndex++;
              continue;
            }
            final budgetedRun = settled.length == group.length ? run : await _budgetPreflight(run, definition);
            if (budgetedRun == null) return;
            run = budgetedRun;
            run = run.copyWith(
              contextJson: {...run.contextJson, '_parallel.current.stepIds': fullGroupStepIds},
              updatedAt: DateTime.now(),
            );
            await _repository.updateOwned(run);
            final results = await _executeParallelGroup(
              run,
              definition,
              group,
              context,
              settled,
              activeWorkspaceRoot: activeWorkspaceRoot,
              isCancelled: isCancelled,
            );
            final postGroupRun = await _repository.getById(run.id) ?? run;
            if (postGroupRun.status == WorkflowRunStatus.paused || postGroupRun.status == WorkflowRunStatus.cancelled) {
              return;
            }
            run = postGroupRun;
            _mergeParallelResults(results, context);

            final failedSteps = results.where((result) => !result.success).toList();
            final blockingFailures = failedSteps
                .where(
                  (result) =>
                      result.accountingStop ||
                      result.outcome == 'cancelled' ||
                      result.awaitingApproval ||
                      _errorPolicyFor(result) != OnErrorPolicy.continueWorkflow,
                )
                .toList();
            // These closures capture `run` and `group` by reference; `run` is reassigned
            // later in this scope. Read only invariant fields (run.id, group's identity)
            // — anything else will see whichever value happens to be live at fire time.
            void fireParallelStepCompletedEvents(List<StepOutcome> eventResults) {
              for (final result in eventResults) {
                final si = stepIndexById[result.step.id] ?? groupStartStepIndex;
                _fireStepCompletedEvent(
                  run: run,
                  step: result.step,
                  stepIndex: si,
                  totalSteps: totalSteps,
                  taskId: result.task?.id ?? '',
                  success: result.success,
                  outcome: result.outcome,
                  reason: result.outcomeReason ?? result.error,
                  tokenCount: result.tokenCount,
                  tokenUsageComplete: result.tokenUsageComplete,
                );
              }
            }
            void fireParallelGroupCompletedEvent(List<StepOutcome> eventResults) {
              final eventFailedSteps = eventResults.where((result) => !result.success).toList();
              _eventBus.fire(
                ParallelGroupCompletedEvent(
                  runId: run.id,
                  stepIds: group.map((step) => step.id).toList(),
                  successCount: eventResults.length - eventFailedSteps.length,
                  failureCount: eventFailedSteps.length,
                  totalTokens: eventResults.fold(0, (sum, result) => sum + result.tokenCount),
                  timestamp: DateTime.now(),
                ),
              );
            }
            if (failedSteps.isNotEmpty) {
              final refreshedRun = await _repository.getById(run.id) ?? run;
              if (refreshedRun.status == WorkflowRunStatus.paused ||
                  refreshedRun.status == WorkflowRunStatus.cancelled) {
                return;
              }
              // Once joined, only blocking failures are eligible for retry.
              final readFaults = results.where((result) => result.accountingReadError && result.task != null).toList();
              final pendingRead = readFaults.singleOrNull;
              run = refreshedRun.copyWith(
                totalTokens: run.totalTokens,
                tokenUsageComplete: run.tokenUsageComplete,
                currentStepIndex: groupStartStepIndex,
                contextJson: {
                  ...privateContextEntries(refreshedRun.contextJson, exclude: '_parallel.'),
                  ...context.toJson(),
                  '_parallel.current.stepIds': fullGroupStepIds,
                  '_parallel.failed.stepIds': blockingFailures.map((result) => result.step.id).toList(),
                  if (pendingRead != null) ...{
                    '_accounting.pendingTaskId': pendingRead.task!.id,
                    '_accounting.pendingStepId': pendingRead.step.id,
                    '_accounting.pendingKnownTokens': pendingRead.accountingKnownBeforeReadError,
                    '_accounting.baseComplete':
                        (postGroupRun.contextJson['_accounting.baseComplete'] as bool? ??
                            postGroupRun.tokenUsageComplete) &&
                        results.every((result) => result.accountingReadError || result.tokenUsageComplete),
                    '_accounting.pendingScope': 'parallel',
                    '_accounting.pendingNextStepIndex': groupStartStepIndex + fullGroup.length,
                    '_accounting.pendingTaskSucceeded': pendingRead.outcome == 'succeeded',
                  },
                },
                updatedAt: DateTime.now(),
              );
              await _persistRunAndContext(run);
              fireParallelStepCompletedEvents(results);
              fireParallelGroupCompletedEvent(results);

              final accountingStop = failedSteps.where((result) => result.accountingStop).firstOrNull;
              if (accountingStop != null) {
                await _failRun(run, accountingStop.error ?? 'Workflow accounting unavailable');
                return;
              }

              // Interruption dominates the group verdict: a teardown-cancelled
              // member pauses the run (group-restart state is already persisted
              // above), never fails it – genuinely-failed members keep their
              // `_parallel.failed.stepIds` restart semantics on resume.
              final cancelledMember = failedSteps.where((result) => result.outcome == 'cancelled').firstOrNull;
              if (cancelledMember != null) {
                await _pauseRun(
                  run,
                  "Parallel step '${cancelledMember.step.id}' was interrupted by task cancellation; "
                  'resume re-runs the interrupted and failed steps.',
                );
                return;
              }
              final approvalHold = failedSteps.where((result) => result.awaitingApproval).firstOrNull;
              if (approvalHold != null) {
                run = await _transitionStepAwaitingApproval(
                  run,
                  approvalHold.step,
                  context,
                  stepIndex: stepIndexById[approvalHold.step.id] ?? groupStartStepIndex,
                  reason: approvalHold.outcomeReason ?? approvalHold.error ?? 'approval required',
                );
                return;
              }
              if (blockingFailures.isNotEmpty) {
                final firstFailure = blockingFailures.first;
                final failedNames = blockingFailures.map((result) => "'${result.step.name}'").join(', ');
                final msg =
                    'Parallel step(s) failed: $failedNames'
                    '${firstFailure.error == null ? '' : ': ${firstFailure.error}'}';
                _logRun(run, msg, level: Level.INFO);
                if (blockingFailures.any((result) => _errorPolicyFor(result) == OnErrorPolicy.fail)) {
                  await _failRun(run, msg);
                } else {
                  await _pauseRun(run, msg);
                }
                return;
              }
            }

            for (final result in results) {
              final task = result.task;
              if (!result.success || task == null) continue;
              final artifactCommitResult = await _maybeCommitArtifacts(
                run: run,
                definition: definition,
                step: result.step,
                context: context,
                task: task,
              );
              if (artifactCommitResult.failed && artifactCommitResult.fatal) {
                final msg =
                    artifactCommitResult.failureReason ??
                    "Artifact commit failed for parallel step '${result.step.id}'";
                run = run.copyWith(
                  currentStepIndex: groupStartStepIndex,
                  contextJson: {
                    ...privateContextEntries(run.contextJson, exclude: '_parallel.'),
                    ...context.toJson(),
                  },
                  updatedAt: DateTime.now(),
                );
                await _persistRunAndContext(run);
                final eventResults = [
                  for (final eventResult in results)
                    eventResult.step.id == result.step.id
                        ? StepOutcome(
                            step: eventResult.step,
                            task: eventResult.task,
                            outputs: eventResult.outputs,
                            tokenCount: eventResult.tokenCount,
                            tokenUsageComplete: eventResult.tokenUsageComplete,
                            success: false,
                            error: msg,
                            outcome: eventResult.outcome,
                            outcomeReason: eventResult.outcomeReason,
                            awaitingApproval: eventResult.awaitingApproval,
                            validationFailure: eventResult.validationFailure,
                          )
                        : eventResult,
                ];
                fireParallelStepCompletedEvents(eventResults);
                fireParallelGroupCompletedEvent(eventResults);
                await _failRun(run, msg);
                return;
              }
            }

            run = run.copyWith(
              currentStepIndex: groupStartStepIndex + fullGroup.length,
              contextJson: {
                ...privateContextEntries(run.contextJson, exclude: '_parallel.'),
                ...context.toJson(),
              },
              updatedAt: DateTime.now(),
            );
            await _persistRunAndContext(run);
            // Events are intentionally emitted after the run row has the same
            // context that sequential step consumers observe.
            if (failedSteps.isEmpty) {
              fireParallelStepCompletedEvents(results);
              fireParallelGroupCompletedEvent(results);
            }
            nodeIndex++;
          case ForeachNode(stepId: final foreachStepId, childStepIds: final childStepIds):
            final foreachStep = stepById[foreachStepId];
            final foreachStepIndex = stepIndexById[foreachStepId];
            if (foreachStep == null || foreachStepIndex == null) {
              await _failRun(run, 'Normalized foreach node references missing step "$foreachStepId".');
              return;
            }
            final budgetedRun = await _budgetPreflight(run, definition);
            if (budgetedRun == null) return;
            run = budgetedRun;
            final foreachCursor = switch (activeCursor) {
              WorkflowExecutionCursor(nodeType: WorkflowExecutionCursorNodeType.foreach, nodeId: final cursorStepId)
                  when cursorStepId == foreachStep.id =>
                activeCursor,
              _ => null,
            };
            final foreachResult = await _executeForeachStep(
              run,
              definition,
              foreachStep,
              childStepIds,
              context,
              activeWorkspaceRoot: activeWorkspaceRoot,
              stepById: stepById,
              stepIndex: foreachStepIndex,
              resumeCursor: foreachCursor,
              isCancelled: isCancelled,
            );
            if (foreachResult == null) return;
            activeCursor = null;
            for (final outputKey in foreachStep.outputKeys) {
              context[outputKey] = foreachResult.results;
            }
            final foreachFailure = foreachResult.failure;
            if (foreachFailure != null) {
              final msg = foreachFailure.message;
              _logRun(run, msg, level: Level.INFO);
              final refreshedRun = await _repository.getById(run.id) ?? run;
              final pendingForeachRead = context['_accounting.pendingScope'] == 'foreach';
              final pendingKnown = pendingForeachRead ? (context['_accounting.pendingKnownTokens'] as int? ?? 0) : 0;
              final previouslyCommitted = refreshedRun.contextJson['_accounting.foreachCommittedTokens'] as int? ?? 0;
              final settledKnown = foreachResult.totalTokens + pendingKnown;
              final newKnown = settledKnown > previouslyCommitted ? settledKnown - previouslyCommitted : 0;
              final pendingContextKey = context['_accounting.pendingContextKey'];
              const pendingKeys = [
                '_accounting.pendingTaskId',
                '_accounting.pendingStepId',
                '_accounting.pendingKnownTokens',
                '_accounting.pendingScope',
                '_accounting.pendingContextKey',
                '_accounting.pendingControllerId',
                '_accounting.pendingIterationIndex',
                '_accounting.pendingTaskSucceeded',
              ];
              final pendingFields = {
                for (final key in pendingKeys)
                  if (pendingForeachRead) key: context[key],
              };
              for (final key in pendingKeys) {
                context.remove(key);
              }
              final baseComplete =
                  refreshedRun.tokenUsageComplete &&
                  context.data.entries.every(
                    (entry) =>
                        entry.key == pendingContextKey ||
                        !entry.key.contains('[') ||
                        !entry.key.endsWith('.tokenCount') ||
                        entry.value != null,
                  );
              // A promotion conflict keeps its cursor so the conflicted item can
              // be re-dispatched; so does a legacy-state resume break, which must
              // leave the persisted cursor describing where the run stopped.
              final keepCursor =
                  pendingForeachRead ||
                  foreachFailure is WorkflowPromotionConflictFailure ||
                  foreachFailure is WorkflowLegacyIterationStateFailure ||
                  foreachResult.results.any((result) => result == null);
              // The shipped stop set: these fail the run even under
              // `onFailure: continue`. The empty-result guard beside it keeps the
              // settle-timeout and the zero-item preflight aggregates out too.
              final stopsRun =
                  (definition.maxTokens != null && !foreachResult.tokenUsageComplete) ||
                  switch (foreachFailure) {
                    WorkflowForeachControllerFailure() ||
                    WorkflowEscalatedHardFailure() ||
                    WorkflowPromotionConflictFailure() ||
                    WorkflowPromotionFailure() ||
                    WorkflowSerializeRemainingSettleTimeout() ||
                    WorkflowLegacyIterationStateFailure() => true,
                    WorkflowIterationFailure() ||
                    WorkflowIterationBlockedHold() ||
                    WorkflowIterationCancelled() => false,
                  };
              if (foreachStep.onFailure == OnFailurePolicy.continueWorkflow &&
                  foreachResult.results.isNotEmpty &&
                  !stopsRun) {
                context['step.${foreachStep.id}.outcome'] = 'failed';
                context['step.${foreachStep.id}.outcome.reason'] = msg;
                run = refreshedRun.copyWith(
                  totalTokens: refreshedRun.totalTokens + foreachResult.totalTokens,
                  tokenUsageComplete: refreshedRun.tokenUsageComplete && foreachResult.tokenUsageComplete,
                  currentStepIndex: foreachStepIndex + 1,
                  executionCursor: keepCursor ? refreshedRun.executionCursor : null,
                  contextJson: {
                    ...privateContextEntries(refreshedRun.contextJson, exclude: '_foreach.current'),
                    ...context.toJson(),
                  },
                  updatedAt: DateTime.now(),
                );
                await _persistRunAndContext(run);
                _fireStepCompletedEvent(
                  run: run,
                  step: foreachStep,
                  stepIndex: foreachStepIndex,
                  totalSteps: totalSteps,
                  taskId: '',
                  success: false,
                  tokenCount: foreachResult.totalTokens,
                  tokenUsageComplete: foreachResult.tokenUsageComplete,
                );
                nodeIndex++;
                continue;
              }
              run = refreshedRun.copyWith(
                totalTokens: refreshedRun.totalTokens + newKnown,
                tokenUsageComplete: refreshedRun.tokenUsageComplete && foreachResult.tokenUsageComplete,
                executionCursor: keepCursor ? refreshedRun.executionCursor : null,
                contextJson: {
                  ...privateContextEntries(refreshedRun.contextJson, exclude: '_foreach.current'),
                  ...context.toJson(),
                  ...pendingFields,
                  if (pendingForeachRead || previouslyCommitted > 0) ...{
                    '_accounting.baseComplete': baseComplete,
                    '_accounting.foreachCommittedTokens': settledKnown > previouslyCommitted
                        ? settledKnown
                        : previouslyCommitted,
                  },
                },
                updatedAt: DateTime.now(),
              );
              await _persistRunAndContext(run);
              if (foreachFailure is WorkflowSerializeRemainingSettleTimeout) {
                await _failRunAndCancelActiveTasks(run, msg, taskCancelTrigger: 'serialize-remaining-settle-timeout');
              } else {
                await _failRun(run, msg);
              }
              return;
            }
            final previouslyCommitted = run.contextJson['_accounting.foreachCommittedTokens'] as int? ?? 0;
            final newlySettled = foreachResult.totalTokens > previouslyCommitted
                ? foreachResult.totalTokens - previouslyCommitted
                : 0;
            run = run.copyWith(
              totalTokens: run.totalTokens + newlySettled,
              tokenUsageComplete: run.tokenUsageComplete && foreachResult.tokenUsageComplete,
              currentStepIndex: foreachStepIndex + 1,
              executionCursor: null,
              contextJson: {
                for (final entry in privateContextEntries(run.contextJson, exclude: '_foreach.current').entries)
                  if (entry.key != '_accounting.foreachCommittedTokens' && entry.key != '_accounting.baseComplete')
                    entry.key: entry.value,
                ...context.toJson(),
              },
              updatedAt: DateTime.now(),
            );
            await _persistRunAndContext(run);
            _fireStepCompletedEvent(
              run: run,
              step: foreachStep,
              stepIndex: foreachStepIndex,
              totalSteps: totalSteps,
              taskId: '',
              success: true,
              tokenCount: foreachResult.totalTokens,
              tokenUsageComplete: foreachResult.tokenUsageComplete,
            );
            nodeIndex++;
          case ActionNode(stepId: final stepId):
            final step = stepById[stepId];
            final stepIndex = stepIndexById[stepId];
            if (step == null || stepIndex == null) {
              await _failRun(run, 'Normalized action node references missing step "$stepId".');
              return;
            }
            final skippedRun = _revisionGateFor(run, definition, step) != null
                ? null
                : await _skipDueToEntryGate(run, step, stepIndex, context);
            if (skippedRun != null) {
              run = skippedRun;
              nodeIndex++;
              continue;
            }
            final budgetedRun = await _budgetPreflight(run, definition);
            if (budgetedRun == null) return;
            run = budgetedRun;
            final followingActionSteps = nodes
                .skip(nodeIndex + 1)
                .whereType<ActionNode>()
                .map((candidate) => stepById[candidate.stepId])
                .nonNulls;
            final result = await _executeStep(
              run,
              definition,
              step,
              context,
              activeWorkspaceRoot: activeWorkspaceRoot,
              stepIndex: stepIndex,
              promoteAfterSuccess: _isLastBranchTouchingStepInScope(definition, step, followingActionSteps),
            );
            if (result == null) return;
            if (isCancelled?.call() ?? false) {
              _log.info("Workflow '${run.id}' cancelled after step ${step.id}");
              return;
            }
            if (!result.success) {
              final reason = result.error ?? result.task?.configJson['failReason'] as String?;
              final msg =
                  "Step '${step.id}' (${step.name}) ${result.task?.status.name ?? 'failed'}"
                  "${reason != null ? ': $reason' : ''}";
              _logRun(run, msg, level: Level.INFO);
              void fireFailedStepCompletedEvent() => _fireStepCompletedEvent(
                run: run,
                step: step,
                stepIndex: stepIndex,
                totalSteps: totalSteps,
                taskId: result.task?.id ?? '',
                success: false,
                outcome: result.outcome,
                reason: result.outcomeReason ?? reason,
                tokenCount: result.tokenCount,
                tokenUsageComplete: result.tokenUsageComplete,
              );

              // Teardown interruption pauses without advancing currentStepIndex
              // (resume re-runs this step) and is checked before `onError:
              // continue` – advancing past a task the run's own teardown killed
              // would dispatch the next step mid-teardown. The partial attempt's
              // tokens are not charged, consistent with crash-resume.
              if (result.outcome == 'cancelled') {
                _mergeStepResultIntoContext(context, result, fallbackStatus: 'cancelled');
                run = run.copyWith(
                  contextJson: {...privateContextEntries(run.contextJson), ...context.toJson()},
                  updatedAt: DateTime.now(),
                );
                await _persistRunAndContext(run);
                fireFailedStepCompletedEvent();
                await _pauseRun(
                  run,
                  "Step '${step.id}' was interrupted by task cancellation; resume re-runs it from its checkpoint.",
                );
                return;
              }
              if (result.accountingStop && result.accountingReadError && result.task != null) {
                _mergeStepResultIntoContext(context, result, fallbackStatus: 'failed');
                run = run.copyWith(
                  totalTokens: run.totalTokens + result.accountingKnownBeforeReadError,
                  tokenUsageComplete: false,
                  currentStepIndex: stepIndex + 1,
                  contextJson: {
                    ...privateContextEntries(run.contextJson),
                    ...context.toJson(),
                    '_accounting.pendingTaskId': result.task!.id,
                    '_accounting.pendingStepId': step.id,
                    '_accounting.pendingKnownTokens': result.accountingKnownBeforeReadError,
                    '_accounting.baseComplete': run.tokenUsageComplete,
                  },
                  updatedAt: DateTime.now(),
                );
                await _persistRunAndContext(run);
                fireFailedStepCompletedEvent();
                await _failRun(run, result.error ?? 'Workflow accounting unavailable');
                return;
              }
              if (_errorPolicyFor(result) == OnErrorPolicy.continueWorkflow) {
                _mergeStepResultIntoContext(context, result, fallbackStatus: 'failed');
                run = run.copyWith(
                  totalTokens: run.totalTokens + result.tokenCount,
                  tokenUsageComplete: run.tokenUsageComplete && result.tokenUsageComplete,
                  currentStepIndex: stepIndex + 1,
                  contextJson: {...privateContextEntries(run.contextJson), ...context.toJson()},
                  updatedAt: DateTime.now(),
                );
                await _persistRunAndContext(run);
                fireFailedStepCompletedEvent();
                if (result.accountingStop) {
                  await _failRun(run, result.error ?? 'Workflow accounting unavailable');
                  return;
                }
                nodeIndex++;
                continue;
              }
              _mergeStepResultIntoContext(context, result, fallbackStatus: 'failed');
              run = run.copyWith(
                totalTokens: run.totalTokens + result.tokenCount,
                tokenUsageComplete: run.tokenUsageComplete && result.tokenUsageComplete,
                currentStepIndex: stepIndex,
                contextJson: {...privateContextEntries(run.contextJson), ...context.toJson()},
                updatedAt: DateTime.now(),
              );
              await _persistRunAndContext(run);
              fireFailedStepCompletedEvent();
              if (result.accountingStop) {
                await _failRun(run, result.error ?? 'Workflow accounting unavailable');
                return;
              }
              if (result.awaitingApproval) {
                run = await _transitionStepAwaitingApproval(
                  run,
                  step,
                  context,
                  stepIndex: stepIndex,
                  reason: result.outcomeReason ?? reason ?? msg,
                );
                return;
              }
              if (_errorPolicyFor(result) == OnErrorPolicy.pause) {
                await _pauseRun(run, msg);
                return;
              }
              await _failRun(run, msg);
              return;
            }
            _mergeStepResultIntoContext(context, result, fallbackStatus: result.task?.status.name ?? 'completed');
            var artifactCommitResult = const workflow_artifact_committer.ArtifactCommitResult.skipped();
            if (result.task != null) {
              artifactCommitResult = await _maybeCommitArtifacts(
                run: run,
                definition: definition,
                step: step,
                context: context,
                task: result.task!,
              );
            }
            if (artifactCommitResult.failed && artifactCommitResult.fatal) {
              final msg = artifactCommitResult.failureReason ?? "Artifact commit failed for step '${step.id}'";
              run = run.copyWith(
                totalTokens: run.totalTokens + result.tokenCount,
                tokenUsageComplete: run.tokenUsageComplete && result.tokenUsageComplete,
                contextJson: {...privateContextEntries(run.contextJson), ...context.toJson()},
                updatedAt: DateTime.now(),
              );
              await _persistRunAndContext(run);
              _fireStepCompletedEvent(
                run: run,
                step: step,
                stepIndex: stepIndex,
                totalSteps: totalSteps,
                taskId: result.task?.id ?? '',
                success: false,
                tokenCount: result.tokenCount,
                tokenUsageComplete: result.tokenUsageComplete,
              );
              await _failRun(run, msg);
              return;
            }
            run = run.copyWith(
              totalTokens: run.totalTokens + result.tokenCount,
              tokenUsageComplete: run.tokenUsageComplete && result.tokenUsageComplete,
              currentStepIndex: stepIndex + 1,
              contextJson: {...privateContextEntries(run.contextJson), ...context.toJson()},
              updatedAt: DateTime.now(),
            );
            await _persistRunAndContext(run);
            _fireStepCompletedEvent(
              run: run,
              step: step,
              stepIndex: stepIndex,
              totalSteps: totalSteps,
              taskId: result.task?.id ?? '',
              success: true,
              tokenCount: result.tokenCount,
              tokenUsageComplete: result.tokenUsageComplete,
            );
            nodeIndex++;
        }
      }
      final settledRun = await _settlePublishChoice(run, definition, context, force: true);
      if (settledRun == null) return;
      run = settledRun;
    } on ReservedWorkflowOutput catch (failure) {
      await _failRun(run, failure.toString());
      return;
    } on GateUnproducedOutputFailure catch (failure) {
      // A gate with nothing to decide on, not a gate that failed. The refusal
      // is only useful as a recorded failure: letting it escape here tears the
      // executor down with no controlled record to resume or report from.
      await _failRun(run, failure.toString());
      return;
    }
    await _completeRun(run, definition, context);
  }

  Future<void> _cancelRun(WorkflowRun run, String reason) async {
    final cancelled = run.copyWith(
      status: WorkflowRunStatus.cancelled,
      completedAt: DateTime.now(),
      errorMessage: null,
      updatedAt: DateTime.now(),
    );
    await _repository.updateOwned(cancelled, expectedStatus: run.status);
    _fireRunStatusChangedEvent(run: run, newStatus: WorkflowRunStatus.cancelled, errorMessage: reason);
    await _cancelActiveTasksForRun(run.id, trigger: 'approval-timeout');
    await _cleanupWorkflowGit(cancelled, preserveWorktrees: !workflowCleanupEnabledForRun(cancelled, _log));
  }

  Future<void> _cancelActiveTasksForRun(String runId, {required String trigger}) async {
    final allTasks = await _taskService.list();
    for (final task in allTasks) {
      if (task.workflowRunId == runId && (task.status == TaskStatus.queued || task.status == TaskStatus.running)) {
        try {
          await _taskService.transition(task.id, TaskStatus.cancelled, trigger: trigger);
        } on StateError {
          // Already transitioned concurrently.
        } catch (e) {
          _log.warning('Failed to cancel task ${task.id} with trigger "$trigger": $e');
        }
      }
    }
  }

  Future<void> _pauseRun(WorkflowRun run, String reason) async {
    final latest = await _repository.getById(run.id) ?? run;
    if (latest.status != WorkflowRunStatus.running) return;
    final paused = latest.copyWith(status: WorkflowRunStatus.paused, errorMessage: reason, updatedAt: DateTime.now());
    await _repository.updateOwned(paused);
    _fireRunStatusChangedEvent(run: latest, newStatus: WorkflowRunStatus.paused, errorMessage: reason);
  }

  Future<void> _failRun(WorkflowRun run, String reason, {bool cleanupWorkflowGit = true}) async {
    reason = await workflow_git_lifecycle.withKeptWorktrees(run, reason, turnAdapter: _turnAdapter);
    run = await _withFinalRevision(run);
    final failed = run.copyWith(status: WorkflowRunStatus.failed, errorMessage: reason, updatedAt: DateTime.now());
    await _repository.updateOwned(failed);
    _fireRunStatusChangedEvent(run: run, newStatus: WorkflowRunStatus.failed, errorMessage: reason);
    if (cleanupWorkflowGit) {
      await _cleanupWorkflowGit(failed, preserveWorktrees: !workflowCleanupEnabledForRun(failed, _log));
    }
  }

  Future<void> _failRunAndCancelActiveTasks(
    WorkflowRun run,
    String reason, {
    required String taskCancelTrigger,
    bool cleanupWorkflowGit = true,
  }) async {
    reason = await workflow_git_lifecycle.withKeptWorktrees(run, reason, turnAdapter: _turnAdapter);
    run = await _withFinalRevision(run);
    final failed = run.copyWith(status: WorkflowRunStatus.failed, errorMessage: reason, updatedAt: DateTime.now());
    await _repository.updateOwned(failed);
    _fireRunStatusChangedEvent(run: run, newStatus: WorkflowRunStatus.failed, errorMessage: reason);
    await _cancelActiveTasksForRun(run.id, trigger: taskCancelTrigger);
    if (cleanupWorkflowGit) {
      await _cleanupWorkflowGit(failed, preserveWorktrees: !workflowCleanupEnabledForRun(failed, _log));
    }
  }

  /// [run] with the commit its work branch points at recorded, and that branch where nothing else names it, for the run's
  /// last write.
  ///
  /// Read it after a publish or push, which can commit pending changes. A branch that cannot be read is logged and leaves
  /// the keys out; it never replaces the run's own outcome.
  Future<WorkflowRun> _withFinalRevision(WorkflowRun run) async {
    // The stored run of a retry that failed before its first step still has the keys of the attempt before.
    final context = WorkflowContext.fromJson({'data': run.contextJson['data'], 'variables': run.variablesJson})
      ..remove(workflowFinalRevisionKey)
      ..remove(workflowFinalBranchKey);
    WorkflowRun recorded() => run.copyWith(contextJson: {...run.contextJson, 'data': context.data});

    final capture = _turnAdapter?.captureWorkflowBranchSha;
    final published = (context['publish.branch'] as String?)?.trim() ?? '';
    final branch = published.isNotEmpty ? published : await _workBranch(run, context);
    if (capture == null || branch.isEmpty) return recorded();
    final projectId = _workflowProjectId(run, context) ?? '';
    String? revision;
    Object? failure;
    try {
      revision = await capture(projectId: projectId, branch: 'refs/heads/$branch');
      final holdsWork = _turnAdapter?.workflowBranchHoldsUndeliveredWork;
      if (revision != null &&
          published.isEmpty &&
          holdsWork != null &&
          branch != context.variables['BRANCH']?.trim() &&
          await holdsWork(runId: run.id, projectId: projectId, branch: branch)) {
        context[workflowFinalBranchKey] = branch;
      }
    } catch (error) {
      failure = error;
    }
    if (revision == null) {
      _log.warning(
        "Workflow '${run.id}': could not read the final revision of branch '$branch'${failure == null ? '' : ': $failure'}",
      );
      return recorded();
    }
    context[workflowFinalRevisionKey] = revision;
    return recorded();
  }

  /// Throws when another process has taken [run] over, so nothing leaves the machine for a run that was cancelled.
  Future<void> _requireRunning(WorkflowRun run) async {
    if ((await _repository.getById(run.id))?.status != WorkflowRunStatus.running) {
      throw WorkflowRunOwnershipLost(run.id);
    }
  }

  /// Fails [run] because its landing or publish did, recording that failure however it came about.
  Future<void> _failDelivery(WorkflowRun run, WorkflowContext context, String error) async {
    context['publish.status'] = WorkflowPublishStatus.failed.toJson();
    context['publish.error'] ??= error;
    final branch = await _workBranch(run, context);
    if (branch.isNotEmpty) context['publish.branch'] ??= branch;
    // Publish persisted its own keys; failing the stale [run] would write over them.
    final current = (await _repository.getById(run.id)) ?? run;
    await _failRun(
      current.copyWith(contextJson: {...current.contextJson, ...context.toJson()}),
      error,
      cleanupWorkflowGit: false,
    );
  }

  /// Records the publish choice once it can be decided and enforces the host's statement on it.
  ///
  /// The statement is checked on every call, not only when the choice is recorded, so a retried run that failed on it
  /// fails again instead of running on. Returns the current run, or null after failing it.
  Future<WorkflowRun?> _settlePublishChoice(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowContext context, {
    required bool force,
  }) async {
    if (recordPublishChoice(definition, context, _gateEvaluator, force: force)) {
      run = run.copyWith(contextJson: {...run.contextJson, ...context.toJson()}, updatedAt: DateTime.now());
      await _persistRunAndContext(run);
    }
    final refusal = localEndingRefusal(context, projectId: _workflowProjectId(run, context));
    if (refusal == null) return run;
    await _failRun(run, refusal);
    return null;
  }

  Future<void> _completeRun(WorkflowRun run, WorkflowDefinition definition, WorkflowContext context) async {
    final choice = WorkflowPublishChoice.of(context);
    if (choice != null) {
      await _requireRunning(run);
      // A retry after a failed attempt records this attempt's error only.
      context.remove('publish.error');
      final publishError = switch (choice) {
        // A resumed run whose pull request is open has delivered; asking for it again would fail on the open one.
        WorkflowPublishChoice.publish when _recordsPullRequest(context) => null,
        WorkflowPublishChoice.publish => await _runDeterministicPublish(run, definition, context),
        WorkflowPublishChoice.local => await _runLocalEnding(run, context),
      };
      if (publishError != null) {
        await _failDelivery(run, context, publishError);
        return;
      }
      final hold = context.executionSurfaceHold;
      if (hold != null) {
        final current = (await _repository.getById(run.id)) ?? run;
        final finalStep =
            definition.steps.lastOrNull ??
            WorkflowStep(id: 'publish', name: 'Publish', taskType: WorkflowTaskType.approval);
        await _transitionStepAwaitingApproval(
          current,
          finalStep,
          context,
          stepIndex: definition.steps.length - 1,
          reason: hold.message,
        );
        return;
      }
      final refreshed = await _repository.getById(run.id);
      if (refreshed != null) {
        run = refreshed;
      }
    }
    Map<String, Object?>? improvement;
    if (definitionRecordsImprovementProposals(definition)) {
      final (:report, :failure) = await _recordImprovementProposals(run, definition, context);
      if (failure != null) {
        await _failRun(run, failure);
        return;
      }
      improvement = report;
    }
    final followUp = await _createFollowUpDraft(run, definition, context);
    run = await _withFinalRevision(run);
    final completed = run.copyWith(
      status: WorkflowRunStatus.completed,
      executionCursor: null,
      completedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      contextJson: {
        ...run.contextJson,
        if (followUp != null) workflowFollowUpContextKey: {'taskId': followUp.taskId, 'count': followUp.count},
        workflowImprovementContextKey: ?improvement,
      },
    );
    await _repository.updateOwned(completed);
    _fireRunStatusChangedEvent(run: run, newStatus: WorkflowRunStatus.completed);
    await _cleanupWorkflowGit(completed, preserveWorktrees: !workflowCleanupEnabledForRun(completed, _log));
    _log.info("Workflow '${run.definitionName}' (${run.id}) completed successfully");
  }

  /// Hands the run's proposals to the host before the completing write, so the report lands in that same update.
  ///
  /// The `running` re-check keeps a concurrently cancelled run from publishing anything. The host stores and
  /// publishes before answering, so an intake failure fails the run and stores no report; a proposal whose
  /// publishing fails is reported in it.
  Future<({Map<String, Object?>? report, String? failure})> _recordImprovementProposals(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowContext context,
  ) async {
    await _requireRunning(run);
    final record = _turnAdapter?.recordImprovementProposals;
    if (record == null) {
      return (
        report: null,
        failure: 'Improvement proposals need the hosted PostgreSQL runtime; this runtime has no proposal store',
      );
    }
    try {
      return (report: await record(run, collectImprovementProposals(definition, context)), failure: null);
    } catch (error, st) {
      _log.warning("Workflow '${run.definitionName}' (${run.id}): improvement intake failed", error, st);
      return (report: null, failure: 'Improvement intake failed: $error');
    }
  }

  /// Runs before the completing write so the follow-up entry lands in that same update and the completed status
  /// event already finds it. The `running` re-check keeps a concurrently cancelled run from getting a draft.
  Future<WorkflowFollowUp?> _createFollowUpDraft(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowContext context,
  ) async {
    final findings = collectFollowUpFindings(definition, context);
    if (findings.isEmpty || (await _repository.getById(run.id))?.status != WorkflowRunStatus.running) return null;
    return createFollowUpDraft(
      run: run,
      findings: findings,
      taskService: _taskService,
      projectId: _workflowProjectId(run, context),
    );
  }

  bool _recordsPullRequest(WorkflowContext context) =>
      context['publish.status'] == WorkflowPublishStatus.success.toJson() &&
      (context['publish.pr_url']?.toString().trim() ?? '').isNotEmpty;

  Future<String?> _runDeterministicPublish(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowContext context,
  ) async => workflow_git_lifecycle.runDeterministicPublish(
    run: run,
    definition: definition,
    context: context,
    turnAdapter: _turnAdapter,
    repository: _repository,
    persistContext: _persistContext,
    workflowProjectId: _workflowProjectId,
    branch: await _workBranch(run, context),
  );

  Future<String?> _runLocalEnding(WorkflowRun run, WorkflowContext context) async =>
      workflow_git_lifecycle.runLocalEnding(
        run: run,
        context: context,
        turnAdapter: _turnAdapter,
        repository: _repository,
        persistContext: _persistContext,
        workflowProjectId: _workflowProjectId,
        workBranch: await _workBranch(run, context),
      );

  Future<void> _cleanupWorkflowGit(WorkflowRun run, {required bool preserveWorktrees}) async {
    await workflow_git_lifecycle.cleanupWorkflowGit(
      run: run,
      turnAdapter: _turnAdapter,
      preserveWorktrees: preserveWorktrees,
    );
  }
}
