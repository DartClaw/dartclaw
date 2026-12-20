import 'dart:convert';

import 'package:logging/logging.dart';

import 'agent_harness.dart' show ClaudeModelUsage, ClaudeUsageSnapshot, ModelCatalogue, ModelCatalogueEntry;

final _log = Logger('ClaudeProtocol');

/// Env vars to clear to prevent claude nesting detection.
/// `CliContentClassifier` in `dartclaw_kernel` strips the same set itself, since kernel cannot import core.
const claudeNestingEnvVars = ['CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS'];

/// Env var the `claude` CLI reads a subscription `setup-token` from.
///
/// Written into a *host* spawn environment after the sensitive-name sanitize,
/// so the token DartClaw stores is what the CLI authenticates on and an
/// inherited shell value never is. Containerized spawns never carry it: the
/// container is mediated by the host gateway and holds no credential.
const claudeOauthTokenEnvVar = 'CLAUDE_CODE_OAUTH_TOKEN';

/// Security-hardening env vars applied to every *host* (direct-spawn) Claude
/// harness launch. Containerized spawns use [claudeContainerHardeningEnvVars].
///
/// `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1` makes the claude CLI scrub the env it
/// hands to child processes, so an allowlisted child cannot read the host
/// `ANTHROPIC_API_KEY`. The CLI also treats it as a broader hardening signal:
/// it forces native `default`, printing a benign stderr notice. Host `dontAsk`
/// pairs this with explicit `--permission-prompts none` so the requested
/// no-prompt behavior survives. Full-access (`approval: never`) spawns opt out with an
/// explicit `=0`, because the forced default mode would neutralize their
/// bypass posture.
const claudeHardeningEnvVars = <String, String>{
  'CLAUDE_CODE_SUBPROCESS_ENV_SCRUB': '1',
  'DISABLE_AUTOUPDATER': '1',
  'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
};

/// Env vars for containerized Claude spawns — [claudeHardeningEnvVars] with
/// the subprocess env-scrub explicitly disabled.
///
/// The scrub buys nothing inside the container boundary: a containerized
/// spawn starts from this minimal set (never the host environment), and the
/// only `ANTHROPIC_API_KEY` present is the non-credential placeholder
/// [containerClaudePlaceholderApiKey] — there is no host secret to scrub.
/// Worse, the current claude CLI reads `=1` as a demand for host-sandbox
/// tooling (bubblewrap) that cannot start under the container's own hardening
/// (`--cap-drop ALL`, `no-new-privileges`). Tool enforcement for containerized
/// spawns is the guard chain plus the host gateway, never Claude's permission
/// mode. The explicit `0` wins over any image-level default.
const claudeContainerHardeningEnvVars = <String, String>{
  'CLAUDE_CODE_SUBPROCESS_ENV_SCRUB': '0',
  'DISABLE_AUTOUPDATER': '1',
  'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
};

/// Placeholder `ANTHROPIC_API_KEY` for a containerized Claude launch.
///
/// Not a credential, and deliberately not one: the claude CLI refuses at its
/// own local auth gate before making any request when no key is present at all
/// – `duration_api_ms: 0`, "Not logged in" – so a containerized client that is
/// meant to be mediated would never reach the host bridge. This value only
/// satisfies that local check. The host adapter drops every client-supplied
/// credential header and injects the real host key last, so this string cannot
/// reach a provider.
const containerClaudePlaceholderApiKey = 'dartclaw-host-mediated-no-credential';

// ---------------------------------------------------------------------------
// Sealed class hierarchy for claude binary JSONL messages
// ---------------------------------------------------------------------------

sealed class ClaudeMessage;

/// System init event — emitted by the CLI at the start of each turn response.
final class SystemInit extends ClaudeMessage {
  final String? sessionId;
  final int toolCount;
  final int? contextWindow;

  new({this.sessionId, required this.toolCount, this.contextWindow});

  @override
  String toString() => 'SystemInit(sessionId: $sessionId, toolCount: $toolCount)';
}

/// Streaming text delta from `content_block_delta`.
final class StreamTextDelta extends ClaudeMessage {
  final String text;

  new(this.text);

  @override
  String toString() => 'StreamTextDelta(text: ${text.length > 80 ? '${text.substring(0, 80)}...' : text})';
}

/// Tool use block from an `assistant` message.
final class ToolUseBlock extends ClaudeMessage {
  final String name;
  final String id;
  final Map<String, dynamic> input;

  new({required this.name, required this.id, required this.input});

  @override
  String toString() => 'ToolUseBlock(name: $name, id: $id)';
}

/// Tool result block. The CLI reports these on a `user` message, not on the
/// `assistant` message that requested the tool.
final class ToolResultBlock extends ClaudeMessage {
  final String toolId;
  final String output;
  final bool isError;

