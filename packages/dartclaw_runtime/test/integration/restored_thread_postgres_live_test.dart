@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../mcp/mcp_test_support.dart';
import 'team_conversations_fixture.dart';

void main() {
  test('recovery validates the installation on the replacement owner', () async {
    for (final mismatch in [false, true]) {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      await (await fixture.open(initialize: true)).close();
      final observer = await fixture.observe();
      final validated = Completer<int>();
      final resume = Completer<void>();
      final marker = PostgresInstallation(fixture.root).marker;
      final original = await marker.readAsString();
      var opens = 0;
      final owner = await PostgresBackend.open(
        dsn: fixture.dsn,
        poolSize: 1,
        writer: PostgresInterlock(
          reconcile: (backend) async {
            if (++opens == 1) return;
            final proof = await backend.query('SELECT pg_backend_pid() AS pid, installation_id FROM dartclaw_schema');
            expect(proof.single['installation_id'], original);
            validated.complete(proof.single['pid']! as int);
            await resume.future;
          },
        ),
        onFatalLoss: fixture.fatal.complete,
        installation: PostgresInstallation(fixture.root),
      );
      addTearDown(owner.close);
      final oldPid = (await owner.query('SELECT pg_backend_pid() AS pid')).single['pid'];
      if (mismatch) await secureWriteFile(marker, 'invalid');
      await observer.query('SELECT pg_terminate_backend(?) AS terminated', [oldPid]);
      if (mismatch) {
        await expectLater(fixture.fatal.future, completion(isA<SchemaIncompatibleException>()));
        expect(validated.isCompleted, isFalse);
        expect(await marker.readAsString(), 'invalid');
        await expectLater(owner.query('SELECT 1'), throwsA(isA<StorageConnectionException>()));
      } else {
        try {
          final newPid = await validated.future.timeout(const Duration(seconds: 10));
          expect(newPid, isNot(oldPid));
          expect(
            await observer.query("""
            SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND granted
              AND database=(SELECT oid FROM pg_database WHERE datname=current_database())
          """),
            [
              {'pid': newPid},
            ],
          );
          await expectLater(owner.query('SELECT 1'), throwsA(isA<StorageConnectionException>()));
          resume.complete();
          await _waitUntilReopened(owner, newPid);
        } finally {
          if (!resume.isCompleted) resume.complete();
        }
      }
      await owner.close();
      final before = await observer.query('SELECT * FROM dartclaw_schema');
      expect(await observer.query('SELECT * FROM dartclaw_schema'), before);
    }
  });

  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);
  test('opens only the matching isolated installation', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final root = fixture.root;
    final installation = PostgresInstallation(root);
    final empty = await fixture.database('empty');
    final backend = await fixture.open(initialize: true);
    expect(await installation.marker.exists(), isTrue);
    if (!Platform.isWindows) expect((await installation.marker.stat()).mode & 0x1ff, 0x180);
    final original = await installation.marker.readAsString();
    expect(p.isWithin(p.join(root.path, 'sessions'), installation.marker.path), isFalse);
    await backend.close();
    final validating = Completer<void>();
    final resume = Completer<void>();
    final reopened = await fixture.open(
      writer: PostgresInterlock(
        schemaGate: (_) async {
          validating.complete();
          await resume.future;
        },
      ),
    );
    await expectLater(fixture.open(writer: reopened.writer), throwsStateError);
    final observer = await fixture.observe();
    final pid = (await reopened.query('SELECT pg_backend_pid() AS pid')).single['pid'];
    await observer.query('SELECT pg_terminate_backend($pid)');
    await validating.future.timeout(const Duration(seconds: 10));
    await installation.marker.writeAsString('wrong');
    final refused = expectLater(fixture.fatal.future, completion(isA<SchemaIncompatibleException>()));
    resume.complete();
    await refused;
    await expectLater(reopened.query('SELECT 1'), throwsA(isA<StorageConnectionException>()));
    await reopened.close();
    final before = await observer.query('SELECT * FROM dartclaw_schema');
    expect(before.single['epoch'], SchemaIdentity.currentEpoch);
    expect(before.single['installation_id'], original);
    final refusal = throwsA(
      isA<SchemaIncompatibleException>()
          .having((e) => e.message, 'expected installation epoch', contains('expected epoch 2'))
          .having((e) => e.action, 'guidance', contains('restore matching')),
    );
    await expectLater(fixture.open(), refusal);
    expect(await installation.marker.readAsString(), 'wrong');
    await installation.marker.writeAsBytes([0xff]);
    await expectLater(fixture.open(), refusal);
    expect(await installation.marker.readAsBytes(), [0xff]);
    await installation.marker.delete();
    await expectLater(fixture.open(), refusal);
    expect(await installation.marker.exists(), isFalse);
    expect(await observer.query('SELECT * FROM dartclaw_schema'), before);
    await secureWriteFile(installation.marker, original);
    await expectLater(fixture.open(dsn: empty), refusal);
    expect(await installation.marker.readAsString(), original);
    final untouched = await fixture.observe(dsn: empty);
    expect(await untouched.query("SELECT tablename FROM pg_tables WHERE schemaname = 'public'"), isEmpty);
    expect(await observer.query('SELECT * FROM dartclaw_schema'), before);
  });
  test('settles and finds one authorized thread exchange', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.serve(initialize: true);
    final observer = await fixture.observe();
    final source = await _admit(app, observer);
    final delivered = Completer<void>();
    final release = Completer<void>();
    app.beforeDelivery = (post) async {
      if (!post.text.contains(_answer)) return;
      delivered.complete();
      await release.future;
    };
    try {
      await app.claude.replyNext(_answer);
      await delivered.future.timeout(const Duration(seconds: 10));
      final rows = await _snapshot(observer);
      expect(rows, hasLength(2));
      expect(rows.last, containsPair('answer_id', rows.last['id']));
      expect(rows.last['request_id'], rows.first['id']);
      expect(rows.last['completion_position'], 1);
      expect(rows.last['cursor'], 2);
      expect(rows.last['content'], _answer);
      expect(await _hits(observer), [rows.last['id']]);
      await _authorized(app, source, rows);
    } finally {
      release.complete();
    }
    final post = await app.postMatching(0, (post) => post.text.contains(_answer));
    expect((post.recipient, post.thread), (team, firstThread));
    expect(app.claude.requests, hasLength(1));
    expect(await _durableFiles(app), isEmpty);
  });

  test('rolls back settlement when lexical indexing fails', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.serve(initialize: true);
    final observer = await fixture.observe();
    final source = await _admit(app, observer);
    await app.db.execute("ALTER TABLE conversation_chunks ADD CONSTRAINT reject_answer CHECK (text <> '$_answer')");
    final pending = (await _snapshot(observer)).single;
    final outcome = app.runtime.server!.turns.waitForOutcome(source.id, pending['turn_id']! as String);
    await app.claude.replyNext(_answer);
    expect((await outcome).status, TurnStatus.failed);
    expect(await _snapshot(observer), [pending]);
    expect(await _hits(observer), isEmpty);
    expect(app.posts.where((post) => post.text.contains(_answer)), isEmpty);
    expect(app.claude.requests, hasLength(1));
  });

  test('reopens only the admitting thread on the restored installation', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.serve(initialize: true);
    final source = await _admit(app, app.db);
    await app.reply(_answer);
    final scope = await app.runtime.sessionService.getConversationState(source.id);
    final sibling = await app.runtime.sessionService.getOrCreateByKey(
      source.channelKey!.replaceFirst(firstThread, secondThread),
      type: source.type,
      provider: source.provider,
      securityProfile: source.securityProfile,
      executionMode: source.executionMode,
      workspace: source.workspace,
    );
    final snapshot = await _snapshot(app.db);
    expect(snapshot, hasLength(2));
    Future<void> check(TeamServe instance) async {
      final current = await instance.session(firstThread);
      expect(current.id, source.id);
      expect((await instance.runtime.sessionService.getConversationState(current.id)).lifetime, scope.lifetime);
      expect(await _snapshot(instance.db), snapshot);
      expect(await _hits(instance.db), [snapshot.last['id']]);
      await _authorized(instance, current, snapshot);
      final other = await instance.session(secondThread);
      expect(other.id, sibling.id);
      final actor = await instance.caller(other, alexOne);
      for (final args in [
        {'query': 'jettyquartz'},
        {'message_id': snapshot.last['id']},
      ]) {
        final response = resultText(toolResult(await callTool(actor, 'conversation_lookup', arguments: args)));
        final result = jsonDecode(response) as Map<String, dynamic>;
        expect(result['status'], args.containsKey('query') ? 'ok' : 'unavailable');
        expect(result['sources'], isEmpty);
      }
    }

    await check(app);
    expect(app.claude.requests, hasLength(1));
    await app.close();
    final restart = await fixture.serve();
    await check(restart);
    expect(restart.claude.requests, isEmpty);
    expect(restart.posts.where((post) => post.text.contains(_answer)), isEmpty);
    await restart.close();
    final copy = await fixture.database('replacement', source: fixture.dsn);
    final fresh = await fixture.root.createTemp('replacement-');
    await secureWriteFile(
      PostgresInstallation(fresh).marker,
      await PostgresInstallation(fixture.root).marker.readAsString(),
    );
    expect(await fresh.list().length, 1);
    final restored = await fixture.serve(dsn: copy, dataDir: fresh);
    await check(restored);
    expect(restored.claude.requests, isEmpty);
    expect(restored.posts.where((post) => post.text.contains(_answer)), isEmpty);
    expect(await _durableFiles(restored), isEmpty);
  });
}

