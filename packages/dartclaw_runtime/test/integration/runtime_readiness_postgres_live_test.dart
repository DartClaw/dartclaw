@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show PostgresWireCut, PostgresCut, TestPostgresInstallation;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'team_conversations_fixture.dart';

const _deadline = Duration(seconds: 10);

// ADR-074 requires one writer through admission, external dispatch and settlement.
void main() {
  test('shutdown fences a queued inbox restore after a committed message', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final writer = PostgresInterlock();
    final owner = await fixture.open(initialize: true, writer: writer);
    final app = await _serve(fixture, owner);
    final observer = await fixture.observe();
    final id = await app.newSoloSession();
    final sessions = app.runtime.sessionService;
    final messages = app.runtime.messageService;
    final message = await messages.insertMessageWithIdentity(
      sessionId: id,
      messageId: '23b63a07-fcdd-4bfc-bacc-d291fd4baa27',
      role: 'user',
      content: 'committed before shutdown',
      createdAt: DateTime.now(),
      notifyObserver: false,
    );
    await sessions.updateInboxMetadata(
      id: id,
      expectedConversationRevision: (await sessions.getConversationState(id)).revision,
      settledAt: DateTime.now(),
    );

    writer.admit(() => messages.publishMessage(message));
    await app.close();

    expect(await observer.query('SELECT id FROM messages WHERE id=?', [message.id]), hasLength(1));
    final stored = await PostgresConversations(observer, language: 'simple').session(id);
    expect(stored!.settledAt, isNotNull);
  });

  test('keeps admission closed through writer shutdown', () async {
    for (final recovering in [false, true]) {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final observer = await fixture.observe();
      final entered = Completer<void>();
      final unblock = Completer<void>();
      addTearDown(() {
        if (!unblock.isCompleted) unblock.complete();
      });
      var validations = 0;
      final writer = PostgresInterlock(
        drainTimeout: const Duration(milliseconds: 500),
        reconcile: (candidate) async {
          if (++validations == 1) return;
          entered.complete();
          await unblock.future;
        },
      );
      final backend = await fixture.open(initialize: true, writer: writer);
      final app = await _serve(fixture, backend);
      final pid = await _pid(backend);
      Future<void>? callback;
      if (recovering) {
        await _kill(observer, pid);
      } else {
        await app.message('pending call');
        await app.claude.waitForNextRequest();
        await app.message('pending queued call');
        app.runtime.channelManager!.queue.flushDebounce();
        callback = expectLater(
          backend.transaction((tx) async {
            await tx.execute("INSERT INTO sessions(id,metadata) VALUES ('late','{}')");
            entered.complete();
            await unblock.future;
          }),
          throwsA(isA<StorageException>()),
        );
      }
      await entered.future.timeout(_deadline);
      final closing = app.close();
      expect(writer.isReady, isFalse);
      expect(() => writer.admit(() => 0), throwsA(isA<StorageConnectionException>()));
      if (!recovering) {
        await expectLater(fixture.open(), throwsA(isA<StorageConnectionException>()));
        expect(app.claude.requests, hasLength(1));
      }
      await closing.timeout(_deadline);
      final successor = await fixture.open();
      unblock.complete();
      await callback;
      expect((await successor.query("SELECT id FROM sessions WHERE id='late'")), isEmpty);
      expect((await observer.query("SELECT id FROM messages WHERE content='retired reply'")), isEmpty);
      expect(writer.isReady, isFalse);
      expect(validations, recovering ? 2 : 1);
      expect(app.posts.where((p) => p.text.contains('retired reply')), isEmpty);
      expect(app.claude.requests, hasLength(recovering ? 0 : 1));
    }
  });

  test('exits with an error on terminal ownership recovery', () async {
    final runtime = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
    final workspace = Directory.fromUri(runtime!.resolve('../../../'));
    final directory = await Directory.systemTemp.createTemp('ownership-probe-');
    addTearDown(() => directory.delete(recursive: true));
    final kernel = directory.uri.resolve('ownership.dill').toFilePath();
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      'apps/dartclaw_cli/test/commands/ownership_loss_child.dart',
      '-o',
      kernel,
    ], workingDirectory: workspace.path);
    expect(compiled.exitCode, 0, reason: '${compiled.stdout}\n${compiled.stderr}');
    for (final mode in ['competition', 'identity', 'retry', 'paused']) {
      printOnFailure(mode);
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final observer = await fixture.observe();
      await (await fixture.open(initialize: true)).close();
      final proxy = await PostgresWireCut.listen(PostgresCut.commitReply);
      addTearDown(proxy.close);
      final child = await Process.start(
        Platform.resolvedExecutable,
        [kernel, mode],
        workingDirectory: workspace.path,
        environment: {
          'DARTCLAW_HOME': fixture.root.path,
          'HOME': fixture.root.path,
          'DARTCLAW_DATABASE_URL': Uri.parse(fixture.dsn).replace(port: proxy.port).toString(),
        },
      );
      addTearDown(() {
        child.kill();
      });
      final logs = child.stderr.transform(utf8.decoder).join();
      final reports = child.stdout.transform(utf8.decoder).transform(const LineSplitter()).asBroadcastStream();
      late final String ready;
      try {
        ready = await reports.firstWhere((line) => line.startsWith('ready ')).timeout(const Duration(seconds: 30));
      } on StateError {
        fail(await logs);
      }
      final uri = Uri.parse('http://127.0.0.1:${ready.split(' ').last}/health');
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<bool> health() async {
        final response = await (await client.getUrl(uri)).close();
        return ((jsonDecode(await response.transform(utf8.decoder).join()) as Map)['storage'] as Map)['ready'] as bool;
      }

      expect(await health(), isTrue);
      final waiting = mode == 'paused' ? reports.firstWhere((line) => line == 'reconciling') : null;
      if (mode == 'identity') await PostgresInstallation(fixture.root).marker.writeAsString('invalid marker');
      Future<Object?>? competitor;
      if (mode == 'competition') {
        competitor = observer.query('SELECT pg_advisory_lock(?) AS lock', [PostgresInterlock.defaultKey]);
        final inspector = await fixture.observe();
        await awaitTeamState(
          () async =>
              (await inspector.query("SELECT pid FROM pg_locks WHERE locktype='advisory' AND NOT granted")).firstOrNull,
          'competing holder',
        );
      }
      if (mode == 'retry') {
        await proxy.close();
      } else {
        proxy.disconnect();
      }
      await competitor;
      if (waiting != null) {
        await waiting.timeout(_deadline);
        expect(await health(), isFalse);
        child.stdin.writeln('release');
      }
      final code = await child.exitCode.timeout(const Duration(seconds: 20));
      final report = await logs;
      expect(code, 1, reason: report);
      expect(
        report,
        contains(switch (mode) {
          'competition' => 'Another DartClaw serving instance acquired',
          'identity' => 'installation',
          _ => 'budget',
        }),
      );
      expect('Shutting down...'.allMatches(report), hasLength(1));
      expect(report, contains('Shutdown complete'));
      expect(report, isNot(contains(Uri.parse(fixture.dsn).userInfo.split(':').last)));
      expect(report, isNot(contains('invalid marker')));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('reconciles request and reply cuts before reopening admission', () async {
    for (final cut in [PostgresCut.commitRequest, PostgresCut.commitReply]) {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final observer = await fixture.observe();
      final proxy = await PostgresWireCut.listen(cut);
      addTearDown(proxy.close);
      final settled = Completer<int>();
      final unblock = Completer<void>();
      addTearDown(() {
        if (!unblock.isCompleted) unblock.complete();
      });
      final decisions = <String>[];
      final observations = Logger.root.onRecord
          .where((event) => event.loggerName == 'PostgresConversations')
          .listen((record) => decisions.add(record.message));
      addTearDown(observations.cancel);
      var validations = 0;
      late final PostgresInterlock writer;
      final opener = InstallationOpener(
        writerFactory: (recover) => writer = PostgresInterlock(
          reconcile: (candidate) async {
            expect(writer.isReady, isFalse);
            await recover(candidate);
            await candidate.query("SELECT current_setting('server_version_num') AS version");
            await candidate.query('SELECT turn_id FROM conversation_attempts LIMIT 0');
            expect(await candidate.installation!.marker.exists(), isTrue);
            validations++;
            if (!proxy.intercepted.isCompleted) return;
            final row = (await candidate.query(
              "SELECT answer_id,completion_position FROM conversation_attempts WHERE turn_id='cut'",
            )).single;
            if (cut == PostgresCut.commitReply) {
              expect(row['answer_id'], isNotNull);
              expect(row['completion_position'], 1);
            } else {
              expect(row['answer_id'], isNull);
            }
            if (!settled.isCompleted) {
              settled.complete(await _pid(candidate));
              await unblock.future;
            }
          },
        ),
      );
      final backend = await opener(
        DartclawConfig(
          server: ServerConfig(dataDir: fixture.root.path),
          database: DatabaseConfig(url: Uri.parse(fixture.dsn).replace(port: proxy.port).toString()),
        ),
        initialize: true,
      );
      addTearDown(backend.close);
      expect(validations, 1);
      final app = await _serve(fixture, backend);
      final session = await app.runtime.sessionService.createSession();
      final request = await app.runtime.messageService.insertMessageWithIdentity(
        sessionId: session.id,
        messageId: '053d679e-f21d-42df-abec-f18ec9aeb0d9',
        role: 'user',
        content: 'synthetic request',
        createdAt: DateTime.now(),
        admission: (turnId: 'cut', submissionId: 'synthetic', revisionId: 'revision', intent: 'answer'),
      );
      proxy.armAfter = 'UPDATE conversation_attempts';
      final outcome = expectLater(
        writer.admit(
          () => TurnCompletion.persistSuccess(
            app.runtime.messageService,
            sessionId: session.id,
            requestId: request.id,
            turnId: 'cut',
            answer: 'synthetic answer',
          ),
        ),
        throwsA(isA<StorageUnknownOutcomeException>()),
      );
      await proxy.intercepted.future.timeout(_deadline);
      proxy.disconnect();
      await outcome;
      final candidatePid = await settled.future.timeout(_deadline);
      expect(decisions, [contains(cut == PostgresCut.commitReply ? 'committed' : 'unconfirmed')]);
      await _health(app, false);
      expect(proxy.dispatches, 1);
      final receipt = await observer.query('SELECT answer_id FROM conversation_attempts WHERE request_id = ?', [
        request.id,
      ]);
      expect(receipt.single['answer_id'], cut == PostgresCut.commitRequest ? isNull : isNotNull);
      expect(
        await observer.query("SELECT id FROM messages WHERE content='synthetic answer'"),
        hasLength(cut == PostgresCut.commitRequest ? 0 : 1),
      );
      await _kill(observer, candidatePid);
      unblock.complete();
      await _ready(writer);
      expect(validations, 3);
      expect(app.claude.requests, isEmpty);
      expect((await app.call('POST', '/api/sessions')).statusCode, 201);
      await app.close();
      final marker = PostgresInstallation(fixture.root).marker;
      await marker.writeAsString('wrong installation');
      await expectLater(
        fixture.open(
          writer: PostgresInterlock(
            reconcile: (_) async {
              validations++;
            },
          ),
        ),
        throwsA(isA<StorageException>()),
      );
      expect(validations, 3);
    }
  });

  test('rejects retired runtime work after reopening', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final writer = PostgresInterlock();
    final owner = await fixture.open(initialize: true, writer: writer);
    final observer = await fixture.observe();
    final app = await _serve(fixture, owner);
    final release = Completer<void>();
    final waiting = Completer<void>();
    var calls = 0;
    final job = ScheduledJob(
      id: 'owner-retry',
      scheduleType: ScheduleType.interval,
      intervalMinutes: 1,
      retryAttempts: 1,
      retryDelaySeconds: 0,
      onExecute: () async {
        if (++calls == 1) {
          waiting.complete();
          await release.future;
          throw const HttpException('retry boundary');
        }
        return 'stale effect';
      },
    );
    final scheduler = app.runtime.scheduleService!;
    final retry = scheduler.executeJobForTesting(job);
    final delayed = writer.admit(() async {
      await release.future;
      return owner.execute("INSERT INTO sessions(id,metadata) VALUES ('late','{}')");
    });
    final statement = await owner.prepare("INSERT INTO sessions(id,metadata) VALUES ('stale','{}')");
    addTearDown(statement.close);
    final write = expectLater(delayed, throwsA(isA<StorageConnectionException>()));
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    await waiting.future.timeout(_deadline);
    await app.message('first dispatch');
    await app.claude.waitForNextRequest();
    await app.message('obsolete queue entry');
    app.runtime.channelManager!.queue.flushDebounce();
    final pid = await _pid(owner);
    await _kill(observer, pid);
    await _changedOwner(owner, pid);
    release.complete();
    await retry;
    await write;
    expect(calls, 1);
    await expectLater(statement.execute(), throwsA(isA<StorageConnectionException>()));
    await app.message('fresh chat');
    await app.claude.replyNext('retired reply');
    final fresh = await app.reply('successor reply');
    expect(fresh.text, contains('fresh chat'));
    expect(app.claude.requests, hasLength(2));
    expect(app.posts.where((p) => p.text.contains('retired reply') || p.text.contains('unable to process')), isEmpty);
    expect(await observer.query("SELECT id FROM sessions WHERE id IN ('late','stale')"), isEmpty);
    expect(
      await observer.query("SELECT content FROM messages WHERE content IN ('obsolete queue entry','retired reply')"),
      isEmpty,
    );
    expect(await observer.query("SELECT content FROM messages WHERE content = 'successor reply'"), hasLength(1));
  });

  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);
  test('refuses fresh work while serving diagnostics during ownership recovery', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final validation = Completer<void>();
    final validated = Completer<void>();
    final reconcile = Completer<void>();
    final reconciled = Completer<void>();
    final writer = PostgresInterlock(
      schemaGate: (_) async {
        validation.complete();
        await validated.future;
      },
      reconcile: (candidate) async {
        if (!validation.isCompleted) return;
        reconcile.complete();
        await reconciled.future;
      },
    );
    final owner = await fixture.open(initialize: true, writer: writer);
    final observer = await fixture.observe();
    final app = await _serve(fixture, owner);
    final scheduler = app.runtime.scheduleService!;
    var fires = 0;
    final job = ScheduledJob(
      id: 'due-during-recovery',
      scheduleType: ScheduleType.interval,
      intervalMinutes: 1,
      onExecute: () async {
        fires++;
        return 'ran';
      },
    );
    const event = {
      'type': 'event_callback',
      'event_id': 'repeat-after-recovery',
      'event': {
        'type': 'message',
        'text': 'synthetic ping',
        'user': alexOne,
        'channel': team,
        'ts': '201.0001',
        'channel_type': 'channel',
        'thread_ts': firstThread,
      },
    };
    final entered = Completer<int>();
    final finish = Completer<void>();
    final disposition = expectLater(
      owner.transaction((tx) async {
        await tx.execute("INSERT INTO sessions(id,metadata,last_cursor) VALUES ('old','{}',879)");
        entered.complete(await _pid(tx));
        await finish.future;
      }),
      throwsA(isA<StorageException>()),
    );
    addTearDown(() {
      if (!validated.isCompleted) validated.complete();
      if (!reconciled.isCompleted) reconciled.complete();
      if (!finish.isCompleted) finish.complete();
    });
    final pid = await entered.future;
    await _health(app, true);
    await _kill(observer, pid);
    await validation.future.timeout(_deadline);
    for (final barrier in [validated, reconciled]) {
      await _health(app, false);
      expect((await app.call('POST', '/api/sessions')).statusCode, 503);
      expect(
        (await app.call('POST', '/mcp', body: {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'})).statusCode,
        503,
      );
      expect((await app.slackDelivery(event)).statusCode, 503);
      await scheduler.executeJobForTesting(job);
      expect(fires, 0);
      expect(
        await observer.query('SELECT id FROM sessions WHERE last_cursor=879 OR route_key LIKE ?', ['%$firstThread%']),
        isEmpty,
      );
      expect(app.claude.requests, isEmpty);
      expect(app.posts, isEmpty);
      barrier.complete();
      await reconcile.future.timeout(_deadline);
    }
    await _ready(writer);
    await _health(app, true);
    expect((await app.slackDelivery(event)).statusCode, 200);
    await app.claude.waitForNextRequest();
    await app.reply('recovered');
    await scheduler.executeJobForTesting(job);
    expect(fires, 1);
    expect((await app.call('POST', '/api/sessions')).statusCode, 201);
    expect(await observer.query("SELECT content FROM messages WHERE content='recovered'"), hasLength(1));
    finish.complete();
    await disposition;
    expect(await observer.query('SELECT id FROM sessions WHERE last_cursor=879'), isEmpty);
    await app.close();
  });
}

Future<TeamServe> _serve(TestPostgresInstallation fixture, PostgresBackend owner) async {
  final app = TeamServe(fixture.root);
  addTearDown(app.close);
  await app.restart(dreaming: false, backend: owner);
  return app;
}

Future<void> _health(TeamServe app, bool ready) async {
  final response = await app.call('GET', '/health', token: '').timeout(const Duration(seconds: 2));
  expect(response.statusCode, 200);
  final data = jsonDecode(await response.readAsString()) as Map;
  expect(data['uptime_s'], isA<int>());
  expect(data['storage'], {'ready': ready, if (!ready) 'reason': 'ownership_unverified'});
  expect(data.containsKey('daily_usage'), isFalse);
}

Future<int> _pid(DatabaseBackend backend) async =>
    (await backend.query('SELECT pg_backend_pid() AS pid')).single['pid']! as int;
Future<void> _kill(DatabaseBackend observer, int pid) async {
  expect((await observer.query('SELECT pg_terminate_backend(?) AS terminated', [pid])).single['terminated'], 1);
}

Future<void> _changedOwner(PostgresBackend owner, int pid) async {
  await awaitTeamState(() async {
    try {
      final current = await _pid(owner);
      return current == pid ? null : current;
    } on StorageConnectionException {
      return null;
    }
  }, 'successor of $pid');
}

Future<void> _ready(PostgresInterlock writer) async {
  await awaitTeamState(() async => writer.isReady ? true : null, 'verified writer');
}
