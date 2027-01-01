@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryTaskRepository, TestPostgresInstallation, PostgresWireCut, PostgresCut;
import 'package:dartclaw_runtime/src/config/scheduling_jobs_applier.dart';
import 'package:dartclaw_runtime/src/runs/runs_list_query.dart';
import 'package:dartclaw_runtime/src/scheduling/schedule_mutation.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnAdmissionClosedException;
import 'package:test/test.dart';

import '../scheduling/schedule_service_fixtures.dart';
import '../delivery_test_support.dart';
import 'team_conversations_fixture.dart' show TeamServe, awaitTeamState;

void main() {
  test('restores spent and parked schedules', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final t0 = DateTime.utc(2026, 1, 1);
    final due = t0.add(const Duration(hours: 2));
    final config = File('${fixture.root.path}/dartclaw.yaml')
      ..writeAsStringSync('''
scheduling:
  jobs:
    - id: weekly
      prompt: Before
      schedule:
        type: once
        at: "${due.toIso8601String()}"
''');
    final writer = ConfigWriter(configPath: config.path);
    final mutations = ScheduleMutationService(writer: writer);
    final raw = (await mutations.readJobs()).single;
    ScheduledJob parse() => ScheduledJob.fromConfig(raw);
    final pending = File('${fixture.root.path}/pending-schedule-changes.json');
    final store = PendingScheduleChangeStore(pending);
    await store.load();
    final proposal =
        (await ScheduleMutationService(
                  writer: writer,
                  approval: ScheduleMutationApproval.operator,
                  pendingChanges: store,
                  now: () => t0,
                ).upsertJob({
                  'id': 'parked',
                  'type': 'prompt',
                  'schedule': '0 9 * * 1',
                  'prompt': 'proposal',
                  'delivery': 'none',
                }, requester: 'synthetic'))
                .result
            as ScheduleMutationParked;
    final turns = ConfigurableTurnManager();
    final timers = <ManualTimer>[];
    var now = t0;
    ScheduleService setup(
      PostgresBackend backend,
      ScheduleMutationService jobs, {
      Future<void> Function(String id, String expected)? remove,
    }) {
      final app = ScheduleService(
        turns: turns,
        sessions: FakeSessionService(),
        jobs: [parse()],
        writer: backend.writer,
        fires: ScheduleFires(backend),
        now: () => now,
        timerFactory: (delay, call) {
          final timer = ManualTimer(delay, call);
          timers.add(timer);
          return timer;
        },
        onOneTimeComplete: remove ?? jobs.removeSpent,
      );
      addTearDown(app.stop);
      return app;
    }

    await db.close();
    final before = await fixture.database('before', source: fixture.dsn);
    final source = await fixture.open();
    final interrupted = Completer<void>();
    final live = setup(
      source,
      mutations,
      remove: (id, digest) async {
        interrupted.complete();
      },
    )..start();
    expect(live.runJobNow('weekly'), RunScheduledJobResult.started);
    await interrupted.future.timeout(const Duration(seconds: 3));
    expect(turns.startTurnCallCount, 1);
    final receipt = (await source.query('SELECT * FROM schedule_fires')).single;
    expect(receipt['one_shot'], parse().definition);
    expect(receipt['state'], 'confirmed');
    expect(await mutations.readJobs(), [raw]);
    live.stop();
    await source.close();

    Future<({PostgresBackend writer, ScheduleMutationService jobs, Directory root})> restore(String dsn) async {
      final root = await fixture.root.createTemp('replacement-');
      await secureWriteFile(
        PostgresInstallation(root).marker,
        await PostgresInstallation(fixture.root).marker.readAsString(),
      );
      final copy = await config.copy('${root.path}/dartclaw.yaml');
      await pending.copy('${root.path}/pending-schedule-changes.json');
      return (
        writer: await fixture.open(dsn: dsn, dataDir: root),
        jobs: ScheduleMutationService(writer: ConfigWriter(configPath: copy.path)),
        root: root,
      );
    }

    final current = await restore(await fixture.database('replacement', source: fixture.dsn));
    final proposals = PendingScheduleChangeStore(File('${current.root.path}/pending-schedule-changes.json'));
    await proposals.load();
    expect(proposals.values.single.changeId, proposal.changeId);
    expect(await current.jobs.readJobs(), [raw]);
    final reboot = setup(current.writer, current.jobs);
    await reboot.removeSpentJobs();
    reboot.start();
    expect(reboot.hasJob('weekly'), isFalse);
    expect(await current.jobs.readJobs(), isEmpty);
    expect(proposals.values.single.changeId, proposal.changeId);

    final changed = await restore(await fixture.database('changed', source: fixture.dsn));
    final raced = setup(changed.writer, changed.jobs);
    await changed.jobs.commit([
      {...raw, 'prompt': 'New definition'},
    ]);
    await raced.removeSpentJobs();
    expect((await changed.jobs.readJobs()).single['prompt'], 'New definition');

    final held = await restore(await fixture.database('held', source: before));
    final owner = ScheduleFires(held.writer);
    final one = parse();
    final pendingId = (await owner.enqueue(
      jobId: one.id,
      definition: one.definition,
      destination: one.destination,
      sessionKey: one.sessionKey,
      once: true,
    ))!;
    await owner.hold((await owner.inspect(pendingId))!);
    final candidate = setup(held.writer, held.jobs)..start();
    await candidate.executeJobForTesting(candidate.jobsForTesting.single);
    expect(candidate.hasJob(one.id), isTrue);
    expect(await held.jobs.readJobs(), [raw]);
    candidate.stop();

    final older = await restore(before);
    final backup = (await older.jobs.readJobs()).single;
    expect(await older.writer.query('SELECT id FROM schedule_fires'), isEmpty);
    expect(backup, raw);
    expect(turns.startTurnCallCount, 1);
    final proven = receipt['one_shot']! as String;
    await older.jobs.removeSpent('weekly', proven);
    expect(await older.jobs.readJobs(), isEmpty);
    now = due;
    for (final timer in timers) {
      timer.fire();
    }
    await Future<void>.delayed(Duration.zero);
    expect(turns.startTurnCallCount, 1);
  });

  // ADR-073: a saved delivery survives the original one-time instant.
  test('restart keeps past-due one-time definitions for queued and held deliveries', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final fires = ScheduleFires(db);
    final due = DateTime.utc(2026, 1, 1);
    Map<String, dynamic> once(String id, String prompt) => {
      'id': id,
      'prompt': prompt,
      'schedule': {'type': 'once', 'at': due.toIso8601String()},
      'delivery': 'announce',
    };
    Future<String> saveDelivery(ScheduledJob job) async {
      final id = (await fires.enqueue(
        jobId: job.id,
        definition: job.definition,
        destination: job.destination,
        sessionKey: job.sessionKey,
        once: true,
      ))!;
      await fires.claim(id, 'execution');
      await fires.executed(id, 'turn', deliver: 'saved response');
      return id;
    }

    final queued = ScheduledJob.fromConfig(once('queued', 'original'));
    final held = ScheduledJob.fromConfig(once('held', 'original'));
    final queuedId = await saveDelivery(queued);
    final heldId = await saveDelivery(held);
    await fires.hold((await fires.inspect(heldId))!);
    await saveDelivery(ScheduledJob.fromConfig(once('changed', 'original')));
    var now = due.add(const Duration(hours: 1));
    final pending = await ScheduleService.pendingDefinitions(fires);
    final composed = composeConfigJobs(
      SchedulingConfig(
        jobs: [
          once('queued', 'original'),
          once('held', 'original'),
          once('changed', 'replacement'),
          once('missed', 'expired'),
          once('elapsed', 'expires before start')
            ..['schedule'] = {'type': 'once', 'at': now.add(const Duration(seconds: 1)).toIso8601String()},
        ],
      ),
      taskService: TaskService(InMemoryTaskRepository()),
      outstandingDefinitions: pending,
      credentials: const CredentialsConfig(),
      dataDir: fixture.root.path,
      now: () => now,
    );
    expect(composed.missedOnce.keys, unorderedEquals(['changed', 'missed']));
    final sessions = FakeSessionService();
    final receiver = _Receiver(sessions: sessions, observer: await fixture.observe());
    final turns = ConfigurableTurnManager();
    final removed = <String>[];
    final app = ScheduleService(
      writer: db.writer,
      fires: fires,
      turns: turns,
      sessions: sessions,
      delivery: receiver,
      now: () => now,
      jobs: composed.jobs,
      outstandingDefinitions: pending,
      onOneTimeComplete: (id, _) async => removed.add(id),
    );
    addTearDown(app.stop);
    await app.removeSpentJobs();
    now = now.add(const Duration(seconds: 2));
    app.start();
    expect(app.hasJob('elapsed'), isFalse);
    await app.recoverQueued();
    expect(app.hasJob(held.id), isTrue);
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (app.hasJob(queued.id) && DateTime.now().isBefore(deadline)) {
      await pumpEventQueue();
    }
    expect(removed, ['elapsed', 'queued']);
    expect(receiver.ids, [queuedId]);
    expect(turns.startTurnCallCount, 0);
    expect((await fires.inspect(queuedId))!.state, 'confirmed');
    expect((await fires.inspect(heldId))!.state, 'uncertain');
  });

  // ADR-073: a lost response can also lose the receiver's tool events.
  test('a failed scheduled turn without dispatch evidence holds the fire without retrying', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final fires = ScheduleFires(db);
    final turns = ConfigurableTurnManager()..returnFailedOutcome = true;
    final job = ScheduledJob(
      id: 'tool',
      prompt: 'send the update',
      scheduleType: ScheduleType.interval,
      intervalMinutes: 5,
      retryAttempts: 1,
      retryDelaySeconds: 0,
    );
    final app = ScheduleService(
      writer: db.writer,
      fires: fires,
      turns: turns,
      sessions: FakeSessionService(),
      jobs: [job],
    );
    addTearDown(app.stop);
    await app.executeJobForTesting(job);
    expect(turns.startTurnCallCount, 1);
    expect((await fires.outstanding()).single.state, 'uncertain');
  });

  final loop = LoopDetection(
    mechanism: LoopMechanism.turnChainDepth,
    sessionId: 'cron',
    message: 'Turn chain too deep',
  );
  for (final (name, refusal) in <(String, Exception)>[
    ('turn capacity', BusyTurnException('Global concurrency limit reached (1)', isSameSession: false)),
    ('the daily budget', const BudgetExhaustedException(tokensUsed: 10, budget: 10)),
    ('loop detection', LoopDetectedException(loop.message, loop)),
    ('worker startup', const WorkerCreationException('Failed to start claude worker')),
  ]) {
    test('a turn refused by $name retries its fire, settles as failed and leaves the next interval free', () async {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final db = await fixture.open(initialize: true);
      final fires = ScheduleFires(db);
      final attempts = <ScheduleFire>[];
      final turns = ConfigurableTurnManager()
        ..onReserveTurn = (_) async {
          attempts.add((await fires.outstanding()).single);
          throw refusal;
        };
      final job = _interval('refused', retryAttempts: 1);
      final app = ScheduleService(
        writer: db.writer,
        fires: fires,
        turns: turns,
        sessions: FakeSessionService(),
        jobs: [job],
        runRecords: PromptJobRunRepository(db),
      );
      addTearDown(app.stop);

      await app.executeJobForTesting(job);
      expect(attempts, hasLength(2));
      expect(attempts.toSet().single.state, 'queued');
      final settled = (await fires.inspect(attempts.first.id))!;
      expect((settled.state, settled.receipt), ('confirmed', 'failed'));
      final run = (await PromptJobRunRepository(db).list(const PromptJobRunFilter())).single;
      expect((run.id, run.status), (settled.id, PromptJobRunStatus.failed));
      expect(run.error, contains('Turn refused'));

      turns.onReserveTurn = null;
      await app.executeJobForTesting(job);
      expect(turns.reservedTurnIds, hasLength(3));
      expect(turns.startTurnCallCount, 1);
      expect(await fires.outstanding(), isEmpty);
    });
  }

  for (final (name, error, dispatched) in <(String, Exception, bool)>[
    ('an unknown error after dispatch holds', Exception('connection reset'), true),
    ('an unknown error before a worker is reserved requeues', Exception('connection reset'), false),
    ('closed admission requeues', TurnAdmissionClosedException(), false),
  ]) {
    test('$name the fire and keeps the one-time entry', () async {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final db = await fixture.open(initialize: true);
      final fires = ScheduleFires(db);
      final turns = ConfigurableTurnManager();
      Future<void> fail(String _) async => throw error;
      dispatched ? turns.onStartTurn = fail : turns.onReserveTurn = fail;
      final removed = <String>[];
      final job = ScheduledJob.fromConfig({
        'id': 'once',
        'prompt': 'send the update',
        'schedule': {'type': 'once', 'at': DateTime.now().add(const Duration(hours: 1)).toIso8601String()},
        'retry': {'attempts': 1, 'delay_seconds': 0},
      });
      final app = ScheduleService(
        writer: db.writer,
        fires: fires,
        turns: turns,
        sessions: FakeSessionService(),
        jobs: [job],
        onOneTimeComplete: (id, _) async => removed.add(id),
      );
      addTearDown(app.stop);

      await app.executeJobForTesting(job);
      expect(turns.startTurnCallCount, dispatched ? 1 : 0);
      expect((await fires.outstanding()).single.state, dispatched ? 'uncertain' : 'queued');
      expect(app.hasJob(job.id), isTrue);
      expect(removed, isEmpty);
    });
  }

  test('a refused claim sends nothing and returns the reserved worker', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    await (await fixture.open(initialize: true)).close();
    final app = TeamServe(fixture.root);
    addTearDown(app.close);
    await app.restart(backend: await fixture.observe(), installation: _oneWorker(fixture));
    final scheduler = app.runtime.scheduleService!;
    final executions = app.runtime.server!.turns.executions;
    expect(scheduler.runJobNow('dispatched'), RunScheduledJobResult.started);
    await app.claude.waitForNextRequest();
    expect(scheduler.runJobNow('waiting'), RunScheduledJobResult.started);
    await awaitTeamState(
      () async => executions.snapshot.providers['claude']!.queued == 1 ? true : null,
      'the one-time job waiting for the worker',
    );
    final fires = scheduler.fires!;
    final waiting = (await fires.outstanding()).singleWhere((fire) => fire.jobId == 'waiting');
    expect(await fires.hold(waiting), isTrue);
    await app.claude.replyNext('done');
    await awaitTeamState(() async => scheduler.isJobRunning('waiting') ? null : true, 'the refused claim');
    await awaitTeamState(
      () async => executions.snapshot.providers['claude']!.active == 0 ? true : null,
      'the returned worker',
    );
    expect(app.claude.requests, hasLength(1));
    expect((await fires.inspect(waiting.id))!.state, 'uncertain');

    expect(scheduler.runJobNow('dispatched'), RunScheduledJobResult.started);
    expect((await app.claude.replyNext('again')).text, contains('occupy the only worker'));
  });

  test('a one-time job waiting for a worker across a lost writer runs once the writer recovers', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final observer = await fixture.observe();
    final fires = ScheduleFires(db);
    final pid = (await db.query('SELECT pg_backend_pid() AS pid')).single['pid'];
    final turns = ConfigurableTurnManager();
    turns.onReserveTurn = (_) async {
      turns.onReserveTurn = null;
      await observer.query('SELECT pg_terminate_backend(?) AS killed', [pid]);
      await awaitTeamState(() async => db.writer!.isReady ? null : true, 'the lost writer');
      await awaitTeamState(() async => db.writer!.isReady ? true : null, 'the recovered writer');
    };
    final timers = <ManualTimer>[];
    var now = DateTime.utc(2026);
    final job = ScheduledJob.fromConfig({
      'id': 'once',
      'prompt': 'send the update',
      'schedule': {'type': 'once', 'at': now.add(const Duration(hours: 1)).toIso8601String()},
      'delivery': 'none',
    });
    final app = ScheduleService(
      writer: db.writer,
      fires: fires,
      turns: turns,
      sessions: FakeSessionService(),
      jobs: [job],
      now: () => now,
      timerFactory: (delay, call) {
        final timer = ManualTimer(delay, call);
        timers.add(timer);
        return timer;
      },
    )..start();
    addTearDown(app.stop);

    await app.executeJobForTesting(job);
    expect(turns.startTurnCallCount, 0);
    expect(turns.releasedTurnIds, turns.reservedTurnIds);
    expect((await fires.outstanding()).single.state, 'queued');

    now = now.add(db.writer!.checkInterval);
    timers.lastWhere((timer) => timer.isActive).fire();
    await awaitTeamState(() async => app.hasJob(job.id) ? null : true, 'the retried one-time job');
    expect(turns.startTurnCallCount, 1);
    expect(await fires.outstanding(), isEmpty);
  });

  for (final (manual, cause) in [
    (false, 'Turn exceeded its 1800s wall-clock budget'),
    (true, 'Turn stalled after 300s without provider progress'),
    (true, null),
  ]) {
    test(
      'a ${manual ? 'manual' : 'timed'} turn cancelled with ${cause ?? 'no recorded cause'} holds its fire',
      () async {
        final fixture = await TestPostgresInstallation.create(addTearDown);
        final db = await fixture.open(initialize: true);
        final fires = ScheduleFires(db);
        final events = EventBus();
        addTearDown(events.dispose);
        final alerts = <ScheduledJobFailedEvent>[];
        events.on<ScheduledJobFailedEvent>().listen(alerts.add);
        final sessions = FakeSessionService();
        final delivery = RecordingDeliveryService(sessions: sessions);
        final turns = ConfigurableTurnManager()
          ..returnCancelledOutcome = true
          ..cancellationCause = cause;
        final removed = <String>[];
        final job = ScheduledJob.fromConfig({
          'id': 'once',
          'prompt': 'send the update',
          'schedule': {'type': 'once', 'at': DateTime.now().add(const Duration(hours: 1)).toIso8601String()},
          'delivery': 'announce',
          'retry': {'attempts': 1, 'delay_seconds': 0},
        });
        final app = ScheduleService(
          writer: db.writer,
          fires: fires,
          turns: turns,
          sessions: sessions,
          delivery: delivery,
          eventBus: events,
          jobs: [job],
          runRecords: PromptJobRunRepository(db),
          onOneTimeComplete: (id, _) async => removed.add(id),
        )..start();
        addTearDown(app.stop);

        if (manual) {
          expect(app.runJobNow(job.id), RunScheduledJobResult.started);
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (app.isJobRunning(job.id) && DateTime.now().isBefore(deadline)) {
            await pumpEventQueue();
          }
          expect(app.isJobRunning(job.id), isFalse);
        } else {
          await app.executeJobForTesting(job);
        }
        await pumpEventQueue();

        final fire = (await fires.outstanding()).single;
        expect((fire.phase, fire.state), ('execution', 'uncertain'));
        expect(turns.startTurnCallCount, 1);
        expect(delivery.calls, isEmpty);
        expect(removed, isEmpty);
        expect(app.hasJob(job.id), isTrue);
        final run = (await PromptJobRunRepository(db).list(const PromptJobRunFilter())).single;
        expect(run.status, PromptJobRunStatus.failed);
        expect(run.error, contains('Turn cancelled: ${cause ?? ''}'));
        expect(alerts.single.error, run.error);
      },
    );
  }

  group('a held past-due fire keeps its one-time definition', () {
    late TestPostgresInstallation fixture;
    late ScheduleMutationService stored;
    late List<Map<String, dynamic>> jobs;
    late String fireId;
    late PostgresBackend db;

    setUp(() async {
      fixture = await TestPostgresInstallation.create(addTearDown);
      db = await fixture.open(initialize: true);
      final writer = ConfigWriter(
        configPath:
            (File('${fixture.root.path}/dartclaw.yaml')..writeAsStringSync('''
scheduling:
  jobs:
    - id: held
      prompt: Send the update
      schedule:
        type: once
        at: "2026-01-01T00:00:00Z"
    - id: missed
      prompt: Never ran
      schedule:
        type: once
        at: "2026-01-01T00:00:00Z"
'''))
                .path,
      );
      addTearDown(writer.dispose);
      stored = ScheduleMutationService(writer: writer);
      jobs = await stored.readJobs();
      final job = ScheduledJob.fromConfig(jobs.first);
      final fires = ScheduleFires(db);
      fireId = (await fires.enqueue(
        jobId: job.id,
        definition: job.definition,
        destination: job.destination,
        sessionKey: job.sessionKey,
        once: true,
      ))!;
      expect(await fires.hold((await fires.inspect(fireId))!), isTrue);
    });

    test('through a server restart', () async {
      await db.close();
      final app = TeamServe(fixture.root);
      addTearDown(app.close);
      await app.restart(
        backend: await fixture.observe(),
        installation: DartclawConfig(
          agent: const AgentConfig(provider: 'claude'),
          credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture-claude')}),
          providers: ProvidersConfig(
            entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
          ),
          database: DatabaseConfig(url: fixture.dsn),
          gateway: const GatewayConfig(authMode: 'none'),
          server: ServerConfig(dataDir: fixture.root.path),
          security: const SecurityConfig(contentGuardEnabled: false),
          scheduling: SchedulingConfig(heartbeatEnabled: false, jobs: jobs),
        ),
      );

      expect(app.runtime.scheduleService!.hasJob('held'), isTrue);
      expect(app.runtime.scheduleService!.hasJob('missed'), isFalse);
      expect(await stored.readJobs(), [jobs.first]);
      expect((await ScheduleFires(await fixture.observe()).inspect(fireId))!.state, 'uncertain');
    });

    test('through a live schedule application', () async {
      final service = ScheduleService(
        writer: db.writer,
        fires: ScheduleFires(db),
        turns: ConfigurableTurnManager(),
        sessions: FakeSessionService(),
        jobs: [],
        onOneTimeComplete: stored.removeSpent,
      )..start();
      addTearDown(service.stop);

      await SchedulingJobsApplier(
        configPath: '${fixture.root.path}/dartclaw.yaml',
        jobs: stored,
        scheduleService: () => service,
        taskService: TaskService(InMemoryTaskRepository()),
      ).apply();

      expect(service.hasJob('held'), isTrue);
      expect(service.hasJob('missed'), isFalse);
      expect(await stored.readJobs(), [jobs.first]);
      expect((await ScheduleFires(db).inspect(fireId))!.state, 'uncertain');
    });
  });

  test('a stop holds a dispatched job and reruns a one-time job that was still waiting for a worker', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    await db.close();
    final observer = await fixture.observe();
    Future<Map<String, Object?>?> fire(String job) async =>
        (await observer.query('SELECT * FROM schedule_fires WHERE job_id=?', [job])).firstOrNull;
    final config = _oneWorker(fixture);
    final app = TeamServe(fixture.root);
    addTearDown(app.close);
    await app.restart(backend: observer, installation: config);
    expect(app.runtime.scheduleService!.runJobNow('dispatched'), RunScheduledJobResult.started);
    await app.claude.waitForNextRequest();
    expect((await fire('dispatched'))!['state'], 'claimed');
    expect(app.runtime.scheduleService!.runJobNow('waiting'), RunScheduledJobResult.started);
    await awaitTeamState(
      () async => app.runtime.server!.turns.executions.snapshot.providers['claude']!.queued == 1 ? true : null,
      'the one-time job waiting for the worker',
    );
    expect(app.claude.requests, hasLength(1));
    final waiting = (await fire('waiting'))!;
    await app.close();
    expect(app.claude.requests, hasLength(1));
    expect((await fire('waiting'))!['state'], 'queued');

    await app.restart(backend: observer, installation: config);
    final rerun = await app.claude.replyNext('done');
    expect(rerun.text, contains('run exactly once'));
    final settled = await awaitTeamState(() async {
      final row = await fire('waiting');
      return row?['state'] == 'confirmed' && !app.runtime.scheduleService!.hasJob('waiting') ? row : null;
    }, 'the recovered one-time job');
    expect(settled['id'], waiting['id']);
    final run = (await PromptJobRunRepository(observer).list(const PromptJobRunFilter(jobId: 'waiting'))).single;
    expect((run.id, run.status), (waiting['id'], PromptJobRunStatus.completed));
    expect(app.runtime.server!.turns.executions.snapshot.providers['claude']!.active, 0);

    expect((await fire('dispatched'))!['state'], 'uncertain');
    expect(app.runtime.scheduleService!.runJobNow('dispatched'), RunScheduledJobResult.started);
    await awaitTeamState(
      () async => app.runtime.scheduleService!.isJobRunning('dispatched') ? null : true,
      'the held job refusing to run',
    );
    expect((await fire('dispatched'))!['state'], 'uncertain');
    expect(app.claude.requests, hasLength(1));
  });

  test('settles only proven schedule effects', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final owner = ScheduleFires(db);
    final observed = await fixture.observe();
    int effects = 0;
    final job = ScheduledJob(
      id: 'unstable',
      scheduleType: ScheduleType.interval,
      intervalMinutes: 5,
      onExecute: () async {
        effects++;
        return 'accepted';
      },
    );
    final restored = ScheduledJob(
      id: 'restored',
      scheduleType: ScheduleType.interval,
      intervalMinutes: 5,
      onExecute: () async {
        effects++;
        return 'restored';
      },
    );
    Future<String> enqueue(ScheduledJob job) async => (await owner.enqueue(
      jobId: job.id,
      definition: job.definition,
      destination: job.destination,
      sessionKey: job.sessionKey,
      once: false,
    ))!;
    final id = await enqueue(job);
    final next = await enqueue(restored);
    await owner.claim(id, 'execution');
    final stale = (await owner.inspect(id))!;
    final queued = (await owner.inspect(next))!;
    await db.close();
    final offline = await fixture.open();
    final evidence = ScheduleFires(offline);
    expect(await evidence.hold(queued), isTrue);
    await evidence.reconcile();
    final unknown = (await evidence.inspect(id))!;
    expect(unknown.state, 'uncertain');
    expect((await evidence.inspect(next))!.state, 'uncertain');
    await expectLater(
      evidence.resolve(unknown, operationId: 'different', destination: job.destination, receipt: 'accepted'),
      throwsStateError,
    );
    await expectLater(
      evidence.resolve(stale, operationId: id, destination: job.destination, receipt: 'accepted'),
      throwsStateError,
    );
    await expectLater(
      evidence.resolve(unknown, operationId: id, destination: 'new-target', receipt: 'accepted'),
      throwsStateError,
    );
    await expectLater(
      evidence.resolve(unknown, operationId: id, destination: job.destination, noEffect: true),
      throwsStateError,
    );
    expect((await evidence.inspect(id)), unknown);
    final app = ScheduleService(
      turns: ConfigurableTurnManager(),
      sessions: FakeSessionService(),
      jobs: [job, restored],
      fires: evidence,
      writer: offline.writer,
    );
    await app.executeJobForTesting(job);
    await app.executeJobForTesting(restored);
    expect(effects, 0);
    final proof = (await evidence.inspect(next))!;
    Future<ScheduleFire> settle() =>
        evidence.resolve(unknown, operationId: id, destination: job.destination, receipt: 'receipt-42');
    final done = await settle();
    expect(done.state, 'confirmed');
    expect(done.receipt, 'receipt-42');
    expect(await settle(), done);
    await expectLater(
      evidence.resolve(unknown, operationId: id, destination: job.destination, receipt: 'conflict'),
      throwsStateError,
    );
    final released = await evidence.resolve(
      proof,
      operationId: next,
      destination: restored.destination,
      noEffect: true,
      excludedLateCompletion: true,
    );
    expect(released.state, 'resumable');
    expect(effects, 0);
    await offline.close();
    final fresh = await fixture.open();
    final live = ScheduleFires(fresh);
    await live.reconcile();
    final service = ScheduleService(
      turns: ConfigurableTurnManager(),
      sessions: FakeSessionService(),
      jobs: [job, restored],
      fires: live,
      writer: fresh.writer,
    );
    await service.executeJobForTesting(restored);
    expect(effects, 0);
    await service.resumeFire(released);
    expect(effects, 1);
    expect((await live.inspect(next))!.state, 'confirmed');
    await expectLater(service.resumeFire(released), throwsStateError);
    expect(effects, 1);
    expect((await observed.query('SELECT id FROM schedule_fires')), hasLength(2));
    await service.executeJobForTesting(job);
    expect(effects, 2);
  });

  for (final (cut, serveStart) in [('a server stop', true), ('a lost writer', false)]) {
    test('a fire rerun after $cut finishes the record its first attempt left', () async {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final db = await fixture.open(initialize: true);
      final fires = ScheduleFires(db);
      final records = PromptJobRunRepository(db);
      var audits = 0;
      final prompt = _interval('prompt', retryAttempts: 1);
      final audited = ScheduledJob(
        id: 'audited',
        scheduleType: ScheduleType.interval,
        intervalMinutes: 5,
        auditedFire: (_) async {
          audits++;
          return PromptJobRunDetails(PromptJobOutcome.empty, calls: 0, reviewed: 0, proposals: 0);
        },
      );
      for (final job in [prompt, audited]) {
        final id = (await fires.enqueue(
          jobId: job.id,
          definition: job.definition,
          destination: job.destination,
          sessionKey: job.sessionKey,
          once: false,
        ))!;
        await records.store(
          PromptJobRun(id: id, jobId: job.id, startedAt: DateTime.utc(2026), status: PromptJobRunStatus.running),
        );
      }
      await fires.reconcile();
      // Writer recovery inside one process reconciles the fires but leaves the records running.
      if (serveStart) expect(await records.failInterrupted(error: 'server stopped'), 2);
      final service = ScheduleService(
        writer: db.writer,
        fires: fires,
        turns: ConfigurableTurnManager(),
        sessions: FakeSessionService(),
        jobs: [prompt, audited],
        runRecords: records,
      );
      addTearDown(service.stop);

      await service.executeJobForTesting(prompt);
      await service.executeJobForTesting(audited);

      expect(audits, 1);
      expect(await fires.outstanding(), isEmpty);
      final runs = await records.list(const PromptJobRunFilter());
      expect(runs, hasLength(2));
      for (final run in runs) {
        expect((run.status, run.error), (PromptJobRunStatus.completed, null), reason: run.jobId);
        expect(run.endedAt, isNotNull, reason: run.jobId);
      }
    });
  }

  test('an announcement nobody received keeps its result in Runs and frees the next fire', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final conversations = PostgresConversations(db, language: 'simple');
    final sessions = SessionService(baseDir: '${fixture.root.path}/sessions', conversations: conversations);
    final web = SseBroadcast();
    addTearDown(web.dispose);
    final channels = ChannelManager(
      queue: MessageQueue(dispatcher: noopTestChannelDispatch),
      config: const ChannelConfig.defaults(),
    );
    addTearDown(channels.dispose);
    final job = ScheduledJob.fromConfig({
      'id': 'digest',
      'prompt': 'summarize',
      'schedule': {'type': 'interval', 'minutes': 5},
      'delivery': 'announce',
    });
    final app = ScheduleService(
      writer: db.writer,
      fires: ScheduleFires(db),
      turns: ConfigurableTurnManager(),
      sessions: sessions,
      jobs: [job],
      delivery: DeliveryService(channelManager: channels, sseBroadcast: web, sessions: sessions),
      runRecords: PromptJobRunRepository(db),
    );
    addTearDown(app.stop);
    final runs = RunsListQuery(promptJobRuns: PromptJobRunRepository(db, installed: true));
    Future<List<String?>> receipts() async => [
      for (final row in await db.query('SELECT delivery_receipt FROM schedule_fires ORDER BY delivery_receipt'))
        row['delivery_receipt'] as String?,
    ];

    await app.executeJobForTesting(job);
    expect(await ScheduleFires(db).outstanding(), isEmpty);
    expect(await receipts(), [ScheduleFires.undeliveredReceipt]);
    final unheard = (await runs.page(background: true)).rows.single;
    final session = (await sessions.listSessions(type: SessionType.cron)).single.id;
    expect((unheard.undelivered, unheard.href), (true, '/sessions/$session'));

    final frames = <String>[];
    final page = web.subscribe().stream.transform(utf8.decoder).listen(frames.add);
    addTearDown(page.cancel);
    await app.executeJobForTesting(job);
    await pumpEventQueue();
    expect(jsonDecode(frames.last.split('data: ').last), containsPair('sessionId', session));
    final both = (await runs.page(background: true)).rows;
    expect(both.map((row) => row.undelivered), unorderedEquals([true, false]));
    expect(await receipts(), containsAll([both.firstWhere((row) => !row.undelivered).id]));

    // A listing outlives the session it links to.
    await db.execute('DELETE FROM sessions WHERE id=?', [session]);
    expect((await runs.page(background: true)).rows.map((row) => row.href), ['/scheduling', '/scheduling']);
  });

  test('recovers fire and delivery independently', () async {
    await _wireCuts();
    await _retiredCallback();
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final observer = await fixture.observe();
    final sessions = FakeSessionService();
    final turns = ConfigurableTurnManager();
    final delivery = _Receiver(sessions: sessions, observer: observer);
    final calls = <String>[];
    Future<String> receiver(String job) async {
      final fire = (await observer.query(
        "SELECT * FROM schedule_fires WHERE job_id=? AND phase='execution' AND state='claimed'",
        [job],
      )).single;
      expect(fire['definition'], hasLength(64));
      expect(fire['destination'], isNotEmpty);
      calls.add(job);
      return 'done';
    }

    final prompt = ScheduledJob(
      id: 'prompt',
      prompt: 'read',
      scheduleType: ScheduleType.interval,
      intervalMinutes: 5,
      deliveryMode: DeliveryMode.announce,
      retryAttempts: 1,
      retryDelaySeconds: 0,
    );
    final jobs = [
      prompt,
      for (final job in ['task', 'shell', 'callback'])
        ScheduledJob(
          id: job,
          scheduleType: ScheduleType.interval,
          intervalMinutes: 5,
          jobType: ScheduledJobType.values.asNameMap()[job] ?? ScheduledJobType.prompt,
          onExecute: () => receiver(job),
        ),
      ScheduledJob(
        id: 'skip',
        scheduleType: ScheduleType.interval,
        intervalMinutes: 5,
        promptResolver: () async => null,
      ),
    ];
    final scheduler = ScheduleService(
      writer: db.writer,
      turns: turns,
      sessions: sessions,
      jobs: jobs,
      delivery: delivery,
      runRecords: PromptJobRunRepository(db),
      fires: ScheduleFires(db),
    )..start();
    addTearDown(scheduler.stop);
    turns.onStartTurn = (session) async {
      expect(
        await observer.query("SELECT * FROM schedule_fires WHERE job_id='prompt' AND state='claimed'"),
        hasLength(1),
      );
    };
    await scheduler.executeJobForTesting(jobs.last);
    expect(await observer.query('SELECT * FROM prompt_job_runs'), isEmpty);
    await observer.execute(
      "ALTER TABLE schedule_fires ADD CONSTRAINT refuse_claim CHECK(state <> 'claimed') NOT VALID",
    );
    await expectLater(scheduler.executeJobForTesting(prompt), throwsA(isA<StorageException>()));
    expect(turns.startTurnCallCount, 0);
    expect(delivery.ids, isEmpty);
    await observer.execute('ALTER TABLE schedule_fires DROP CONSTRAINT refuse_claim');
    await scheduler.executeJobForTesting(prompt);
    expect(delivery.ids, hasLength(1));
    expect((await observer.query("SELECT * FROM schedule_fires WHERE job_id='prompt'")).single['state'], 'confirmed');
    delivery.dropReply = true;
    await scheduler.executeJobForTesting(prompt);
    expect(delivery.ids.toSet(), hasLength(2));
    expect(turns.startTurnCallCount, 2);
    expect((await observer.query("SELECT * FROM schedule_fires WHERE state='uncertain'")).single['phase'], 'delivery');
    expect((await observer.query("SELECT * FROM prompt_job_runs WHERE status='completed'")), hasLength(2));
    await scheduler.executeJobForTesting(prompt);
    expect(turns.startTurnCallCount, 2);
    for (final job in jobs.skip(1).take(3)) {
      await scheduler.executeJobForTesting(job);
    }
    expect(calls, ['task', 'shell', 'callback']);
    final acts = <String>[];
    final retry = ScheduledJob(
      id: 'retry',
      prompt: 'safe retry',
      scheduleType: ScheduleType.interval,
      intervalMinutes: 5,
      retryAttempts: 1,
      retryDelaySeconds: 0,
    );
    turns.returnFailedOutcome = true;
    turns.failedBeforeDispatch = true;
    turns.onStartTurn = (session) async {
      final fire = (await observer.query("SELECT id FROM schedule_fires WHERE state='claimed' AND job_id='retry'"))
          .single;
      acts.add(fire['id']! as String);
      if (acts.length == 1) scheduleMicrotask(() => turns.returnFailedOutcome = false);
    };
    await scheduler.executeJobForTesting(retry);
    expect(acts, hasLength(2));
    expect(acts.toSet(), hasLength(1));
    expect((await observer.query("SELECT id FROM prompt_job_runs WHERE job_id='retry'")).single['id'], acts.first);
    expect((await observer.query('SELECT * FROM prompt_job_runs')), hasLength(3));
  });
}

