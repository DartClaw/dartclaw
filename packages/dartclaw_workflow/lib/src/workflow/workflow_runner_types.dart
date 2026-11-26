import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show EventBus, HarnessFactory, KvService, ProjectService, Task, TaskRepository, WorkflowTaskService;

import 'workflow_definition.dart'
    show ActionNode, ForeachNode, LoopNode, ParallelGroupNode, WorkflowDefinition, WorkflowNode, WorkflowStep;
import 'workflow_run.dart' show WorkflowRun;
import 'workflow_run_repository.dart' show WorkflowRunRepository;

import 'package:uuid/uuid.dart';

import 'context_extractor.dart';
import 'bash_process_owner.dart';
import 'gate_evaluator.dart';
import '../skills/provider_auth_preflight.dart';
import 'prompt_augmenter.dart';
import 'skill_introspector.dart';
import 'skill_prompt_builder.dart';
import 'step_config_resolver.dart';
import 'workflow_context.dart';
import 'workflow_failure.dart';
import 'workflow_gate_feedback.dart' show WorkflowGateFeedback;
import 'workflow_git_port.dart';
import 'workflow_template_engine.dart';
import 'workflow_turn_adapter.dart';

/// Effect-free result returned by an executable lookup executor.
typedef ExecutableLookupResult = ({int exitCode, String stdout});

/// Runs the platform-provided executable lookup command for a bash step.
typedef ExecutableLookupExecutor = Future<ExecutableLookupResult> Function(String executable, List<String> arguments);

/// Returns true for the normalized AST node types this runner package handles.
///
/// Every current subtype is handled, so this always returns true today. The
/// switch is exhaustive over the sealed hierarchy on purpose: adding a node type
/// without a runner arm breaks compilation here rather than at runtime.
bool isSupportedWorkflowRunnerNode(WorkflowNode node) => switch (node) {
  ActionNode() || ParallelGroupNode() || LoopNode() || ForeachNode() => true,
};

/// Typed validation failure produced while normalizing step outputs.
final class StepValidationFailure {
  final String reason;
  final List<String> missingArtifacts;

  const new({required this.reason, this.missingArtifacts = const <String>[]});

  List<String> get missingPaths => missingArtifacts;

  @override
  String toString() => reason;
}

typedef StorySpecOutputValidation = ({Map<String, dynamic> outputs, StepValidationFailure? validationFailure});

/// Result of a single workflow step execution.
class StepOutcome {
  final WorkflowStep step;
  final Task? task;
  final Map<String, dynamic> outputs;
  final int tokenCount;
  final bool tokenUsageComplete;
  final bool accountingReadError;
  final bool accountingStop;
  final int accountingKnownBeforeReadError;
  final bool success;
  final bool executionError;
  final String? error;
  final String? outcome;
  final String? outcomeReason;
  final bool awaitingApproval;

  /// Set by a nested loop that escalated on exhaustion (`onMaxIterations:
  /// escalate`): the enclosing foreach must hold open dependents for human
  /// review even under `onFailure: continue`. Carried explicitly so the hold
  /// never depends on structural fingerprints of the outcome (task type,
  /// null task).
  final bool requiresDependencyHold;
  final StepValidationFailure? validationFailure;

  /// Typed failure the dispatching host chose for a `failed` outcome, and the
  /// sole input to the step-retry early stop. Null for every other outcome.
  final WorkflowStepRetryFailure? retryFailure;

  const new({
    required this.step,
    this.task,
    this.outputs = const {},
    this.tokenCount = 0,
    this.tokenUsageComplete = true,
    this.accountingReadError = false,
    this.accountingStop = false,
    this.accountingKnownBeforeReadError = 0,
    required this.success,
    this.executionError = false,
    this.error,
    this.outcome,
    this.outcomeReason,
    this.awaitingApproval = false,
    this.requiresDependencyHold = false,
    this.validationFailure,
    this.retryFailure,
  });
}

/// Result of a map/fan-out step execution.
final class MapStepResult {
  final List<dynamic> results;
  final int totalTokens;
  final bool tokenUsageComplete;

  /// Typed reason the aggregate failed; null exactly when it succeeded.
  final WorkflowFailure? failure;

