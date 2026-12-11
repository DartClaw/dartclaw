import 'package:logging/logging.dart';

import 'claude_protocol.dart' as claude_protocol;
import 'canonical_tool.dart';
import 'base_protocol_adapter.dart';
import 'protocol_message.dart';
import 'tool_policy.dart' as tool_policy;

/// Claude-specific implementation of [ProtocolAdapter].
class ClaudeProtocolAdapter extends BaseProtocolAdapter {
  static final _log = Logger('ClaudeProtocolAdapter');

  static const _ownMcpPrefix = 'mcp__${dartclawMcpServerName}__';

  /// Claude built-ins with no canonical category whose `claude:<name>` fallback
  /// is the name guards match them by (`TaskToolFilterGuard` admits each under
  /// any allowlist), so evaluating them under it is expected rather than a gap
  /// in the taxonomy.
  static const expectedFallbackToolNames = {'Skill', 'ToolSearch', 'StructuredOutput'};

  final Map<String, CanonicalTool> _ownMcpToolCanonicals;

  new({Map<String, CanonicalTool> ownMcpToolCanonicals = const {}})
    : _ownMcpToolCanonicals = Map.unmodifiable(ownMcpToolCanonicals);

  @override
  ProtocolMessage? parseLine(String line) {
    final message = claude_protocol.parseJsonlLine(line);
    if (message == null) return null;

    return switch (message) {
      claude_protocol.StreamTextDelta(:final text) => TextDelta(text),
      claude_protocol.ToolUseBlock(:final name, :final id, :final input) => ToolUse(name: name, id: id, input: input),
      claude_protocol.ToolResultBlock(:final toolId, :final output, :final isError) => ToolResultMessage(
        toolId: toolId,
        output: output,
        isError: isError,
      ),
      claude_protocol.ControlRequest(:final requestId, :final subtype, :final data) => ControlRequest(
        requestId: requestId,
        subtype: subtype,
        data: data,
      ),
      claude_protocol.TerminalResult(
        :final stopReason,
        :final subtype,
        :final structuredOutput,
        :final finalText,
        :final costUsd,
        :final durationMs,
        :final inputTokens,
        :final outputTokens,
        :final cacheReadInputTokens,
        :final cacheCreationInputTokens,
        :final usageSnapshot,
      ) =>
        TurnComplete(
          stopReason: stopReason,
          subtype: subtype,
          structuredOutput: structuredOutput,
          finalText: finalText,
          costUsd: costUsd,
          durationMs: durationMs,
          inputTokens: inputTokens,
          outputTokens: outputTokens,
          cacheReadTokens: cacheReadInputTokens,
          cacheWriteTokens: cacheCreationInputTokens,
          claudeUsageSnapshot: usageSnapshot,
        ),
      claude_protocol.SystemInit(:final sessionId, :final toolCount, :final contextWindow) => SystemInit(
        sessionId: sessionId,
        toolCount: toolCount,
        contextWindow: contextWindow,
      ),
      claude_protocol.CompactBoundary(:final trigger, :final preTokens) => CompactBoundary(
        trigger: trigger,
        preTokens: preTokens,
      ),
      claude_protocol.BackgroundTasksChanged(:final tasks) => BackgroundTasksChanged(tasks: tasks),
    };
  }

  /// Builds a Claude JSONL turn request.
  ///
  /// The [history] parameter is intentionally unused here — the Claude CLI
  /// stream-json protocol has no `previousResponseItems` equivalent. History
  /// replay is handled by [ClaudeCodeHarness] via user-message injection on
  /// cold-process turns. [CodexProtocolAdapter] actively uses [history] for
  /// `previousResponseItems`; the parameter remains on the [ProtocolAdapter]
  /// interface so Codex call sites are unaffected.
  ///
  /// [images] extends the [ProtocolAdapter] signature: each `{mediaType, data}` entry becomes a base64 `image` content
  /// block after the text block. Without images `content` stays the plain string.
  @override
  Map<String, dynamic> buildTurnRequest({
    required String message,
    String? systemPrompt,
    String? threadId,
    List<Map<String, dynamic>>? history,
    Map<String, dynamic>? settings,
    List<Map<String, dynamic>>? images,
  }) {
    final payload = <String, dynamic>{
      'type': 'user',
      'message': {
        'role': 'user',
        'content': images == null || images.isEmpty
            ? message
            : [
                {'type': 'text', 'text': message},
                for (final image in images)
                  {
                    'type': 'image',
                    'source': {'type': 'base64', 'media_type': image['mediaType'], 'data': image['data']},
                  },
              ],
      },
    };
    if (systemPrompt != null) {
      payload['system_prompt'] = systemPrompt;
    }
    return payload;
  }

