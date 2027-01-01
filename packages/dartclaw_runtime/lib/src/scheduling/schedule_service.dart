import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

import '../api/sse_broadcast.dart';
import '../execution_coordinator.dart' show WorkerCreationException;
import '../governance/budget_exhausted_exception.dart';
import 'delivery.dart';
import 'scheduled_job.dart';

final _log = Logger('ScheduleService');

Future<String> _noopChannelDispatch(
  String sessionKey,
  String message, {
  required ChannelType channelType,
  String? senderJid,
  String? senderDisplayName,
  String? groupJid,
  String? recipientId,
  String? threadId,
  List<ChannelAttachment> attachments = const [],
  List<ChannelMessage> originals = const [],
}) async => '';

DeliveryService _defaultDeliveryService(SessionService sessions) {
  return DeliveryService(
    channelManager: ChannelManager(
      queue: MessageQueue(dispatcher: _noopChannelDispatch),
      config: const ChannelConfig.defaults(),
    ),
    sseBroadcast: SseBroadcast(),
    sessions: sessions,
  );
}

/// Thrown when a scheduled turn fails and its fire may be retried.
class ScheduleTurnFailureException implements Exception {
  final String message;
  final Object? cause;

  new(this.message, {this.cause});

  @override
  String toString() => cause != null
      ? 'ScheduleTurnFailureException: $message (cause: $cause)'
      : 'ScheduleTurnFailureException: $message';
}

/// Result of attempting to start a runnable scheduling entry immediately.
enum RunScheduledJobResult { started, alreadyRunning, notFound }

/// One job [ScheduleService] loaded at construction, as listing surfaces read it.
///
/// [cronExpression] is null for an interval or one-time job — those carry no
/// cron text, and inventing one would misreport when the job fires.
typedef LoadedScheduleEntry = ({String id, String? cronExpression, bool paused});

/// Manages time-based job execution: cron, interval, and one-time schedules.
///
/// Each job runs in an isolated session (via [SessionKey.cronSession]) to avoid
/// polluting user chat. Uses single-shot [Timer] + reschedule pattern
/// to handle variable cron intervals and timer drift.
class ScheduleService {
  final PostgresInterlock? writer;
  final ScheduleFires? fires;
  // A timer installed by a config edit starts a new fire, independent of the editing request.
  final _schedulerZone = Zone.current;
  final TurnManager _turns;
  final SessionService _sessions;
  final List<ScheduledJob> _jobs;
  final DeliveryService _delivery;
  final String? _workerProviderId;
  final ExecutionPolicy? _workerPolicy;
  final Timer Function(Duration duration, void Function() callback) _timerFactory;
  final DateTime Function() _now;
  final Future<void> Function(String jobId, String definition)? _onOneTimeComplete;
  final PromptJobRunRepository? _runRecords;
  final Set<String> _reservedJobIds;

  final _timers = <String, ({Timer timer, DateTime fireAt})>{};
  final _auditStops = <String, Completer<void>>{};
  final Set<String> _running = {};
  final Set<String> _paused = {};
  Set<String> _pendingDefinitions;
  bool _started = false;
  final EventBus? _eventBus;

  new({
    this.writer,
    this.fires,
    required TurnManager turns,
    required SessionService sessions,
    required List<ScheduledJob> jobs,
    DeliveryService? delivery,
    EventBus? eventBus,
    String? workerProviderId,
    ExecutionPolicy? workerPolicy,
    Timer Function(Duration duration, void Function() callback)? timerFactory,
    DateTime Function()? now,
    Future<void> Function(String jobId, String definition)? onOneTimeComplete,
    PromptJobRunRepository? runRecords,
    Set<String> reservedJobIds = const {},
    Set<String> outstandingDefinitions = const {},
  }) : _turns = turns,
       _pendingDefinitions = outstandingDefinitions,
       _sessions = sessions,
       _jobs = _withoutShadowedBuiltIns(jobs, reservedJobIds),
       _delivery = delivery ?? _defaultDeliveryService(sessions),
       _eventBus = eventBus,
       _workerProviderId = workerProviderId,
       _workerPolicy = workerPolicy,
       _timerFactory = timerFactory ?? Timer.new,
       _now = now ?? DateTime.now,
       _onOneTimeComplete = onOneTimeComplete,
       _runRecords = runRecords,
       _reservedJobIds = Set.unmodifiable(reservedJobIds);