const _request = 'Where is the emergency rendezvous?';
const _answer = 'The rendezvous is at jettyquartz tonight.';

Future<Session> _admit(TeamServe app, DatabaseBackend observer) async {
  final native = await app.message(_request);
  await app.claude.waitForNextRequest();
  final source = await app.session(firstThread);
  final row = (await _snapshot(observer)).single;
  expect(row['session_id'], source.id);
  expect(row['request_id'], row['id']);
  expect(row['lifetime'], 0);
  expect(row['role'], 'user');
  expect(row['cursor'], 1);
  expect(row['content'], _request);
  expect(row['metadata'], allOf(contains(alexOne), contains(native)));
  expect(row['revision_id'], isNotEmpty);
  expect(row['submission_id'], isNotEmpty);
  expect(row['turn_id'], isNotEmpty);
  expect(row['answer_id'], isNull);
  expect(row['completion_position'], isNull);
  return source;
}

Future<List<Map<String, Object?>>> _snapshot(DatabaseBackend observer) => observer.query('''
  SELECT s.route_key, m.*, a.turn_id, a.request_id, a.revision_id, a.submission_id,
         a.intent, a.answer_id, a.completion_position
  FROM sessions s JOIN messages m ON m.session_id = s.id
  LEFT JOIN conversation_attempts a ON a.session_id = s.id AND a.lifetime = m.lifetime
    AND (a.request_id = m.id OR a.answer_id = m.id)
  ORDER BY m.cursor
''');