  @override
  Map<String, dynamic> buildApprovalResponse(
    String requestId, {
    required bool allow,
    String? toolUseId,
    String? reason,
  }) {
    return tool_policy.buildToolResponse(requestId, allow: allow, toolUseId: toolUseId);
  }

  /// Builds a Claude `hook_callback` success response.
  Map<String, dynamic> buildHookResponse(String requestId, {required bool allow, String? reason}) {
    return tool_policy.buildHookResponse(requestId, allow: allow, reason: reason);
  }

  /// Builds a Claude success response for unrecognised control subtypes.
  Map<String, dynamic> buildGenericResponse(String requestId) {
    return tool_policy.buildGenericResponse(requestId);
  }

  /// Builds a Claude initialize `control_request`.
  ///
  /// Only hooks travel here. Tool policy, turn caps, model and effort are spawn
  /// flags: the SDK protocol has no initialize field for them and the CLI
  /// ignores unknown ones.
  Map<String, dynamic> buildInitializeRequest({required String requestId, required Map<String, dynamic> hooks}) {
    final request = <String, dynamic>{'subtype': 'initialize', 'hooks': hooks};
    return {'type': 'control_request', 'request_id': requestId, 'request': request};
  }

  /// Builds a Claude `get_settings` `control_request`, whose `applied.model`
  /// names the model this process runs.
  Map<String, dynamic> buildGetSettingsRequest({required String requestId}) => {
    'type': 'control_request',
    'request_id': requestId,
    'request': {'subtype': 'get_settings'},
  };

  /// Builds a Claude credential-strip hook response with an updated input.
  Map<String, dynamic> buildCredentialStripResponse(String requestId, Map<String, dynamic> updatedInput) {
    return {
      'type': 'control_response',
      'response': {
        'subtype': 'success',
        'request_id': requestId,
        'response': {
          'continue': true,
          'hookSpecificOutput': {'hookEventName': 'PreToolUse', 'updatedInput': updatedInput},
        },
      },
    };
  }

  /// The Claude-native spelling of a canonical tool name, for `--disallowedTools`.
  ///
  /// The inverse of [mapToolName] for the built-ins it maps; a name that is
  /// not a canonical stable name is already native (or an MCP tool) and passes
  /// through. `file_read` and `file_edit` name several built-ins, so they
  /// expand to all of them.
  static List<String> nativeToolNames(String name) => switch (name) {
    'shell' => const ['Bash'],
    'file_read' => const ['Read', 'Grep', 'Glob'],
    'file_write' => const ['Write'],
    'file_edit' => const ['Edit', 'NotebookEdit'],
    'web_fetch' => const ['WebFetch'],
    'web_search' => const ['WebSearch'],
    _ => [name],
  };

  @override
  CanonicalTool? mapToolName(String providerToolName, {String? kind}) {
    final canonical = switch (providerToolName) {
      'Bash' => CanonicalTool.shell,
      'Read' || 'Grep' || 'Glob' => CanonicalTool.fileRead,
      'Write' || 'write_file' => CanonicalTool.fileWrite,
      'Edit' || 'NotebookEdit' || 'edit_file' => CanonicalTool.fileEdit,
      'WebFetch' || 'web_fetch' => CanonicalTool.webFetch,
      'WebSearch' => CanonicalTool.webSearch,
      _ when providerToolName.startsWith(_ownMcpPrefix) =>
        _ownMcpToolCanonicals[providerToolName.substring(_ownMcpPrefix.length)] ?? CanonicalTool.mcpCall,
      _ when providerToolName.startsWith('mcp_') => CanonicalTool.mcpCall,
      _ => null,
    };

    if (canonical == null && expectedFallbackToolNames.contains(providerToolName)) {
      _log.fine('Claude tool $providerToolName evaluates under its claude:$providerToolName fallback');
      return null;
    }
    return warnOnUnmappedToolName(_log, 'Claude', providerToolName, canonical);
  }
}
