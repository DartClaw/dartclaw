import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:uuid/uuid.dart';

import '../governance/refusal_audit.dart';
import '../task/channel_review_gate.dart';
import '../task/channel_work_authority.dart';
import '../task/review_resolvers.dart';
import '../task/task_review_service.dart';
import '../task/task_service.dart';
import 'mcp_caller_origin.dart';
import 'mcp_server.dart' show ContextualMcpTool, McpCallerContext;
import 'mcp_work_scope.dart';
import 'tool_schema.dart';

/// Principal recorded as the creator of a task a model asked for.
///
/// A tool call carries no per-caller identity — the `/mcp` route authenticates
/// one shared gateway token — so the principal is host-chosen and is never an
/// argument.
const taskToolPrincipal = 'agent';

const _taskToolTrigger = 'agent_tool';

/// Default and maximum number of tasks either listing returns.
const _taskListDefaultLimit = 50;
const _taskListingMaxLimit = 200;

/// MCP tool that creates a task through the existing task service.
///
/// A task records the calling turn's origin ([mcpCallerOrigin]): one created during a chat-channel turn runs its
/// work with the requester's identity (`delegatedTurnProvenance`) rather than none.
class TaskCreateTool extends ContextualMcpTool {
  new({required TaskService tasks}) : _tasks = tasks;

  final TaskService _tasks;

  @override
  String get name => 'task_create';

  @override
  String get description =>
      'Create a task. The task ID and creator are host-assigned; a task\'s security profile, placement, provider, '
      'model and token budget are operator-set and cannot be supplied here.';

  @override
  Map<String, dynamic> get inputSchema => toolSchema(
    {
      'title': {'type': 'string', 'description': 'Short title shown in task lists and review surfaces.'},
      'description': {'type': 'string', 'description': 'Full description of the work to perform.'},
      'acceptance_criteria': {'type': 'string', 'description': 'What the task must satisfy to be accepted.'},
      'project_id': {'type': 'string', 'description': 'Project the task belongs to.'},
      'auto_start': {'type': 'boolean', 'description': 'Queue the task immediately instead of leaving it in draft.'},
    },
    const ['title', 'description'],
  );

  @override
  McpToolAccess get access => McpToolAccess.write;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) =>
      _create(args, context.turn);

  Future<ToolResult> _create(Map<String, dynamic> args, TurnProvenance? turn) async {
    final invalid = validateToolArguments(inputSchema, args);
    if (invalid != null) return invalid;

    final origin = mcpCallerOrigin(turn);
    final channelType = origin.channelType;
    if (channelType != null && origin.chat == null) {
      return toolError('invalid_request', 'The calling $channelType turn carries no recipient or session to record');
    }

    final Task task;
    try {
      task = await _tasks.create(
        id: const Uuid().v4(),
        title: args['title'] as String,
        description: args['description'] as String,
        autoStart: args['auto_start'] as bool? ?? false,
        acceptanceCriteria: args['acceptance_criteria'] as String?,
        projectId: args['project_id'] as String?,
        createdBy: taskToolPrincipal,
        trigger: _taskToolTrigger,
        origin: origin,
      );
    } on WorkAdmissionRefused catch (error) {
      return toolError('work_origin_refused', error.message);
    }
    return toolJson({'task_id': task.id, 'title': task.title, 'status': task.status.name});
  }
}

/// MCP tool that accepts, rejects or pushes a task back from review.
///
/// A chat turn reviews only as an admin sender would on a review card, through the card's `TaskReviewGate` rule
/// and audit entry ([admitTaskReview]); a delegated turn never reviews. Web and turn-less callers are not gated.
class TaskReviewTool extends ContextualMcpTool {
  new({
    required TaskReviewService reviews,
    required bool Function(String senderId) isAdmin,
    GuardAuditLogger? auditLogger,
  }) : _reviews = reviews,
       _isAdmin = isAdmin,
       _auditLogger = auditLogger;

  final TaskReviewService _reviews;
  final bool Function(String senderId) _isAdmin;
  final GuardAuditLogger? _auditLogger;

  @override
  String get name => 'task_review';

  @override
  String get description =>
      'Accept, reject or push back a task that is awaiting review. Takes the full task ID — list pending reviews '
      'with review_list first.';

