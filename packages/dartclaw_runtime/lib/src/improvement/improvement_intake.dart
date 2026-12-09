import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;
import 'package:uuid/uuid.dart';

/// One pattern the proposer reports, citing the runs behind it by the ids the signals tool handed out.
final class ProposalCandidate {
  /// Creates a candidate; [citedRunIds] are run ids, or a workflow child task's id standing for its run.
  const new({
    required this.pattern,
    required this.problem,
    required this.fix,
    required this.target,
    required this.citedRunIds,
  });

  final String pattern;
  final String problem;
  final String fix;
  final ProposalTarget target;
  final List<String> citedRunIds;
}

/// Why the intake refused a candidate.
enum ProposalRefusal {
  /// The run read no signals, so nothing it cites can be checked.
  noSignalsSupplied,

  /// A field is empty.
  invalid,

  /// A cited id was never supplied to the run.
  notSupplied,

  /// Two cited ids are one run.
  notDistinct,
}

/// What the intake did with one candidate.
sealed class ProposalOutcome {
  const new({this.candidateIndex});

  /// The candidate's position in the input; `null` on a repeated intake's report of an earlier raise.
  final int? candidateIndex;
}

/// A proposal stood and was stored.
final class ProposalRaised extends ProposalOutcome {
  const new(this.proposal, {super.candidateIndex});

  final ImprovementProposal proposal;
}

/// Fewer than 3 counted runs stand behind the pattern, so it is kept to grow across later runs.
final class ProposalHeldBack extends ProposalOutcome {
  const new({
    required this.pattern,
    required this.target,
    required this.count,
    this.sinceRejection,
    super.candidateIndex,
  });

  final String pattern;
  final ProposalTarget target;

  /// The distinct runs counted.
  final int count;

  /// When the pattern's last proposal was rejected; only runs with signals after it count.
  final DateTime? sinceRejection;
}

/// An open proposal already covers the pattern and target.
final class ProposalDuplicate extends ProposalOutcome {
  const new({required this.openProposalId, required this.newCitingRuns, super.candidateIndex});

  final String openProposalId;

  /// The cited runs the open proposal does not cite; they are reported, not added to it.
  final List<CitedRun> newCitingRuns;
}

/// The candidate cannot stand as cited.
final class ProposalRefused extends ProposalOutcome {
  const new(this.reason, this.detail, {super.candidateIndex});

  final ProposalRefusal reason;
  final String detail;
}

/// What one improvement run's intake decided.
final class ImprovementIntakeReport {
  const new({required this.runId, this.projectId, this.repeated = false, required this.outcomes});

  final String runId;

  /// The project the run read; `null` when it read no signals.
  final String? projectId;

  /// Whether the run's intake had already completed, so this one stored nothing and reports its earlier raises.
  final bool repeated;
  final List<ProposalOutcome> outcomes;
}

/// The one place improvement proposals are decided and created.
///
/// The evidence bar is host code (ADR-054): a proposal stands only on at least [evidenceThreshold] distinct runs, all
/// taken from the signals supplied to the citing run, and the watermark moves only when an intake completes.
class ImprovementIntake {
  /// Creates the intake on the shared task [_backend].
  const new(this._backend);

  /// Distinct runs a pattern needs before it becomes a proposal.
  static const evidenceThreshold = 3;

  final DatabaseBackend _backend;

  /// Decides [candidates] for [runId] in one transaction, then completes the run's supply so the project's
  /// watermark moves to what it read.
  ///
  /// A run that read no signals refuses every candidate and writes nothing. A run whose intake already completed
  /// writes nothing and reports its stored proposals with [ImprovementIntakeReport.repeated]. A failure rolls the
  /// whole intake back, watermark included.
  Future<ImprovementIntakeReport> accept({
    required String runId,
    required List<ProposalCandidate> candidates,
    DateTime? now,
  }) => _backend.transaction((tx) async {
    final at = (now ?? DateTime.now()).toUtc();
    final store = ImprovementProposalRepository(tx);
    final supply = await store.supplyFor(runId);
    if (supply == null) {
      return ImprovementIntakeReport(
        runId: runId,
        outcomes: [
          for (final (index, _) in candidates.indexed)
            ProposalRefused(
              ProposalRefusal.noSignalsSupplied,
              'Run $runId read no improvement signals',
              candidateIndex: index,
            ),
        ],
      );
    }
    if (supply.completedAt != null) {
      return ImprovementIntakeReport(
        runId: runId,
        projectId: supply.projectId,
        repeated: true,
        outcomes: [
          for (final proposal in await store.listProposals(runId: runId, limit: 1000)) ProposalRaised(proposal),
        ],
      );
    }
    final outcomes = <ProposalOutcome>[
      for (final (index, candidate) in candidates.indexed)
        await _decide(store, supply, candidate, index: index, at: at, runId: runId),
    ];
    await store.completeSupply(runId, at);
    return ImprovementIntakeReport(runId: runId, projectId: supply.projectId, outcomes: outcomes);
  });

