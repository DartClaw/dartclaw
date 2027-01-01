import 'dart:async';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:logging/logging.dart';

import '../concurrency/session_mutation_coordinator.dart';
import '../conversation/conversation_clear.dart';
import '../conversation/conversation_service.dart' show ConversationMutationException;
import '../runtime/channel_agent_binding.dart';

/// Describes the effect that a reset confirmation authorizes.
String sessionResetConfirmation({required bool archives}) => archives
    ? 'Archive this conversation and start a fresh session? Saved memory stays. You can only reverse its approved changes while this chat is active. Changes waiting for review stay under Memory.'
    : 'Remove the messages, queued work and attachments? This chat keeps its settings. Saved memory stays, but you can no longer reverse its changes from Reviews.';

typedef ChannelResetBinding = ({ChannelAgentBinding? binding, ChannelDmRoute? dmRoute});

/// Manages session reset policies: daily timer + per-session idle timeout.
///
/// On reset, keyed sessions (main/channel/cron) are converted to archive type
/// and a fresh session is created with the same key. User sessions have their
/// messages cleared in place. The daily timer fires at a configurable hour
/// (default 4 AM); a negative hour disables it. Idle timeout is opt-in
/// (default 0 = disabled).
class SessionResetService implements Reconfigurable {
  static final _log = Logger('SessionResetService');

  final SessionService _sessions;
  Future<bool> Function(String key)? canRotateScheduled;
  final MessageService _messages;
  int? _configuredResetHour;
  int _idleTimeoutMinutes;
  Future<void> Function(String sessionId)? _resetSessionContinuity;
  SessionMutationCoordinator _mutations = SessionMutationCoordinator();
  final _channelAdmissions = SessionMutationCoordinator();
  ChannelResetBinding Function(Session, ChannelMessage?, ChannelDmRoute?)? _resolveBinding;
  Future<void> Function(String)? _clearConversation;
  final DateTime Function() _clock;

  Timer? _dailyTimer;
  bool _started = false;
  final Map<String, ({Timer timer, DateTime activity})> _idleTimers = {};

  new({
    required SessionService sessions,
    required MessageService messages,
    int? resetHour,
    DateTime Function()? clock,
    int idleTimeoutMinutes = 0,
  }) : _sessions = sessions,
       _messages = messages,
       _configuredResetHour = resetHour,
       _clock = clock ?? DateTime.now,
       _idleTimeoutMinutes = idleTimeoutMinutes;

  int get _resetHour => _configuredResetHour ?? const SessionConfig.defaults().resetHour;

  @override
  Set<String> get watchKeys => const {'sessions.*'};

  @override
  void reconfigure(ConfigDelta delta) {
    final newHour = delta.current.sessions.resetHour;
    final newIdle = delta.current.sessions.idleTimeoutMinutes;
    final hourChanged = newHour != _resetHour;
    _configuredResetHour = delta.current.sessions.configuredResetHour;
    if (newIdle != _idleTimeoutMinutes) {
      _idleTimeoutMinutes = newIdle;
      for (final MapEntry(key: sessionId, :value) in _idleTimers.entries.toList()) {
        _scheduleIdleTimer(sessionId, value.activity, _clock().difference(value.activity));
      }
    }
    _log.info('SessionResetService reconfigured (resetHour: $_resetHour, idleTimeoutMinutes: $_idleTimeoutMinutes)');
    // A disabled hour holds no timer, so a null one no longer distinguishes
    // "never started" from "switched off" — only `_started` does.
    if (hourChanged && _started) {
      _dailyTimer?.cancel();
      _dailyTimer = null;
      _scheduleDailyTimer();
    }
  }

  /// Starts the daily reset timer.
  void start() {
    _started = true;
    _scheduleDailyTimer();
  }

  /// Records activity on [sessionId], resetting the idle timer.
  void touchActivity(String sessionId) => _scheduleIdleTimer(sessionId, _clock(), Duration.zero);

  void _scheduleIdleTimer(String sessionId, DateTime activity, Duration elapsed) {
    _idleTimers.remove(sessionId)?.timer.cancel();
    if (_idleTimeoutMinutes <= 0) return;
    final remaining = Duration(minutes: _idleTimeoutMinutes) - elapsed;
    final timer = Timer(remaining, () {
      _idleTimers.remove(sessionId);
      unawaited(runIdleReset(sessionId));
    });
    _idleTimers[sessionId] = (timer: timer, activity: activity);
  }

