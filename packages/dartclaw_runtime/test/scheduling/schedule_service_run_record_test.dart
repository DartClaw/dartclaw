import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import '../delivery_test_support.dart';
import 'schedule_service_fixtures.dart';

void main() {
  late FakeSessionService sessions;
  late RecordingDeliveryService delivery;
  late EventBus eventBus;
  late List<ScheduledJobFailedEvent> failures;
  late _RecordingRunRecords records;

  setUp(() {
    sessions = FakeSessionService();
    delivery = RecordingDeliveryService(sessions: sessions);
    eventBus = EventBus();
    addTearDown(eventBus.dispose);
    failures = [];
    final subscription = eventBus.on<ScheduledJobFailedEvent>().listen(failures.add);
    addTearDown(subscription.cancel);
    records = _RecordingRunRecords();
  });

  ScheduleService service(
    TurnManager turns, {
    List<ScheduledJob> jobs = const [],
    PromptJobRunRepository? runRecords,
    Timer Function(Duration, void Function())? timerFactory,
  }) {
    final scheduler = ScheduleService(
      turns: turns,
      sessions: sessions,
      jobs: jobs,
      delivery: delivery,
      eventBus: eventBus,
      timerFactory: timerFactory,
      runRecords: runRecords ?? records,
    )..start();
    addTearDown(scheduler.stop);
    return scheduler;
  }

  ScheduledJob promptJob({int retryAttempts = 0, bool perFireSession = false}) => ScheduledJob(
    id: 'daily-summary',
    prompt: 'Summarize the day',
    scheduleType: ScheduleType.interval,
    intervalMinutes: 60,
    deliveryMode: DeliveryMode.announce,
    retryAttempts: retryAttempts,
    retryDelaySeconds: 0,
    perFireSession: perFireSession,
  );

  group('a fire with nothing to run, or a job that is not a prompt job, records nothing', () {
    test('a heartbeat fire with no checklist', () async {
      final turns = _ScriptedTurns([]);
      final heartbeat = ScheduledJob(
        id: 'heartbeat',
        scheduleType: ScheduleType.interval,
        intervalMinutes: 30,
        perFireSession: true,
        promptResolver: () async => null,
      );

      await service(turns, jobs: [heartbeat]).executeJobForTesting(heartbeat);

      expect(turns.startTurnCallCount, 0);
      expect(records.calls, isEmpty);
    });

    test('a paused job', () async {
      final turns = _ScriptedTurns([_completed()]);
      final job = promptJob();
      final scheduler = service(turns, jobs: [job])..pauseJob(job.id);

      await scheduler.executeJobForTesting(job);

      expect(turns.startTurnCallCount, 0);
      expect(records.calls, isEmpty);
    });

    test('a fire landing while the previous one still runs', () async {
      final release = Completer<void>();
      final turns = _ScriptedTurns([_completed()])..onStartTurn = (_) => release.future;
      final job = promptJob();
      final scheduler = service(turns, jobs: [job]);

      expect(scheduler.runJobNow(job.id), RunScheduledJobResult.started);
      await pumpEventQueue();
      await scheduler.executeJobForTesting(job);
      release.complete();
      await pumpEventQueue();

      expect(turns.startTurnCallCount, 1);
      expect(records.calls, ['store', 'finish'], reason: 'only the in-flight fire is recorded');
    });

    test('a callback job and a shell job', () async {
      final turns = _ScriptedTurns([]);
      final callback = ScheduledJob(
        id: 'knowledge-inbox',
        scheduleType: ScheduleType.interval,
        intervalMinutes: 60,
        onExecute: () async => 'inbox processed',
      );
      final shell = ScheduledJob(
        id: 'disk-report',
        scheduleType: ScheduleType.interval,
        intervalMinutes: 60,
        jobType: ScheduledJobType.shell,
        onExecute: () async => 'disk ok',
      );
      final scheduler = service(turns, jobs: [callback, shell]);

      await scheduler.executeJobForTesting(callback);
      await scheduler.executeJobForTesting(shell);

      expect(delivery.calls.map((call) => call.result), ['inbox processed', 'disk ok']);
      expect(records.calls, isEmpty);
    });
  });

  group('scheduled and on-demand fires are recorded alike', () {
    test('a timer fire leaves one completed record with its session and tokens', () async {
      final turns = _ScriptedTurns([_completed(input: 1000, output: 200, cacheRead: 500, cacheWrite: 50)]);
      final timers = <ManualTimer>[];
      final job = promptJob();
      service(
        turns,
        jobs: [job],
        timerFactory: (duration, callback) {
          final timer = ManualTimer(duration, callback);
          timers.add(timer);
          return timer;
        },
      );

      timers.single.fire();
      await pumpEventQueue();

      final run = records.single;
      expect(run.status, PromptJobRunStatus.completed);
      expect(run.jobId, 'daily-summary');
      expect(run.sessionId, turns.sessionIds.single);
      expect(run.error, isNull);
      expect(run.endedAt, isNotNull);
      expect(run.endedAt!.isBefore(run.startedAt), isFalse);
      expect(_tokens(run), (1000, 200, 500, 50));
      expect(records.calls, ['store', 'finish']);
    });

    test('an on-demand run leaves one completed record', () async {
      final turns = _ScriptedTurns([_completed(input: 7)]);
      final job = promptJob();

      expect(service(turns, jobs: [job]).runJobNow(job.id), RunScheduledJobResult.started);
      await pumpEventQueue();

      expect(records.single.status, PromptJobRunStatus.completed);
      expect(records.single.inputTokens, 7);
      expect(records.calls, ['store', 'finish']);
      expect(delivery.calls, hasLength(1));
    });

    test('a retried fire that succeeds on its second attempt is one completed record summing both', () async {
      final turns = _ScriptedTurns([
        _failed('provider overloaded', input: 100, output: 10, cacheRead: 1, cacheWrite: 2),
        _completed(input: 300, output: 30, cacheRead: 3, cacheWrite: 4),
      ]);
      final job = promptJob(retryAttempts: 1);

      await service(turns, jobs: [job]).executeJobForTesting(job);

      final run = records.single;
      expect(run.status, PromptJobRunStatus.completed);
      expect(run.error, isNull);
      expect(_tokens(run), (400, 40, 4, 6));
      expect(records.calls, ['store', 'finish']);
      expect(failures, isEmpty);
    });
  });

  test('a fire whose attempts all fail is one failed record with the last error and session', () async {
    final turns = _ScriptedTurns([
      _failed('first attempt broke', input: 11, output: 1),
      _failed('second attempt broke', input: 22, output: 2, cacheRead: 3, cacheWrite: 4),
    ]);
    final job = promptJob(retryAttempts: 1, perFireSession: true);

    await service(turns, jobs: [job]).executeJobForTesting(job);
    await pumpEventQueue();

    final run = records.single;
    expect(run.status, PromptJobRunStatus.failed);
    expect(run.error, contains('second attempt broke'));
    expect(run.sessionId, turns.sessionIds.last);
    expect(_tokens(run), (33, 3, 3, 4));
    expect(records.calls, ['store', 'finish']);
    expect(failures, hasLength(1));
    expect(failures.single.error, run.error);
  });

  test('a cancelled turn is one failed record that alerts with its cause and delivers nothing', () async {
    final turns = _ScriptedTurns([_failed('Turn exceeded its 1800s wall-clock budget', status: TurnStatus.cancelled)]);
    final job = promptJob();

    expect(service(turns, jobs: [job]).runJobNow(job.id), RunScheduledJobResult.started);
    await pumpEventQueue();

    expect(records.single.status, PromptJobRunStatus.failed);
    expect(records.single.error, contains('Turn cancelled: Turn exceeded its 1800s wall-clock budget'));
    expect(failures.single.error, records.single.error);
    expect(delivery.calls, isEmpty);
  });

  test('a turn that throws before its outcome adds no tokens', () async {
    final turns = _ScriptedTurns([StateError('harness gone'), _completed(input: 5)]);
    final job = promptJob(retryAttempts: 1);

    await service(turns, jobs: [job]).executeJobForTesting(job);

    expect(records.single.status, PromptJobRunStatus.completed);
    expect(_tokens(records.single), (5, 0, 0, 0));
  });

  group('a record that cannot be written does not stop the job', () {
    test('throwing writes leave delivery and the failure alert as without a store, and log a warning', () async {
      final warnings = <String>[];
      final subscription = Logger.root.onRecord
          .where((record) => record.level == Level.WARNING)
          .listen((record) => warnings.add(record.message));
      addTearDown(subscription.cancel);
      final throwing = _RecordingRunRecords(throwOnWrite: true);
      final job = promptJob();

      await service(_ScriptedTurns([_completed()]), jobs: [job], runRecords: throwing).executeJobForTesting(job);
      await service(_ScriptedTurns([_failed('broke')]), jobs: [job], runRecords: throwing).executeJobForTesting(job);
      await pumpEventQueue();

      expect(delivery.calls.map((call) => call.result), ['done']);
      expect(failures, hasLength(1));
      expect(
        warnings.where((message) => message.contains('"daily-summary"') && message.contains('run record')),
        hasLength(2),
      );
    });

    test('a finish that throws neither retries a delivered fire nor drops the failure alert', () async {
      final warnings = <String>[];
      final subscription = Logger.root.onRecord
          .where((record) => record.level == Level.WARNING)
          .listen((record) => warnings.add(record.message));
      addTearDown(subscription.cancel);
      final throwing = _RecordingRunRecords(throwOnFinish: true);
      final job = promptJob(retryAttempts: 1);
      final completing = _ScriptedTurns([_completed()]);
      final failing = _ScriptedTurns([_failed('broke'), _failed('broke again')]);

      await service(completing, jobs: [job], runRecords: throwing).executeJobForTesting(job);
      await service(failing, jobs: [job], runRecords: throwing).executeJobForTesting(job);
      await pumpEventQueue();

      expect(completing.startTurnCallCount, 1, reason: 'a delivered fire is not retried');
      expect(delivery.calls.map((call) => call.result), ['done']);
      expect(failures, hasLength(1));
      expect(throwing.calls, ['store', 'finish', 'store', 'finish']);
      expect(
        warnings.where((message) => message.contains('"daily-summary"') && message.contains('run record')),
        hasLength(2),
      );
    });

    test('a scheduler with no store still runs, delivers and alerts', () async {
      final job = promptJob();
      final withoutStore = ScheduleService(
        turns: _ScriptedTurns([_completed(), _failed('broke')]),
        sessions: sessions,
        jobs: [job],
        delivery: delivery,
        eventBus: eventBus,
      )..start();
      addTearDown(withoutStore.stop);

      await withoutStore.executeJobForTesting(job);
      await withoutStore.executeJobForTesting(job);
      await pumpEventQueue();

      expect(delivery.calls.map((call) => call.result), ['done']);
      expect(failures, hasLength(1));
      expect(records.calls, isEmpty);
    });
  });
}

