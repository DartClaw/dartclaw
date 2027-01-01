import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show workflowRunProjectId;

import '../improvement/improvement_signal_reader.dart';
import 'mcp_server.dart';
import 'tool_schema.dart';

/// MCP tool that hands an improvement run its project's trusted signals.
///
/// It takes no arguments: the project and an optional `SINCE`/`UNTIL` window come from the calling workflow run's
/// variables, and the filter (`admin` feedback and host-recorded failures, never error text) is the reader's. It
/// registers whatever the store; without a reader it answers `improvement_not_enabled`.
class ImprovementSignalsTool extends ContextualMcpTool {
  new({required ImprovementSignalReader? signals, DateTime Function()? now})
    : _signals = signals,
      _now = now ?? DateTime.now;

  /// The window's length when the run sets no `SINCE`.
  static const defaultWindow = Duration(days: 30);

  final ImprovementSignalReader? _signals;
  final DateTime Function() _now;

  @override
  String get name => 'improvement_signals';

  @override
  String get description =>
      "Read this improvement run's project signals: the owner's review feedback and the host-recorded failures of the "
      "run's SINCE/UNTIL window, by default the last ${defaultWindow.inDays} days (at most the newest "
      '${ImprovementSignalReader.maxSignals}, oldest first). Cite runs by the run_id it returns. Takes no arguments.';

  @override
  Map<String, dynamic> get inputSchema => toolSchema(const {}, const []);

  @override
  McpToolAccess get access => McpToolAccess.read;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    if (args.isNotEmpty) return toolError('invalid_request', 'improvement_signals takes no arguments');
    final signals = _signals;
    if (signals == null) {
      return toolError('improvement_not_enabled', 'Improvement signals are recorded only by dartclaw serve');
    }
    final run = await signals.callingRun(sessionId: context.sessionId, taskId: context.taskId);
    if (run == null) {
      return toolError('not_a_workflow_step', 'improvement_signals is called from a running workflow step');
    }
    final projectId = workflowRunProjectId(run);
    if (projectId == null) return toolError('project_missing', 'Workflow run ${run.id} has no PROJECT');

    final ({DateTime since, DateTime until}) window;
    try {
      window = _window(run.variablesJson);
    } on FormatException catch (error) {
      return toolError('invalid_window', error.message);
    }
    final batch = await signals.read(projectId: projectId, after: window.since, until: window.until);
    return toolJson({
      'project': projectId,
      'since': window.since.toIso8601String(),
      'until': window.until.toIso8601String(),
      'signals': [for (final signal in batch.signals) _signalJson(signal)],
      'truncated': batch.truncated,
    });
  }

  ({DateTime since, DateTime until}) _window(Map<String, String> variables) {
    DateTime? bound(String variable) {
      final raw = variables[variable]?.trim() ?? '';
      if (raw.isEmpty) return null;
      final parsed = DateTime.tryParse(raw);
      if (parsed == null) throw FormatException('$variable must be an ISO-8601 date-time, got "$raw"');
      return parsed.toUtc();
    }

    final until = bound('UNTIL') ?? _now().toUtc();
    final since = bound('SINCE') ?? until.subtract(defaultWindow);
    if (!since.isBefore(until)) throw const FormatException('The window must start before it ends');
    return (since: since, until: until);
  }
}

Map<String, Object?> _signalJson(ImprovementSignal signal) => {
  'kind': signal.kind.wireName,
  'run_id': signal.runId,
  'task_id': ?signal.taskId,
  'step_id': ?signal.stepId,
  'resolution': ?signal.resolution,
  'failure_kind': ?signal.failureKind,
  'text': ?signal.text,
  'at': signal.at.toIso8601String(),
};