  new({required this.toolId, required this.output, this.isError = false});

  @override
  String toString() => 'ToolResultBlock(toolId: $toolId, isError: $isError)';
}

/// Control request from the claude binary (e.g. `can_use_tool`, `hook_callback`).
final class ControlRequest extends ClaudeMessage {
  final String requestId;
  final String subtype;
  final Map<String, dynamic> data;

  new({required this.requestId, required this.subtype, required this.data});

  @override
  String toString() => 'ControlRequest(requestId: $requestId, subtype: $subtype)';
}

/// Compact boundary signal — emitted after context compaction completes.
///
final class CompactBoundary({required final String trigger, final int? preTokens, final int? postTokens})
    extends ClaudeMessage;

/// The CLI's current set of background tasks – subagents and shell commands
/// running beside the conversation – re-listed in full on every change.
///
/// Wire format: `{"type": "system", "subtype": "background_tasks_changed",
///               "tasks": [{"task_id": "…", "task_type": "local_agent", "description": "…"}]}`.
/// An entry without a string `task_id` cannot be tracked and is dropped.
final class BackgroundTasksChanged extends ClaudeMessage {
  final List<({String id, String? type})> tasks;

  new({required this.tasks});

  @override
  String toString() => 'BackgroundTasksChanged(tasks: $tasks)';
}

/// Terminal-result `subtype` the CLI reports when structured-output retries ran
/// out; the turn produced no schema-valid payload.
const String claudeStructuredOutputRetriesExhaustedSubtype = 'error_max_structured_output_retries';

/// Terminal result — signals turn completion.
final class TerminalResult extends ClaudeMessage {
  final String? stopReason;

  final String? subtype;

  /// Payload the CLI validated against the turn's `--json-schema`.
  final Map<String, dynamic>? structuredOutput;

  /// The final assistant message's text, as the CLI reports it on `result`.
  ///
  /// Null on an error line, where `result` carries the failure detail instead,
  /// and when the CLI reports no text.
  final String? finalText;
  final double? costUsd;
  final int? durationMs;
  final int? inputTokens;
  final int? outputTokens;
  final int? cacheReadInputTokens;
  final int? cacheCreationInputTokens;
  final ClaudeUsageSnapshot? usageSnapshot;

