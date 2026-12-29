import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRecordImprovementProposals;

import '../improvement/improvement_intake.dart';
import '../improvement/improvement_publisher.dart';
import '../improvement/improvement_run_completion.dart';
import '../improvement/improvement_signal_reader.dart';
import '../improvement/improvement_start_guard.dart';
import '../task/pr_creator.dart';
import 'project_wiring.dart';
import 'service_wiring.dart' show publishWorkflowBranchWithProjectAuth;
import 'storage_wiring.dart';
import 'task_wiring.dart';

/// The improvement workflow's host side: the proposal record, the trusted-signal reader, the intake, the start guard
/// and the run completion.
///
/// The record, reader and intake are built on the PostgreSQL task backend only; a file-store composition has none of
/// them, so the signals tool answers `improvement_not_enabled`, the start guard refuses an improvement start, and no
/// completion is handed to the workflow engine.
final class ImprovementWiring {
  /// The one set of pieces for [storage]'s composition, built on first use.
  ///
  /// Keyed by the storage wiring every composition step is handed, so each consumer reaches the same instance without
  /// another parameter through `service_wiring.dart`. Call it only after `StorageWiring.wire` has run: before that the
  /// backend is unknown, and the empty result would be kept for the composition.
  factory of(StorageWiring storage) => _byStorage[storage] ??= ImprovementWiring._wire(storage);

  static final _byStorage = Expando<ImprovementWiring>('ImprovementWiring');

  /// Builds the pieces on [storage]'s hosted task backend, or none for a standalone composition.
  factory _wire(StorageWiring storage) {
    final backend = storage.hostedTaskBackend;
    final feedback = storage.reviewFeedbackRepository;
    if (backend == null || feedback == null) {
      return ImprovementWiring._(
        storage: storage,
        startGuard: ImprovementStartGuard(storage.workflowRunRepository, hasProposalStore: false),
      );
    }
    return ImprovementWiring._(
      storage: storage,
      startGuard: ImprovementStartGuard(storage.workflowRunRepository, hasProposalStore: true),
      proposals: ImprovementProposalRepository(backend),
      signals: ImprovementSignalReader(
        storage.workflowRunRepository,
        storage.taskRepository,
        storage.agentExecutionRepository,
        storage.taskEventService,
        feedback,
      ),
      intake: ImprovementIntake(backend),
    );
  }

  new _({required StorageWiring storage, required this.startGuard, this.proposals, this.signals, this.intake})
    : _storage = storage;

  final StorageWiring _storage;
  final ImprovementStartGuard startGuard;
  final ImprovementProposalRepository? proposals;
  final ImprovementSignalReader? signals;
  final ImprovementIntake? intake;

  /// The completion the workflow engine hands an improvement run's proposals to, or `null` without a proposal store.
  ///
  /// Its publisher opens pull requests through [project]'s checkouts and [task]'s push service, with [prCreator] in
  /// place of [task]'s when given; a composition with a [localFallbackDir] (the zero-server lane) opens none.
  WorkflowRecordImprovementProposals? recorder(
    ProjectWiring project,
    TaskWiring task,
    PrCreator? prCreator,
    String? localFallbackDir,
  ) {
    final (proposals, intake) = (this.proposals, this.intake);
    if (proposals == null || intake == null) return null;
    final publisher = ImprovementPublisher(
      proposals: proposals,
      projectService: project.projectService,
      credentials: _storage.config.credentials,
      baseUrl: _storage.config.server.baseUrl,
      publishesNothing: localFallbackDir != null,
      publishBranch: ({required runId, required projectId, required branch, required pullRequest}) =>
          publishWorkflowBranchWithProjectAuth(
            runId: runId,
            projectId: projectId,
            branch: branch,
            pullRequestBase: null,
            projectService: project.projectService,
            taskService: _storage.taskService,
            remotePushService: task.remotePushService,
            prCreator: prCreator ?? task.prCreator,
            pullRequest: pullRequest,
          ),
    );
    return ImprovementRunCompletion(intake: intake, publish: publisher.publish).record;
  }
}
