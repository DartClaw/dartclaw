/// Unified workflow parsing, registry, validation, and execution utilities.
library;

export 'src/generated/embedded_assets.g.dart' show embeddedWorkflowAssets;

export 'package:dartclaw_core/dartclaw_core.dart'
    show
        ArtifactKind,
        EventBus,
        KvService,
        LoopIterationCompletedEvent,
        MapIterationCompletedEvent,
        MapStepCompletedEvent,
        WorkflowSerializationEnactedEvent,
        MessageService,
        SessionService,
        ParallelGroupCompletedEvent,
        Task,
        TaskArtifact,
        TaskReviewReadyEvent,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowApprovalRequestedEvent,
        WorkflowApprovalResolvedEvent,
        WorkflowBudgetWarningEvent,
        WorkflowLifecycleEvent,
        WorkflowRunStatusChangedEvent,
        WorkflowStepCompletedEvent,
        WorkflowTaskService,
        atomicWriteJson;

export 'src/workflow/workflow_definition.dart'
    show
        ActionNode,
        ForeachNode,
        LoopNode,
        MergeResolveConfig,
        MergeResolveEscalation,
        OnErrorPolicy,
        OnFailurePolicy,
        OutputConfig,
        OutputFormat,
        OutputMode,
        ParallelGroupNode,
        StepConfigDefault,
        WorkflowDefinition,
        WorkflowGitArtifactsStrategy,
        WorkflowGitStrategy,
        WorkflowGitWorktreeStrategy,
        WorkflowLoop,
        WorkflowNode,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowGitWorktreeMode,
        WorkflowVariable;
export 'src/workflow/workflow_run.dart'
    show WorkflowExecutionCursor, WorkflowExecutionCursorNodeType, WorkflowRun, WorkflowWorktreeBinding;
export 'src/workflow/workflow_gate_feedback.dart' show workflowRunProjectId;
export 'src/workflow/workflow_cleanup_policy.dart' show workflowCleanupEnabledForRun;
export 'src/workflow/workflow_asset_source_resolver.dart' show WorkflowAssetSourceResolver;
export 'src/workflow/workflow_run_repository.dart' show WorkflowRunRepository, WorkflowRunChangeSource;
export 'src/storage/database_workflow_run_repository.dart' show DatabaseWorkflowRunRepository;
export 'src/storage/file_workflow_run_repository.dart' show FileWorkflowRunRepository;

export 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowStepExecutionRepository;

export 'src/workflow/workflow_runtime_artifacts_pruner.dart'
    show RuntimeArtifactsPruneAction, RuntimeArtifactsPruneReport, WorkflowRuntimeArtifactsPruner;
export 'src/workflow/workflow_task_binding_coordinator.dart' show WorkflowTaskBindingCoordinator;

export 'src/workflow/context_extractor.dart' show ContextExtractor, StructuredOutputFallbackRecorder;
export 'src/workflow/gate_evaluator.dart' show GateEvaluator, GateUnproducedOutputFailure;
export 'src/workflow/map_context.dart' show MapContext;
export 'src/workflow/missing_artifact_failure.dart' show MissingArtifactFailure;
export 'src/workflow/output_resolver.dart' show FileSystemOutput, InlineOutput, OutputResolver;
export 'src/workflow/produced_artifact_resolver.dart'
    show
        ProducedArtifactResolver,
        ProducedArtifacts,
        StorySpecPathResolution,
        resolveStorySpecPathAgainstPlanDir,
        resolveStorySpecPaths;
export 'src/workflow/execution_envelope_schema.dart' show buildFinalizerPrompt;
export 'src/workflow/prompt_augmenter.dart' show PromptAugmenter;
export 'src/workflow/schema_presets.dart'
    show
        SchemaPreset,
        defaultOutputResolverFor,
        diffSummaryPreset,
        findingsCountPreset,
        gatingFindingsCountPreset,
        improvementProposalsPreset,
        narrativeTextPreset,
        nonNegativeIntegerPreset,
        outputResolverFor,
        reviewReportPathPreset,
        schemaPresets,
        storySpecsPreset,
        validationSummaryPreset,
        verdictPreset;