typedef _Step = TurnOutcome Function(String sessionId, String turnId);

_Step _completed({int input = 0, int output = 0, int cacheRead = 0, int cacheWrite = 0}) =>
    (sessionId, turnId) => TurnOutcome(
      turnId: turnId,
      sessionId: sessionId,
      status: TurnStatus.completed,
      responseText: 'done',
      inputTokens: input,
      outputTokens: output,
      cacheReadTokens: cacheRead,
      cacheWriteTokens: cacheWrite,
      completedAt: DateTime.now(),
    );

_Step _failed(
  String error, {
  TurnStatus status = TurnStatus.failed,
  int input = 0,
  int output = 0,
  int cacheRead = 0,
  int cacheWrite = 0,
}) =>
    (sessionId, turnId) => TurnOutcome(
      turnId: turnId,
      sessionId: sessionId,
      status: status,
      errorMessage: error,
      inputTokens: input,
      outputTokens: output,
      cacheReadTokens: cacheRead,
      cacheWriteTokens: cacheWrite,
      completedAt: DateTime.now(),
    );

(int, int, int, int) _tokens(PromptJobRun run) =>
    (run.inputTokens, run.outputTokens, run.cacheReadTokens, run.cacheWriteTokens);

/// Answers each attempt's outcome from a script: a [_Step] builds the outcome, any other entry is thrown.
class _ScriptedTurns extends ConfigurableTurnManager {
  new(this._script);