  /// Drops any config-declared job whose id a built-in already owns.
  ///
  /// The same rule [replaceConfigJobs] applies, enforced here too because a
  /// shadowing entry would otherwise take the built-in's place in [_loadedJob]
  /// and leave the built-in's timer un-armed for the life of the process.
  static List<ScheduledJob> _withoutShadowedBuiltIns(List<ScheduledJob> jobs, Set<String> reserved) {
    final builtIns = _builtInJobIds(jobs, reserved);
    final loadable = <ScheduledJob>[];
    for (final job in jobs) {
      if (job.isConfigDeclared && builtIns.contains(job.id)) {
        _log.warning('Job "${job.id}": a built-in already owns this id — the config entry is not loaded');
        continue;
      }
      loadable.add(job);
    }
    return loadable;
  }

  /// Definitions still needed for delivery or operator disposition.
  static Future<Set<String>> pendingDefinitions(ScheduleFires? ledger) async => {
    if (ledger != null)
      for (final fire in await ledger.outstanding()) fire.definition,
  };

  /// Retire a one-time definition consumed before the last configuration write.
  Future<void> removeSpentJobs() async {
    final ledger = fires;
    if (ledger == null) return;
    for (final job in [..._jobs]) {
      if (job.scheduleType != ScheduleType.once || !await ledger.isSpent(job.definition)) continue;
      _unloadConfigJob(job.id);
      await _onOneTimeComplete?.call(job.id, job.definition);
    }
  }

  /// Schedule all jobs. Calculates next fire time for each and sets timers.
  void start() {
    if (_started) return;
    _started = true;

    if (_jobs.isEmpty) {
      _log.info('No scheduled jobs configured');
      return;
    }

    _log.info('Starting ${_jobs.length} scheduled job(s)');
    // A copy: arming a one-time job whose instant has already passed unloads it,
    // which mutates _jobs mid-iteration.
    for (final job in [..._jobs]) {
      _scheduleNext(job);
    }
  }

  /// Cancel all timers and stop scheduling.
  void stop() {
    for (final entry in _timers.values) {
      entry.timer.cancel();
    }
    _timers.clear();
    for (final stopped in _auditStops.values) {
      if (!stopped.isCompleted) stopped.complete();
    }
    _started = false;
  }

  /// Pause a job by name: cancel its pending timer and prevent future fires.
  ///
  /// Idempotent. If the job is currently executing it will complete but
  /// will not reschedule. Call [resumeJob] to re-enable.
  ///
  /// A one-time job keeps its timer: its instant arrives once, and the fire it
  /// arrives for is skipped as paused and then treated as terminal, so the job
  /// unloads and its entry goes instead of outliving the instant as a paused
  /// row nothing will ever run.
  void pauseJob(String id) {
    _paused.add(id);
    final job = _loadedJob(id);
    if (job != null && _armsWhilePaused(job)) return;
    _timers.remove(id)?.timer.cancel();
  }

  /// Whether [job] keeps a timer while it is paused.
  ///
  /// A one-time job does. Its instant arrives once, and a job that sleeps
  /// through it while paused must still be noticed and unloaded rather than
  /// left as a paused row nothing will ever run — [_executeJob] skips the fire
  /// and treats it as terminal. Every site that decides whether to arm a paused
  /// job asks here, so the two cannot answer differently.
  static bool _armsWhilePaused(ScheduledJob job) => job.scheduleType == ScheduleType.once;

  /// Resume a paused job. Re-schedules the next fire time if the service
  /// is currently running.
  ///
  /// Idempotent. No-op if the job was not paused.
  void resumeJob(String id) {
    _paused.remove(id);
    if (!_started) return;
    final job = _loadedJob(id);
    if (job != null) _scheduleNext(job);
  }

  /// Whether [id] is currently paused.
  bool isJobPaused(String id) => _paused.contains(id);

  bool isJobRunning(String id) => _running.contains(id);

  DateTime? nextFireFor(String id) => _timers[id]?.fireAt;