export 'src/workflow/schema_validator.dart' show SchemaValidator;
export 'src/workflow/workflow_schema_emitter.dart' show renderWorkflowJsonSchema;
export 'src/workflow/path_safety_policy.dart' show validateArgumentSafePath;
export 'src/skills/cli_skill_introspector.dart'
    show CliSkillIntrospector, SkillProbeEnvironmentBuilder, SkillProbeRunner;
export 'src/skills/provider_probe_environment.dart' show ProviderProbeEnvironment;
export 'src/skills/provider_auth_preflight.dart'
    show
        AuthProbeEnvironmentBuilder,
        AuthProbeRunner,
        CliProviderAuthPreflight,
        ProviderAuthPreflight,
        ProviderAuthResult;
export 'src/workflow/skill_introspector.dart'
    show
        PluginState,
        PluginVisibility,
        RequiredSkillPlugin,
        SkillIntrospector,
        SkillPluginRemedies,
        WorkflowPreflightException,
        WorkflowSkillPreflightConfig,
        skillIntrospectionPrompt;
export 'src/workflow/workflow_skill_preflight.dart'
    show WorkflowSkillCheckResult, WorkflowSkillCheckWarning, checkWorkflowSkillRefs;
export 'src/workflow/skill_prompt_builder.dart' show SkillPromptBuilder;
export 'src/workflow/agent_step_projection.dart' show AgentStepProjection, projectAgentSteps;
export 'src/workflow/step_config_resolver.dart'
    show
        EffectiveStepConfig,
        ResolvedStepConfig,
        StepLaunchDefaults,
        StepValue,
        StepValueSource,
        WorkflowRoleDefault,
        WorkflowRoleDefaults,
        globMatchStepId,
        resolveEffectiveStepConfig,
        resolveStepConfig,
        syntheticWorkflowSkillSteps; // retained: consumed by CLI validation/wiring and workflow barrel tests
export 'src/workflow/workflow_execution_surface_hold.dart' show WorkflowExecutionSurfaceHold, workflowApprovedCandidate;
export 'src/workflow/workflow_output_contract.dart' show workflowExecutionSurfaceHoldKey, workflowFinalBranchKey;
export 'src/workflow/workflow_context.dart' show WorkflowContext, unproducedKeysSystemPrefix;
export 'src/workflow/workflow_definition_parser.dart' show WorkflowDefinitionParser;
export 'src/workflow/workflow_definition_resolver.dart' show WorkflowDefinitionResolver;
export 'src/workflow/workflow_definition_source.dart'
    show
        WorkflowDefinitionLoadException,
        WorkflowDefinitionOrigin,
        WorkflowDefinitionSource,
        WorkflowSource,
        WorkflowSummary; // retained: injected as host-facing definition lookup seam
export 'src/workflow/workflow_definition_validator.dart'
    show WorkflowValidationError, WorkflowValidationErrorType, ValidationReport, WorkflowDefinitionValidator;
export 'src/workflow/merge_resolve_attempt_artifact.dart' show MergeResolveAttemptArtifact;
export 'src/workflow/workflow_executor.dart' show WorkflowExecutor;
export 'src/workflow/workflow_git_port.dart'
    show
        GitStatus,
        WorkflowGitCommit,
        WorkflowGitException,
        WorkflowGitMergeStrategy,
        WorkflowGitPort,
        isWorkflowOwnedBranch,
        resolveIntegrationBranchName;
export 'src/workflow/workflow_output_contract.dart'
    show
        StepOutcomePayload,
        executionEnvelopeMarkerKey,
        executionEnvelopeOutputsKey,
        executionEnvelopeStepOutcomeKey,
        executionEnvelopeVersion,
        executionEnvelopeDeclaredOutputKeys,
        isExecutionEnvelope,
        reservedEnvelopeOutputKeys,
        stepOutcomeClose,
        stepOutcomeOpen,
        stepOutcomeTag,
        parseStepOutcomePayload,
        stepOutcomeRegExp;
export 'src/workflow/follow_up_draft.dart' show WorkflowFollowUp, WorkflowFollowUpLabel, workflowFollowUp;
export 'src/workflow/improvement_proposals.dart'
    show
        WorkflowRecordImprovementProposals,
        definitionRecordsImprovementProposals,
        workflowImprovementContextKey,
        workflowImprovementReport;
