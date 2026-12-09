/// How a review round was resolved: three task actions and three gate outcomes.
enum ReviewFeedbackResolution {
  accept('accept'),
  reject('reject'),
  pushBack('push_back'),
  approved('approved'),
  rejected('rejected'),
  changesRequested('changes_requested');

  /// The stored and serialized spelling.
  final String wireName;

  new(this.wireName);

  /// The resolution spelled [name], or `null` when no resolution has that spelling.
  static ReviewFeedbackResolution? tryParse(String name) => values.where((value) => value.wireName == name).firstOrNull;
}

/// Who resolved a review round, by trust class.
///
/// `admin` is the web UI, CLI, HTTP API or an administrator channel sender; `channel` any other channel sender;
/// `agent` or `mcp` a tool call; `system` an automatic resolution; `unknown` a backfilled row.
enum ReviewResolverKind {
  admin,
  channel,
  agent,
  mcp,
  system,
  unknown;

  /// The kind named [name], or `null` when no kind has that name.
  static ReviewResolverKind? tryParse(String name) => values.asNameMap()[name];
}

/// The resolver of one review round.
final class ReviewResolver {
  const new({required this.kind, required this.surface, this.id, this.displayName});

  /// The resolver's trust class.
  final ReviewResolverKind kind;

  /// Where the resolution arrived: `web`, `cli`, `api`, `mcp`, `system`, a channel type such as `slack`, or
  /// `unknown` for backfilled rows.
  final String surface;

  /// The resolver's identity on [surface], such as a channel sender id; `null` where the surface carries none.
  final String? id;

  /// The resolver's display name, when the surface supplies one.
  final String? displayName;
}

/// The resolver of an automatic resolution, for task reviews and gates alike: an `auto-accept` review mode (every
/// workflow child task has it), a `worktree-only` task without a worktree, `tasks.completion_action: accept`, or a
/// gate `workflow.approvals: auto` approves.
const systemReviewResolver = ReviewResolver(kind: ReviewResolverKind.system, surface: 'system');

/// One append-only record of a task review or gate resolution.
///
/// A task row carries [taskId], plus [runId] when the task belongs to a workflow run; a gate row carries [runId]
/// and [stepId] and no [taskId]. A row with neither [taskId] nor [runId] is refused at construction.
final class ReviewFeedback {
  /// Creates a feedback row; [createdAt] is stored in UTC.
  ///
  /// Throws [ArgumentError] when neither [taskId] nor [runId] is given.
  new({
    required this.id,
    this.taskId,
    this.runId,
    this.projectId,
    this.stepId,
    this.revision,
    required this.resolution,
    this.text = '',
    required this.resolver,
    required DateTime createdAt,
  }) : createdAt = createdAt.toUtc() {
    if (taskId == null && runId == null) {
      throw ArgumentError('A review feedback row needs a task id or a run id');
    }
  }

  final String id;

  /// The reviewed task, for a task review.
  final String? taskId;

  /// The workflow run: a gate's run, or the run a reviewed task belongs to.
  final String? runId;

  /// The project the reviewed work targets, when bound to one.
  final String? projectId;

  /// The gate's step id.
  final String? stepId;

  /// The gate's revision round.
  final int? revision;

  /// How the round was resolved.
  final ReviewFeedbackResolution resolution;

  /// The resolver's comment, empty when none was given.
  final String text;

  /// Who resolved the round.
  final ReviewResolver resolver;

  /// When the round was resolved, in UTC.
  final DateTime createdAt;

  /// Serializes this row for the HTTP API.
  Map<String, Object?> toJson() => {
    'id': id,
    'taskId': taskId,
    'runId': runId,
    'projectId': projectId,
    'stepId': stepId,
    'revision': revision,
    'resolution': resolution.wireName,
    'text': text,
    'resolver': {'kind': resolver.kind.name, 'id': resolver.id, 'displayName': resolver.displayName},
    'surface': resolver.surface,
    'createdAt': createdAt.toIso8601String(),
  };
}