  Future<PromptJobRun?> latestFireFor(String id) async =>
      (await _runRecords?.list(PromptJobRunFilter(jobId: id), limit: 1))?.firstOrNull;

  /// Every job this service currently has loaded, with its schedule text and
  /// pause state.
  ///
  /// An entry here is a job that will actually fire. [replaceConfigJobs] keeps
  /// the config-declared half in step with `scheduling.jobs`, so a job written
  /// through the mutation seam appears without a restart, and a spent one-time
  /// job is gone.
  List<LoadedScheduleEntry> get entries => [
    for (final job in _jobs)
      (id: job.id, cronExpression: job.cronExpression?.expression, paused: _paused.contains(job.id)),
  ];

  /// The ids the runtime registered itself, which no `scheduling.jobs` entry
  /// may claim and no live application may replace or unload.
  Set<String> get builtInJobIds => _builtInJobIds(_jobs, _reservedJobIds);

  static Set<String> _builtInJobIds(List<ScheduledJob> jobs, Set<String> reserved) => {
    ...reserved,
    for (final job in jobs)
      if (!job.isConfigDeclared) job.id,
  };

  /// Applies [jobs] as the complete set of config-declared jobs.
  ///
  /// Built-in jobs are untouched. An id that is new is armed; one whose
  /// definition changed has its timer cancelled and re-armed, keeping its pause
  /// state; one that is gone is unloaded — timer cancelled, pause state dropped,
  /// and an in-flight fire left to finish without re-arming. An id a built-in
  /// already owns is refused, so a hand-edited collision cannot shadow it.
  void replaceConfigJobs(List<ScheduledJob> jobs, {Set<String> outstandingDefinitions = const {}}) {
    _pendingDefinitions = outstandingDefinitions;
    final builtIns = builtInJobIds;
    final incoming = <String, ScheduledJob>{
      for (final job in jobs)
        if (!builtIns.contains(job.id)) job.id: job,
    };
    for (final id in jobs.map((job) => job.id).where(builtIns.contains)) {
      _log.warning('Job "$id": a built-in already owns this id — the config entry is not loaded');
    }
    final loaded = <String, ScheduledJob>{
      for (final job in _jobs)
        if (job.isConfigDeclared) job.id: job,
    };

    for (final id in loaded.keys.toList()) {
      if (!incoming.containsKey(id)) _unloadConfigJob(id);
    }
    for (final job in incoming.values) {
      final current = loaded[job.id];
      if (current != null && _sameDefinition(current, job)) continue;
      if (current != null) _unloadConfigJob(job.id, keepPauseState: true);
      _jobs.add(job);
      if (_started && (!_paused.contains(job.id) || _armsWhilePaused(job))) _scheduleNext(job);
    }
  }

  void _unloadConfigJob(String id, {bool keepPauseState = false}) {
    _timers.remove(id)?.timer.cancel();
    _jobs.removeWhere((job) => job.id == id && job.isConfigDeclared);
    if (!keepPauseState) _paused.remove(id);
  }

  /// Whether two definitions of the same id would behave identically.
  ///
  /// Covers every field a `scheduling.jobs` entry can set, so a job the write
  /// did not touch keeps its armed timer and any change at all re-arms.
  static bool _sameDefinition(ScheduledJob a, ScheduledJob b) => a.definition == b.definition;

  ScheduledJob? _loadedJob(String id) {
    for (final job in _jobs) {
      if (job.id == id) return job;
    }
    return null;
  }

  /// Only loaded recurring definitions own a reusable route. Pausing keeps the definition.
  Set<String> get activeJobIds => {
    for (final job in _jobs)
      if (job.canRotate) job.sessionJobId,
  };

  Future<bool> canRotate(String key) async =>
      !(await fires?.protects(key) ?? false) &&
      _jobs.any((job) => job.canRotate && job.sessionKey == key && !_running.contains(job.id));

  /// Whether this scheduler has a loaded definition for [id].
  bool hasJob(String id) => _jobs.any((job) => job.id == id);

