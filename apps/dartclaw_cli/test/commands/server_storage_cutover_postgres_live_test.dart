@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'installation_live_support.dart';
import 'installed_server_fixture.dart';

import 'package:dartclaw_workflow/dartclaw_workflow.dart';

// ADR-073 requires the shipped composition and all offline owners to agree.
void main() {
  setUpAll(InstalledServer.compile);
  test('installed export survives matching restore', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await InstalledServer.create(fixture);
    await app.start();
    final live = await app.createSession();
    const hiddenText = 'unaccepted-entry-secret';
    const raw = 'Bearer SyntheticMarkedSecretContactX9';
    final visible = await app.turn(live, 'visible-one $raw', 'opaque-fixture-content');
    await app.turn(live, 'visible-two', 'approved-file');
    final hidden = await app.turn(live, hiddenText, 'missing-source-fixture');
    await app.close();

    final db = await fixture.open();
    final sessions = SessionService(
      baseDir: app.sessions.path,
      conversations: PostgresConversations(db, language: 'english'),
    );
    var snapshot = await sessions.getConversationState(live);
    final original = snapshot.submissions.first;
    final concealed = snapshot.submissions.last;
    snapshot = snapshot.put(concealed.copyWith(workState: ConversationWorkState.removed));
    for (final kind in [ConversationRecordKind.tool, ConversationRecordKind.approval]) {
      snapshot = snapshot.putRecord(
        ConversationDisplayRecord(
          id: 'record-${kind.name}',
          attemptId: original.attemptId!,
          turnId: original.turnId!,
          kind: kind,
          state: kind == ConversationRecordKind.tool
              ? ConversationRecordState.succeeded
              : ConversationRecordState.approved,
          label: 'display-${kind.name}',
          arguments: 'provider-native-protected',
          result: 'receipt-never-export',
          createdAt: original.createdAt,
          updatedAt: original.updatedAt,
        ),
      );
    }
    await sessions.updateConversationState(live, snapshot);
    final message = await db.query("SELECT id FROM messages WHERE session_id=? AND role='assistant' ORDER BY cursor", [
      live,
    ]);
    await db.close();
    await app.start();
    final fork = await app.request(
      'POST',
      '/api/sessions/$live/messages/${message.first['id']}/branch',
      status: 201,
      body: {'kind': 'fork', 'mutation_id': 'fixture-branch', 'conversation_revision': '${snapshot.revision}'},
    );
    final child = (jsonDecode(fork) as Map)['destinationSessionId'] as String;
    const accepted = {'confirmed': true, 'durableCopyAccepted': true};
    Future<String> download() async {
      final path = '/api/sessions/$live/export';
      final denied = await app.request('POST', path, owner: false, status: 401, body: accepted);
      expect(denied, isNot(contains(live)));
      expect(denied, isNot(contains('visible-one')));
      for (final option in accepted.keys) {
        final refused = await app.request('POST', path, status: 400, body: {...accepted}..remove(option));
        expect(refused, contains('CONFIRMATION_REQUIRED'));
      }
      return app.request('POST', path, status: 200, body: accepted);
    }

    final first = await download();
    expect(first, contains('visible-one'));
    expect(first, contains('visible-two'));
    expect(first, contains(r'display\-tool'));
    expect(first, contains(r'display\-approval'));
    expect(first, contains('approved'));
    expect(first, contains(child));
    expect(first.indexOf('visible-one'), lessThan(first.indexOf('visible-two')));
    expect(first, contains('available at export time'));
    expect(first, contains(visible['digest']));
    expect(first, contains('user · '));
    expect(first, contains('assistant · '));
    expect(first, contains('Bearer S***'));
    expect(first, contains(r'visible\-two\.txt'));
    for (final forbidden in [
      hiddenText,
      hidden['id'],
      hidden['digest'],
      hidden['filename'],
      'provider-native-protected',
      'receipt-never-export',
      'opaque-fixture-content',
      raw,
    ]) {
      expect(first.replaceAll(r'\', ''), isNot(contains(forbidden)));
    }
    await app.close();
    final replacement = await fixture.database('restored', source: fixture.dsn);
    final config = File(p.join(fixture.root.path, 'dartclaw.yaml'));
    await secureWriteFile(config, (await config.readAsString()).replaceFirst(r'${DARTCLAW_DATABASE_URL}', replacement));
    app.token = 'CurrentSyntheticQ8';
    final observer = await fixture.observe(dsn: replacement);
    // A revoked source on a hidden request must not be resolved during export.
    await observer.execute(
      """UPDATE attachment_files SET manifest=jsonb_set(manifest::jsonb,'{scope}','"revoked"'::jsonb)::text WHERE id=?""",
      [hidden['id']],
    );
    expect(await observer.query('SELECT id FROM attachment_files WHERE id=?', [hidden['id']]), hasLength(1));
    expect(await observer.query('SELECT content FROM messages WHERE content=?', [hiddenText]), hasLength(1));
    expect(await app.sessions.exists(), isFalse);
    await app.start();
    final stale = await app.request(
      'POST',
      '/api/sessions/$live/export',
      status: 401,
      credential: 'SyntheticLocalInstallX9',
      body: accepted,
    );
    expect(stale, isNot(contains(live)));
    expect(await download(), first);
    final withdrawn = await File(p.join(fixture.root.path, 'attachments', visible['id'] as String))
        .rename(p.join(fixture.root.path, 'withdrawn'));
    expect(await download(), contains('content is no longer available'));
    expect(await withdrawn.readAsString(), 'opaque-fixture-content');
    await app.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('installed consumers refuse incompatible storage', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await InstalledServer.create(fixture);
    final writer = await fixture.open();
    final sessions = SessionService(
      baseDir: app.sessions.path,
      conversations: PostgresConversations(writer, language: 'english'),
    );
    for (final name in ['operator', 'second']) {
      await sessions.getOrCreateByKey(name);
    }
    await writer.close();
    final legacy = SessionService(baseDir: app.sessions.path);
    await legacy.createSession();
    final partial = await fixture.database('partial', source: fixture.dsn);
    final released = await fixture.database('epoch1', source: fixture.dsn);
    final db = await fixture.observe();
    final image = await databaseSnapshot(db);
    final before = await snapshot(fixture.root);
    final status = await app.command(['status']);
    expect(status.exitCode, 0, reason: '${status.stdout} ${status.stderr}');
    expect(status.stdout, contains('Sessions:  2'));
    expect(await databaseSnapshot(db), image);
    expect(await snapshot(fixture.root), before);

    final other = await TestPostgresInstallation.create(addTearDown);
    await (await other.open(initialize: true)).close();
    final empty = await fixture.database('blank');
    final old = await fixture.observe(dsn: released);
    await old.execute('UPDATE dartclaw_schema SET epoch=1');
    final broken = await fixture.observe(dsn: partial);
    await broken.execute('ALTER TABLE attachment_uses DROP COLUMN message_id CASCADE');
    final marker = PostgresInstallation(fixture.root).marker;
    final identity = await marker.readAsString();
    for (final dsn in [other.dsn, empty, released, partial, fixture.dsn]) {
      if (dsn == fixture.dsn) await secureWriteFile(marker, 'invalid');
      final observed = await fixture.observe(dsn: dsn);
      final original = await databaseSnapshot(observed);
      final disk = await snapshot(fixture.root);
      for (final command in ['status', 'doctor', 'sessions cleanup --enforce', 'rebuild-index', 'serve']) {
        final result = await app.command(command.split(' '), dsn: dsn);
        expect(result.exitCode, 1, reason: '$command ${result.stdout} ${result.stderr}');
        expect('${result.stdout} ${result.stderr}', contains('restore matching'), reason: command);
        expect(result.stdout, isNot(contains('Sessions:')));
        expect(await databaseSnapshot(observed), original);
        expect(await snapshot(fixture.root), disk, reason: command);
      }
    }
    await secureWriteFile(marker, identity);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('installed serve reopens durable state', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await InstalledServer.create(fixture);
    final writer = await fixture.open();
    final source = PostgresConversations(writer, language: 'english', attachments: PostgresAttachments(writer));
    final sessions = SessionService(baseDir: app.sessions.path, conversations: source);
    final messages = MessageService(baseDir: app.sessions.path, conversations: source);
    final first = await sessions.getOrCreateByKey('slack:fixture:first', type: SessionType.channel);
    final sibling = await sessions.getOrCreateByKey('slack:fixture:second', type: SessionType.channel);
    final ids = <String>[];
    for (final content in ['first original', 'second original']) {
      final item = await messages.insertMessage(sessionId: first.id, role: 'user', content: content);
      ids.add(item.id);
    }
    await populateTask(writer, 'installed-task');
    final now = DateTime.now().toUtc();
    await DatabaseWorkflowRunRepository(writer).insert(
      WorkflowRun(
        id: 'installed-run',
        definitionName: 'contract-report',
        status: WorkflowRunStatus.completed,
        startedAt: now,
        updatedAt: now,
        completedAt: now,
        origin: const RunOrigin(surface: 'web', starter: 'synthetic'),
      ),
    );
    await PromptJobRunRepository(writer).store(
      PromptJobRun(
        id: 'protected-schedule',
        jobId: 'synthetic-report-job',
        startedAt: now,
        endedAt: now,
        status: PromptJobRunStatus.failed,
        error: 'fixture refusal',
      ),
    );
    await RunThreadBindingStore.postgres(writer)
        .create(const RunThreadBinding(channelType: 'slack', threadId: 'fixture-first', runId: 'installed-run'));
    await WebhookDeliveryStore.commitRun(ChannelClaims(writer), 'synthetic-delivery', 'installed-run');
    await KvService.postgres(writer).set('proof:installed', 'retained');
    await writer.close();
    expect(await app.sessions.exists(), isFalse);
    await app.start();
    final live = await app.createSession();
    final attachment = await app.turn(live, 'control-first', 'fixture-control-file');
    await app.turn(live, 'control-second', 'fixture-next-file');
    final observed = await fixture.observe();
    final attempts = await observed.query('SELECT * FROM conversation_attempts WHERE session_id=? ORDER BY turn_id', [
      live,
    ]);
    expect(attempts, hasLength(2));
    await app.close();
    final audit = File(GuardAuditLogger(dataDir: fixture.root.path).auditFilePath);
    Future<List<String>> connectionDecisions() async => [
      if (await audit.exists())
        for (final line in await audit.readAsLines())
          if (jsonDecode(line) case {'guard': 'DatabaseEgress', 'decision': final String decision}) decision,
    ];

    final priorDecisions = await connectionDecisions();
    for (var restart = 0; restart < 2; restart++) {
      await app.start();
      expect(await app.get('/api/sessions/$live/messages'), contains('control-second'));
      expect(
        await observed.query('SELECT * FROM conversation_attempts WHERE session_id=? ORDER BY turn_id', [live]),
        attempts,
      );
      expect(await observed.query('SELECT * FROM usage_events WHERE session_id=?', [live]), hasLength(2));
      expect(
        await File(p.join(fixture.root.path, 'attachments', attachment['id'] as String)).readAsString(),
        'fixture-control-file',
      );
      final history = jsonDecode(await app.get('/api/sessions/${first.id}/messages')) as List;
      expect(history.map((m) => (m as Map)['id']), ids);
      expect(history.map((m) => (m as Map)['content']), ['first original', 'second original']);
      expect(jsonDecode(await app.get('/api/sessions/${sibling.id}/messages')), isEmpty);
      expect(await app.get('/api/tasks/installed-task'), contains('retain'));
      expect(await app.get('/api/workflows/runs/installed-run'), contains('contract-report'));
      expect(await app.get('/runs?background=1'), contains('synthetic-report-job'));
      expect(await app.get('/api/inbox'), contains(live));
      final bindings = RunThreadBindingStore.postgres(observed);
      await bindings.load();
      expect(bindings.lookupByThread('slack', 'fixture-first')?.runId, 'installed-run');
      expect(await WebhookDeliveryStore.runFor(ChannelClaims(observed), 'synthetic-delivery'), 'installed-run');
      final created = jsonDecode(await app.request('POST', '/api/sessions')) as Map;
      final observer = await fixture.observe();
      expect(await observer.query('SELECT id FROM sessions WHERE id=?', [created['id']]), hasLength(1));
      expect(await KvService.postgres(observer).get('proof:installed'), 'retained');
      final health = jsonDecode(await app.get('/health')) as Map;
      expect(health['session_count'], greaterThanOrEqualTo(2));
      await app.close();
      expect(await connectionDecisions(), [
        ...priorDecisions,
        for (var i = 0; i <= restart; i++) ...['open', 'close'],
      ]);
      for (final path in ['sessions', 'kv.json', 'turn_state.json', 'thread-bindings.json', 'webhook_deliveries']) {
        expect(
          await FileSystemEntity.type(p.join(fixture.root.path, path)),
          FileSystemEntityType.notFound,
          reason: path,
        );
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
