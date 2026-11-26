/// Where an improvement proposal stands.
enum ImprovementProposalState {
  /// Raised and not yet resolved.
  open,

  /// Its pull request merged, or the operator filed its issue draft or applied its patch draft.
  approved,

  /// Its pull request closed without a merge, or the operator dismissed its draft.
  rejected;

  /// The state stored as [name], or `null` when no state has that name.
  static ImprovementProposalState? tryParse(String name) => values.asNameMap()[name];
}

/// How a proposal was published; a proposal with no kind is not published yet.
enum ImprovementProposalKind {
  pullRequest('pull_request'),
  issueDraft('issue_draft'),
  patchDraft('patch_draft');

  /// The stored and serialized spelling.
  final String wireName;

  new(this.wireName);

  /// Who decides the proposal's state: `github` for a pull request, `operator` for either draft.
  String get stateSource => this == pullRequest ? 'github' : 'operator';

  /// The kind spelled [name], or `null` when no kind has that spelling.
  static ImprovementProposalKind? tryParse(String name) => values.where((value) => value.wireName == name).firstOrNull;
}

/// What a proposal changes: a file in the project, or an AndThen skill.
enum ProposalTargetKind {
  projectFile('project_file'),
  andthenSkill('andthen_skill');

  /// The stored and serialized spelling.
  final String wireName;

  new(this.wireName);

  /// The kind spelled [name], or `null` when no kind has that spelling.
  static ProposalTargetKind? tryParse(String name) => values.where((value) => value.wireName == name).firstOrNull;
}

/// The file or skill a proposal changes.
final class ProposalTarget {
  /// Creates a target; [value] is a project-relative POSIX path for [ProposalTargetKind.projectFile], else a skill
  /// name.
  const new({required this.kind, required this.value});

  final ProposalTargetKind kind;
  final String value;

  /// The form two targets are compared in: [normalizePattern] of [value], a path also without a leading `./`.
  String get key {
    final normalized = normalizePattern(value);
    return kind == ProposalTargetKind.projectFile && normalized.startsWith('./') ? normalized.substring(2) : normalized;
  }

  /// Whether [other] names the same file or skill.
  bool sameAs(ProposalTarget other) => kind == other.kind && key == other.key;

  Map<String, Object?> toJson() => {'kind': kind.wireName, 'value': value};
}

/// Whether a cited run is a standalone task or a workflow run.
enum CitedRunKind {
  task,
  workflow;

  /// The kind stored as [name], or `null` when no kind has that name.
  static CitedRunKind? tryParse(String name) => values.asNameMap()[name];
}

/// One distinct run behind a pattern: a standalone task, or a workflow run with its child tasks counted as it.
final class CitedRun {
  /// Creates a citation; [signalAt] is kept in UTC.
  new({required this.id, required this.kind, required DateTime signalAt}) : signalAt = signalAt.toUtc();

  /// Parses the stored form [toJson] writes.
  factory fromJson(Map<String, dynamic> json) => CitedRun(
    id: json['id'] as String,
    kind: CitedRunKind.tryParse(json['kind'] as String) ?? (throw FormatException('Unknown cited run kind', json)),
    signalAt: DateTime.parse(json['signal_at'] as String),
  );

  final String id;
  final CitedRunKind kind;

  /// The time of this run's newest signal supplied to the citing run.
  final DateTime signalAt;

  Map<String, Object?> toJson() => {'id': id, 'kind': kind.name, 'signal_at': signalAt.toIso8601String()};
}

/// A proposal the host raised from at least 3 distinct cited runs.
final class ImprovementProposal {
  /// Creates a proposal record; every time is kept in UTC.
  new({
    required this.id,
    required this.projectId,
    required this.runId,
    required this.pattern,
    required this.problem,
    required this.fix,
    required this.target,
    required this.citedRuns,
    required this.evidenceCount,
    this.kind,
    this.url,
    this.draftBody,
    this.state = ImprovementProposalState.open,
    this.remoteStatus,
    DateTime? stateRefreshedAt,
    required DateTime createdAt,
    DateTime? resolvedAt,
  }) : stateRefreshedAt = stateRefreshedAt?.toUtc(),
       createdAt = createdAt.toUtc(),
       resolvedAt = resolvedAt?.toUtc();

  /// A v4 UUID.
  final String id;
  final String projectId;

  /// The improvement run that raised it.
  final String runId;