  /// Starts a runnable prompt or shell job without changing its schedule or
  /// pause state.
  ///
  /// A shell job is admitted on its kind, never on [ScheduledJob.isConfigDeclared]:
  /// `auto-task-*` jobs are config-declared callback jobs too, and admitting
  /// those would make every scheduled task on-demand runnable.
  RunScheduledJobResult runJobNow(String id) {
    writer?.checkAdmission();
    if (!_started) return RunScheduledJobResult.notFound;

    ScheduledJob? job;
    for (final candidate in _jobs) {
      if (candidate.id == id && (candidate.onExecute == null || candidate.jobType == ScheduledJobType.shell)) {
        job = candidate;
        break;
      }
    }
    if (job == null) return RunScheduledJobResult.notFound;
    if (!_running.add(id)) return RunScheduledJobResult.alreadyRunning;

    unawaited(
      _runScheduled(job, manual: true).catchError((Object error, StackTrace stackTrace) {
        _log.severe('Job "$id": on-demand execution failed unexpectedly', error, stackTrace);
      }),
    );
    return RunScheduledJobResult.started;
  }

  /// Unload a completed or expired one-time definition and drop its matching configuration.
  ///
  /// Every disposition arrives here — a completed fire, one whose retries are
  /// exhausted, one the running-guard skipped, an on-demand run, and an instant
  /// that had already passed when the job was armed or resumed — because a
  /// one-time job has exactly one instant and it is now behind us. Leaving the
  /// entry would make the next start warn about a job nothing will ever run.
  void _completeOneTime(ScheduledJob job) {
    if (job.scheduleType != ScheduleType.once || !identical(_loadedJob(job.id), job)) return;
    _timers.remove(job.id)?.timer.cancel();
    if (!job.isConfigDeclared) return;
    _log.info('Job "${job.id}": one-time fire is over — unloading and removing its entry');
    _unloadConfigJob(job.id);
    final removeEntry = _onOneTimeComplete;
    if (removeEntry == null) return;
    unawaited(
      removeEntry(job.id, job.definition).catchError((Object error, StackTrace stackTrace) {
        _log.severe('Job "${job.id}": removing the spent one-time entry failed', error, stackTrace);
      }),
    );
  }

  void _scheduleNext(ScheduledJob job, {DateTime? completedCronBoundary}) {
    // A job a live application removed or replaced must not re-arm: the
    // in-flight fire that reaches here still holds the object it started with.
    if (!identical(_loadedJob(job.id), job)) return;
    _timers.remove(job.id)?.timer.cancel();
    final now = _now();
    late final DateTime fireAt;
    late final Duration delay;

    switch (job.scheduleType) {
      case ScheduleType.cron:
        final cron = job.cronExpression;
        if (cron == null) {
          _log.severe('Job "${job.id}": cron expression missing');
          return;
        }
        try {
          final reference = completedCronBoundary != null && completedCronBoundary.isAfter(now)
              ? completedCronBoundary
              : now;
          final next = cron.nextFrom(reference);
          fireAt = next;
          delay = next.difference(now);
          _log.info('Job "${job.id}": next fire at $next (${delay.inMinutes}m)');
        } on StateError catch (e) {
          _log.severe('Job "${job.id}": cannot calculate next cron time: $e');
          return;
        }

      case ScheduleType.interval:
        final minutes = job.intervalMinutes;
        if (minutes == null || minutes < 1) {
          _log.severe('Job "${job.id}": invalid interval minutes');
          return;
        }
        delay = Duration(minutes: minutes);
        fireAt = now.add(delay);
        _log.info('Job "${job.id}": next fire in ${delay.inMinutes}m');

      case ScheduleType.once:
        final at = job.onceAt;
        if (at == null) {
          _log.severe('Job "${job.id}": missing "at" time for one-time schedule');
          return;
        }
        if (at.isBefore(now)) {
          if (_pendingDefinitions.contains(job.definition)) return;
          _log.warning('Job "${job.id}": one-time schedule at $at is in the past — skipping');
          _completeOneTime(job);
          return;
        }
        fireAt = at;
        delay = at.difference(now);
        _log.info('Job "${job.id}": one-time fire at $at (${delay.inMinutes}m)');
    }

    _armTimer(job, fireAt, delay, guardBoundary: job.scheduleType != ScheduleType.interval);
  }

