import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart';

/// Bridges guard verdict, permission denied and failed authentication events
/// from the core event bus into audit logging.
class GuardAuditSubscriber {
  final GuardAuditLogger _logger;
  StreamSubscription<GuardBlockEvent>? _subscription;
  StreamSubscription<ToolPermissionDeniedEvent>? _permissionDeniedSubscription;
  StreamSubscription<FailedAuthEvent>? _failedAuthSubscription;

  /// Webhook surfaces throttle nobody and a caller can rotate addresses, so entries are bounded per surface.
  final _failedAuthEntries = SlidingWindowRateLimiter(limit: 20, window: const Duration(minutes: 1));

  new(this._logger);

  /// Start listening on the given [EventBus].
  void subscribe(EventBus bus) {
    _subscription = bus.on<GuardBlockEvent>().listen((event) {
      _logger.logVerdict(
        verdict: switch (event.verdict) {
          'block' => GuardVerdict.block(event.verdictMessage ?? ''),
          'warn' => GuardVerdict.warn(event.verdictMessage ?? ''),
          _ => GuardVerdict.warn(event.verdictMessage ?? ''),
        },
        guardName: event.guardName,
        guardCategory: event.guardCategory,
        hookPoint: event.hookPoint,
        timestamp: event.timestamp,
        rawProviderToolName: event.rawProviderToolName,
        tool: event.toolName,
        agentId: event.agentId,
        sessionId: event.sessionId,
        channel: event.channel,
        peerId: event.peerId,
        command: event.command,
      );
    });
    _permissionDeniedSubscription = bus.on<ToolPermissionDeniedEvent>().listen((event) {
      _logger.logPermissionDenied(
        toolName: event.toolName,
        reason: event.reason,
        sessionId: event.sessionId,
        timestamp: event.timestamp,
      );
    });
    _failedAuthSubscription = bus.on<FailedAuthEvent>().listen(_logFailedAuth);
  }

  /// Records neither the caller-controlled path nor any credential.
  void _logFailedAuth(FailedAuthEvent event) {
    if (event.limited || !_failedAuthEntries.check(event.source, now: event.timestamp)) return;
    final remoteKey = event.remoteKey;
    _logger.logVerdict(
      verdict: GuardVerdict.block(event.reason),
      guardName: 'FailedAuth',
      guardCategory: 'auth',
      hookPoint: event.source,
      timestamp: event.timestamp,
      // Behind a trusted proxy the caller can write this value.
      peerId: remoteKey == null ? null : truncate(remoteKey, 64),
    );
  }

  /// Cancel all subscriptions.
  Future<void> cancel() async {
    await _subscription?.cancel();
    await _permissionDeniedSubscription?.cancel();
    await _failedAuthSubscription?.cancel();
  }
}