  new({
    this.stopReason,
    this.subtype,
    this.structuredOutput,
    this.finalText,
    this.costUsd,
    this.durationMs,
    this.inputTokens,
    this.outputTokens,
    this.cacheReadInputTokens,
    this.cacheCreationInputTokens,
    this.usageSnapshot,
  });
  @override
  String toString() =>
      'TerminalResult(stopReason: $stopReason, subtype: $subtype, structuredOutput: $structuredOutput, '
      'finalText: $finalText, costUsd: $costUsd, durationMs: $durationMs, '
      'inputTokens: $inputTokens, outputTokens: $outputTokens, '
      'cacheReadInputTokens: $cacheReadInputTokens, cacheCreationInputTokens: $cacheCreationInputTokens)';
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

/// Parse a single JSONL line from the claude binary into a [ClaudeMessage].
///
/// Returns `null` for malformed JSON, unknown types, or irrelevant stream
/// events (message lifecycle, input_json_delta, etc.).
ClaudeMessage? parseJsonlLine(String line) {
  if (line.isEmpty) return null;

  Map<String, dynamic> json;
  try {
    json = jsonDecode(line) as Map<String, dynamic>;
  } catch (_) {
    _log.warning('Failed to parse Claude JSONL');
    return null;
  }

  final type = json['type'] as String?;

  return switch (type) {
    'system' => _parseSystem(json),
    'stream_event' => _parseStreamEvent(json),
    'assistant' || 'user' => _parseToolBlocks(json),
    'control_request' => _parseControlRequest(json),
    'result' => _parseResult(json),
    _ => null,
  };
}

// ---------------------------------------------------------------------------
// Internal parsers
// ---------------------------------------------------------------------------

ClaudeMessage? _parseSystem(Map<String, dynamic> json) {
  final subtype = json['subtype'] as String?;

  if (subtype == 'init') {
    final sessionId = json['session_id'] as String?;
    final tools = json['tools'] as List?;
    final contextWindow = json['context_window'] as int?;
    return SystemInit(sessionId: sessionId, toolCount: tools?.length ?? 0, contextWindow: contextWindow);
  }

  if (subtype == 'compact_boundary') {
    final metadata = switch (json['compact_metadata']) {
      final Map<String, dynamic> nested => nested,
      _ => json,
    };
    return CompactBoundary(
      trigger: metadata['trigger'] == 'manual' ? 'manual' : 'auto',
      preTokens: metadata['pre_tokens'] is int ? metadata['pre_tokens'] as int : null,
      postTokens: metadata['post_tokens'] is int ? metadata['post_tokens'] as int : null,
    );
  }

  if (subtype == 'background_tasks_changed') {
    final rawTasks = json['tasks'];
    return BackgroundTasksChanged(
      tasks: [
        if (rawTasks is List)
          for (final entry in rawTasks)
            if (entry is Map<String, dynamic> && entry['task_id'] is String)
              (id: entry['task_id'] as String, type: entry['task_type'] as String?),
      ],
    );
  }

  return null;
}

ClaudeMessage? _parseStreamEvent(Map<String, dynamic> json) {
  final event = json['event'] as Map<String, dynamic>?;
  if (event == null) return null;

  final eventType = event['type'] as String?;
  if (eventType != 'content_block_delta') return null;

  final delta = event['delta'] as Map<String, dynamic>?;
  if (delta == null) return null;

  final deltaType = delta['type'] as String?;
  if (deltaType != 'text_delta') return null;

  final text = delta['text'] as String? ?? '';
  if (text.isEmpty) return null;

  return StreamTextDelta(text);
}

/// Parse `assistant` and `user` messages for tool_use and tool_result blocks.
///
/// Both types are scanned by one reader because the CLI splits the pair across
/// them: the request rides the `assistant` message, the result comes back on a
/// synthetic `user` message. Reading only `assistant` leaves every tool stuck
/// in its running state for the whole conversation.
///
/// Text is intentionally ignored here — it comes from stream_event to avoid
/// double-counting. Returns the first tool block found; multiple blocks per
/// message are possible but rare.
ClaudeMessage? _parseToolBlocks(Map<String, dynamic> json) {
  final message = json['message'] as Map<String, dynamic>?;
  if (message == null) return null;

  final content = message['content'];
  if (content is! List) return null;

  for (final block in content) {
    if (block is! Map<String, dynamic>) continue;
    final blockType = block['type'] as String?;

    if (blockType == 'tool_use') {
      return ToolUseBlock(
        name: block['name'] as String? ?? 'unknown',
        id: block['id'] as String? ?? '',
        input: block['input'] as Map<String, dynamic>? ?? {},
      );
    }

    if (blockType == 'tool_result') {
      return ToolResultBlock(
        toolId: block['tool_use_id'] as String? ?? '',
        output: _toolResultText(block['content']),
        isError: block['is_error'] as bool? ?? false,
      );
    }
  }

  return null;
}

/// A tool result's `content` is a bare string for some tools and a content-block
/// list for others; both shapes reduce to the text the transcript shows.
String _toolResultText(Object? content) => switch (content) {
  String text => text,
  List<dynamic> blocks =>
    blocks
        .whereType<Map<String, dynamic>>()
        .map((block) => block['text'] as String? ?? '')
        .where((text) => text.isNotEmpty)
        .join('\n'),
  _ => '',
};

const postCompactCallbackId = 'hook_post_compact';

ClaudeMessage _parseControlRequest(Map<String, dynamic> json) {
  final requestId = json['request_id'] as String? ?? '';
  final request = json['request'] as Map<String, dynamic>? ?? {};
  final subtype = request['subtype'] as String? ?? 'unknown';
  final input = request['input'];
  // Neither the callback nor the boundary attests the summary's inputs.
  if (subtype == 'hook_callback' &&
      (request['callback_id'] == postCompactCallbackId ||
          (input is Map<String, dynamic> && input['hook_event_name'] == 'PostCompact'))) {
    return ControlRequest(
      requestId: requestId,
      subtype: subtype,
      data: const {
        'input': {'hook_event_name': 'PostCompact'},
      },
    );
  }
  return ControlRequest(requestId: requestId, subtype: subtype, data: request);
}

ClaudeMessage _parseResult(Map<String, dynamic> json) {
  final usage = json['usage'] as Map<String, dynamic>?;
  // Retry exhaustion is an error whether or not the CLI flags it as one: the
  // turn produced no schema-valid payload, and a success carrying a null one
  // is indistinguishable from a model that chose to return nothing.
  final isError = json['is_error'] == true || json['subtype'] == claudeStructuredOutputRetriesExhaustedSubtype;
  final resultText = json['result'];
  return TerminalResult(
    stopReason: isError ? 'error' : json['stop_reason'] as String?,
    subtype: json['subtype'] as String?,
    structuredOutput: json['structured_output'] is Map<String, dynamic>
        ? json['structured_output'] as Map<String, dynamic>
        : null,
    finalText: !isError && resultText is String && resultText.isNotEmpty ? resultText : null,
    costUsd: switch (json['total_cost_usd']) {
      final num value when value.isFinite && value >= 0 => value.toDouble(),
      _ => null,
    },
    durationMs: json['duration_ms'] as int?,
    inputTokens: _nonNegativeToken(usage?['input_tokens']),
    outputTokens: _nonNegativeToken(usage?['output_tokens']),
    cacheReadInputTokens: _nonNegativeToken(usage?['cache_read_input_tokens']),
    cacheCreationInputTokens: _nonNegativeToken(usage?['cache_creation_input_tokens']),
    usageSnapshot: _parseUsageSnapshot(json),
  );
}

int? _nonNegativeToken(Object? value) => value is int && value >= 0 ? value : null;

ClaudeUsageSnapshot? _parseUsageSnapshot(Map<String, dynamic> json) {
  final id = json['session_id'];
  final rawModels = json['modelUsage'];
  if (id is! String || id.isEmpty || rawModels is! Map || rawModels.isEmpty) return null;
  final models = <String, ClaudeModelUsage>{};
  for (final entry in rawModels.entries) {
    if (entry.key is! String || (entry.key as String).isEmpty || entry.value is! Map) return null;
    final model = entry.value as Map;
    final input = model['inputTokens'];
    final output = model['outputTokens'];
    final cacheRead = model['cacheReadInputTokens'];
    final cacheWrite = model['cacheCreationInputTokens'];
    if (input is! int ||
        input < 0 ||
        output is! int ||
        output < 0 ||
        cacheRead is! int ||
        cacheRead < 0 ||
        cacheWrite is! int ||
        cacheWrite < 0) {
      return null;
    }
    models[entry.key as String] = ClaudeModelUsage(
      input: input,
      output: output,
      cacheRead: cacheRead,
      cacheWrite: cacheWrite,
    );
  }
  final rawCost = json['total_cost_usd'];
  final cost = rawCost is num && rawCost.isFinite && rawCost >= 0 ? rawCost.toDouble() : null;
  return ClaudeUsageSnapshot(nativeSessionId: id, models: models, totalCostUsd: cost);
}

// ---------------------------------------------------------------------------
// Model catalogue
// ---------------------------------------------------------------------------

/// Builds the account's model catalogue from the `initialize` and
/// `get_settings` control responses, each passed as the whole stdout line.
///
/// Both surfaces are undocumented CLI output, so a missing or mistyped field
/// this reads throws [FormatException] instead of yielding a partial list. The
/// `default` row is the account default rather than a model, and a `disabled`
/// row is not selectable; neither becomes an entry. The default resolves to the
/// first entry whose `resolvedModel` or `value` equals `applied.model`.
ModelCatalogue claudeModelCatalogue({
  required Map<String, dynamic> initialize,
  required Map<String, dynamic> settings,
}) {
  final rows = _controlPayload(initialize, 'initialize')['models'];
  if (rows is! List) throw const FormatException('Claude initialize response carries no models list');
  final applied = _controlPayload(settings, 'get_settings')['applied'];
  final appliedModel = applied is Map<String, dynamic> ? applied['model'] : null;
  if (appliedModel is! String) throw const FormatException('Claude get_settings response carries no applied.model');

  final entries = <ModelCatalogueEntry>[];
  String? defaultId;
  for (final row in rows) {
    if (row is! Map<String, dynamic>) throw const FormatException('Claude models row is not an object');
    final value = row['value'];
    final label = row['displayName'];
    final resolved = row['resolvedModel'];
    final efforts = row['supportedEffortLevels'];
    final disabled = row['disabled'];
    if (value is! String || label is! String || resolved is! String) {
      throw FormatException('Claude models row lacks value, displayName or resolvedModel: $row');
    }
    if ((efforts != null && (efforts is! List || efforts.any((effort) => effort is! String))) ||
        (disabled != null && disabled is! bool)) {
      throw FormatException('Claude models row "$value" carries malformed supportedEffortLevels or disabled');
    }
    if (value == 'default' || disabled == true) continue;
    entries.add(
      ModelCatalogueEntry(
        id: value,
        label: label,
        efforts: List<String>.unmodifiable(efforts == null ? const <String>[] : (efforts as List).cast<String>()),
      ),
    );
    if (defaultId == null && (resolved == appliedModel || value == appliedModel)) defaultId = value;
  }
  return ModelCatalogue(entries: List.unmodifiable(entries), defaultId: defaultId);
}

Map<String, dynamic> _controlPayload(Map<String, dynamic> line, String request) {
  final response = line['response'];
  final payload = response is Map<String, dynamic> && response['subtype'] == 'success' ? response['response'] : null;
  if (payload is! Map<String, dynamic>) throw FormatException('Claude $request control response is not a success');
  return payload;
}
