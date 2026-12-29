import 'agent_harness.dart' show ClaudeUsageSnapshot;

/// Provider-agnostic protocol message returned by a [ProtocolAdapter].
sealed class ProtocolMessage {
  const new();
}

/// Streaming text delta from the agent.
final class TextDelta extends ProtocolMessage {
  final String text;

  const new(this.text);

  @override
  String toString() => 'TextDelta(text: ${text.length > 80 ? '${text.substring(0, 80)}...' : text})';
}

/// Tool invocation by the agent.
final class ToolUse extends ProtocolMessage {
  final String name;
  final String id;
  final Map<String, dynamic> input;

  const new({required this.name, required this.id, required this.input});

  @override
  String toString() => 'ToolUse(name: $name, id: $id)';
}

/// Tool execution result.
final class ToolResultMessage extends ProtocolMessage {
  final String toolId;
  final String output;
  final bool isError;

  const new({required this.toolId, required this.output, this.isError = false});

  @override
  String toString() => 'ToolResultMessage(toolId: $toolId, isError: $isError)';
}

/// Non-response progress or thought text from the provider.
final class ProgressMessage extends ProtocolMessage {
  final String text;
  final String kind;

  const new({required this.text, required this.kind});

  @override
  String toString() => 'ProgressMessage(kind: $kind, text: ${text.length > 80 ? '${text.substring(0, 80)}...' : text})';
}

/// Session metadata update from the provider.
final class SessionMetadataUpdate extends ProtocolMessage {
  final String? title;
  final Map<String, dynamic> metadata;

  /// A background run whose notification reached the current turn.
  final String? deliveredTaskRunId;

  const new({this.title, this.metadata = const <String, dynamic>{}, this.deliveredTaskRunId});

  @override
  String toString() => 'SessionMetadataUpdate(title: $title, metadata: $metadata)';
}

/// Diagnostic for skipped or malformed provider protocol input.
final class ProtocolDiagnostic extends ProtocolMessage {
  final String message;
  final String? method;
  final String? updateType;

  const new({required this.message, this.method, this.updateType});

  @override
  String toString() => 'ProtocolDiagnostic(method: $method, updateType: $updateType, message: $message)';
}

/// Control request from the provider.
final class ControlRequest extends ProtocolMessage {
  final String requestId;
  final String subtype;
  final Map<String, dynamic> data;

  const new({required this.requestId, required this.subtype, required this.data});

  @override
  String toString() => 'ControlRequest(requestId: $requestId, subtype: $subtype)';
}

/// Turn completion with result metadata.
final class TurnComplete extends ProtocolMessage {
  final String? stopReason;

  /// Provider-specific terminal subtype, when the provider reports one.
  final String? subtype;

  /// Payload the provider enforced against the turn's output schema.
  final Map<String, dynamic>? structuredOutput;

  /// The turn's authoritative assistant text, when the provider reports it on
  /// completion rather than only as a delta stream.
  ///
  /// A turn that produces several agent messages — a council review's
  /// sub-reviewers — streams their deltas interleaved, so the concatenated
  /// stream is not the answer. This is.
  final String? finalText;
  final double? costUsd;
  final int? durationMs;
  final int? inputTokens;
  final int? outputTokens;
  final int? cacheReadTokens;
  final int? cacheWriteTokens;
  final ClaudeUsageSnapshot? claudeUsageSnapshot;

  /// Claude identifies a task notification by run, a peer handback by task.
  final String? notificationRunId;
  final String? handbackTaskId;

  const new({
    this.stopReason,
    this.subtype,
    this.structuredOutput,
    this.finalText,
    this.costUsd,
    this.durationMs,
    this.inputTokens,
    this.outputTokens,
    this.cacheReadTokens,
    this.cacheWriteTokens,
    this.claudeUsageSnapshot,
    this.notificationRunId,
    this.handbackTaskId,
  });

  @override
  String toString() =>
      'TurnComplete(stopReason: $stopReason, subtype: $subtype, structuredOutput: $structuredOutput, '
      'costUsd: $costUsd, durationMs: $durationMs, '
      'inputTokens: $inputTokens, outputTokens: $outputTokens, '
      'cacheReadTokens: $cacheReadTokens, cacheWriteTokens: $cacheWriteTokens)';
}

/// One background task the provider runs beside the turn: its id and the
/// provider's own task type (`local_agent`, `local_bash`, …).
typedef BackgroundTaskRef = ({String id, String? type});

/// The provider's current set of background tasks, re-listed in full on every
/// change – a task starting in the background or finishing.
final class BackgroundTasksChanged extends ProtocolMessage {
  final List<BackgroundTaskRef> tasks;

  /// Tasks the provider waits for inline, with no separate notification turn.
  final Set<String> inlineTaskIds;

  /// Provider run IDs keyed by task ID. Resuming a task starts a new run.
  final Map<String, String> runIds;

  const new({required this.tasks, this.inlineTaskIds = const {}, this.runIds = const {}});

  @override
  String toString() => 'BackgroundTasksChanged(tasks: $tasks)';
}

/// Context compaction completed signal from the provider.
final class CompactBoundary({required final String trigger, final int? preTokens, final int? postTokens})
    extends ProtocolMessage;

/// System/session initialization metadata.
final class SystemInit extends ProtocolMessage {
  final String? sessionId;
  final int toolCount;
  final int? contextWindow;

  const new({this.sessionId, required this.toolCount, this.contextWindow});

  @override
  String toString() => 'SystemInit(sessionId: $sessionId, toolCount: $toolCount, contextWindow: $contextWindow)';
}

/// Codex context compaction starting (item/started with contextCompaction type).
final class CompactionStarted extends ProtocolMessage {
  /// Optional item id from the Codex protocol item.
  final String? id;

  const new({this.id});

  @override
  String toString() => 'CompactionStarted(id: $id)';
}

/// Codex context compaction completed (item/completed with contextCompaction type).
final class CompactionCompleted extends ProtocolMessage {
  /// Optional item id from the Codex protocol item.
  final String? id;

  const new({this.id});

  @override
  String toString() => 'CompactionCompleted(id: $id)';
}