  void _armTimer(ScheduledJob job, DateTime fireAt, Duration delay, {required bool guardBoundary}) {
    final timer = _timerFactory(delay.isNegative ? Duration.zero : delay, () {
      final remaining = fireAt.difference(_now());
      if (guardBoundary && remaining > Duration.zero) {
        _armTimer(job, fireAt, remaining, guardBoundary: true);
        return;
      }
      _timers.remove(job.id);
      _schedulerZone.run(() => unawaited(_executeJob(job, scheduledFor: guardBoundary ? fireAt : null)));
    });
    _timers[job.id] = (timer: timer, fireAt: fireAt);
  }

  Future<void> _executeJob(ScheduledJob job, {DateTime? scheduledFor}) async {
    final gate = writer;
    if (gate != null && !gate.isReady) {
      // A refused one-shot has no run to settle. Completing it would delete its configuration.
      if (job.scheduleType == ScheduleType.once && scheduledFor != null && _started) {
        _armTimer(job, scheduledFor, gate.checkInterval, guardBoundary: true);
      } else {
        _reschedule(job, completedCronBoundary: scheduledFor);
      }
      return;
    }
    if (_paused.contains(job.id)) {
      _log.info('Job "${job.id}": paused — skipping fire');
      _completeOneTime(job);
      return;
    }
    if (_running.contains(job.id)) {
      _log.warning('Job "${job.id}": still running from previous fire — skipping');
      _reschedule(job, completedCronBoundary: scheduledFor);
      return;
    }

    _running.add(job.id);
    _log.info('Job "${job.id}": executing');

    await _runScheduled(job, scheduledFor: scheduledFor);
  }

  /// Whether the fire kept its writer admission to the end.
  Future<bool> _admitFire(ScheduledJob job, {ScheduleFire? queued}) async {
    final owner = writer;
    if (owner == null) {
      await _executeWithRetry(job);
      return true;
    }
    return owner.admit(() async {
      try {
        await _executeWithRetry(job, queued: queued);
      } on StorageConnectionException {
        if (owner.canDispatch) rethrow;
      }
      return owner.canDispatch;
    });
  }

  /// Only a queued boundary may continue after restart. A restored hold
  /// requires a separate disposition even when the matching timer is due.
  Future<void> recoverQueued() async {
    if (fires == null) return;
    for (final fire in await fires!.outstanding()) {
      final job = _loadedJob(fire.jobId);
      if (fire.state != 'queued' ||
          job == null ||
          job.definition != fire.definition ||
          !_started ||
          _paused.contains(job.id) ||
          !_running.add(job.id)) {
        continue;
      }
      _timers.remove(job.id)?.timer.cancel();
      _schedulerZone.run(() => unawaited(_runScheduled(job, queued: fire)));
    }
  }

  Future<void> _runScheduled(
    ScheduledJob job, {
    DateTime? scheduledFor,
    ScheduleFire? queued,
    bool manual = false,
  }) async {
    var admitted = true;
    try {
      admitted = await _admitFire(job, queued: queued);
    } finally {
      _running.remove(job.id);
      // A refused or held one-shot still needs its original definition for recovery.
      if (job.scheduleType == ScheduleType.once) {
        await _retireIfSpent(job);
        // Losing the writer while waiting for a worker leaves the fire queued, and nothing else retries a one-shot.
        if (!admitted && _started && identical(_loadedJob(job.id), job)) {
          final delay = writer!.checkInterval;
          _timers.remove(job.id)?.timer.cancel();
          _armTimer(job, _now().add(delay), delay, guardBoundary: true);
        }
      } else if (!manual) {
        _reschedule(job, completedCronBoundary: scheduledFor);
      }
    }
  }

  Future<void> _retireIfSpent(ScheduledJob job) async {
    if (job.scheduleType != ScheduleType.once) return;
    if (fires != null && (writer?.isReady == false || !await fires!.isSpent(job.definition))) return;
    _completeOneTime(job);
  }

  /// Explicitly resume an offline-cleared fire against the unchanged, loaded definition.
  Future<void> resumeFire(ScheduleFire expected) async {
    final job = _loadedJob(expected.jobId);
    if (job == null || job.definition != expected.definition || _paused.contains(job.id) || !_running.add(job.id)) {
      throw StateError('Schedule changed or unavailable');
    }
    try {
      await writer!.admit(() async {
        await fires!.resume(expected);
        await _executeWithRetry(job);
        await _retireIfSpent(job);
      });
    } finally {
      _running.remove(job.id);
    }
  }

