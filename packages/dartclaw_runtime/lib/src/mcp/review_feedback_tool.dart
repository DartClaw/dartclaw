import 'package:dartclaw_core/dartclaw_core.dart';

import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowService;

import '../task/channel_work_authority.dart';
import '../task/task_service.dart';
import 'mcp_server.dart';
import 'mcp_work_scope.dart';
import 'tool_schema.dart';

const _feedbackListDefaultLimit = 50;
const _feedbackListMaxLimit = 200;

/// MCP tool that lists review feedback rows, newest first, with the filters of `dartclaw feedback list`.
///
/// It registers whatever the store; a runtime without a feedback repository (the standalone file store) answers
/// `feedback_not_enabled` at call time, so the tool list does not change with the store.
class FeedbackListTool extends ContextualMcpTool {
  new({
    required ReviewFeedbackRepository? feedback,
    TaskService? tasks,
    WorkflowService? workflows,
    ChannelWorkAuthority authority = const ChannelWorkAuthority.unavailable(),
  }) : _feedback = feedback,
       _tasks = tasks,
       _workflows = workflows,
       _authority = authority;

  final ReviewFeedbackRepository? _feedback;
  final TaskService? _tasks;
  final WorkflowService? _workflows;
  final ChannelWorkAuthority _authority;

  @override
  String get name => 'feedback_list';

  @override
  String get description =>
      'List review feedback – how each task review and workflow gate was resolved, by whom and with what comment – '
      'newest first, optionally filtered. Returns at most $_feedbackListMaxLimit rows.';

  @override
  Map<String, dynamic> get inputSchema => toolSchema({
    'project_id': {'type': 'string', 'description': 'Rows for this project.'},
    'task_id': {'type': 'string', 'description': 'Rows for this task.'},
    'run_id': {'type': 'string', 'description': 'Rows for this workflow run, its gates and its child tasks alike.'},
    'step_id': {'type': 'string', 'description': 'Rows for this workflow gate step.'},
    'resolution': {
      'type': 'string',
      'enum': ReviewFeedbackResolution.values.map((value) => value.wireName).toList(growable: false),
    },
    'resolver_kind': {
      'type': 'string',
      'enum': ReviewResolverKind.values.map((value) => value.name).toList(growable: false),
    },
    'since': {'type': 'string', 'description': 'ISO-8601 date-time; rows created at or after it.'},
    'until': {'type': 'string', 'description': 'ISO-8601 date-time; rows created at or before it.'},
    'limit': {
      'type': 'integer',
      'minimum': 1,
      'maximum': _feedbackListMaxLimit,
      'description': 'Maximum rows to return. Defaults to $_feedbackListDefaultLimit.',
    },
  }, const []);

  @override
  McpToolAccess get access => McpToolAccess.read;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext caller) async {
    final invalid = validateToolArguments(inputSchema, args);
    if (invalid != null) return invalid;

    final times = <String, DateTime>{};
    for (final argument in const ['since', 'until']) {
      final raw = args[argument] as String?;
      if (raw == null) continue;
      final parsed = DateTime.tryParse(raw);
      if (parsed == null) return toolError('invalid_request', '$argument must be an ISO-8601 date-time');
      times[argument] = parsed;
    }

    final feedback = _feedback;
    if (feedback == null) {
      return toolError('feedback_not_enabled', 'Review feedback is recorded only on a PostgreSQL-backed deployment');
    }

    ({Set<String> taskIds, Set<String> runIds})? scope;
    if (!hasOwnerWorkScope(caller)) {
      final origin = channelWorkCaller(caller, _authority);
      final tasks = _tasks;
      final workflows = _workflows;
      if (origin == null || tasks == null || workflows == null) return noWorkReadScope;
      final visible = await visibleTasks(tasks, await tasks.list(), _authority, origin);
      scope = (
        taskIds: {for (final task in visible) task.id},
        runIds: {
          for (final run in await workflows.summaries())
            if (_authority.allows(run.origin, origin)) run.id,
        },
      );
    }

    final resolution = args['resolution'] as String?;
    final resolverKind = args['resolver_kind'] as String?;
    final limit = args['limit'] as int? ?? _feedbackListDefaultLimit;
    // One row past the limit tells a full page from a truncated one without a count query.
    final rows = await feedback.list(
      ReviewFeedbackFilter(
        projectId: args['project_id'] as String?,
        taskId: args['task_id'] as String?,
        runId: args['run_id'] as String?,
        stepId: args['step_id'] as String?,
        resolution: resolution == null ? null : ReviewFeedbackResolution.tryParse(resolution),
        resolverKind: resolverKind == null ? null : ReviewResolverKind.tryParse(resolverKind),
        since: times['since'],
        until: times['until'],
        workScope: scope,
      ),
      limit: limit + 1,
    );
    if (scope != null && channelWorkCaller(caller, _authority) == null) return noWorkReadScope;
    return toolJson({
      'feedback': rows.take(limit).map((row) => row.toJson()).toList(growable: false),
      'truncated': rows.length > limit,
    });
  }
}