Future<List<String>> _hits(DatabaseBackend observer) async {
  final rows = await observer.query(
    "SELECT message_id FROM conversation_chunks WHERE content_tsv @@ plainto_tsquery('english', 'jettyquartz')",
  );
  return [for (final row in rows) (row['message_id']! as String).split('/').last];
}

Future<void> _authorized(TeamServe app, Session source, List<Map<String, Object?>> snapshot) async {
  final actor = await app.caller(source, alexOne);
  final originals = await app.runtime.messageService.getMessages(source.id);
  expect(originals.map((row) => row.id), snapshot.map((row) => row['id']));
  expect(originals.map((row) => row.cursor), [1, 2]);
  expect(originals.map((row) => row.role), ['user', 'assistant']);
  expect(originals.map((row) => row.createdAt.toIso8601String()), snapshot.map((row) => row['created_at']));
  final found = resultText(
    toolResult(await callTool(actor, 'conversation_lookup', arguments: {'query': 'jettyquartz'})),
  );
  expect((jsonDecode(found) as Map)['status'], 'ok');
  expect(found, contains(originals.last.id));
  for (final message in originals) {
    final result = resultText(
      toolResult(await callTool(actor, 'conversation_lookup', arguments: {'message_id': message.id})),
    );
    final opened = jsonDecode(result) as Map<String, dynamic>;
    expect(opened['status'], 'ok');
    final original = (opened['sources'] as List).single as Map;
    expect(original['message_id'], message.id);
    expect(original['session_id'], source.id);
    expect(original['text'], message.content);
    expect(original['role'], message.role);
    expect(original['sender_id'], message.role == 'user' ? alexOne : null);
    expect(original['created_at'], message.createdAt.toUtc().toIso8601String());
  }
}

Future<List<String>> _durableFiles(TeamServe app) async {
  final sessions = Directory(p.join(app.directory.path, 'sessions'));
  if (!sessions.existsSync()) return [];
  return sessions
      .list(recursive: true)
      .where(
        (file) =>
            file is File && ['meta.json', 'messages.ndjson', '.session_keys.json'].contains(p.basename(file.path)) ||
            file is File && p.split(file.path).contains('conversation'),
      )
      .map((file) => file.path)
      .toList();
}

extension on TestPostgresInstallation {
  Future<TeamServe> serve({String? dsn, Directory? dataDir, bool initialize = false}) async {
    final backend = await open(dsn: dsn, dataDir: dataDir, initialize: initialize);
    final app = TeamServe(dataDir ?? root);
    addTearDown(app.close);
    await app.restart(dreaming: false, backend: backend);
    return app;
  }
}

Future<void> _waitUntilReopened(PostgresBackend owner, int pid) async {
  final limit = Stopwatch()..start();
  while (true) {
    try {
      expect(await owner.query('SELECT pg_backend_pid() AS pid'), [
        {'pid': pid},
      ]);
      return;
    } on StorageConnectionException {
      if (limit.elapsed > const Duration(seconds: 10)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
}