  /// Connects reset orchestration to the turn layer after services are wired.
  void bindSessionContinuityResetter(Future<void> Function(String sessionId)? resetter) {
    _resetSessionContinuity = resetter;
  }

  /// Use web admission's mutation chain and file owner for an in-place clear.
  void bindConversationClear({required SessionMutationCoordinator mutations, Future<void> Function(String)? clear}) {
    _mutations = mutations;
    _clearConversation = clear;
  }

  /// Resolves active channel bindings from the same authority that admits incoming turns.
  void bindChannelResolver(ChannelResetBinding Function(Session, ChannelMessage?, ChannelDmRoute?) resolver) {
    _resolveBinding = resolver;
  }

  /// Serializes preparation and reservation against rotation of the same key.
  Future<T> admitChannel<T>(String key, Future<T> Function() admit) => _channelAdmissions.run(key, admit);

  /// Rotates the key or clears the unkeyed conversation after revalidating its current target.
  ///
  /// Returns the retained session ID for an in-place clear.
  Future<String?> resetSession(
    String sessionId, {
    int? expectedRevision,
    String? expectedKey,
    ChannelMessage? command,
  }) => _mutations.run(sessionId, () async {
    final session = await _sessions.getSession(sessionId);
    if (session == null) {
      throw const ConversationMutationException(404, 'SESSION_NOT_FOUND', 'Session not found');
    }
    if (session.type == SessionType.archive ||
        session.type == SessionType.task ||
        session.type == SessionType.logicalAgent) {
      throw ConversationMutationException(403, 'FORBIDDEN', 'Cannot reset ${session.type.name} session');
    }
    final key = session.channelKey;
    if (expectedKey != null && expectedKey != key) {
      throw const ConversationMutationException(409, 'RESET_TARGET_CHANGED', 'Conversation route changed');
    }
    final revision = await _checkRevision(sessionId, expectedRevision);
    if (key == null) {
      await _invalidateContinuity(sessionId);
      await _checkRevision(sessionId, revision);
      final clear = _clearConversation;
      if (clear == null) {
        await clearConversation(sessions: _sessions, messages: _messages, sessionId: sessionId, now: _clock());
      } else {
        await clear(sessionId);
      }
    } else {
      if (_channelAdmissions.hasPending(key)) {
        throw const ConversationMutationException(409, 'SESSION_BUSY', 'Cannot reset: turn admission in progress');
      }
      await _channelAdmissions.run(key, () => _rotate(session, key, command, revision));
    }
    _idleTimers.remove(sessionId)?.timer.cancel();
    return key == null ? sessionId : null;
  });

  Future<int> _checkRevision(String sessionId, int? expectedRevision) async {
    final current = await _sessions.getConversationState(sessionId);
    if (expectedRevision != null && current.revision != expectedRevision) {
      throw ConversationMutationException(
        409,
        'STALE_CONVERSATION_REVISION',
        'Conversation changed since this action was shown',
        current: current,
      );
    }
    return current.revision;
  }

  Future<void> _invalidateContinuity(String id) async {
    try {
      await _resetSessionContinuity?.call(id);
    } on BusyTurnException {
      throw const ConversationMutationException(409, 'SESSION_BUSY', 'Cannot reset: turn in progress');
    }
  }

  Future<void> _requireCurrentKey(Session session, String key) async {
    if ((await _sessions.getByKey(key))?.id != session.id) {
      throw const ConversationMutationException(409, 'RESET_TARGET_CHANGED', 'Conversation route changed');
    }
  }

  Future<ChannelResetBinding> _requireCurrentBinding(Session session, ChannelMessage? command) async {
    if (session.type != SessionType.channel) return (binding: null, dmRoute: null);
    final key = SessionKey.parse(session.channelKey!);
    final dmRoute = command == null && key.scope == 'dm' && key.channelRoute?.channelType == null
        ? await _sessions.readChannelDmRoute(session.id)
        : null;
    final reset = _resolveBinding?.call(session, command, dmRoute) ?? (binding: null, dmRoute: null);
    final binding = reset.binding;
    if (binding?.definition.workspace != session.workspace ||
        binding?.providerId != session.provider ||
        binding?.policy.containerProfile != session.securityProfile ||
        (binding != null && binding.policy.mode != session.executionMode)) {
      throw const ConversationMutationException(
        409,
        'RESET_BINDING_CHANGED',
        'Conversation binding changed or is unavailable',
      );
    }
    return reset;
  }