  /// The pattern's name, in [normalizePattern] form.
  final String pattern;
  final String problem;
  final String fix;
  final ProposalTarget target;
  final List<CitedRun> citedRuns;
  final int evidenceCount;

  /// How it was published; `null` until it is.
  final ImprovementProposalKind? kind;

  /// The pull request's URL, or a filed issue's.
  final String? url;

  /// The issue draft's or patch draft's body.
  final String? draftBody;
  final ImprovementProposalState state;

  /// GitHub's last answer for the pull request: `open`, `merged`, `closed` or `not_found`.
  final String? remoteStatus;

  /// When [remoteStatus] was last read.
  final DateTime? stateRefreshedAt;
  final DateTime createdAt;

  /// When [state] left [ImprovementProposalState.open].
  final DateTime? resolvedAt;

  /// Who decides [state], or `null` while the proposal is unpublished.
  String? get stateSource => kind?.stateSource;
}

/// A pattern cited by fewer than 3 counted runs, kept per project so later runs can add to it.
///
/// A row with no runs records only that the pattern's last proposal was rejected at [lastRejectedAt]; runs whose
/// newest supplied signal is not later than that time no longer count for it.
final class HeldBackPattern {
  /// Creates a held-back record; times are kept in UTC.
  new({
    required this.projectId,
    required this.pattern,
    required this.target,
    this.problem = '',
    this.citedRuns = const [],
    DateTime? lastRejectedAt,
    required DateTime updatedAt,
  }) : lastRejectedAt = lastRejectedAt?.toUtc(),
       updatedAt = updatedAt.toUtc();

  final String projectId;

  /// The pattern's name, in [normalizePattern] form.
  final String pattern;
  final ProposalTarget target;

  /// The latest wording of the problem.
  final String problem;
  final List<CitedRun> citedRuns;
  final DateTime? lastRejectedAt;
  final DateTime updatedAt;
}

/// The kinds of trusted signal the improvement workflow reads.
enum ImprovementSignalKind {
  /// A review-feedback row whose resolver is `admin`.
  feedback('feedback'),

  /// A failed workflow run.
  runFailed('run_failed'),

  /// A failed workflow child task.
  stepFailed('step_failed'),

  /// A task's recorded error, without its text.
  taskError('task_error'),

  /// A task put back in the queue to retry.
  taskRetry('task_retry');

  /// The serialized spelling.
  final String wireName;

  new(this.wireName);
}

/// One trusted signal, as the host supplies it to the proposer.
///
/// Only a feedback signal carries [text]: failure signals carry their kind, run, step and time, because error text
/// holds harness and tool output.
final class ImprovementSignal {
  /// Creates a signal; [at] is kept in UTC.
  new({
    required this.id,
    required this.kind,
    required this.run,
    this.taskId,
    this.stepId,
    this.resolution,
    this.failureKind,
    this.text,
    required DateTime at,
  }) : at = at.toUtc();

  /// `<kind>:<source id>`.
  final String id;
  final ImprovementSignalKind kind;

  /// The distinct run the signal belongs to, with [CitedRun.signalAt] at [at].
  final CitedRun run;
  final String? taskId;
  final String? stepId;

  /// A feedback row's resolution wire name.
  final String? resolution;

  /// The failure-kind key the host last recorded for the task, where it recorded one.
  final String? failureKind;

  /// A feedback row's text, cut to 2,000 characters.
  final String? text;
  final DateTime at;
}

/// What one improvement run was supplied: its project's watermark is the latest [readUntil] among completed supplies.
final class SignalSupply {
  /// Creates a supply record; times are kept in UTC.
  new({
    required this.runId,
    required this.projectId,
    required DateTime readUntil,
    required this.runs,
    this.aliases = const {},
    required DateTime readAt,
    DateTime? completedAt,
  }) : readUntil = readUntil.toUtc(),
       readAt = readAt.toUtc(),
       completedAt = completedAt?.toUtc();

  /// The improvement run that read the signals.
  final String runId;
  final String projectId;

  /// The end of the window read; the next completed run reads after it.
  final DateTime readUntil;

  /// The distinct runs supplied, by id.
  final Map<String, CitedRun> runs;

  /// Workflow child task id → its workflow run id, so a child's id cites its parent.
  final Map<String, String> aliases;
  final DateTime readAt;

  /// When the run's intake completed; only a completed supply moves the watermark.
  final DateTime? completedAt;
}

/// The comparison form of a pattern name or target: trimmed, lowercased, whitespace runs collapsed to one space.
String normalizePattern(String value) => value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
