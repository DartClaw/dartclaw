import 'package:dartclaw_core/dartclaw_core.dart';

import '../improvement/improvement_intake.dart';
import '../improvement/improvement_signal_reader.dart';
import 'storage_wiring.dart';

/// The improvement workflow's host side: the proposal record, the trusted-signal reader and the intake.
///
/// Built on the PostgreSQL task backend only; a file-store composition has none of them, and the signals tool then
/// answers `improvement_not_enabled`.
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
    if (backend == null || feedback == null) return const ImprovementWiring._();
    return ImprovementWiring._(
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

  const new _({this.proposals, this.signals, this.intake});

  final ImprovementProposalRepository? proposals;
  final ImprovementSignalReader? signals;
  final ImprovementIntake? intake;
}