  final List<Object> _script;
  final sessionIds = <String>[];

  @override
  Future<TurnOutcome> waitForOutcome(String sessionId, String turnId) async {
    await super.waitForOutcome(sessionId, turnId);
    sessionIds.add(sessionId);
    final step = _script[sessionIds.length - 1];
    if (step is _Step) return step(sessionId, turnId);
    throw step;
  }
}

/// Keeps stored records by id and applies [finish] as the repository does; [throwOnWrite] makes every write throw,
/// [throwOnFinish] only [finish].
class _RecordingRunRecords implements PromptJobRunRepository {
  new({this.throwOnWrite = false, this.throwOnFinish = false});

  final bool throwOnWrite;
  final bool throwOnFinish;
  final calls = <String>[];
  final runs = <String, PromptJobRun>{};

  PromptJobRun get single => runs.values.single;

  @override
  Future<bool> store(PromptJobRun run) async {
    calls.add('store');
    if (throwOnWrite) throw StateError('database unavailable');
    runs[run.id] = run;
    return true;
  }

  @override
  Future<bool> finish(PromptJobRun run) async {
    calls.add('finish');
    if (throwOnWrite || throwOnFinish) throw StateError('database unavailable');
    if (runs[run.id]?.status != PromptJobRunStatus.running) return false;
    runs[run.id] = run;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}
