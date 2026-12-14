import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';

import 'guard_verdict.dart';
import 'message_redactor.dart';
import 'string_util.dart';

// ---------------------------------------------------------------------------
// AuditEntry
// ---------------------------------------------------------------------------

/// A single guard audit event persisted to a date-partitioned audit NDJSON file.
class AuditEntry {
  /// When the audited event occurred.
  final DateTime timestamp;

  /// Stable name of the guard that emitted the verdict.
  final String guard;

  /// Hook point at which the guard evaluated.
  final String hook;

  /// Verdict label such as `pass`, `warn`, or `block`.
  final String verdict;

  /// Optional explanatory reason attached to the verdict.
  final String? reason;

  /// Raw provider-native tool name associated with the verdict, if any.
  final String? rawProviderToolName;

  /// Logical-agent identity associated with the verdict, if any.
  final String? agentId;

  /// Session identifier associated with the event, if available.
  final String? sessionId;

  /// Channel name associated with the event, if available.
  final String? channel;

  /// Peer identifier associated with the event, if available.
  final String? peerId;

  /// External MCP server name or inbound tool host, if available.
  final String? server;

  /// Tool name associated with the audited decision, if available.
  final String? tool;

  /// Egress decision label such as `allow` or `deny`, if available.
  final String? decision;

  /// Principal responsible for the audited action, if available.
  final String? principal;

  /// Knowledge reader identity, when the event concerns a shared read.
  final String? reader;

  /// Credential reference name, never the resolved credential value.
  final String? credentialRef;

  /// Workflow run the audited decision concerns, if any.
  final String? runId;

  /// Workflow step the audited decision concerns, if any.
  final String? stepId;

  /// Shell command of the audited tool call, if any, as [GuardAuditLogger.logVerdict] recorded it: redacted, then
  /// bounded to [GuardAuditLogger.maxCommandLength].
  final String? command;

  /// Creates a structured audit entry.
  const new({
    required this.timestamp,
    required this.guard,
    required this.hook,
    required this.verdict,
    this.reason,
    this.rawProviderToolName,
    this.agentId,
    this.sessionId,
    this.channel,
    this.peerId,
    this.server,
    this.tool,
    this.decision,
    this.principal,
    this.reader,
    this.credentialRef,
    this.runId,
    this.stepId,
    this.command,
  });

  /// Deserializes an [AuditEntry] from a JSON map (NDJSON line).
  factory fromJson(Map<String, dynamic> json) {
    return AuditEntry(
      timestamp: DateTime.parse(json['timestamp'] as String),
      guard: json['guard'] as String,
      hook: json['hook'] as String,
      verdict: json['verdict'] as String,
      reason: json['reason'] as String?,
      rawProviderToolName: json['rawProviderToolName'] as String?,
      agentId: json['agentId'] as String?,
      sessionId: json['sessionId'] as String?,
      channel: json['channel'] as String?,
      peerId: json['peerId'] as String?,
      server: json['server'] as String?,
      tool: json['tool'] as String?,
      decision: json['decision'] as String?,
      principal: json['principal'] as String?,
      reader: json['reader'] as String?,
      credentialRef: json['credentialRef'] as String?,
      runId: json['runId'] as String?,
      stepId: json['stepId'] as String?,
      command: json['command'] as String?,
    );
  }

  /// Serializes this audit entry to a JSON-safe map.
  Map<String, dynamic> toJson() => {
    'timestamp': timestamp.toIso8601String(),
    'guard': guard,
    'hook': hook,
    'verdict': verdict,
    if (reason != null) 'reason': reason,
    if (rawProviderToolName != null) 'rawProviderToolName': rawProviderToolName,
    if (agentId != null) 'agentId': agentId,
    if (sessionId != null) 'sessionId': sessionId,
    if (channel != null) 'channel': channel,
    if (peerId != null) 'peerId': peerId,
    if (server != null) 'server': server,
    if (tool != null) 'tool': tool,
    if (decision != null) 'decision': decision,
    if (principal != null) 'principal': principal,
    if (reader != null) 'reader': reader,
    if (credentialRef != null) 'credentialRef': credentialRef,
    if (runId != null) 'runId': runId,
    if (stepId != null) 'stepId': stepId,
    if (command != null) 'command': command,
  };
}

// ---------------------------------------------------------------------------
// GuardAuditLogger
// ---------------------------------------------------------------------------

/// Structured audit logger for guard verdicts and tool usage.
///
/// When [dataDir] is provided, appends NDJSON entries to date-partitioned
/// `audit-YYYY-MM-DD.ndjson` files
/// alongside existing stdout logging. File writes are fire-and-forget
/// via [unawaited] to avoid affecting guard verdict latency.
class GuardAuditLogger {
  static final _log = Logger('GuardAudit');
  static final _auditFilePattern = RegExp(r'^audit-(\d{4}-\d{2}-\d{2})\.ndjson$');

