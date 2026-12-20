@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show initEmbeddedTemplates, resetTemplates;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeChannel, FakeThreadedNotifications;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/failing_database_backend.dart';
import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import '../mcp/mcp_test_support.dart';
import 'team_conversations_fixture.dart';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('upgrades a populated released installation after an interruption', () async {
    final fixture = await _releasedFixture();
    Map<String, Object?>? clean;
    for (final (label, failAt, afterStatements) in [
      ('uninterrupted', null, null),
      ('after commit', null, null),
      ('first addition', 1, null),
      ('second addition', 2, null),
      ('schema revalidation', 1000, 2),
    ]) {
      await withPostgresBackend((backend, namespace) async {
        final directory = await Directory.systemTemp.createTemp('team-upgrade-');
        try {
          await _restoreRelease(fixture, backend, directory);
          final oldCatalog = await _catalog(backend);
          expect(oldCatalog, fixture['catalog'], reason: 'restore the catalog emitted by the tagged 0.30 build');
          final approved = (fixture['rows'] as Map)['kg_facts'];
          if (failAt != null) {
            final interrupted = FailingDatabaseBackend(
              backend,
              failAt: failAt,
              failQueryAfterExecutes: afterStatements,
            );
            await expectLater(
              PostgresSchemaGate.prepare(interrupted, databaseIdentity: backend.databaseIdentity),
              throwsA(isA<StateError>().having((error) => error.message, 'error', contains('injected'))),
              reason: label,
            );
            expect(await _catalog(backend), oldCatalog);
            expect(await backend.query('SELECT id, value FROM kg_facts'), [
              {'id': approved.single['id'], 'value': approved.single['value']},
            ]);
          }
          if (label == 'after commit') {
            await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
            await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: backend.databaseIdentity);
          }
          // The next startup acquires its own backend. The old filesystem stays in place.
          final app = await TeamServe.start(namespace, dataDir: directory, dreaming: false);
          try {
            await PostgresSchemaGate.validateCurrent(app.db, databaseIdentity: backend.databaseIdentity);
            final snapshot = await _verifyUpgrade(app, fixture);
            if (clean == null) {
              clean = snapshot;
            } else {
              expect(snapshot, clean, reason: label);
            }
          } finally {
            await app.close();
          }
        } finally {
          await directory.delete(recursive: true);
        }
      });
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('starts and reopens a fresh PostgreSQL installation with Dreaming off', () async {
    await withPostgresBackend((backend, namespace) async {
      final app = await TeamServe.start(namespace, dreaming: null);
      try {
        expect((await app.call('POST', '/api/scheduling/jobs/dreaming/run')).statusCode, 404);
        expect(await app.runs.list(), isEmpty);
        final id = await app.newSoloSession();
        await app.webExchange(id, 'Fresh PostgreSQL question.', 'Fresh PostgreSQL answer.');
        await app.restart(dreaming: null);
        expect((await app.call('POST', '/api/scheduling/jobs/dreaming/run')).statusCode, 404);
        await app.webExchange(id, 'Reopened PostgreSQL question.', 'Reopened PostgreSQL answer.');
        final messages = await app.runtime.messageService.getMessages(id);
        expect(messages.map((message) => message.content), [
          'Fresh PostgreSQL question.',
          'Fresh PostgreSQL answer.',
          'Reopened PostgreSQL question.',
          'Reopened PostgreSQL answer.',
        ]);
        await PostgresSchemaGate.validateCurrent(app.db, databaseIdentity: backend.databaseIdentity);
      } finally {
        await app.close();
      }
    });
  });
}

Future<Map<String, dynamic>> _releasedFixture() async {
  final lib = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
  final file = File(p.join(p.dirname(lib!.toFilePath()), '../test/fixtures/upgrade/v0.30.0.json'));
  return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
}

Future<List<Map<String, Object?>>> _catalog(DatabaseBackend backend) => backend.query('''
  SELECT table_name, string_agg(column_name::text, ',' ORDER BY column_name) AS columns
  FROM information_schema.columns WHERE table_schema = current_schema()
  GROUP BY table_name ORDER BY table_name
''');

Future<void> _restoreRelease(Map<String, dynamic> fixture, PostgresBackend backend, Directory directory) async {
  for (final entry in (fixture['files'] as Map<String, dynamic>).entries) {
    final file = File(p.join(directory.path, entry.key));
    await file.parent.create(recursive: true);
    await file.writeAsString(entry.value as String);
  }
  await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
  await backend.execute('ALTER TABLE kg_facts DROP COLUMN publication_witness');
  await backend.execute('ALTER TABLE prompt_job_runs DROP COLUMN details');
  final rows = fixture['rows'] as Map<String, dynamic>;
  for (final table in ['agent_executions', 'tasks', 'kg_facts', 'prompt_job_runs']) {
    for (final row in rows[table] as List) {
      await backend.execute('INSERT INTO $table SELECT * FROM json_populate_record(NULL::$table, ?::json)', [
        jsonEncode(row),
      ]);
    }
  }
}

Future<Map<String, Object?>> _verifyUpgrade(TeamServe app, Map<String, dynamic> fixture) async {
  final sessionId = fixture['legacySession'] as String;
  final archiveId = fixture['archive'] as String;
  final forkId = fixture['fork'] as String;
  final taskId = fixture['work'] as String;
  final old = (await app.runtime.sessionService.getSession(sessionId))!;
  expect(old.channelKey, SessionKey.groupShared(agentId: 'main', channelType: 'googlechat', groupId: 'spaces/LEGACY'));
  final legacyOriginals = await app.runtime.messageService.getMessages(sessionId);
  expect(legacyOriginals.first.id, fixture['legacyMessage']);
  expect(legacyOriginals.map((message) => message.content), [
    'RELEASED-SPACE: This old decision has no thread.',
    'Old space answer.',
  ]);
  final archive = (await app.runtime.sessionService.getSession(archiveId))!;
  expect(archive.type, SessionType.archive);
  final archived = await app.runtime.messageService.getMessages(archive.id);
  expect(archived.map((message) => message.id), fixture['archiveMessages']);
  final fork = await app.runtime.messageService.getMessages(forkId);
  expect(fork.map((message) => message.content), archived.map((message) => message.content));
  expect(fork.map((message) => message.id), fixture['archiveMessages']);
  final link = (await app.runtime.sessionService.getConversationState(forkId)).branches.single;
  expect((link.sourceSessionId, link.destinationSessionId), (archiveId, forkId));
  final target = await app.call(
    'GET',
    '/api/conversation-search/target?session_id=$sessionId&message_id=${fixture['legacyMessage']}',
  );
  expect(target.statusCode, 200);
  expect(await target.readAsString(), contains('RELEASED-SPACE'));
  final task = (await app.runtime.taskService.get(taskId))!;
  expect(task.origin, RunOrigin.unknown);
  final start = await app.call('POST', '/api/tasks/$taskId/start');
  expect(start.statusCode, inInclusiveRange(400, 499));
  expect(await start.readAsString(), contains('origin'));
  expect((await app.runtime.taskService.get(taskId))?.status, TaskStatus.draft);
  expect(app.claude.requests, isEmpty);
  final binding = app.channels.threadBindingStore!.lookupByThread('googlechat', 'spaces/LEGACY/threads/ONE')!;
  expect(binding.targetId, task.id);

  final approved = resultText(await app.rpc('memory_search', {'query': 'Keep the original meeting decision'}));
  expect(approved, allOf(contains('RELEASED-APPROVED'), contains('00000000-0000-4000-8000-000000000001')));
  final raw = resultText(await app.rpc('memory_search', {'query': 'RELEASED-AMBIGUOUS'}));
  expect(raw, isNot(contains('A raw observation')));
  final onDisk = File(p.join(app.directory.path, 'workspace/memory/2026-12-16.md'));
  expect(await onDisk.readAsString(), contains('RELEASED-AMBIGUOUS'));

  final threaded = FakeThreadedNotifications(threadMetadataKey: threadIdMetadataKey);
  final channel = FakeChannel(type: ChannelType.googlechat, ownsAllJids: true, threadedNotifications: threaded);
  final manager = app.runtime.channelManager!;
  manager.registerChannel(channel);
  for (final name in ['ONE', 'TWO']) {
    final thread = 'spaces/LEGACY/threads/$name';
    final input = 'New question in $name.';
    manager.handleInboundMessage(
      ChannelMessage(
        channelType: ChannelType.googlechat,
        senderJid: 'users/1',
        groupJid: 'spaces/LEGACY',
        text: input,
        metadata: {'spaceName': 'spaces/LEGACY', threadIdMetadataKey: thread},
      ),
    );
    final before = channel.sentMessages.length;
    final frame = await app.claude.replyNext('New answer in $name.');
    expect(frame.text, contains(input));
    expect(frame.text, isNot(anyOf(contains('RELEASED-SPACE'), contains('Old space answer.'))));
    final delivery = await awaitTeamState(
      () async => channel.sentMessages.length > before ? channel.sentMessages[before] : null,
      'Google Chat reply in $thread',
    );
    expect(delivery.$1, 'spaces/LEGACY');
    expect(delivery.$2.metadata[threadIdMetadataKey], thread);
  }
  final job = (await PromptJobRunRepository(app.db).getById('legacy-job-run'))!;
  expect(job.status, PromptJobRunStatus.completed);
  expect((job.inputTokens, job.outputTokens), (17, 3));
  expect(job.details, isNull);
  final fact = (await app.graph.query(entity: 'Öresund')).single;
  expect(fact.id, fixture['fact']);
  expect(fact.domains.values, ['eng']);
  expect(fact.source, 'Confirmed in the originating thread');
  expect(fact.value, 'RELEASED-PUBLISHED: Confirmed launch.');
  return {
    'legacy': legacyOriginals.map((message) => message.id).toList(),
    'fork': fork.map((message) => message.id).toList(),
    'fact': fact.toJson(),
    'task': task.id,
    'binding': binding.toJson(),
  };
}