  const new({required this.results, required this.totalTokens, this.tokenUsageComplete = true, this.failure});

  /// Derived, not stored: a failed aggregate is exactly one that named a
  /// [failure], so no aggregate can fail without a vocabulary value.
  bool get success => failure == null;

  /// Operator-facing failure message, carried by [failure].
  String? get error => failure?.message;
}

final class StepExecutionContext {
  final WorkflowTaskService taskService;
  final EventBus eventBus;
  final KvService kvService;
  final WorkflowRunRepository repository;
  final GateEvaluator gateEvaluator;
  final ContextExtractor contextExtractor;
  final WorkflowTurnAdapter? turnAdapter;
  final SkillIntrospector? skillIntrospector;
  final ProviderAuthPreflight? providerAuthPreflight;
  final WorkflowSkillPreflightConfig skillPreflightConfig;
  final TaskRepository? taskRepository;
  final AgentExecutionRepository? agentExecutionRepository;
  final WorkflowStepExecutionRepository? workflowStepExecutionRepository;
  final ExecutionRepositoryTransactor? executionTransactor;

  /// The writer of the `system` row a policy-approved gate appends; `null` where no feedback store is kept.
  final WorkflowGateFeedback? gateFeedback;
  final ProjectService? projectService;
  final String? defaultWorkspaceRoot;
  final String? dataDir;
  final WorkflowTemplateEngine? templateEngine;
  final WorkflowGitPort? workflowGitPort;
  final SkillPromptBuilder? skillPromptBuilder;
  final WorkflowRoleDefaults roleDefaults;
  final Map<String, String>? hostEnvironment;
  final List<String> bashStepEnvAllowlist;
  final List<String> bashStepExtraStripPatterns;

  /// Platform policy used by host-executed bash steps.
  final PlatformCapabilities platformCapabilities;

  /// Optional executable-lookup effect override for bash-step hosts and tests.
  final ExecutableLookupExecutor? executableLookupExecutor;

  /// Lifecycle owner for Bash subprocesses started by this workflow service.
  final BashProcessOwner bashProcessOwner;
  final Uuid uuid;
  final WorkflowRun? run;
  final WorkflowDefinition? definition;
  final WorkflowContext? workflowContext;

  new({
    required this.taskService,
    required this.eventBus,
    required this.kvService,
    required this.repository,
    required this.gateEvaluator,
    required this.contextExtractor,
    this.turnAdapter,
    this.skillIntrospector,
    this.providerAuthPreflight,
    this.skillPreflightConfig = const WorkflowSkillPreflightConfig(),
    this.taskRepository,
    this.agentExecutionRepository,
    this.workflowStepExecutionRepository,
    this.executionTransactor,
    this.gateFeedback,
    this.projectService,
    this.defaultWorkspaceRoot,
    this.dataDir,
    this.templateEngine,
    this.workflowGitPort,
    this.skillPromptBuilder,
    this.roleDefaults = const WorkflowRoleDefaults(),
    this.hostEnvironment,
    this.bashStepEnvAllowlist = BashStepPolicy.defaultEnvAllowlist,
    this.bashStepExtraStripPatterns = const <String>[],
    PlatformCapabilities? platformCapabilities,
    this.executableLookupExecutor,
    BashProcessOwner? bashProcessOwner,
    Uuid? uuid,
    this.run,
    this.definition,
    this.workflowContext,
  }) : platformCapabilities = platformCapabilities ?? PlatformCapabilities(),
       bashProcessOwner = bashProcessOwner ?? BashProcessOwner(),
       uuid = uuid ?? const Uuid();