  Future<void> _executeWithRetry(ScheduledJob job, {ScheduleFire? queued}) async {
    final ledger = fires;
    if (queued != null && await ledger!.inspect(queued.id) != queued) return;
    final id =
        queued?.id ??
        await ledger?.enqueue(
          jobId: job.id,
          definition: job.definition,
          destination: job.destination,
          sessionKey: job.sessionKey,
          once: job.scheduleType == ScheduleType.once,
        );
    if (ledger != null && id == null) return;
    if (id != null && (await ledger!.inspect(id))!.phase == 'delivery') {
      await _send(job, id, null);
      return;
    }
    final runRecords = _runRecords;
    final record = runRecords == null ? null : _FireRecord(job.id, runRecords, _now, id);
    if (job.auditedFire case final fire?) {
      final stopped = _auditStops[job.id] = Completer<void>();
      try {
        if (record == null || !await record.begin()) {
          _log.warning('Job "${job.id}": deferred because the run record could not be opened');
          return;
        }
        if (stopped.isCompleted) return;
        writer?.checkAdmission();
        if (id != null) await ledger!.claim(id, 'execution');
        writer?.checkAdmission();
        final details = await fire(stopped.future);
        writer?.checkAdmission();
        if (id != null) await ledger!.executed(id, details.outcome.name);
        await record.finish(null, details: details);
        _log.info('Job "${job.id}": ${details.outcome.name}, ${details.reviewed} reviewed, ${details.calls} calls');
      } finally {
        _auditStops.remove(job.id);
      }
      return;
    }
    final maxAttempts = job.retryAttempts + 1;
    Object? lastError;

    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        writer?.checkAdmission();
        final result = await _runJobTurn(job, record, id);
        writer?.checkAdmission();
        if (result == null) {
          _log.fine('Job "${job.id}": nothing to run this fire — skipping');
          if (id != null) await ledger!.settleUnsent(id, 'skipped');
          await record?.finish(lastError);
          return;
        }
        // Callback jobs report on durable state the operator has to audit later,
        // so their result is logged independently of delivery: `DeliveryMode.none`
        // returns immediately and `announce` reaches nothing when no channel
        // session is open. Prompt-job responses are not logged – they are model
        // output the operator routed deliberately.
        if (job.onExecute != null) _log.info('Job "${job.id}": result\n$result');
        if (id != null) {
          await ledger!.executed(
            id,
            record?.attemptId ?? id,
            deliver: job.deliveryMode == DeliveryMode.none ? null : result,
          );
        }
        await record?.finish(null);
        if (job.deliveryMode != DeliveryMode.none || ledger == null) await _send(job, id, result);
        _log.info('Job "${job.id}": completed (attempt $attempt/$maxAttempts)');
        return;
      } catch (e) {
        if (writer?.canDispatch == false) return;
        if (id != null && e is StorageException) rethrow;
        if (id != null) {
          final fire = await ledger!.inspect(id);
          if (fire?.phase == 'delivery') return;
          if (fire?.state == 'claimed') {
            if (e is ScheduleTurnFailureException) {
              if (attempt < maxAttempts) {
                await ledger.retry(id);
              } else {
                await ledger.executed(id, 'failed');
              }
            } else {
              await ledger.interrupt(id);
              lastError = e;
              break;
            }
          } else if (e is ScheduleTurnFailureException && attempt == maxAttempts) {
            await ledger.settleUnsent(id, 'failed');
            await record?.begin();
          }
        }
        lastError = e;
        _log.severe('Job "${job.id}": attempt $attempt/$maxAttempts failed: $e');
        if (attempt < maxAttempts) {
          _log.info('Job "${job.id}": retrying in ${job.retryDelaySeconds}s');
          await Future<void>.delayed(Duration(seconds: job.retryDelaySeconds));
        }
      }
    }

    await record?.finish(lastError);
    // All attempts exhausted — fire alert event if EventBus is wired.
    _eventBus?.fire(
      ScheduledJobFailedEvent(
        jobId: job.id,
        jobName: job.id,
        error: lastError?.toString() ?? 'unknown error',
        timestamp: DateTime.now(),
      ),
    );
  }

  Future<void> _send(ScheduledJob job, String? id, String? result) async {
    // A delivery recovered after a restart reaches its run only through the record.
    final sessionId = id == null ? null : (await _runRecords?.getById(id))?.sessionId;
    if (id != null) result = await fires!.claim(id, 'delivery');
    writer?.checkAdmission();
    try {
      final outcome = await _delivery.deliver(
        mode: job.deliveryMode,
        jobId: job.id,
        result: result!,
        webhookUrl: job.webhookUrl,
        sessionId: sessionId,
      );
      if (outcome == DeliveryOutcome.undelivered) {
        _log.warning('Job "${job.id}": nobody received the result. No web page was open and no DM was active');
      }
      if (id != null) {
        await switch (outcome) {
          DeliveryOutcome.delivered => fires!.delivered(id),
          DeliveryOutcome.undelivered => fires!.undelivered(id),
          DeliveryOutcome.uncertain => fires!.interrupt(id),
        };
      }
    } on Object {
      if (id == null || writer?.canDispatch == false) rethrow;
      await fires!.interrupt(id);
      _log.warning('Delivery uncertain for fire $id');
    }
  }

  /// Runs one attempt; [record] is the fire's run record, present only for a prompt job with a run-record store.
  Future<String?> _runJobTurn(ScheduledJob job, _FireRecord? record, String? id) async {
    // Built-in callback jobs run directly — no agent turn needed.
    if (job.onExecute != null) {
      await _sessions.getOrCreateByKey(job.sessionKey, type: SessionType.cron, workspace: job.workspace);
      if (id != null) await fires!.claim(id, 'execution');
      writer?.checkAdmission();
      return job.onExecute!();
    }

    // Resolve before the session exists: a skipped fire must leave no cron session behind.
    var prompt = job.prompt;
    if (job.promptResolver != null) {
      final resolved = await job.promptResolver!();
      if (resolved == null) return null;
      prompt = resolved;
    }
    final sessionKey = job.perFireSession
        ? SessionKey.cronSession(jobId: '${job.sessionJobId}:${DateTime.now().toUtc().toIso8601String()}')
        : job.sessionKey;

    // Create isolated session for this cron job
    final session = await _sessions.getOrCreateByKey(
      sessionKey,
      type: SessionType.cron,
      provider: _workerProviderId,
      securityProfile: _workerProviderId == null ? null : _workerPolicy?.containerProfile,
      executionMode: _workerProviderId == null ? null : _workerPolicy?.mode,
      workspace: job.workspace,
    );
    record?.ready(session.id);

    Future<void> Function()? release;
    if (job.composePrompt case final compose?) {
      final composed = await compose(session.id);
      prompt = composed.prompt;
      release = composed.release;
    }

    try {
      writer?.checkAdmission();
      final agentName = 'cron:${job.id}';
      final String turnId;
      try {
        // Can wait for a free worker, so the fire stays queued until this returns.
        turnId = await _turns.reserveTurn(
          session.id,
          agentName: agentName,
          model: job.model,
          effort: job.effort,
          allowedTools: job.allowedTools,
          promptScope: PromptScope.task,
          provenance: TurnProvenance.cron(jobId: job.id),
        );
      } on Object catch (error) {
        // Without a ledger no later run can reuse this fire's id, so every failed start is recorded.
        if (id == null) await record?.begin();
        if (error
            case BusyTurnException() ||
                BudgetExhaustedException() ||
                LoopDetectedException() ||
                WorkerCreationException()) {
          throw ScheduleTurnFailureException('Turn refused', cause: error);
        }
        rethrow;
      }
      try {
        writer?.checkAdmission();
        if (id != null) await fires!.claim(id, 'execution', sessionKey: sessionKey);
        await record?.begin();
        writer?.checkAdmission();
        _turns.executeTurn(
          session.id,
          turnId,
          [
            {'role': 'user', 'content': prompt},
          ],
          source: 'cron',
          agentName: agentName,
        );
      } on Object {
        _turns.releaseTurn(session.id, turnId);
        rethrow;
      }
      record?.attemptId = turnId;
      final outcome = await _turns.waitForOutcome(session.id, turnId);
      record?.addTokens(outcome);

      if (outcome.status != TurnStatus.completed) {
        final message = 'Turn ${outcome.status.name}: ${outcome.errorMessage ?? "unknown error"}';
        // A failed or stopped provider can lose both its response and the tool events.
        if (id != null && !outcome.failedBeforeDispatch) throw StateError(message);
        throw ScheduleTurnFailureException(message);
      }

      return outcome.responseText ?? '';
    } finally {
      await release?.call();
    }
  }

  // Exposed for testing only — do not call from production code.
  Future<void> executeJobForTesting(ScheduledJob job) => _executeJob(job);

  // Exposed for wiring tests that need to assert composition-root jobs.
  List<ScheduledJob> get jobsForTesting => List.unmodifiable(_jobs);

  void _reschedule(ScheduledJob job, {DateTime? completedCronBoundary}) {
    if (!identical(_loadedJob(job.id), job)) return;

    // A one-time job never reschedules; its fire was terminal however it ended.
    if (job.scheduleType == ScheduleType.once) {
      _completeOneTime(job);
      return;
    }

    if (!_started || _paused.contains(job.id)) return;
    _scheduleNext(job, completedCronBoundary: completedCronBoundary);
  }
}

