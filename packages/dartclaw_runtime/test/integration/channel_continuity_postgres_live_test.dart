@Tags(['integration'])
library;

import 'dart:async';

import 'package:dartclaw_runtime/src/runtime/service_wiring.dart' show sendNotificationToOriginChannel;
import 'package:dartclaw_runtime/src/task/channel_notification_delivery.dart';
import 'package:dartclaw_runtime/src/task/channel_work_authority.dart';

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeGoogleJwtVerifier;
import 'package:http/testing.dart';
import 'package:dartclaw_runtime/src/api/github_webhook.dart';
import 'package:dartclaw_workflow/testing.dart' show InMemoryDefinitionSource;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowDefinition, WorkflowStep, WorkflowTaskType;
import 'package:shelf/shelf.dart' show Request;
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show initEmbeddedTemplates, resetTemplates;
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun;
import 'package:test/test.dart';

import '../mcp/mcp_test_support.dart';
import 'team_conversations_fixture.dart';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  // The writer and replacement use the same domain schema and installation identity (ADR-073, ADR-074).
  test('preserves committed thread bindings on replacement', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    const runPosts = WorkflowChatNotificationsConfig(channel: ChannelType.slack, recipient: team);
    final app = await fixture.launch(initialize: true, chatNotifications: runPosts);
    final observer = await fixture.observe();
    final store = app.channels.runThreadBindings!;
    RunThreadBinding held(String run, String thread) =>
        RunThreadBinding(channelType: 'slack', threadId: '$team:$thread', runId: run);

    await observer.execute('ALTER TABLE thread_bindings ADD CONSTRAINT refuse CHECK (false)');
    await expectLater(store.create(held('pending', 'approval')), throwsA(anything));
    expect(store.lookupByRun('pending'), isEmpty);
    expect(await observer.query('SELECT * FROM thread_bindings'), isEmpty);
    await observer.execute('ALTER TABLE thread_bindings DROP CONSTRAINT refuse');

    final now = DateTime.now();
    await app.runs.insert(
      WorkflowRun(
        id: 'pending',
        definitionName: 'decision-check',
        startedAt: now,
        updatedAt: now,
        status: WorkflowRunStatus.awaitingApproval,
      ),
    );
    await store.create(held('pending', 'approval'));
    await store.create(held('gone', 'gone'));
    // Rows an earlier version wrote for tasks stay in the table and must not stop a startup.
    await observer.execute('INSERT INTO thread_bindings(id,binding) VALUES (?,?)', [
      'slack::$team:$firstThread',
      jsonEncode({
        'channelType': 'slack',
        'threadId': '$team:$firstThread',
        'kind': 'task',
        'taskId': 'old-task',
        'createdAt': now.toIso8601String(),
        'lastActivity': now.toIso8601String(),
      }),
    ]);
    await app.close();
    await observer.close();
    final copy = await fixture.database('replacement', source: fixture.dsn);
    final restored = await fixture.launch(dsn: copy, chatNotifications: runPosts);
    final reopened = restored.channels.runThreadBindings!;
    expect(reopened.lookupByRun('pending').single.threadId, '$team:approval');
    expect(reopened.lookupByRun('gone'), isEmpty);
    expect(reopened.lookupByThread('slack', '$team:$firstThread'), isNull);
    restored.nativeId = app.nativeId;
    await restored.message('Reply in an old task thread.');
    expect((await restored.reply('Acknowledged.')).text, isNot(contains('old-task')));
    await reopened.create(held('pending', firstThread));
    expect(reopened.lookupByThread('slack', '$team:$firstThread')?.runId, 'pending');
    expect(await File('${restored.directory.path}/thread-bindings.json').exists(), isFalse);
    await restored.close();
    for (final table in ['thread_bindings', 'channel_claims']) {
      final broken = await fixture.database('broken_$table', source: copy);
      final admin = await fixture.observe(dsn: broken);
      await admin.execute('DROP TABLE $table');
      await expectLater(
        fixture.open(dsn: broken, dataDir: restored.directory),
        throwsA(isA<SchemaIncompatibleException>()),
      );
    }
  });
  test('reconciles repeated ingress by stable source identity', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch(initialize: true);
    final db = await fixture.observe();
    Future<List<String>> admissions(String surface) async => [
      for (final row in await db.query("SELECT receipt FROM channel_claims WHERE phase='admitted' AND target=?", [
        surface,
      ]))
        row['receipt']! as String,
    ];
    expect(await _hook(app, 'forged', valid: false), 403);
    expect(await admissions('github'), isEmpty);
    await db.execute("ALTER TABLE channel_claims ADD CONSTRAINT stop_admission CHECK (phase <> 'admitted')");
    await expectLater(_hook(app, 'git-a'), throwsA(isA<StorageException>()));
    expect(await db.query('SELECT id FROM workflow_runs'), isEmpty);
    await db.execute('ALTER TABLE channel_claims DROP CONSTRAINT stop_admission');
    expect(await Future.wait([_hook(app, 'git-a'), _hook(app, 'git-a')]), [200, 200]);
    final run = (await db.query('SELECT id FROM workflow_runs')).single['id'];
    expect(await admissions('github'), [run]);
    expect(await _hook(app, 'git-b'), 200);
    expect(await admissions('github'), [run]);
    expect(await admissions('github'), [run]);
    expect(await db.query('SELECT id FROM workflow_runs'), hasLength(1));

    final envelope = _event('EvNative', '100.0100', 'Trace original');
    final bad = await app.slackDelivery({...envelope, 'event_id': 'invalid'}, valid: false);
    expect(bad.statusCode, 401);
    expect(await admissions('slack'), isEmpty);
    await Future.wait([app.slackDelivery(envelope), app.slackDelivery(envelope)]);
    await app.claude.waitForNextRequest();
    final receipt = (await admissions('slack')).single;
    final turns = await db.query('SELECT request_id, turn_id FROM conversation_attempts');
    expect(turns.single['turn_id'], receipt);
    expect(turns.single['request_id'], isNotEmpty);
    await app.reply('Noted.');
    expect(app.claude.requests, hasLength(1));
    final google = _Google(app);
    await google.webhook();
    expect((await app.claude.replyNext('Chat acknowledged.')).text, contains('Chat original'));
    await google.refused.future;
    expect(google.rest.sentMessages, hasLength(1));
    expect(await admissions('googlechat'), hasLength(1));
    expect(
      Uri.decodeFull(
        (await db.query("SELECT route_key FROM sessions WHERE route_key LIKE '%googlechat%'")).single['route_key']!
            as String,
      ),
      contains('threads/BBB'),
    );
    await app.db.execute("UPDATE workflow_runs SET status='completed' WHERE id=?", [run]);
    await app.close();
    final restored = await fixture.launch();
    restored.nativeId = app.nativeId;
    expect(await _hook(restored, 'git-a'), 200);
    expect(await db.query('SELECT id FROM workflow_runs'), hasLength(1));
    await _Google(restored).spaceEvent();
    await restored.slackDelivery(_event('EvNative', '100.0101', 'Replay'));
    await restored.message('Unrelated input', thread: secondThread);
    final reply = await restored.reply('Only the unrelated turn.');
    expect(reply.text, isNot(contains('Replay')));
    expect(restored.claude.requests, hasLength(1));
    expect(await admissions('googlechat'), hasLength(1));
    expect(await admissions('slack'), containsAll([receipt]));
    expect(await admissions('slack'), hasLength(2));
    expect(await Future.wait([_hook(restored, 'git-c'), _hook(restored, 'git-d')]), [200, 200]);
    expect(await db.query('SELECT id FROM workflow_runs'), hasLength(2));
  });

  test('rechecks grouped and held origins before dispatch', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch(initialize: true);
    final db = await fixture.observe();
    await app.message('/pause');
    await app.postMatching(0, (post) => post.text.contains('paused'));
    Future<void> hold(
      String text, {
      String thread = firstThread,
      String sender = alexOne,
      String recipient = team,
    }) async {
      final count = app.posts.length;
      await app.message(text, thread: thread, sender: sender, recipient: recipient);
      await app.postMatching(count, (post) => post.text.contains('queued'));
    }

    await hold('Original A');
    await hold('Original B');
    await hold('Other Alex', sender: alexTwo);
    await hold('Different native route', thread: secondThread);
    await hold('Revoked before recovery', sender: pat, recipient: patGroup);
    final brokenId = app.nativeId + 1;
    await hold('Broken thread', thread: '700.0001');
    expect(await db.query("SELECT id FROM channel_claims WHERE phase='held'"), hasLength(6));
    // The persisted admitting route must still match if its original loses the required thread.
    await db.execute("""UPDATE channel_claims SET receipt=(receipt::jsonb #- '{metadata,threadId}')::text
      WHERE phase='held' AND receipt::jsonb->>'text'='Broken thread'""");
    expect(app.claude.requests, isEmpty);
    await app.close();
    final restored = await fixture.launch(permitPat: false, workspaceRoot: fixture.root.path);
    restored.nativeId = app.nativeId;
    expect(
      await db.query('SELECT phase FROM channel_claims'),
      unorderedEquals([
        for (var i = 0; i < 4; i++) {'phase': 'held'},
        {'phase': 'refused'},
        {'phase': 'refused'},
      ]),
    );
    await restored.message('/resume');
    await restored.postMatching(0, (p) => p.text.contains('resumed'));
    final observed = <String, String?>{};
    for (final answer in ['Answer one', 'Answer two', 'Answer three']) {
      final response = await restored
          .reply(answer)
          .timeout(
            const Duration(seconds: 2),
            onTimeout: () => throw StateError('$answer $observed ${restored.posts}'),
          );
      final marker = ['Original A', 'Other Alex', 'Different native route'].singleWhere(response.text.contains);
      observed[marker] = response.post.thread;
      expect(response.text, isNot(contains('Revoked before recovery')));
      if (marker == 'Original A') {
        expect(response.text, contains('Original B'));
        expect(response.text, contains(alexOne));
      }
      if (marker == 'Other Alex') expect(response.text, contains(alexTwo));
    }
    expect(observed, {'Original A': firstThread, 'Other Alex': firstThread, 'Different native route': secondThread});
    expect(restored.claude.requests, hasLength(3));
    final delivery = ChannelNotificationDelivery(authority: ChannelWorkAuthority(restored.channels.currentWorkRowFor));
    final originals = restored.claude.contexts.where((c) => c.provenance?.threadId == '$team:$firstThread').toList();
    expect(originals, hasLength(2));
    for (final source in [originals.first, originals.last, originals.first]) {
      await sendNotificationToOriginChannel(
        sessionId: source.sessionId,
        text: 'Check token use.',
        label: 'budget warning',
        taskService: restored.runtime.taskService,
        channelManager: restored.runtime.channelManager!,
        delivery: delivery,
        provenance: source.provenance,
      );
    }
    expect(restored.posts.where((p) => p.text.contains('Check token use.')), hasLength(2));
    // A replay of a refused held ID must not take its new neighbor down in admission.
    await restored.slackDelivery(_event('event-$brokenId.0001', '800.0001', 'Replay of damaged route'));
    await restored.message('Fresh neighbor.');
    final clean = await restored.reply('Just the fresh neighbor.');
    expect(clean.text, contains('Fresh neighbor.'));
    expect(clean.text, isNot(contains('Replay of damaged route')));
    expect(restored.posts.where((p) => p.thread == '700.0001'), isEmpty);
    expect(restored.codex.startFrames, isEmpty);
    expect(restored.posts.where((p) => p.recipient == patGroup), isEmpty);
    expect(await db.query("SELECT id FROM channel_claims WHERE phase='admitted'"), hasLength(5));
    expect(await db.query("SELECT DISTINCT receipt FROM channel_claims WHERE phase='admitted'"), hasLength(4));
    expect(
      await db.query("SELECT content FROM messages WHERE role='user' AND content LIKE '%Original A%Original B%'"),
      hasLength(1),
    );
    final since = restored.posts.length;
    await restored.message('/pause');
    await restored.postMatching(since, (p) => p.text.contains('paused'));
    restored.slackDownload = (_) => utf8.encode('Staged once.');
    await restored.message(
      'Pause with an attachment.',
      files: [
        {
          'name': 'check.txt',
          'mimetype': 'text/plain',
          'size': 12,
          'url_private_download': 'https://slack.com/synthetic-files/one',
        },
      ],
    );
    await restored.postMatching(since + 1, (p) => p.text.contains('queued'));
    final handles = await db.query('SELECT id FROM attachment_files');
    expect(handles, hasLength(1));
    await restored.message('/resume');
    expect((await restored.reply('Read the file.')).text, contains('Staged once.'));
    expect(await db.query('SELECT id FROM attachment_files'), handles);
  });

  test('keeps delegated and resumed work on its current grant', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch(initialize: true);
    final restricted = await app.runtime.sessionService.getOrCreateByKey(
      SessionKey.groupShared(agentId: 'main', channelType: 'slack', groupId: filtered, threadId: firstThread),
      type: SessionType.channel,
    );
    final reader = await app.caller(restricted, pat);
    const task = {'title': 'Admitted revision', 'description': 'Use the thread grant.'};
    const run = {'definition': 'decision-check'};
    for (final command in [('task_create', task), ('workflow_run', run)]) {
      expect(toolResult(await callTool(reader, command.$1, arguments: command.$2))['isError'], isTrue);
    }
    expect(await app.runs.list(), isEmpty);
    expect(await app.runtime.taskService.list(), isEmpty);
    await app.message('Delegate the check.');
    await app.reply('Checking.');
    final caller = app.callerFor(app.claude.contexts.first);
    Future<String> create(String tool, Map<String, dynamic> args, String key) async =>
        resultPayload(toolResult(await callTool(caller, tool, arguments: args)))[key] as String;
    final id = await create('task_create', task, 'task_id');
    final taskOrigin = (await app.runtime.taskService.get(id))!.origin;
    final runId = await create('workflow_run', run, 'run_id');
    await app.claude.replyNext('Draft complete.');
    final native = await app.postMatching(0, (p) => p.blocks.toString().contains('run_approve'));
    final db = await fixture.observe();
    await db.expectDelivery('confirmed', receipt: native.ts);
    final origin = (await app.runs.getById(runId))!.origin;
    expect(taskOrigin.admittingRow, origin.admittingRow);
    expect(origin.workBindingProof, isNotEmpty);
    expect(origin.threadId, '$team:$firstThread');
    expect(origin.senderId, alexOne);
    await app.close();
    Future<int> revise(TeamServe host) async => (await host.call(
      'POST',
      '/api/workflows/runs/$runId/request-changes',
      body: {'feedback': 'Add dates.'},
    )).statusCode;
    final changed = await fixture.launch();
    expect((await changed.call('POST', '/api/tasks/$id/start')).statusCode, 409);
    expect(await revise(changed), 409);
    expect(changed.claude.requests, isEmpty);
    await changed.close();
    final narrowed = await fixture.launch(authorizeTeam: false, workspaceRoot: fixture.root.path);
    expect((await narrowed.call('POST', '/api/tasks/$id/start')).statusCode, 409);
    expect(await revise(narrowed), 409);
    expect(narrowed.claude.requests, isEmpty);
    expect((await narrowed.runtime.taskService.get(id))!.origin, taskOrigin);
    await narrowed.close();
    final authorized = await fixture.launch(workspaceRoot: fixture.root.path);
    await authorized.runtime.taskService.requireExecutionAuthority((await authorized.runtime.taskService.get(id))!);
    expect(await revise(authorized), 200);
    expect((await authorized.claude.replyNext('Revised.')).text, contains('Add dates.'));
    final route = authorized.claude.contexts.last.provenance!;
    expect(route.admittingRow, origin.admittingRow);
    expect(route.threadId, origin.threadId);
    expect(route.senderId, alexOne);
    final post = await authorized.postMatching(0, (p) => p.blocks.toString().contains('run_approve'));
    expect((post.recipient, post.thread), (team, firstThread));
    final edit = await authorized.postMatching(0, (p) => p.method == 'chat.update' && p.ts == native.ts);
    expect(edit.recipient, team);
    await db.expectDelivery('confirmed', receipt: native.ts, count: 2);
  });

  test('reconciles native sends through writer handover', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final owner = await fixture.open(
      initialize: true,
      writer: PostgresInterlock(reconcile: (backend) => ChannelClaims(backend).reconcile()),
    );
    final db = await fixture.observe();
    final app = TeamServe(fixture.root);
    addTearDown(app.close);
    await app.restart(dreaming: false, backend: owner);
    final accepted = Completer<SlackPost>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    final received = <SlackPost>[];
    app.beforeDelivery = (post) async {
      if (!post.text.contains('Delayed native result')) return;
      received.add(post);
      if (!accepted.isCompleted) accepted.complete(post);
      await release.future;
    };
    final boundary = app.runtime.channelManager!.queue.claims!;
    final writes = <String>[];
    Future<String?> post(bool allowed) =>
        ChannelClaims.send(boundary, ['route-probe', 'unsent'], ['notice', team, firstThread], () => allowed, () async {
          writes.add('accepted');
          ChannelClaims.received('probe-native');
          return 'accepted';
        });
    expect(await post(false), isNull);
    expect(writes, isEmpty);
    expect(await post(true), 'accepted');
    expect(await post(true), isNull);
    expect(writes, ['accepted']);
    // A successful original can outlive its active lifetime while subsequent native parts are still pending.
    await app.message('Advance the lifetime.');
    final first = (await app.reply('First part posted.')).post;
    final attempt = (await db.query('SELECT turn_id,session_id FROM conversation_attempts')).single;
    final turn = attempt['turn_id'];
    await app.runtime.resetService!.resetSession(attempt['session_id']! as String);
    await ChannelClaims.send(boundary, ['answer', turn, 1], [team, firstThread], () => true, () async {
      writes.add('retired part');
      return true;
    });
    expect(writes, ['accepted']);
    expect(first.thread, firstThread);
    await app.message('Hold the receiver.');
    await app.claude.replyNext('Delayed native result');
    final delayed = await accepted.future;
    final pending = (await db.query("SELECT id,target,phase FROM channel_claims WHERE phase='sending'")).single;
    final id = pending['id'];
    final pid = (await owner.query('SELECT pg_backend_pid() AS pid')).single['pid'];
    await db.query('SELECT pg_terminate_backend(?)', [pid]);
    await awaitTeamState(() async {
      try {
        final current = (await owner.query('SELECT pg_backend_pid() AS pid')).single['pid'];
        return current == pid ? null : current;
      } on StorageConnectionException {
        return null;
      }
    }, 'verified replacement writer');
    release.complete();
    await app.postMatching(0, (p) => p.ts == delayed.ts);
    expect(received, hasLength(1));
    expect((await db.query('SELECT phase,receipt FROM channel_claims WHERE id=?', [id])).single, {
      'phase': 'uncertain',
      'receipt': null,
    });
    final claims = app.runtime.channelManager!.queue.claims!;
    final unresolved = (await claims.unresolved()).single;
    expect(unresolved.id, id);
    expect(unresolved.target, pending['target']);
    await expectLater(claims.resolve(unresolved, noEffect: true), throwsStateError);
    await app.message('Separate request.', thread: secondThread);
    final text = List.filled(1200, 'Second part.').join(' ');
    final count = app.channels.slackChannel!.formatResponse(text).length;
    expect(count, greaterThan(1));
    await app.claude.replyNext(text);
    await awaitTeamState(
      () async =>
          (await db.query(
                "SELECT receipt FROM channel_claims WHERE phase='confirmed' AND receipt NOT IN ('probe-native',?)",
                [first.ts],
              )).length ==
              count
          ? true
          : null,
      'multi-part receipts',
    );
    final parts = app.posts.where((p) => p.thread == secondThread);
    expect(parts, hasLength(count));
    final receipts = await db.query(
      "SELECT receipt FROM channel_claims WHERE phase='confirmed' AND receipt NOT IN ('probe-native',?)",
      [first.ts],
    );
    expect(receipts.map((r) => r['receipt']), unorderedEquals(parts.map((p) => p.ts)));
    await app.close();
    final admin = ChannelClaims(db);
    await admin.resolve(unresolved, receipt: delayed.ts);
    await admin.resolve(unresolved, receipt: delayed.ts);
    await expectLater(admin.resolve(unresolved, receipt: 'wrong'), throwsStateError);
    expect(await admin.unresolved(), isEmpty);
    final restored = await fixture.launch();
    await restored.slackDelivery(_event('event-401.0001', '401.0001', 'Hold the receiver.'));
    restored.nativeId = app.nativeId;
    await restored.message('Unrelated after replacement.');
    await restored.reply('Fresh reply.');
    expect(restored.claude.requests, hasLength(1));
    expect(restored.posts.where((p) => p.text.contains('Delayed native result')), isEmpty);
    expect(received, hasLength(1));
    expect((await db.query('SELECT receipt FROM channel_claims WHERE id=?', [id])).single['receipt'], delayed.ts);
  });

  test('keeps push-back completion separate from its native reply', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch(initialize: true);
    final db = await fixture.observe();
    await app.message('Delegate a review.');
    await app.reply('Ready.');
    final caller = app.callerFor(app.claude.contexts.first);
    Future<String> create(String title) async {
      final id =
          resultPayload(
                toolResult(
                  await callTool(caller, 'task_create', arguments: {'title': title, 'description': 'Channel review'}),
                ),
              )['task_id']
              as String;
      for (final state in [TaskStatus.queued, TaskStatus.running, TaskStatus.review]) {
        await app.runtime.taskService.transition(id, state);
      }
      return id;
    }

    Future<void> revise(String id, String feedback) async {
      final result = await app.rpc('task_review', {'task_id': id, 'action': 'push_back', 'feedback': feedback});
      expect(result['isError'], isNot(true), reason: resultText(result));
      expect((await app.runtime.taskService.get(id))!.status, TaskStatus.running);
    }

    Future<void> settled(String id) async {
      final finalTask = await awaitTeamState(() async {
        final t = await app.runtime.taskService.get(id);
        return t?.status == TaskStatus.running ? null : t;
      }, 'revision ready');
      expect(finalTask.status, TaskStatus.review, reason: finalTask.configJson.toString());
    }

    final success = await create('Successful');
    await app.message('Busy original.');
    await app.claude.waitForNextRequest();
    await revise(success, 'Revise after busy turn.');
    expect(app.claude.requests, hasLength(2));
    final busy = await app.claude.replyNext('Busy turn complete.');
    expect(busy.text, contains('Busy original.'));
    await app.postMatching(0, (p) => p.text.contains('Busy turn complete.'));
    final revision = await app.reply('First revision complete.');
    expect(revision.text, contains('Revise after busy turn.'));
    expect((revision.post.recipient, revision.post.thread), (team, firstThread));
    await settled(success);
    expect(app.posts.where((p) => p.text.contains('First revision complete.')), hasLength(1));
    await db.expectDelivery('confirmed', receipt: revision.post.ts);
    final refused = await create('Native refusal');
    var rejected = 0;
    app.refuseDelivery = (p) {
      if (!p.text.contains('Refused revision answer.')) return false;
      rejected++;
      return true;
    };
    await revise(refused, 'Expand the description.');
    await app.claude.replyNext('Refused revision answer.');
    await settled(refused);
    await db.expectDelivery('rejected');
    expect(rejected, 1);
    final revoked = await create('Route revoked');
    final denied = await create('Grant removed');
    await revise(revoked, 'Check remaining work.');
    await app.claude.waitForNextRequest();
    app.runtime.channelManager!.revokeGroup(ChannelType.slack, team);
    await app.claude.replyNext('Withheld after provider.');
    await settled(revoked);
    expect(app.posts.where((p) => p.text.contains('Withheld after provider.')), isEmpty);
    expect(
      await db.query(
        "SELECT id FROM messages WHERE content LIKE '%Withheld after provider.%' AND role='assistant' AND metadata LIKE '%completed%'",
      ),
      isEmpty,
    );
    expect(app.posts.where((p) => p.thread == secondThread), isEmpty);
    await awaitTeamState(
      () async => (await db.query("SELECT id FROM channel_claims WHERE phase='sending'")).isEmpty ? true : null,
      'post cancellation',
    );
    await app.close();
    final narrowed = await fixture.launch(authorizeTeam: false, workspaceRoot: fixture.root.path);
    final refusal = await narrowed.rpc('task_review', {
      'task_id': denied,
      'action': 'push_back',
      'feedback': 'Deny the launch.',
    });
    expect(refusal['isError'], isTrue);
    expect(narrowed.claude.requests, isEmpty);
    expect(narrowed.posts, isEmpty);
    expect((await narrowed.runtime.taskService.get(refused))!.status, TaskStatus.review);
  }, timeout: const Timeout(Duration(seconds: 55)));
}