  @override
  Map<String, dynamic> get inputSchema => toolSchema(
    {
      'task_id': {'type': 'string', 'description': 'Full task ID, as returned by review_list.'},
      'action': {
        'type': 'string',
        'enum': const ['accept', 'reject', 'push_back'],
      },
      'feedback': {
        'type': 'string',
        'description': 'Required for push_back, rejected for any other action: what the agent should do next.',
      },
    },
    const ['task_id', 'action'],
  );

  @override
  McpToolAccess get access => McpToolAccess.write;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    if (refusesUnattributedWorkControl(context)) return noWorkReadScope;
    return _review(args, context.turn, authorityId: context.authorityId);
  }

  Future<ToolResult> _review(Map<String, dynamic> args, TurnProvenance? turn, {required String authorityId}) async {
    final invalid = validateToolArguments(inputSchema, args);
    if (invalid != null) return invalid;

    final taskId = args['task_id'] as String;
    final action = args['action'] as String;
    final feedback = args['feedback'] as String?;
    // The pairing is part of this tool's declared input contract, so the model
    // meets it as an argument refusal rather than as a lifecycle refusal from
    // inside the review service.
    if (action == 'push_back' && feedback == null) {
      return toolError('invalid_request', 'feedback is required when action is push_back');
    }
    if (action != 'push_back' && feedback != null) {
      return toolError('invalid_request', 'feedback is only accepted when action is push_back');
    }

    final refusal = await _refuseChatCaller(turn, taskId, action);
    if (refusal != null) return refusal;

    final result = await _reviews.review(
      taskId,
      action,
      comment: feedback,
      trigger: _taskToolTrigger,
      resolver: toolReviewResolver(turn: turn, authorityId: authorityId),
      channelCaller: turn?.channelType == null ? null : mcpCallerOrigin(turn),
    );
    return switch (result) {
      // push_back's feedback delivery is a best-effort callback the review
      // service does not report on, so the response claims only the transition.
      ReviewSuccess(:final task) => toolJson({
        'task_id': task.id,
        'title': task.title,
        'action': action,
        'status': task.status.name,
      }),
      ReviewExecutionSurfaceHold(:final taskId, :final paths, :final message) => toolError('review_required', message, {
        'task_id': taskId,
        'paths': paths,
      }),
      ReviewMergeConflict(:final taskId, :final taskTitle, :final conflictingFiles, :final details) => toolError(
        'merge_conflict',
        details,
        {'task_id': taskId, 'title': taskTitle, 'conflicting_files': conflictingFiles},
      ),
      ReviewNotFound(:final taskId) => toolError('not_found', 'No task with ID $taskId', {'task_id': taskId}),
      ReviewInvalidTransition(:final taskId, :final currentStatus, :final message) => toolError(
        'invalid_status',
        message,
        {'task_id': taskId, 'current_status': currentStatus.name},
      ),
      ReviewInvalidRequest(:final message) => toolError('invalid_request', message),
      ReviewActionFailed(:final message) => toolError('action_failed', message),
    };
  }

  /// Refuses a delegated turn, which acts for a requester but is never a live chat message, and a chat turn whose
  /// sender is not an admin. A web turn and a caller with no turn are not chat callers and pass untouched; the
  /// sender is the host's record of the calling turn, never an argument.
  Future<ToolResult?> _refuseChatCaller(TurnProvenance? turn, String taskId, String action) async {
    if (turn == null) return null;
    if (turn.delegated) {
      await auditRefusal(
        _auditLogger,
        guard: taskReviewGuard,
        hook: 'tool',
        tool: 'task_$action',
        reason: 'delegated work never stands in for a human (task $taskId)',
        channel: turn.channelType,
        senderId: turn.senderId,
      );
      return toolError('needs_chat_turn', 'A task or workflow step cannot review a task; ask in chat');
    }
    final channel = turn.channelType;
    if (channel == null) return null;
    final admitted = await admitTaskReview(
      taskId,
      action,
      isAdmin: _isAdmin,
      auditLogger: _auditLogger,
      hook: 'tool',
      channelType: channel,
      senderId: turn.senderId,
    );
    if (admitted) return null;
    return toolError('not_admin', 'Only admin senders can review a task from chat (governance.admin_senders)');
  }
}

