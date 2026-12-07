import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun, validateArgumentSafePath;
import 'package:logging/logging.dart';

import 'improvement_intake.dart';
import 'improvement_publisher.dart';

/// Whether [path] is a project file an improvement proposal may rewrite: a workflow definition directly in
/// `workflows/` (the registry loads that directory non-recursively, and `.yaml` only), or a file of a project-local
/// skill under `.claude/skills/<skill>/` or `.agents/skills/<skill>/` other than a DartClaw-managed `dartclaw-*` one.
bool isImprovementTargetPath(String path) {
  try {
    validateArgumentSafePath(path, fieldName: 'target', rawPath: path);
  } on FormatException {
    return false;
  }
  final segments = path.split('/');
  if (segments.any((segment) => segment.isEmpty || segment == '.')) return false;
  return switch (segments) {
    ['workflows', final name] => name.endsWith('.yaml') && name.length > '.yaml'.length,
    ['.claude' || '.agents', 'skills', final skill, _, ...] => !skill.startsWith('dartclaw-'),
    _ => false,
  };
}

/// An admitted proposal entry: its index in the run's output, its intake candidate and its project file's content.
typedef _AdmittedEntry = ({int index, ProposalCandidate candidate, String? content});

final _andthenSkillName = RegExp(r'^andthen:[a-z0-9]+(?:-[a-z0-9]+)*$');

/// Completes an improvement run on the host: refuses what may not reach the intake, decides the rest through
/// [ImprovementIntake], publishes each raised proposal not yet published, and returns the run report.
///
/// The report is the value stored under the run's `_improvement` context key: `repeated`, and the `raised`,
/// `held_back`, `duplicates` and `refused` lists, each entry naming its pattern and its outcome's reason. A raised
/// entry whose publishing threw has `published: null` and the error in `detail`.
final class ImprovementRunCompletion {
  /// Creates the completion; [publish] is [ImprovementPublisher.publish] outside tests.
  new({required ImprovementIntake intake, required ImprovementPublish publish}) : _intake = intake, _publish = publish;

  static final _log = Logger('ImprovementRunCompletion');

  final ImprovementIntake _intake;
  final ImprovementPublish _publish;

  /// Decides and publishes [proposals], the run's `improvement_proposals` entries, and answers [run]'s report.
  ///
  /// An intake failure throws, having stored nothing and moved no watermark. A publish failure does not throw: the
  /// intake has committed by then, so that proposal is reported unpublished and the others still publish. A repeated
  /// intake (a completion run again after a crash) publishes only the stored proposals still open and unpublished, each
  /// matched to its entry by normalized pattern and target; a dismissed one is reported unpublished with no detail.
  Future<Map<String, Object?>> record(WorkflowRun run, List<Map<String, Object?>> proposals) async {
    final refused = <Map<String, Object?>>[];
    final admitted = <_AdmittedEntry>[];
    for (final (index, entry) in proposals.indexed) {
      switch (_admit(entry)) {
        case _Admitted(:final candidate, :final content):
          admitted.add((index: index, candidate: candidate, content: content));
        case _NotAdmitted(:final reason, :final detail):
          refused.add({'index': index, 'pattern': entry['pattern'], 'reason': reason, 'detail': detail});
      }
    }

    final intake = await _intake.accept(runId: run.id, candidates: [for (final entry in admitted) entry.candidate]);
    final raised = <Map<String, Object?>>[];
    final heldBack = <Map<String, Object?>>[];
    final duplicates = <Map<String, Object?>>[];
    for (final outcome in intake.outcomes) {
      final source = switch (outcome.candidateIndex) {
        final int index => admitted[index],
        null => null,
      };
      switch (outcome) {
        case ProposalRaised(:final proposal):
          final content = (source ?? _matching(admitted, proposal))?.content;
          raised.add(await _raised(run, proposal, content: content));
        case ProposalHeldBack(:final pattern, :final target, :final count, :final sinceRejection):
          heldBack.add({
            'pattern': pattern,
            'target': target.toJson(),
            'count': count,
            'since_rejection': sinceRejection?.toUtc().toIso8601String(),
          });
        case ProposalDuplicate(:final openProposalId, :final newCitingRuns):
          duplicates.add({
            'pattern': source?.candidate.pattern,
            'target': source?.candidate.target.toJson(),
            'open_proposal_id': openProposalId,
            'new_citing_runs': [for (final cited in newCitingRuns) _citedRun(cited)],
          });
        case ProposalRefused(:final reason, :final detail):
          refused.add({
            'index': source?.index,
            'pattern': source?.candidate.pattern,
            'reason': _snakeCase(reason.name),
            'detail': detail,
          });
      }
    }
    refused.sort((a, b) => (a['index']! as int).compareTo(b['index']! as int));
    return {
      'repeated': intake.repeated,
      'raised': raised,
      'held_back': heldBack,
      'duplicates': duplicates,
      'refused': refused,
    };
  }