/// One prompt-job fire's run record, carried across its attempts.
///
/// A write that throws is logged and dropped: bookkeeping never changes how the fire runs, is delivered or alerts.
final class _FireRecord {
  new(this._jobId, this._repository, this._now, this._id);
  final String? _id;
  String? attemptId;

  final String _jobId;
  final PromptJobRunRepository _repository;
  final DateTime Function() _now;
  PromptJobRun? _started;
  DateTime? _readyAt;
  String? sessionId;
  var _inputTokens = 0;
  var _outputTokens = 0;
  var _cacheReadTokens = 0;
  var _cacheWriteTokens = 0;

  /// Marks an attempt that has a prompt to run; the first one is when the run started, any wait for a worker included.
  void ready(String session) {
    sessionId = session;
    _readyAt ??= _now();
  }

  /// Stores the `running` record once.
  Future<bool> begin() async {
    if (_started != null) return true;
    final run = _started = PromptJobRun(
      id: _id ?? const Uuid().v4(),
      jobId: _jobId,
      startedAt: _readyAt ?? _now(),
      status: PromptJobRunStatus.running,
    );
    try {
      if (!await _repository.store(run)) {
        _started = null;
        _log.warning('Job "$_jobId": run record ${run.id} is already completed');
      }
    } on Object catch (error) {
      _started = null;
      _log.warning('Job "$_jobId": could not store its run record: $error');
    }
    return _started != null;
  }