export 'src/workflow/workflow_registry.dart' show WorkflowExclusion, WorkflowRegistry;
export 'src/workflow/bash_process_owner.dart' show BashProcessOwner;
export 'src/workflow/workflow_failure.dart'
    show
        WorkflowEscalatedHardFailure,
        WorkflowFailure,
        WorkflowForeachControllerFailure,
        WorkflowIterationBlockedHold,
        WorkflowIterationCancelled,
        WorkflowIterationFailure,
        WorkflowLegacyIterationStateFailure,
        WorkflowModelDeclaredFailure,
        WorkflowOutputValidationFailure,
        WorkflowPromotionConflictFailure,
        WorkflowPromotionFailure,
        WorkflowSerializeRemainingSettleTimeout,
        WorkflowStepRetryFailure,
        WorkflowTaskTerminalStatusFailure,
        workflowFailureFromPersisted,
        workflowFailureKinds;
export 'src/workflow/workflow_runner_types.dart'
    show
        BashStepPolicy,
        ExecutableLookupExecutor,
        ExecutableLookupResult,
        MapStepResult,
        StepExecutionContext,
        StepOutcome,
        StepPromptConfiguration,
        StepValidationFailure,
        StorySpecOutputValidation,
        isSupportedWorkflowRunnerNode;
export 'src/workflow/workflow_task_config.dart' show WorkflowTaskConfig;
export 'src/workflow/workflow_approval_interaction.dart'
    show
        WorkflowApprovalExpectation,
        WorkflowApprovalInteraction,
        WorkflowApprovalPost,
        WorkflowApprovalRefusal,
        WorkflowApprovalRefused,
        WorkflowApprovalResolution,
        WorkflowApprovalResolver,
        WorkflowApprovalSource,
        workflowApprovalInteractionContextKey,
        workflowRevisionContextKey;
export 'src/workflow/workflow_publish_choice.dart'
    show
        WorkflowPublishChoice,
        isInlineWorkflowRun,
        workflowLocalEndingAvailable,
        workflowLocalEndingUnavailable,
        workflowPublishChoiceKey,
        workflowPublishLocalEndingKey,
        workflowPublishLocalReasonKey;
export 'src/workflow/workflow_pull_request.dart'
    show
        WorkflowPullRequest,
        WorkflowPullRequestAttachment,
        WorkflowPullRequestHandoff,
        pullRequestAttachmentExtensions,
        pullRequestAttachmentMaxBytes,
        pullRequestAttachmentMaxCount,
        pullRequestHandoffFileName,
        readPullRequestHandoff,
        workflowPullRequestFrom;
export 'src/workflow/workflow_service.dart'
    show WorkflowService, missingRequiredWorkflowVariables, missingRequiredWorkflowVariablesMessage;
export 'src/workflow/workflow_service_deps.dart'
    show WorkflowGitContext, WorkflowPersistencePorts, WorkflowServiceOptions;
export 'src/workflow/workflow_turn_adapter.dart'
    show
        WorkflowExecuteTurn,
        WorkflowGitIntegrationBranchResult,
        WorkflowGitLandingResult,
        WorkflowGitPromotionConflict,
        WorkflowGitPromotionHeld,
        WorkflowGitPromotionError,
        WorkflowGitPromotionResult,
        WorkflowGitPromotionSerializeRemaining,
        WorkflowGitPromotionSuccess,
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowStartResolution,
        WorkflowTurnAdapter,
        WorkflowTurnOutcome; // retained: host-injected workflow turn/git bridge seam
export 'src/workflow/workflow_view_helpers.dart'
    show
        buildLoopInfo,
        formatContextForDisplay,
        stepStatusFromTask,
        workflowBlockedOutcomeSummary,
        workflowCanApprove,
        workflowCanReject,
        workflowCanResume,
        workflowCanRetry,
        workflowContextValue,
        WorkflowRevisionState,
        workflowRevisionState,
        workflowStatusBadgeClass,
        workflowStatusLabel;

export 'src/skills/workspace_skill_inventory.dart' show WorkspaceSkillInventory;

export 'src/workflow/bash_step_runner.dart'
    show
        BashShellInvocation,
        PosixProcessInspectionException,
        posixProcessIdentity,
        selectBashShell,
        terminateProcessIdentities;