/// MCP tool that lists tasks with their full IDs.
class TaskListTool extends ContextualMcpTool {
  new({required TaskService tasks, ChannelWorkAuthority authority = const ChannelWorkAuthority.unavailable()})
    : _tasks = tasks,
      _authority = authority;

  final TaskService _tasks;
  final ChannelWorkAuthority _authority;

  @override
  String get name => 'task_list';

  @override
  String get description =>
      'List tasks with their full IDs, optionally filtered by status. Returns at most $_taskListingMaxLimit tasks.';

  @override
  Map<String, dynamic> get inputSchema => toolSchema({
    'status': {'type': 'string', 'enum': TaskStatus.values.map((status) => status.name).toList(growable: false)},
    'limit': {
      'type': 'integer',
      'minimum': 1,
      'maximum': _taskListingMaxLimit,
      'description': 'Maximum tasks to return. Defaults to $_taskListDefaultLimit.',
    },
  }, const []);

  @override
  McpToolAccess get access => McpToolAccess.read;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext caller) async {
    final invalid = validateToolArguments(inputSchema, args);
    if (invalid != null) return invalid;
    final origin = channelWorkCaller(caller, _authority);
    if (origin == null && !hasOwnerWorkScope(caller)) return noWorkReadScope;

    final statusName = args['status'] as String?;
    final limit = args['limit'] as int? ?? _taskListDefaultLimit;
    final candidates = await _tasks.list(status: statusName == null ? null : TaskStatus.values.byName(statusName));
    final tasks = origin == null ? candidates : await visibleTasks(_tasks, candidates, _authority, origin);
    if (origin != null && !_authority.isCurrent(origin)) return noWorkReadScope;
    return toolJson({
      'tasks': tasks.take(limit).map(_taskSummary).toList(growable: false),
      'truncated': tasks.length > limit,
    });
  }
}

/// MCP tool that lists tasks awaiting review, oldest first.
class ReviewListTool extends ContextualMcpTool {
  new({required TaskService tasks, ChannelWorkAuthority authority = const ChannelWorkAuthority.unavailable()})
    : _tasks = tasks,
      _authority = authority;

  final TaskService _tasks;
  final ChannelWorkAuthority _authority;

  @override
  String get name => 'review_list';

  @override
  String get description =>
      'List the tasks awaiting review, oldest first, with their full IDs. An ordinal reference in the conversation '
      '("the second one") resolves against this order. Returns at most $_taskListingMaxLimit reviews.';

  @override
  Map<String, dynamic> get inputSchema => toolSchema(const {}, const []);

  @override
  McpToolAccess get access => McpToolAccess.read;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext caller) async {
    final invalid = validateToolArguments(inputSchema, args);
    if (invalid != null) return invalid;
    final origin = channelWorkCaller(caller, _authority);
    if (origin == null && !hasOwnerWorkScope(caller)) return noWorkReadScope;

    // The shared repository query orders newest-first, so the ordering an
    // ordinal reference depends on is applied here rather than by changing a
    // query other callers read.
    final candidates = await _tasks.list(status: TaskStatus.review);
    final tasks = origin == null ? candidates : await visibleTasks(_tasks, candidates, _authority, origin);
    if (origin != null && !_authority.isCurrent(origin)) return noWorkReadScope;
    final pending = [...tasks]
      ..sort((a, b) {
        final byCreation = a.createdAt.compareTo(b.createdAt);
        return byCreation != 0 ? byCreation : a.id.compareTo(b.id);
      });
    // Bounded by the host, not by an argument: an unbounded listing runs into
    // the result cap, which cuts the JSON mid-structure rather than refusing.
    return toolJson({
      'reviews': pending.take(_taskListingMaxLimit).map(_taskSummary).toList(growable: false),
      'truncated': pending.length > _taskListingMaxLimit,
    });
  }
}

Map<String, Object?> _taskSummary(Task task) => {
  'task_id': task.id,
  'title': task.title,
  'status': task.status.name,
  'created_at': task.createdAt.toUtc().toIso8601String(),
};
