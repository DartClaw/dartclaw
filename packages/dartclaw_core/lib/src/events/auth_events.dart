part of 'dartclaw_event.dart';

/// Fired when authentication fails on a gateway, login, or webhook surface.
// NOT_ALERTABLE: auth telemetry — tracked in audit logs and metrics
final class FailedAuthEvent extends DartclawEvent {
  /// Surface that emitted the authentication failure.
  final String source;

  /// Request path or endpoint associated with the failure.
  final String path;

  /// Human-readable explanation of the failure.
  final String reason;

  /// Optional remote key such as IP address or token fingerprint.
  final String? remoteKey;

  /// Whether rate limiting or a hard limit was applied.
  final bool limited;

  @override
  /// Timestamp when the authentication failure occurred.
  final DateTime timestamp;

  /// Creates an authentication failure event.
  new({
    required this.source,
    required this.path,
    required this.reason,
    this.remoteKey,
    required this.limited,
    required this.timestamp,
  });

  @override
  String toString() => 'FailedAuthEvent(source: $source, path: $path, reason: $reason, limited: $limited)';
}

/// Fired when a guard blocks or warns on input.
final class GuardBlockEvent extends DartclawEvent {
  /// Stable name of the guard that emitted the verdict.
  final String guardName;

  /// High-level guard category such as `file` or `network`.
  final String guardCategory;

  /// Verdict label such as `warn` or `block`.
  final String verdict;

  /// Optional explanatory message returned by the guard.
  final String? verdictMessage;

  /// Hook point where the guard evaluated the input.
  final String hookPoint;

  /// Raw provider-native tool name associated with the verdict, if any.
  final String? rawProviderToolName;

  /// Canonical tool name evaluated by the guard, if any.
  final String? toolName;

  /// Logical-agent identity associated with the verdict, if any.
  final String? agentId;

  /// Deterministic session key associated with the event, if known.
  final String? sessionKey;

  /// Concrete session id associated with the event, if known.
  final String? sessionId;

  /// Channel associated with the event, if any.
  final String? channel;

  /// Peer identifier associated with the event, if any.
  final String? peerId;

  /// Shell command of the evaluated tool call, if any, unredacted: a sink redacts it before it leaves the process.
  final String? command;

  @override
  /// Timestamp when the guard verdict was produced.
  final DateTime timestamp;

  /// Creates a guard block-or-warn event.
  new({
    required this.guardName,
    required this.guardCategory,
    required this.verdict,
    this.verdictMessage,
    required this.hookPoint,
    this.rawProviderToolName,
    this.toolName,
    this.agentId,
    this.sessionKey,
    this.sessionId,
    this.channel,
    this.peerId,
    this.command,
    required this.timestamp,
  });

  @override
  String toString() =>
      'GuardBlockEvent(guard: $guardName, category: $guardCategory, verdict: $verdict, hook: $hookPoint)';
}

/// Fired when Claude Code denies a tool call at its own permission layer.
///
/// This fires when Claude Code itself denies a tool, NOT when DartClaw's guard
/// chain blocks it. A tool denied by `PreToolUse` never reaches this hook.
/// Informational only — no response action needed from DartClaw.
// NOT_ALERTABLE: informational telemetry — no operator action required
final class ToolPermissionDeniedEvent extends DartclawEvent {
  /// Native Claude Code tool name that was denied.
  final String toolName;

  /// Session ID from the harness, if available.
  final String? sessionId;

  /// Optional reason provided by Claude Code.
  final String? reason;

  @override
  final DateTime timestamp;

  /// Creates a tool permission denied event.
  new({required this.toolName, this.sessionId, this.reason, required this.timestamp});

  @override
  String toString() => 'ToolPermissionDeniedEvent(tool: $toolName, reason: $reason)';
}

/// Fired when configuration values change via the config API.
// NOT_ALERTABLE: config mutation telemetry — surfaced in UI state
final class ConfigChangedEvent extends DartclawEvent {
  /// Fully-qualified config keys that changed.
  final List<String> changedKeys;

  /// Previous values for changed keys.
  final Map<String, dynamic> oldValues;

  /// New values for changed keys.
  final Map<String, dynamic> newValues;

  /// Whether the change requires a runtime restart to fully apply.
  final bool requiresRestart;

  @override
  /// Timestamp when the config change was recorded.
  final DateTime timestamp;

  /// Creates a configuration change event.
  new({
    required this.changedKeys,
    required this.oldValues,
    required this.newValues,
    required this.requiresRestart,
    required this.timestamp,
  });

  @override
  String toString() => 'ConfigChangedEvent(keys: $changedKeys, requiresRestart: $requiresRestart)';
}
