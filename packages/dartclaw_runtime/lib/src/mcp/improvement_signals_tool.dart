import 'package:dartclaw_core/dartclaw_core.dart';

import '../improvement/improvement_signal_reader.dart';
import 'mcp_server.dart';
import 'tool_schema.dart';

/// MCP tool that hands an improvement run its project's trusted signals, held-back patterns and open proposals.
///
/// It takes no arguments: the project and an optional `SINCE`/`UNTIL` window come from the calling workflow run's
/// variables, and the filter (`admin` feedback and host-recorded failures, never error text) is the reader's. Each
/// call records what the run was supplied, which is what the intake later checks citations against. It registers
/// whatever the store; without one it answers `improvement_not_enabled`.
class ImprovementSignalsTool extends ContextualMcpTool {
  new({
    required ImprovementSignalReader? signals,
    required ImprovementProposalRepository? proposals,
    DateTime Function()? now,
  }) : _signals = signals,
       _proposals = proposals,
       _now = now ?? DateTime.now;

  final ImprovementSignalReader? _signals;
  final ImprovementProposalRepository? _proposals;
  final DateTime Function() _now;

  @override
  String get name => 'improvement_signals';

  @override
  String get description =>
      "Read this improvement run's project signals: the owner's review feedback and the host-recorded failures newer "
      'than the last completed improvement run (at most ${ImprovementSignalReader.maxSignals}, oldest first), with the '
      'held-back patterns and open proposals. Cite runs by the ids it returns. Takes no arguments.';

  @override
  Map<String, dynamic> get inputSchema => toolSchema(const {}, const []);

  // It records the supply, but that is host bookkeeping: it changes no work, definition or feedback.
  @override
  McpToolAccess get access => McpToolAccess.read;

  @override
  Future<ToolResult> callWithContext(Map<String, dynamic> args, McpCallerContext context) async {
    if (args.isNotEmpty) return toolError('invalid_request', 'improvement_signals takes no arguments');
    final signals = _signals;
    final proposals = _proposals;
    if (signals == null || proposals == null) {
      return toolError(
        'improvement_not_enabled',
        'Improvement proposals are recorded only on a PostgreSQL-backed deployment',
      );
    }
    final run = await signals.callingRun(sessionId: context.sessionId, taskId: context.taskId);
    if (run == null) {
      return toolError('not_a_workflow_step', 'improvement_signals is called from a running workflow step');
    }
    final projectId = run.variablesJson['PROJECT']?.trim() ?? '';
    if (projectId.isEmpty) return toolError('project_missing', 'Workflow run ${run.id} has no PROJECT');

    final window = <String, DateTime>{};
    for (final variable in const ['SINCE', 'UNTIL']) {
      final raw = run.variablesJson[variable]?.trim() ?? '';
      if (raw.isEmpty) continue;
      final parsed = DateTime.tryParse(raw);
      if (parsed == null) return toolError('invalid_window', '$variable must be an ISO-8601 date-time, got "$raw"');
      window[variable] = parsed.toUtc();
    }
    final readAt = _now().toUtc();
    // Nothing after the read time has been read, so a later UNTIL would carry the watermark past signals still to come.
    final requestedUntil = window['UNTIL'];
    final until = requestedUntil == null || requestedUntil.isAfter(readAt) ? readAt : requestedUntil;
    final since = window['SINCE'] ?? await proposals.watermark(projectId);
    if (since != null && !since.isBefore(until)) {
      return toolError('invalid_window', 'The window must start before it ends');
    }

    final batch = await signals.read(projectId: projectId, after: since, until: until);
    await proposals.recordSupply(
      SignalSupply(
        runId: run.id,
        projectId: projectId,
        readUntil: batch.readUntil,
        runs: batch.runs,
        aliases: batch.aliases,
        readAt: readAt,
      ),
    );
    final held = await proposals.listHeldPatterns(projectId);
    final open = await proposals.listProposals(projectId: projectId, states: {ImprovementProposalState.open});
    return toolJson({
      'project': projectId,
      'since': since?.toIso8601String(),
      'until': batch.readUntil.toIso8601String(),
      'signals': [for (final signal in batch.signals) _signalJson(signal)],
      'held_back': [
        for (final pattern in held)
          {
            'pattern': pattern.pattern,
            'target': pattern.target.toJson(),
            'problem': pattern.problem,
            'citing_runs': [for (final run in pattern.citedRuns) _runJson(run)],
            if (pattern.lastRejectedAt case final rejectedAt?) 'rejected_at': rejectedAt.toIso8601String(),
          },
      ],
      'open_proposals': [
        for (final proposal in open)
          {'id': proposal.id, 'pattern': proposal.pattern, 'target': proposal.target.toJson()},
      ],
      'truncated': batch.truncated,
    });
  }
}

Map<String, Object?> _runJson(CitedRun run) => {'id': run.id, 'kind': run.kind.name};

Map<String, Object?> _signalJson(ImprovementSignal signal) => {
  'id': signal.id,
  'kind': signal.kind.wireName,
  'run': _runJson(signal.run),
  'task_id': ?signal.taskId,
  'step_id': ?signal.stepId,
  'resolution': ?signal.resolution,
  'failure_kind': ?signal.failureKind,
  'text': ?signal.text,
  'at': signal.at.toIso8601String(),
};