  /// The `detail` [report] holds for proposal [proposalId] when its publishing threw, else `null`.
  static String? publishFailure(Map<String, Object?> report, String proposalId) {
    if (report['raised'] case final List<Object?> raised) {
      for (final entry in raised) {
        if (entry case {'proposal_id': final String id, 'published': null, 'detail': final String detail}
            when id == proposalId) {
          return detail;
        }
      }
    }
    return null;
  }

  Future<Map<String, Object?>> _raised(WorkflowRun run, ImprovementProposal proposal, {String? content}) async {
    final entry = <String, Object?>{
      'proposal_id': proposal.id,
      'pattern': proposal.pattern,
      'target': proposal.target.toJson(),
      'cited_runs': [for (final cited in proposal.citedRuns) _citedRun(cited)],
    };
    final ImprovementPublication publication;
    try {
      publication = proposal.kind == null && proposal.state == ImprovementProposalState.open
          ? await _publish(run, proposal, content: content)
          : (kind: proposal.kind, url: proposal.url, draftReason: null);
    } catch (error, stackTrace) {
      _log.warning('Improvement proposal ${proposal.id}: not published', error, stackTrace);
      return {...entry, 'published': null, 'detail': 'Not published: $error'};
    }
    return {
      ...entry,
      'published': publication.kind?.wireName,
      'url': ?publication.url,
      'draft_reason': ?publication.draftReason?.wireName,
    };
  }

  /// [entry] as a candidate and its project file's content, or the reason and detail it is refused before the intake.
  ///
  /// [entry] has the `improvement_proposals` preset's shape: the step's finalizer envelope was validated against it
  /// strictly, failing the step on a mismatch. What remains here is what that schema cannot express: the project file
  /// policy, content being required for a project file only, and the AndThen skill name's form.
  static _Admission _admit(Map<String, Object?> entry) {
    final {'kind': kindName as String, 'value': value as String} = entry['target']! as Map<String, Object?>;
    final kind = ProposalTargetKind.tryParse(kindName)!;
    final content = entry['content'];
    switch (kind) {
      case ProposalTargetKind.projectFile:
        if (!isImprovementTargetPath(value)) return _NotAdmitted('path_not_allowed', value);
        if (content is! String || content.trim().isEmpty) return _NotAdmitted('invalid', 'Empty content for $value');
      case ProposalTargetKind.andthenSkill:
        if (!_andthenSkillName.hasMatch(value)) return _NotAdmitted('invalid', 'Not an AndThen skill name: "$value"');
    }
    final candidate = ProposalCandidate(
      pattern: entry['pattern']! as String,
      problem: entry['problem']! as String,
      fix: entry['fix']! as String,
      target: ProposalTarget(kind: kind, value: value),
      citedRunIds: (entry['cited_run_ids']! as List<Object?>).cast<String>(),
    );
    return _Admitted(candidate, kind == ProposalTargetKind.projectFile ? content as String : null);
  }

  /// The admitted entry a repeated intake's stored [proposal] came from.
  static _AdmittedEntry? _matching(List<_AdmittedEntry> admitted, ImprovementProposal proposal) => admitted
      .where(
        (entry) =>
            normalizePattern(entry.candidate.pattern) == proposal.pattern &&
            entry.candidate.target.sameAs(proposal.target),
      )
      .firstOrNull;

  static Map<String, Object?> _citedRun(CitedRun run) => {'id': run.id, 'kind': run.kind.name};

  static String _snakeCase(String name) => name.replaceAllMapped(RegExp('[A-Z]'), (m) => '_${m[0]!.toLowerCase()}');
}

sealed class _Admission {
  const new();
}

final class _Admitted extends _Admission {
  const new(this.candidate, this.content);

  final ProposalCandidate candidate;

  /// The project file's full new content; `null` for an AndThen skill.
  final String? content;
}

final class _NotAdmitted extends _Admission {
  const new(this.reason, this.detail);

  final String reason;
  final String detail;
}
