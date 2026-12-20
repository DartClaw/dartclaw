import 'package:dartclaw_core/dartclaw_core.dart';

import '../task/channel_work_authority.dart';
import '../task/task_service.dart';
import 'mcp_caller_origin.dart';
import 'mcp_server.dart';

bool hasOwnerWorkScope(McpCallerContext caller) =>
    caller.turn?.channelType == null &&
    caller.turn?.delegated != true &&
    caller.knowledgeScope != McpKnowledgeScope.sharedOnly &&
    (caller.deployment ||
        (caller.authorityId == mcpStewardPrincipal && caller.agentId == null && caller.taskId == null));

bool refusesUnattributedWorkControl(McpCallerContext caller) =>
    caller.turn?.channelType == null &&
    (caller.taskId != null || caller.knowledgeScope == McpKnowledgeScope.sharedOnly);

RunOrigin? channelWorkCaller(McpCallerContext caller, ChannelWorkAuthority authority) {
  if (caller.turn?.channelType == null) return null;
  final origin = mcpCallerOrigin(caller.turn);
  return authority.isCurrent(origin) ? origin : null;
}

const noWorkReadScope = ToolResult.error('Cannot establish work scope for this caller');

Future<List<Task>> visibleTasks(
  TaskService tasks,
  List<Task> candidates,
  ChannelWorkAuthority authority,
  RunOrigin origin,
) async => [
  for (final task in candidates)
    if (await authority.allowsTask(tasks, task, origin)) task,
];
