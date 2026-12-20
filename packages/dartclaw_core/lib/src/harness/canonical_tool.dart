/// Provider-agnostic tool categories used by the harness and guard pipeline.
///
/// Each variant exposes a stable string [stableName] for guard evaluation,
/// audit logging, and configuration. Provider-specific adapters map raw tool
/// names to these canonical categories before policy evaluation.
///
/// See ADR-016 Part 1 for the canonical taxonomy decision.
enum CanonicalTool {
  /// Shell or command execution.
  shell('shell'),

  /// File read operations.
  fileRead('file_read'),

  /// File write or create operations.
  fileWrite('file_write'),

  /// File edit or modify operations.
  fileEdit('file_edit'),

  /// Web or HTTP fetch operations.
  webFetch('web_fetch'),

  /// Web search operations.
  webSearch('web_search'),

  /// Curated personal-memory writes.
  memoryApply('memory_apply'),

  /// Non-authoritative memory capture.
  memoryObserve('memory_observe'),

  /// Memory and knowledge search.
  memorySearch('memory_search'),

  /// Bounded memory and knowledge read.
  memoryRead('memory_read'),

  /// Synthesized, cited read across owner knowledge.
  contextResearch('context_research'),
  conversationLookup('conversation_lookup'),

  /// Create a new logical-agent session.
  sessionsSpawn('sessions_spawn'),

  /// Continue an existing logical-agent session.
  sessionsSend('sessions_send'),

  /// Task creation.
  taskCreate('task_create'),

  /// Accept, reject or push back a task awaiting review.
  taskReview('task_review'),

  /// Task listing.
  taskList('task_list'),

  /// Listing of the tasks awaiting review.
  reviewList('review_list'),

  /// Listing of the review feedback record.
  feedbackList('feedback_list'),

  /// Associate a channel conversation with a task.
  taskBind('task_bind'),

  /// Remove a task's channel thread bindings.
  taskUnbind('task_unbind'),

  /// Start a workflow run.
  workflowRun('workflow_run'),

  /// Listing of the available workflow definitions.
  workflowList('workflow_list'),

  /// Resume a paused or approval-held workflow run.
  workflowResume('workflow_resume'),

  /// Cancel a workflow run.
  workflowCancel('workflow_cancel'),

  /// Send a workflow run waiting at an approval gate back to its revise step.
  workflowRequestChanges('workflow_request_changes'),

  /// Read a workflow run's state.
  workflowStatus('workflow_status'),

  /// Create or update a scheduled job.
  scheduleUpsert('schedule_upsert'),

  /// Listing of the scheduled jobs.
  scheduleList('schedule_list'),

  /// Deliver a workspace file to a channel.
  attachMedia('attach_media'),

  /// Write or merge a wiki page.
  wikiWrite('wiki_write'),

  /// The improvement workflow's read of one project's trusted signals.
  improvementSignals('improvement_signals'),

  /// MCP tool calls routed through an MCP server.
  mcpCall('mcp_call');

  /// Stable string name used across providers.
  final String stableName;

  new(this.stableName);

  /// Returns the canonical tool for [name], or `null` when it is unknown.
  static CanonicalTool? fromName(String name) {
    for (final tool in values) {
      if (tool.stableName == name) {
        return tool;
      }
    }
    return null;
  }
}

/// MCP server name used by DartClaw's built-in tool surface.
const dartclawMcpServerName = 'dartclaw';