extension on PostgresBackend {
  // The receiver sees the post before the writer commits its delivery result.
  Future<void> expectDelivery(String phase, {String? receipt, int count = 1}) async {
    final claims = await awaitTeamState(() async {
      final rows = await query(
        'SELECT id FROM channel_claims WHERE phase=?${receipt == null ? '' : ' AND receipt=?'}',
        [phase, ?receipt],
      );
      return rows.length < count ? null : rows;
    }, '$count $phase channel deliveries');
    expect(claims, hasLength(count));
  }
}

extension on TestPostgresInstallation {
  Future<TeamServe> launch({
    bool authorizeTeam = true,
    String? dsn,
    String? workspaceRoot,
    bool permitPat = true,
    bool initialize = false,
    WorkflowChatNotificationsConfig? chatNotifications,
  }) async {
    final directory = initialize ? root : await Directory.systemTemp.createTemp('channel-replacement-');
    if (!initialize) addTearDown(() => directory.delete(recursive: true));
    if (!initialize) await PostgresInstallation(root).marker.copy(PostgresInstallation(directory).marker.path);
    if (!initialize) {
      final volume = PostgresInstallation(directory).attachments;
      await volume.create(recursive: true);
      chmodOwnerOnlyDirSync(volume.path);
      await PostgresInstallation(PostgresInstallation(root).attachments).marker
          .copy(PostgresInstallation(volume).marker.path);
    }
    final app = TeamServe(directory)..chatNotifications = chatNotifications;
    addTearDown(app.close);
    await app.restart(
      authorizeTeam: authorizeTeam,
      debounce: const Duration(milliseconds: 25),
      workspaceRoot: workspaceRoot,
      permitPat: permitPat,
      dreaming: false,
      backend: await open(dsn: dsn, dataDir: directory, initialize: initialize),
    );
    return app;
  }
}