  /// Base data directory where audit partitions are stored, or `null` for stdout only.
  final String? dataDir;

  /// Retained for constructor compatibility; date partitioning replaces rotation.
  final int maxEntries;

  /// Retained for constructor compatibility; no longer used.
  final int rotationCheckInterval;

  /// Longest recorded [AuditEntry.command], in UTF-16 code units, the `…` marker included.
  static const maxCommandLength = 2048;

  final MessageRedactor _redactor;
  bool _dirChecked = false;
  Future<void> _pendingWrite = Future.value();

  /// Creates an audit logger with optional file-backed persistence.
  ///
  /// [redactor] masks secrets in a recorded command; pass the deployment's instance so its configured patterns and
  /// registered literals apply. Without one, the built-in patterns still do, so a command is never written unredacted.
  new({this.dataDir, MessageRedactor? redactor, this.maxEntries = 10000, this.rotationCheckInterval = 100})
    : _redactor = redactor ?? MessageRedactor();

  /// Path to today's audit NDJSON partition. Only meaningful when [dataDir] is set.
  String get auditFilePath => _auditFilePathForDate(DateTime.now());

  /// Logs a verdict produced by a guard evaluation.
  ///
  /// Log level: INFO for pass, WARNING for warn and block. A block is the
  /// guard doing its job; a guard that throws or times out logs SEVERE in
  /// `GuardChain` before its failure becomes a block.
  /// When [dataDir] is set, also appends to a date-partitioned NDJSON file
  /// (fire-and-forget). [command], the shell command of the evaluated tool call, goes to that file only, redacted and
  /// then bounded to [maxCommandLength]; the log line never carries it.
  void logVerdict({
    required GuardVerdict verdict,
    required String guardName,
    required String guardCategory,
    required String hookPoint,
    required DateTime timestamp,
    String? rawProviderToolName,
    String? agentId,
    String? sessionId,
    String? channel,
    String? peerId,
    String? server,
    String? tool,
    String? decision,
    String? principal,
    String? credentialRef,
    String? command,
  }) {
    // Existing stdout logging — always runs.
    final msg =
        '[$guardName][$guardCategory][$hookPoint] '
        'verdict=${_verdictLabel(verdict)}'
        '${verdict.message != null ? ' msg=${verdict.message}' : ''} '
        'at=${timestamp.toIso8601String()}';

    if (verdict.isBlock || verdict.isWarn) {
      _log.warning(msg);
    } else {
      _log.info(msg);
    }

    // File sink — fire-and-forget when dataDir is configured.
    if (dataDir != null) {
      final entry = AuditEntry(
        timestamp: timestamp,
        guard: guardName,
        hook: hookPoint,
        verdict: _verdictLabel(verdict),
        reason: verdict.message,
        rawProviderToolName: rawProviderToolName,
        agentId: agentId,
        sessionId: sessionId,
        channel: channel,
        peerId: peerId,
        server: server,
        tool: tool,
        decision: decision,
        principal: principal,
        credentialRef: credentialRef,
        // Redacted before the cut, which could otherwise leave a secret's prefix that no longer matches its pattern.
        command: command == null ? null : truncate(_redactor.redact(command), maxCommandLength),
      );
      _pendingWrite = _pendingWrite.then((_) => _appendEntry(entry));
      unawaited(_pendingWrite);
    }
  }

  /// Completes when the appends queued **at call time** have been written.
  ///
  /// [logVerdict] and [logPermissionDenied] append fire-and-forget, so a caller
  /// shutting down must await this or lose the entries still in flight. It is
  /// not a global barrier: an append enqueued after this returns is not covered,
  /// so quiesce every producer first.
  ///
  /// Never throws. [writeEntry] resets the shared chain after a failed append,
  /// so it should not be in an error state; the handler stays as a guard against
  /// a caller's shutdown being aborted by an audit failure.
  Future<void> flush() => _pendingWrite.then((_) {}, onError: (_) {});

  /// Writes [entry] synchronously enough for callers that must fail closed.
  Future<void> writeEntry(AuditEntry entry) async {
    final msg =
        '[${entry.guard}][${entry.hook}] verdict=${entry.verdict}'
        '${entry.reason != null ? ' msg=${entry.reason}' : ''} at=${entry.timestamp.toIso8601String()}';
    switch (entry.verdict) {
      case 'pass':
      case 'allow':
        _log.info(msg);
      case 'warn':
        _log.warning(msg);
      default:
        _log.severe(msg);
    }
    if (dataDir == null) return;
    final write = _pendingWrite.then((_) => _appendEntryStrict(entry));
    // The awaiting caller still sees the failure, but the shared chain is reset
    // to a clean future: leaving it errored would make every later
    // fire-and-forget append a silent no-op (`.then` skips its callback) and
    // make every later writeEntry re-throw this stale error, permanently
    // killing the audit trail and wedging egress closed until restart.
    _pendingWrite = write.then((_) {}, onError: (_) {});
    await write;
  }