/// A server with one provider worker, an interval job to occupy it and a one-time job to wait behind it.
DartclawConfig _oneWorker(TestPostgresInstallation fixture) => DartclawConfig(
  agent: const AgentConfig(provider: 'claude'),
  credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture-claude')}),
  providers: ProvidersConfig(entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)}),
  database: DatabaseConfig(url: fixture.dsn),
  gateway: const GatewayConfig(authMode: 'none'),
  server: ServerConfig(dataDir: fixture.root.path),
  security: const SecurityConfig(contentGuardEnabled: false),
  scheduling: SchedulingConfig(
    heartbeatEnabled: false,
    jobs: [
      {
        'id': 'dispatched',
        'prompt': 'occupy the only worker',
        'schedule': {'type': 'interval', 'minutes': 600},
        'delivery': 'none',
      },
      {
        'id': 'waiting',
        'prompt': 'run exactly once',
        'schedule': {'type': 'once', 'at': DateTime.now().add(const Duration(hours: 1)).toIso8601String()},
        'delivery': 'none',
      },
    ],
  ),
);

ScheduledJob _interval(String id, {required int retryAttempts}) => ScheduledJob(
  id: id,
  prompt: 'send the update',
  scheduleType: ScheduleType.interval,
  intervalMinutes: 5,
  retryAttempts: retryAttempts,
  retryDelaySeconds: 0,
);