Map<String, Object?> _event(
  String id,
  String ts,
  String text, {
  String sender = alexOne,
  String thread = firstThread,
}) => {
  'type': 'event_callback',
  'event_id': id,
  'event': {
    'type': 'message',
    'text': text,
    'user': sender,
    'channel': team,
    'channel_type': 'channel',
    'ts': ts,
    'thread_ts': thread,
  },
};

Future<int> _hook(TeamServe app, String id, {bool valid = true}) async {
  final handler = GitHubWebhookHandler(
    config: const GitHubWebhookConfig(
      enabled: true,
      webhookSecret: 'synthetic',
      triggers: [
        GitHubWorkflowTrigger(event: 'pull_request', actions: ['opened'], labels: [], workflow: 'review'),
      ],
    ),
    workflows: app.runtime.workflowService,
    definitions: InMemoryDefinitionSource([
      const WorkflowDefinition(
        name: 'review',
        description: 'Synthetic review',
        steps: [
          WorkflowStep(id: 'hold', name: 'hold', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
        ],
      ),
    ]),
  );
  final body = jsonEncode({
    'action': 'opened',
    'pull_request': {
      'number': 42,
      'title': 'Review',
      'head': {'ref': 'work'},
      'base': {'ref': 'main'},
    },
    'repository': {'full_name': 'owner/test'},
  });
  final signature = Hmac(sha256, utf8.encode('synthetic')).convert(utf8.encode(body));
  final response = await handler.handle(
    Request(
      'POST',
      Uri.parse('http://localhost/webhook/github'),
      headers: {
        'x-github-event': 'pull_request',
        'x-github-delivery': id,
        'x-hub-signature-256': valid ? 'sha256=$signature' : 'sha256=invalid',
      },
      body: body,
    ),
  );
  return response.statusCode;
}

final class _Google(final TeamServe app) {
  final refused = Completer<void>();
  late final rest = FakeGoogleChatRestClient(
    onSend: ({required spaceName, text, card, threadKey, threadName}) async {
      expect(threadName, 'spaces/LEGACY/threads/BBB');
      refused.complete();
      return (messageName: null, threadName: null);
    },
  );
  late final channel = GoogleChatChannel(
    config: const GoogleChatConfig(
      groupAccess: GroupAccessMode.open,
      requireMention: false,
      typingIndicatorMode: TypingIndicatorMode.disabled,
    ),
    restClient: rest,
  );
  late final manager = app.runtime.channelManager!..registerChannel(channel);
  final space = {'name': 'spaces/LEGACY', 'type': 'SPACE', 'spaceThreadingState': 'THREADED_MESSAGES'};
  final sender = {'name': 'users/12', 'type': 'HUMAN', 'displayName': 'Alex'};
  late final message = {
    'name': 'spaces/LEGACY/messages/XYZ',
    'createTime': '2026-03-28T10:00:00Z',
    'text': 'Chat original',
    'thread': {'name': 'spaces/LEGACY/threads/BBB'},
    'space': space,
    'sender': sender,
  };
  Future<void> webhook() async {
    final handler = GoogleChatWebhookHandler(
      channel: channel,
      jwtVerifier: FakeGoogleJwtVerifier(),
      config: channel.config,
      channelManager: manager,
    );
    expect(
      (await handler.handle(
        Request(
          'POST',
          Uri.parse('http://localhost/chat'),
          body: jsonEncode({'type': 'MESSAGE', 'space': space, 'message': message, 'user': sender}),
        ),
      )).statusCode,
      200,
    );
  }

  Future<void> spaceEvent() async {
    final client = MockClient((_) async => throw StateError('Unexpected subscription call'));
    final wiring = GoogleChatSpaceEventsWiring(
      pubSubClient: PubSubClient(
        authClient: client,
        projectId: 'test',
        subscription: 'events',
        onMessage: (_) async => true,
      ),
      subscriptionManager: WorkspaceEventsManager(
        authClient: client,
        config: const SpaceEventsConfig(enabled: true),
        dataDir: app.directory.path,
      ),
      adapter: CloudEventAdapter(),
      deduplicator: MessageDeduplicator(),
      channelManager: manager,
      channel: channel,
    );
    final event = ReceivedMessage(
      ackId: 'ack',
      messageId: 'pubsub',
      data: base64Encode(utf8.encode(jsonEncode({'message': message}))),
      publishTime: '2026-03-28T10:00:00Z',
      attributes: const {'ce-type': 'google.workspace.chat.message.v1.created', 'ce-id': 'cloud-id'},
    );
    expect(CloudEventAdapter().processMessage(event), isA<MessageResult>());
    expect(await wiring.processMessage(event), isTrue);
  }
}
