import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

import '../conversation/session_findings.dart';
import '../turn_manager.dart';

export 'dreaming_policy.dart';

/// Limits one fire before it opens any conversation or worker.
final class const DreamingLimits({
  final int sessions = 24,
  final int calls = 4,
  final int inputBytes = 96 * 1024,
  final int outputTokens = 6144,
  final Duration elapsed = const Duration(minutes: 1),
  final int spendCents = 180,
});

/// Reviews one authorized conversation at a time using the requested-summary service.
final class DreamingJob(
  final SessionService sessions,
  final SessionFindings findings,
  final TurnManager turns,
  final TurnProvenance? Function(Session, String) channelProvenance,
  final KvService kv, {
  final DreamingLimits limits = const DreamingLimits(),
}) {
  static const _scanKey = 'dreaming:scan_after';
  static const _sourceTypes = [SessionType.main, SessionType.user, SessionType.channel];
  static const _maxOutputPerCall = 1536;

  // Reserve the worst priced request before dispatch. Haiku 4.5 at 200k context,
  // full one-hour cache writes and 1,536 output tokens costs under $0.41.
  static const _reserveCents = 45;
  static const _nativeLimit = 0.03;
  static final _log = Logger('Dreaming');

  Future<PromptJobRunDetails> run(Future<void> stopped) async {
    final elapsed = Stopwatch()..start();
    final ended = Completer<void>();
    void stop() {
      if (!ended.isCompleted) ended.complete();
    }

    final timer = Timer(limits.elapsed, stop);
    var interrupted = false;
    unawaited(
      stopped.then((_) {
        interrupted = true;
        stop();
      }),
    );
    var calls = 0;
    var reviewed = 0;
    var earlier = 0;
    var proposals = 0;
    var hasFindings = false;
    var inputBytes = 0;
    var outputReserved = 0;
    var inputTokens = 0;
    var output = 0;
    var cacheRead = 0;
    var cacheWrite = 0;
    var cost = 0.0;
    var usageKnown = true;
    var costKnown = true;
    var hasDeferred = false;
    var refused = false;
    var budgetExhausted = false;

    bool stillRunning() => !ended.isCompleted && elapsed.elapsed < limits.elapsed;

    Future<FindingsExtraction> extract(
      Session source,
      ConversationState state,
      String input,
      TurnProvenance? provenance,
      Future<bool> Function() canSend,
    ) async {
      final bytes = utf8.encode(input).length;
      final outputLimit = min(_maxOutputPerCall, limits.outputTokens - outputReserved);
      final remaining = limits.elapsed - elapsed.elapsed;
      if (remaining <= Duration.zero ||
          calls >= limits.calls ||
          outputLimit <= 0 ||
          bytes + inputBytes > limits.inputBytes ||
          (calls + 1) * _reserveCents > limits.spendCents) {
        budgetExhausted = calls > 0;
        return const FindingsExtraction(unavailable: true);
      }
      final before = calls;
      final result = await turns.extractSessionFindings(
        source,
        state,
        input,
        provenance,
        () async => stillRunning() && await canSend() && stillRunning(),
        deadline: remaining < const Duration(seconds: 15) ? remaining : const Duration(seconds: 15),
        outputTokens: outputLimit,
        spendLimit: _nativeLimit,
        cancellation: ended.future,
        onDispatch: () {
          calls++;
          inputBytes += bytes;
          outputReserved += outputLimit;
        },
      );
      if (calls > before) {
        final measured = result.result;
        final snapshot = measured?.claudeUsageSnapshot;
        if (snapshot != null) {
          for (final model in snapshot.models.values) {
            inputTokens += model.input;
            cacheRead += model.cacheRead;
            cacheWrite += model.cacheWrite;
            output += model.output;
          }
        } else if (measured != null && measured.tokenUsageComplete) {
          inputTokens += measured.inputTokens;
          cacheRead += measured.cacheReadTokens;
          cacheWrite += measured.cacheWriteTokens;
          output += measured.outputTokens;
        } else {
          usageKnown = false;
        }
        final dollars = measured?.costUsd ?? snapshot?.totalCostUsd;
        if (dollars == null) costKnown = false;
        cost += dollars ?? 0;
      }
      return result;
    }

    try {
      final sources = (await sessions.listSessions(
        types: _sourceTypes,
      )).where((session) => session.hasSearchableOrigin).toList()..sort((left, right) => left.id.compareTo(right.id));
      final startAfter = await kv.get(_scanKey);
      final next = startAfter == null ? 0 : sources.indexWhere((session) => session.id.compareTo(startAfter) > 0);
      var considered = 0;
      for (var index = 0; index < sources.length && index < limits.sessions; index++) {
        if (!stillRunning()) break;
        final session = sources[(max(0, next) + index) % sources.length];
        considered++;
        try {
          final provenance = session.type == SessionType.channel
              ? (await findings.recentSenders(
                  session.id,
                  stillReading: stillRunning,
                )).map((sender) => channelProvenance(session, sender)).nonNulls.firstOrNull
              : null;
          if (session.type == SessionType.channel && provenance == null) {
            refused = true;
          } else {
            final result = await findings.prepare(
              session.id,
              provenance: provenance,
              scheduled: true,
              scheduledExtract: extract,
              stillRunning: stillRunning,
            );
            if (result.summary case final summary?) {
              reviewed += summary.newlyReviewed;
              earlier += summary.earlier;
              hasFindings |= summary.findings.isNotEmpty;
              if (result.createdReview) proposals++;
              hasDeferred |= result.hasUnreviewedLater;
            } else if (result.status == FindingsStatus.unavailable || result.status == FindingsStatus.reviewLimit) {
              hasDeferred = true;
            } else if (result.status == FindingsStatus.failed) {
              refused = true;
            }
          }
        } on StateError {
          hasDeferred = true;
        } on FormatException {
          hasDeferred = true;
        }
        // Resume at the first source that did not fit. Denied sources still yield their place.
        if (budgetExhausted) break;
        if (stillRunning()) await kv.set(_scanKey, session.id);
      }
      hasDeferred |= considered < sources.length || !stillRunning();
    } catch (error) {
      // Neither provider text nor local conversation paths belong in fire history.
      _log.warning('Review scan refused (${error.runtimeType})');
      refused = true;
    } finally {
      timer.cancel();
      stop();
    }
    final outcome = switch ((interrupted, refused, hasDeferred, reviewed, hasFindings || proposals > 0)) {
      (true, _, _, _, _) => PromptJobOutcome.interrupted,
      (_, true, _, _, _) => PromptJobOutcome.refused,
      (_, _, true, _, _) => PromptJobOutcome.deferred,
      (_, _, _, 0, _) => PromptJobOutcome.empty,
      (_, _, _, _, false) => PromptJobOutcome.noFindings,
      _ => PromptJobOutcome.reviewed,
    };
    return PromptJobRunDetails(
      outcome,
      calls: calls,
      reviewed: reviewed,
      earlier: earlier,
      proposals: proposals,
      deferred: hasDeferred || refused ? null : 0,
      inputTokens: usageKnown ? inputTokens : null,
      outputTokens: usageKnown ? output : null,
      cacheReadTokens: usageKnown ? cacheRead : 0,
      cacheWriteTokens: usageKnown ? cacheWrite : 0,
      costUsd: costKnown ? cost : null,
    );
  }
}