  void addTokens(TurnOutcome outcome) {
    _inputTokens += outcome.inputTokens;
    _outputTokens += outcome.outputTokens;
    _cacheReadTokens += outcome.cacheReadTokens;
    _cacheWriteTokens += outcome.cacheWriteTokens;
  }

  /// Ends a begun record: `completed` without [lastError], `failed` with it.
  Future<void> finish(Object? lastError, {PromptJobRunDetails? details}) async {
    final started = _started;
    if (started == null) return;
    _started = null;
    try {
      await _repository.finish(
        PromptJobRun(
          id: started.id,
          jobId: _jobId,
          startedAt: started.startedAt,
          endedAt: _now(),
          status:
              lastError != null ||
                  details?.outcome == PromptJobOutcome.refused ||
                  details?.outcome == PromptJobOutcome.interrupted
              ? PromptJobRunStatus.failed
              : PromptJobRunStatus.completed,
          details: details,
          sessionId: sessionId,
          error: lastError?.toString(),
          inputTokens: _inputTokens,
          outputTokens: _outputTokens,
          cacheReadTokens: _cacheReadTokens,
          cacheWriteTokens: _cacheWriteTokens,
        ),
      );
    } on Object catch (error) {
      _log.warning('Job "$_jobId": could not finish its run record: $error');
    }
  }
}