  Future<ProposalOutcome> _decide(
    ImprovementProposalRepository store,
    SignalSupply supply,
    ProposalCandidate candidate, {
    required int index,
    required DateTime at,
    required String runId,
  }) async {
    final empty = [
      if (candidate.pattern.trim().isEmpty) 'pattern',
      if (candidate.problem.trim().isEmpty) 'problem',
      if (candidate.fix.trim().isEmpty) 'fix',
      if (candidate.target.value.trim().isEmpty) 'target',
      if (candidate.citedRunIds.isEmpty) 'cited runs',
    ];
    if (empty.isNotEmpty) {
      return ProposalRefused(ProposalRefusal.invalid, 'Empty ${empty.join(', ')}', candidateIndex: index);
    }

    final unknown = [
      for (final id in candidate.citedRunIds)
        if (_supplied(supply, id) == null) id,
    ];
    if (unknown.isNotEmpty) {
      return ProposalRefused(ProposalRefusal.notSupplied, 'Not supplied: ${unknown.join(', ')}', candidateIndex: index);
    }
    final cited = <String, CitedRun>{};
    for (final id in candidate.citedRunIds) {
      final run = _supplied(supply, id)!;
      if (cited.containsKey(run.id)) {
        return ProposalRefused(
          ProposalRefusal.notDistinct,
          id == run.id ? 'Run $id is cited twice' : 'Task $id is run ${run.id}, cited twice',
          candidateIndex: index,
        );
      }
      cited[run.id] = run;
    }

    final pattern = normalizePattern(candidate.pattern);
    final projectId = supply.projectId;
    final open = await store.findOpenProposal(projectId: projectId, pattern: pattern, target: candidate.target);
    if (open != null) {
      final known = {for (final run in open.citedRuns) run.id};
      return ProposalDuplicate(
        openProposalId: open.id,
        newCitingRuns: [
          for (final run in cited.values)
            if (!known.contains(run.id)) run,
        ],
        candidateIndex: index,
      );
    }

    final held = await store.heldPattern(projectId: projectId, pattern: pattern, target: candidate.target);
    final rejectedAt = held?.lastRejectedAt;
    final evidence = <String, CitedRun>{
      for (final run in [...?held?.citedRuns, ...cited.values])
        if (rejectedAt == null || run.signalAt.isAfter(rejectedAt)) run.id: run,
    };
    if (evidence.length < evidenceThreshold) {
      await store.upsertHeldPattern(
        HeldBackPattern(
          projectId: projectId,
          pattern: pattern,
          target: candidate.target,
          problem: candidate.problem,
          citedRuns: evidence.values.toList(growable: false),
          lastRejectedAt: rejectedAt,
          updatedAt: at,
        ),
      );
      return ProposalHeldBack(
        pattern: pattern,
        target: candidate.target,
        count: evidence.length,
        sinceRejection: rejectedAt,
        candidateIndex: index,
      );
    }
    final proposal = ImprovementProposal(
      id: const Uuid().v4(),
      projectId: projectId,
      runId: runId,
      pattern: pattern,
      problem: candidate.problem,
      fix: candidate.fix,
      target: candidate.target,
      citedRuns: evidence.values.toList(growable: false),
      evidenceCount: evidence.length,
      createdAt: at,
    );
    await store.insertProposal(proposal);
    await store.deleteHeldPattern(projectId: projectId, pattern: pattern, target: candidate.target);
    return ProposalRaised(proposal, candidateIndex: index);
  }

  /// The supplied run [id] names: a run id, or a workflow child task's id standing for its run.
  static CitedRun? _supplied(SignalSupply supply, String id) => supply.runs[id] ?? supply.runs[supply.aliases[id]];
}
