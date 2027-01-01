@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../delivery_test_support.dart';
import '../integration/team_conversations_fixture.dart';

final class _DroppedReply extends RecordingDeliveryService {
  new({required super.sessions, required this.awaitLoss});
  final Future<void> Function() awaitLoss;
  @override
  Future<DeliveryOutcome> deliver({
    required DeliveryMode mode,
    required String jobId,
    required String result,
    String? webhookUrl,
    String? sessionId,
  }) async {
    await super.deliver(mode: mode, jobId: jobId, result: result, webhookUrl: webhookUrl);
    await awaitLoss();
    throw const SocketException('synthetic dropped delivery reply');
  }
}

void main() {
  test('installed serving waits for ordered recovery', () async {
    initEmbeddedTemplates();
    addTearDown(resetTemplates);
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = TeamServe(fixture.root);
    final observer = await fixture.observe();
    final config = DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      database: DatabaseConfig(url: fixture.dsn),
    );
    await (await const InstallationOpener().call(config, initialize: true)).close();
    final prompt = ScheduledJob(
      id: 'lost-notice',
      prompt: 'synthetic witness',
      scheduleType: ScheduleType.interval,
      intervalMinutes: 5,
      deliveryMode: DeliveryMode.announce,
    );
    final reached = List.generate(4, (_) => Completer<void>());
    final releases = List.generate(4, (_) => Completer<void>());
    var pass = 0;
    late PostgresInterlock writer;
    final opener = InstallationOpener(
      writerFactory: (recover) => writer = PostgresInterlock(
        checkInterval: const Duration(milliseconds: 150),
        reconcile: (candidate) async {
          final stage = pass++ * 2;
          expect(writer.isReady, isFalse);
          expect(await candidate.installation!.marker.exists(), isTrue);
          expect((await candidate.query('SELECT epoch FROM dartclaw_schema')).single['epoch'], 2);
          reached[stage].complete();
          await releases[stage].future;
          await recover(candidate);
          expect(writer.isReady, isFalse);
          reached[stage + 1].complete();
          await releases[stage + 1].future;
        },
      ),
    );
    var bound = false;
    addTearDown(() async {
      for (final release in releases) {
        if (!release.isCompleted) release.complete();
      }
      await app.close();
    });
    final serving = opener(config).then((backend) async {
      addTearDown(backend.close);
      await app.restart(dreaming: false, backend: backend);
      bound = true;
      return backend;
    });
    Future<void> barrier(int index) async {
      await reached[index].future.timeout(const Duration(seconds: 10));
      expect(writer.isReady, isFalse);
      final probe = await observer.query(
        "SELECT pid FROM pg_locks WHERE locktype='advisory' AND granted AND database=(SELECT oid FROM pg_database WHERE datname=current_database())",
      );
      expect(probe, hasLength(1));
      await expectLater(const InstallationOpener().call(config), throwsA(isA<StorageConnectionException>()));
    }

    for (var stage = 0; stage < 2; stage++) {
      await barrier(stage);
      expect(bound, isFalse);
      expect(app.posts, isEmpty);
      releases[stage].complete();
    }
    final owner = await serving;
    final pid = (await owner.query('SELECT pg_backend_pid() AS pid')).single['pid'];
    final delivery = _DroppedReply(
      sessions: app.runtime.sessionService,
      awaitLoss: () async {
        expect(
          await observer.query("SELECT id FROM schedule_fires WHERE state='claimed' AND phase='delivery'"),
          hasLength(1),
        );
        await observer.query('SELECT pg_terminate_backend(?) AS killed', [pid]);
        await reached[2].future.timeout(const Duration(seconds: 10));
      },
    );
    final scheduler = ScheduleService(
      writer: writer,
      turns: app.runtime.server!.turns,
      sessions: app.runtime.sessionService,
      jobs: [prompt],
      delivery: delivery,
      runRecords: PromptJobRunRepository(owner),
      fires: ScheduleFires(owner),
    )..start();
    addTearDown(scheduler.stop);
    final dispatch = scheduler.executeJobForTesting(prompt);
    await app.claude.replyNext('bound result');
    await dispatch;
    expect(delivery.calls, hasLength(1));
    expect(app.claude.requests, hasLength(1));
    final prior = await observer.query("SELECT * FROM schedule_fires WHERE job_id='lost-notice'");
    final fire = prior.single;
    expect(fire['phase'], 'delivery');
    expect(fire['state'], 'claimed');
    final attempt = fire['execution_receipt'];
    expect(attempt, isNotNull);
    expect(
      await observer.query("SELECT id FROM prompt_job_runs WHERE id=? AND status='completed'", [fire['id']]),
      hasLength(1),
    );
    expect(
      await observer.query('SELECT id FROM usage_events WHERE id=? AND reading IS NOT NULL', [attempt]),
      hasLength(1),
    );

    for (var stage = 2; stage < 4; stage++) {
      await barrier(stage);
      expect(
        (await observer.query('SELECT state FROM schedule_fires')).single['state'],
        stage == 2 ? 'claimed' : 'uncertain',
      );
      final health = jsonDecode(await (await app.call('GET', '/health', token: '')).readAsString()) as Map;
      expect((health['storage'] as Map)['ready'], isFalse);
      expect((await app.call('POST', '/api/sessions')).statusCode, 503);
      await app.runtime.scheduleService!.executeJobForTesting(prompt);
      await scheduler.executeJobForTesting(prompt);
      expect(delivery.calls, hasLength(1));
      expect(app.claude.requests, hasLength(1));
      releases[stage].complete();
    }
    await awaitTeamState(() async => writer.isReady ? true : null, 'owner readmission');
    expect((await app.call('POST', '/api/sessions')).statusCode, 201);
    await scheduler.executeJobForTesting(prompt);
    expect(delivery.calls, hasLength(1));
    expect(app.claude.requests, hasLength(1));
    expect(await observer.query("SELECT * FROM schedule_fires WHERE job_id='lost-notice'"), [
      {...fire, 'state': 'uncertain', 'revision': (fire['revision'] as int) + 1},
    ]);
    expect(await observer.query('SELECT id FROM usage_events WHERE id=?', [attempt]), hasLength(1));
    expect(await observer.query('SELECT * FROM prompt_job_runs'), hasLength(1));
    expect(pass, 2);
    await app.close();
    final audit = File(GuardAuditLogger(dataDir: fixture.root.path).auditFilePath);
    expect(
      [
        for (final line in await audit.readAsLines())
          if (jsonDecode(line) case {'guard': 'DatabaseEgress', 'decision': final String decision}) decision,
      ],
      ['open', 'close'],
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('second serving build refuses before the gate while headless composition remains concurrent', () async {
    final fixture = await _installed();
    final owner = await _buildPostgresRuntime(fixture.root, fixture.dsn);
    addTearDown(owner.shutdown);

    final contenderDir = await _temporaryDirectory('postgres_interlock_contender_');
    final records = <LogRecord>[];
    final subscription = Logger.root.onRecord.listen(records.add);
    try {
      // The contender's data directory has no marker, so an ownership refusal shows the gate was never reached.
      await expectLater(
        _buildPostgresRuntime(contenderDir, fixture.dsn, exitFn: (code) => throw _RuntimeExit(code)),
        throwsA(isA<_RuntimeExit>().having((error) => error.code, 'code', 1)),
      );
    } finally {
      await subscription.cancel();
    }
    final observable = records.map((record) => '${record.message}\n${record.error ?? ''}').join('\n');
    expect(observable, contains('Another DartClaw serving instance owns this PostgreSQL database'));
    expect(observable, contains('Stop the other instance or use a separate database'));
    expect(observable, isNot(contains(Uri.parse(fixture.dsn).userInfo)));

    final headlessDir = await _temporaryDirectory('postgres_interlock_headless_');
    final headless = await _buildPostgresRuntime(headlessDir, fixture.dsn, headless: true);
    addTearDown(headless.shutdown);
    expect(headless.server, isNull);
    final task = await headless.taskService.create(
      id: 'headless-concurrent',
      origin: const RunOrigin(surface: 'api'),
      title: 'Concurrent one-shot',
      description: 'Headless composition remains outside the serving interlock.',
    );
    expect((await headless.taskService.get(task.id))?.title, task.title);
    expect(await owner.taskService.get(task.id), isNull);
    expect(File(_postgresConfig(headlessDir, fixture.dsn).standaloneExecutionPath).existsSync(), isTrue);

    final ownerTask = await owner.taskService.create(
      id: 'owner-still-serving',
      origin: const RunOrigin(surface: 'api'),
      title: 'Owner remains active',
      description: 'The refused attach did not disturb the owner.',
    );
    expect((await owner.taskService.get(ownerTask.id))?.title, ownerTask.title);
  });

  test('shutdown keeps ownership until the writer closes and permits immediate reacquisition', () async {
    final fixture = await _installed();
    final observer = await fixture.observe();
    final backend = await fixture.open();
    final owner = await _buildPostgresRuntime(fixture.root, fixture.dsn, backend: backend);

    final transactionEntered = Completer<void>();
    final releaseTransaction = Completer<void>();
    final transaction = backend.transaction((_) async {
      transactionEntered.complete();
      await releaseTransaction.future;
    });
    await transactionEntered.future;

    var shutdownComplete = false;
    final shutdown = owner.shutdown().then((_) => shutdownComplete = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(shutdownComplete, isFalse);
    expect(await _lockHolderCount(observer), 1);

    releaseTransaction.complete();
    await transaction;
    await shutdown;
    expect(fixture.fatal.isCompleted, isFalse);
    expect(await _lockHolderCount(observer), 0);
    await expectLater(() => backend.query('SELECT 1'), throwsStateError);

    final successor = await _buildPostgresRuntime(fixture.root, fixture.dsn);
    addTearDown(successor.shutdown);
    expect(await _lockHolderCount(observer), 1);
  });

  test('failed post-storage assembly releases ownership for an immediate serving successor', () async {
    final fixture = await _installed();
    final observer = await fixture.observe();
    final failingHarnesses = HarnessFactory()
      ..register('claude', (_) => FakeAgentHarness())
      ..register('failing-registry-probe', (_) => throw StateError('registry failed after storage'));
    await expectLater(
      _buildPostgresRuntime(fixture.root, fixture.dsn, harnessFactory: failingHarnesses),
      throwsA(isA<StateError>().having((error) => error.message, 'message', 'registry failed after storage')),
    );
    expect(await _lockHolderCount(observer), 0);

    final successor = await _buildPostgresRuntime(fixture.root, fixture.dsn);
    addTearDown(successor.shutdown);
    expect(await _lockHolderCount(observer), 1);
  });
}

Future<TestPostgresInstallation> _installed() async {
  final fixture = await TestPostgresInstallation.create(addTearDown);
  await (await fixture.open(initialize: true)).close();
  return fixture;
}

Future<Directory> _temporaryDirectory(String prefix) async {
  final directory = await Directory.systemTemp.createTemp(prefix);
  addTearDown(() => directory.delete(recursive: true));
  return directory;
}

Future<DartclawRuntime> _buildPostgresRuntime(
  Directory dataDir,
  String dsn, {
  PostgresBackend? backend,
  bool headless = false,
  ExitFn exitFn = _unexpectedExit,
  HarnessFactory? harnessFactory,
}) async {
  final config = _postgresConfig(dataDir, dsn);
  await seedCanonicalMemory(config.workspaceDir);
  final configFile = File(p.join(dataDir.path, 'dartclaw.yaml'))..writeAsStringSync('# live interlock fixture\n');
  return DartclawRuntime.build(
    config,
    dataDir: dataDir.path,
    port: 0,
    harnessFactory: harnessFactory ?? (HarnessFactory()..register('claude', (_) => FakeAgentHarness())),
    taskBackendFactory: backend == null ? null : (_) async => backend,
    stderrLine: (_) {},
    exitFn: exitFn,
    resolvedConfigPath: configFile.path,
    messageRedactor: MessageRedactor(),
    resolvedAssets: const ResolvedAssets.embedded(),
    headless: headless,
    providerAuthPreflight: FakeProviderAuthPreflight(),
  );
}

DartclawConfig _postgresConfig(Directory dataDir, String dsn) => DartclawConfig(
  agent: const AgentConfig(provider: 'claude'),
  credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
  providers: ProvidersConfig(entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)}),
  gateway: const GatewayConfig(authMode: 'none'),
  database: DatabaseConfig(url: dsn, poolSize: 3),
  server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
);

Future<int> _lockHolderCount(PostgresBackend observer) async {
  final rows = await observer.query('''
    SELECT COUNT(*)::integer AS holders
    FROM pg_locks
    WHERE locktype = 'advisory' AND granted
      AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
  ''');
  return rows.single['holders']! as int;
}

Never _unexpectedExit(int code) => throw StateError('Unexpected exit($code) during PostgreSQL interlock test');

final class _RuntimeExit implements Exception {
  const new(this.code);

  final int code;
}