  /// Logs a `PermissionDenied` event from Claude Code's own permission layer.
  ///
  /// Log level: WARNING. When [dataDir] is set, appends an NDJSON audit entry
  /// with `guard: 'PermissionDenied'` and `verdict: 'denied'`.
  void logPermissionDenied({required String toolName, String? reason, String? sessionId, required DateTime timestamp}) {
    final msg =
        '[PermissionDenied][permission][PreToolUse] '
        'tool=$toolName'
        '${reason != null ? ' reason=$reason' : ''} '
        'at=${timestamp.toIso8601String()}';
    _log.warning(msg);

    if (dataDir != null) {
      final entry = AuditEntry(
        timestamp: timestamp,
        guard: 'PermissionDenied',
        hook: 'PermissionDenied',
        verdict: 'denied',
        reason: reason,
        rawProviderToolName: toolName,
        sessionId: sessionId,
      );
      _pendingWrite = _pendingWrite.then((_) => _appendEntry(entry));
      unawaited(_pendingWrite);
    }
  }

  /// Logs a PostToolUse audit entry (stdout only — no file sink).
  void logPostToolUse({required String toolName, required bool success, required Map<String, dynamic> response}) {
    final msg =
        '[PostToolUse] tool=$toolName success=$success'
        '${response.containsKey('error') ? ' error=${response['error']}' : ''}';
    if (success) {
      _log.info(msg);
    } else {
      _log.warning(msg);
    }
  }

  // ---------------------------------------------------------------------------
  // File sink internals
  // ---------------------------------------------------------------------------

  Future<void> _appendEntry(AuditEntry entry) async {
    try {
      await _appendEntryStrict(entry);
    } catch (e) {
      _log.warning('Failed to append audit entry: $e');
    }
  }

  Future<void> _appendEntryStrict(AuditEntry entry) async {
    await _ensureDataDirExists();

    final line = jsonEncode(entry.toJson());
    await File(_auditFilePathForDate(entry.timestamp)).writeAsString('$line\n', mode: FileMode.append);
  }

  /// Deletes dated partitions older than [maxRetentionDays]. Legacy
  /// `audit.ndjson` is deleted when its modification date crosses the same
  /// threshold.
  ///
  /// Returns the number of deleted files. `0` disables cleanup.
  Future<int> cleanOldFiles(int maxRetentionDays) {
    final cleanup = _pendingWrite.then((_) => _cleanOldFilesInternal(maxRetentionDays));
    // Same reset as writeEntry: the invariant that the shared chain is never
    // left errored must hold structurally, not by _cleanOldFilesInternal's
    // catch-all happening to swallow everything.
    _pendingWrite = cleanup.then((_) {}, onError: (_) {});
    return cleanup;
  }

  Future<int> _cleanOldFilesInternal(int maxRetentionDays) async {
    try {
      if (dataDir == null || maxRetentionDays <= 0) {
        return 0;
      }

      final dir = Directory(dataDir!);
      if (!dir.existsSync()) {
        return 0;
      }

      final cutoffDate = _dateOnly(DateTime.now()).subtract(Duration(days: maxRetentionDays - 1));
      var deletedCount = 0;

      await for (final entity in dir.list()) {
        if (entity is! File) {
          continue;
        }

        final fileName = entity.uri.pathSegments.last;
        final date = _auditDateFromFileName(fileName);
        final legacyDate = fileName == 'audit.ndjson' ? _dateOnly(await entity.lastModified()) : null;
        if (!(date?.isBefore(cutoffDate) ?? legacyDate?.isBefore(cutoffDate) ?? false)) {
          continue;
        }

        await entity.delete();
        deletedCount++;
      }

      return deletedCount;
    } catch (e) {
      _log.warning('Failed to clean old audit files: $e');
      return 0;
    }
  }

  String _auditFilePathForDate(DateTime date) => '$dataDir/audit-${date.toIso8601String().substring(0, 10)}.ndjson';

  Future<void> _ensureDataDirExists() async {
    if (_dirChecked) {
      return;
    }

    final dir = Directory(dataDir!);
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    _dirChecked = true;
  }

  static DateTime _dateOnly(DateTime value) => DateTime(value.year, value.month, value.day);

  static DateTime? _auditDateFromFileName(String fileName) {
    final match = _auditFilePattern.firstMatch(fileName);
    if (match == null) {
      return null;
    }

    try {
      return DateTime.parse(match.group(1)!);
    } on FormatException {
      return null;
    }
  }

  static String _verdictLabel(GuardVerdict v) => switch (v) {
    GuardBlock() => 'block',
    GuardWarn() => 'warn',
    GuardPass() => 'pass',
  };
}