  Future<void> _rotate(Session session, String key, ChannelMessage? command, int revision) async {
    await _requireCurrentKey(session, key);
    await _requireCurrentBinding(session, command);
    await _invalidateContinuity(session.id);
    final needsArchiveTitle =
        session.title == null && (await _messages.getMessagesPrefix(session.id, count: 1)).isNotEmpty;
    final archiveTitle = needsArchiveTitle ? 'Session ${session.createdAt.toIso8601String().substring(0, 10)}' : null;
    // Provider teardown may wait while the loaded route is revoked or reconfigured.
    await _requireCurrentKey(session, key);
    final (:binding, :dmRoute) = await _requireCurrentBinding(session, command);
    try {
      if (await _sessions.rotateCurrent(
        session,
        expectedRevision: revision,
        dmRoute: dmRoute,
        archiveTitle: archiveTitle,
        requireDmEvidence: command == null && dmRoute != null,
      )) {
        return;
      }
    } on ConversationRevisionMismatch {
      throw const ConversationMutationException(
        409,
        'STALE_CONVERSATION_REVISION',
        'Conversation changed during reset',
      );
    } on StateError {
      throw const ConversationMutationException(409, 'RESET_TARGET_CHANGED', 'Conversation route changed');
    }
    await _sessions.updateSessionType(session.id, SessionType.archive);
    if (session.type == SessionType.channel) {
      await getOrCreateChannelSession(_sessions, key, binding, dmRoute: dmRoute);
    } else {
      await _sessions.getOrCreateByKey(
        key,
        type: session.type,
        provider: session.provider,
        securityProfile: session.securityProfile,
        executionMode: session.executionMode,
        workspace: session.workspace,
      );
    }
    if (archiveTitle != null) await _sessions.updateTitle(session.id, archiveTitle);
  }

  /// Cancels all timers.
  void dispose() {
    _started = false;
    _dailyTimer?.cancel();
    _dailyTimer = null;
    for (final entry in _idleTimers.values) {
      entry.timer.cancel();
    }
    _idleTimers.clear();
  }

  void _scheduleDailyTimer() {
    if (_resetHour < 0) {
      _log.info('Daily reset disabled (sessions.reset_hour: $_resetHour)');
      return;
    }
    final now = _clock();
    var next = DateTime(now.year, now.month, now.day, _resetHour);
    if (next.isBefore(now) || next.isAtSameMomentAs(now)) {
      next = DateTime(now.year, now.month, now.day + 1, _resetHour);
    }
    final delay = next.difference(now);
    _dailyTimer = Timer(delay, () {
      unawaited(runDailyReset());
      _scheduleDailyTimer(); // reschedule for next day
    });
    _log.info('Daily reset scheduled for $next (in ${delay.inMinutes} minutes)');
  }

  /// Types subject to automatic reset (daily + idle) and key-based reset
  /// (archive old, create fresh).
  static const _resettableTypes = {SessionType.main, SessionType.channel, SessionType.cron};

  Future<void> _autoReset(Session session) async {
    final key = session.channelKey!;
    if (session.type == SessionType.cron &&
        (!(await canRotateScheduled?.call(key) ?? false) ||
            (await _messages.getMessagesPrefix(session.id, count: 1)).isEmpty)) {
      return;
    }
    await resetSession(session.id, expectedKey: key);
  }

  Future<void> runDailyReset() async {
    _log.info('Daily reset triggered');
    final allSessions = await _sessions.listSessions();
    for (final session in allSessions) {
      if (!_resettableTypes.contains(session.type) || session.channelKey == null) continue;
      if (_configuredResetHour == null && session.type == SessionType.channel && _isSharedThread(session.channelKey!)) {
        continue;
      }
      try {
        await _autoReset(session);
      } catch (e) {
        _log.warning('Failed to reset session ${session.id}: $e');
      }
    }
  }

  bool _isSharedThread(String key) {
    try {
      final parsed = SessionKey.parse(key);
      return parsed.scope == 'group' && parsed.channelRoute?.threadId != null && parsed.groupMemberId == null;
    } on FormatException {
      return false;
    }
  }

  Future<void> runIdleReset(String sessionId) async {
    _log.info('Idle timeout for session $sessionId');
    try {
      final session = await _sessions.getSession(sessionId);
      if (session == null || session.channelKey == null || !_resettableTypes.contains(session.type)) {
        return;
      }
      await _autoReset(session);
    } catch (e) {
      _log.warning('Failed to reset idle session $sessionId: $e');
    }
  }
}