  StepExecutionContext configured({
    required String dataDir,
    required StepPromptConfiguration promptConfiguration,
    required WorkflowRoleDefaults roleDefaults,
    required BashStepPolicy bashStepPolicy,
    required Uuid uuid,
  }) {
    return StepExecutionContext(
      taskService: taskService,
      eventBus: eventBus,
      kvService: kvService,
      repository: repository,
      gateEvaluator: gateEvaluator,
      contextExtractor: contextExtractor,
      turnAdapter: turnAdapter,
      skillIntrospector: skillIntrospector,
      providerAuthPreflight: providerAuthPreflight,
      skillPreflightConfig: skillPreflightConfig,
      taskRepository: taskRepository,
      agentExecutionRepository: agentExecutionRepository,
      workflowStepExecutionRepository: workflowStepExecutionRepository,
      executionTransactor: executionTransactor,
      gateFeedback: gateFeedback,
      projectService: projectService,
      defaultWorkspaceRoot: defaultWorkspaceRoot,
      dataDir: dataDir,
      templateEngine: promptConfiguration.templateEngine,
      workflowGitPort: workflowGitPort,
      skillPromptBuilder: promptConfiguration.skillPromptBuilder,
      roleDefaults: roleDefaults,
      hostEnvironment: bashStepPolicy.hostEnvironment,
      bashStepEnvAllowlist: List.unmodifiable(bashStepPolicy.envAllowlist),
      bashStepExtraStripPatterns: List.unmodifiable(bashStepPolicy.extraStripPatterns),
      platformCapabilities: platformCapabilities,
      executableLookupExecutor: executableLookupExecutor,
      bashProcessOwner: bashProcessOwner,
      uuid: uuid,
      run: run,
      definition: definition,
      workflowContext: workflowContext,
    );
  }

  StepExecutionContext scoped({
    required WorkflowRun run,
    required WorkflowDefinition definition,
    required WorkflowContext workflowContext,
  }) {
    return StepExecutionContext(
      taskService: taskService,
      eventBus: eventBus,
      kvService: kvService,
      repository: repository,
      gateEvaluator: gateEvaluator,
      contextExtractor: contextExtractor,
      turnAdapter: turnAdapter,
      skillIntrospector: skillIntrospector,
      providerAuthPreflight: providerAuthPreflight,
      skillPreflightConfig: skillPreflightConfig,
      taskRepository: taskRepository,
      agentExecutionRepository: agentExecutionRepository,
      workflowStepExecutionRepository: workflowStepExecutionRepository,
      executionTransactor: executionTransactor,
      gateFeedback: gateFeedback,
      projectService: projectService,
      defaultWorkspaceRoot: defaultWorkspaceRoot,
      dataDir: dataDir,
      templateEngine: templateEngine,
      workflowGitPort: workflowGitPort,
      skillPromptBuilder: skillPromptBuilder,
      roleDefaults: roleDefaults,
      hostEnvironment: hostEnvironment,
      bashStepEnvAllowlist: bashStepEnvAllowlist,
      bashStepExtraStripPatterns: bashStepExtraStripPatterns,
      platformCapabilities: platformCapabilities,
      executableLookupExecutor: executableLookupExecutor,
      bashProcessOwner: bashProcessOwner,
      uuid: uuid,
      run: run,
      definition: definition,
      workflowContext: workflowContext,
    );
  }
}

final class StepPromptConfiguration {
  final WorkflowTemplateEngine templateEngine;
  final SkillPromptBuilder skillPromptBuilder;

  new({
    WorkflowTemplateEngine? templateEngine,
    SkillPromptBuilder? skillPromptBuilder,
    PromptAugmenter? promptAugmenter,
    HarnessFactory? harnessFactory,
  }) : templateEngine = templateEngine ?? WorkflowTemplateEngine(),
       skillPromptBuilder =
           skillPromptBuilder ??
           SkillPromptBuilder(
             augmenter: promptAugmenter ?? const PromptAugmenter(),
             harnessFactory: (harnessFactory ?? HarnessFactory())..warnIfEmpty(context: 'WorkflowExecutor'),
           );
}

final class BashStepPolicy {
  static const defaultEnvAllowlist = <String>[
    'PATH',
    'HOME',
    'LANG',
    'LC_*',
    'TZ',
    'USER',
    'SHELL',
    'TERM',
    'TMPDIR',
    'TMP',
    'TEMP',
  ];

  final Map<String, String>? hostEnvironment;
  final List<String> envAllowlist;
  final List<String> extraStripPatterns;

  const new({
    this.hostEnvironment,
    this.envAllowlist = defaultEnvAllowlist,
    this.extraStripPatterns = const <String>[],
  });
}