class _Receiver extends RecordingDeliveryService {
  new({required super.sessions, required this.observer});
  final PostgresBackend observer;
  final ids = <String>[];
  bool dropReply = false;
  @override
  Future<DeliveryOutcome> deliver({
    required DeliveryMode mode,
    required String jobId,
    required String result,
    String? webhookUrl,
    String? sessionId,
  }) async {
    final row = (await observer.query(
      "SELECT * FROM schedule_fires WHERE job_id=? AND phase='delivery' AND state='claimed'",
      [jobId],
    )).single;
    expect(row['execution_receipt'], isNotNull);
    expect(row['definition'], hasLength(64));
    expect(row['destination'], hasLength(64));
    ids.add(row['id']! as String);
    if (dropReply) throw const SocketException('late response');
    return .delivered;
  }
}

Future<void> _wireCuts() async {
  for (final boundary in ["state='claimed',revision", 'SET execution_receipt=']) {
    for (final cut in PostgresCut.values.take(2)) {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final observer = await fixture.observe();
      final proxy = await PostgresWireCut.listen(cut);
      addTearDown(proxy.close);
      final backend = await const InstallationOpener()(
        DartclawConfig(
          server: ServerConfig(dataDir: fixture.root.path),
          database: DatabaseConfig(url: Uri.parse(fixture.dsn).replace(port: proxy.port).toString()),
        ),
        initialize: true,
      );
      addTearDown(backend.close);
      final counts = <String>[];
      final job = ScheduledJob(
        id: 'callback',
        scheduleType: ScheduleType.interval,
        intervalMinutes: 5,
        onExecute: () async {
          counts.add('call');
          return 'ack';
        },
      );
      ScheduleService scheduler(PostgresBackend writer) => ScheduleService(
        writer: writer.writer,
        turns: ConfigurableTurnManager(),
        sessions: FakeSessionService(),
        jobs: [job],
        fires: ScheduleFires(writer),
      );
      proxy.armAfter = boundary;
      final firing = scheduler(backend).executeJobForTesting(job).catchError((Object error) {
        expect(error, isA<StorageException>());
      });
      await proxy.intercepted.future.timeout(const Duration(seconds: 5));
      final row = (await observer.query('SELECT * FROM schedule_fires')).single;
      expect(
        row['state'],
        boundary.startsWith('state')
            ? cut == PostgresCut.commitRequest
                  ? 'queued'
                  : 'claimed'
            : cut == PostgresCut.commitRequest
            ? 'claimed'
            : 'confirmed',
      );
      proxy.disconnect();
      await firing;
      await backend.close();
      final successor = await fixture.open();
      await ScheduleFires(successor).reconcile();
      final restarted = scheduler(successor)..start();
      addTearDown(restarted.stop);
      await restarted.recoverQueued();
      final limit = DateTime.now().add(const Duration(seconds: 5));
      while (restarted.isJobRunning(job.id) && DateTime.now().isBefore(limit)) {
        await pumpEventQueue();
      }
      expect(restarted.isJobRunning(job.id), isFalse);
      expect(counts, boundary.startsWith('state') && cut == PostgresCut.commitReply ? isEmpty : ['call']);
      expect(proxy.dispatches, 1);
      expect((await observer.query('SELECT id FROM schedule_fires')).single['id'], row['id']);
    }
  }
}

Future<void> _retiredCallback() async {
  final fixture = await TestPostgresInstallation.create(addTearDown);
  final writer = await fixture.open(initialize: true);
  final receiver = Completer<void>();
  final release = Completer<String>();
  final recorder = RecordingDeliveryService(sessions: FakeSessionService());
  final job = ScheduledJob(
    id: 'delayed',
    scheduleType: ScheduleType.interval,
    intervalMinutes: 3,
    deliveryMode: DeliveryMode.announce,
    onExecute: () {
      receiver.complete();
      return release.future;
    },
  );
  final scheduler = ScheduleService(
    turns: ConfigurableTurnManager(),
    sessions: FakeSessionService(),
    jobs: [job],
    delivery: recorder,
    writer: writer.writer,
    fires: ScheduleFires(writer),
  );
  final pending = scheduler.executeJobForTesting(job);
  await receiver.future;
  await writer.close();
  final restored = ScheduleFires(await fixture.open());
  await restored.reconcile();
  expect((await restored.outstanding()).single.state, 'uncertain');
  release.complete('late');
  await pending;
  expect(recorder.calls, isEmpty);
  expect((await restored.outstanding()).single.receipt, isNull);
}
