@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart' show Response;

import 'package:dartclaw_runtime/src/concurrency/session_mutation_coordinator.dart';
import 'package:dartclaw_runtime/src/conversation/conversation_service.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/runtime/channel_turn_attachments.dart';
import 'package:dartclaw_runtime/src/runtime_tool_history.dart' show RuntimeToolApprovalRequest;
import 'package:dartclaw_runtime/src/turn_runner.dart';
import 'package:dartclaw_runtime/src/turn_wait_status.dart' show TurnCancelReason;

import '../conversation/provider_continuity_fixture.dart';

import 'package:dartclaw_runtime/dartclaw_runtime.dart' show initEmbeddedTemplates, resetTemplates;
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation, PostgresWireCut, PostgresCut;
import 'package:test/test.dart';

import '../mcp/mcp_test_support.dart';
import 'conversation_operations_fixture.dart';
import 'team_conversations_fixture.dart';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('admits complete requests', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch();
    final observer = await fixture.observe();
    final sid = await app.newSoloSession();
    await observer.execute(
      "ALTER TABLE conversation_work ADD CONSTRAINT refuse_claim CHECK (claim NOT LIKE '%rollback-prompt%')",
    );
    Future<String> upload(String label) async {
      final draft = await app.call(
        'POST',
        '/api/sessions/$sid/attachments',
        body: {
          'filename': '$label.txt',
          'mediaType': 'text/plain',
          'size': label.length,
          'contentBase64': base64Encode(utf8.encode(label)),
        },
      );
      expect(draft.statusCode, 201);
      return (jsonDecode(await draft.readAsString()) as Map)['id'] as String;
    }

    final file = await upload('rollback-file');
    final refused = await app.send(sid, 'rollback-prompt', attachment: file);
    expect(refused.statusCode, greaterThanOrEqualTo(400));
    for (final table in ['conversation_attempts', 'conversation_work', 'messages', 'conversation_chunks']) {
      expect(await observer.query('SELECT * FROM $table'), isEmpty, reason: table);
    }
    expect((await observer.query('SELECT message_id FROM attachment_uses')).single['message_id'], '');
    expect((await observer.query('SELECT stage FROM attachment_files WHERE id=?', [file])).single['stage'], 'ready');
    await observer.execute('ALTER TABLE conversation_work DROP CONSTRAINT refuse_claim');
    final response = await app.send(sid, 'real-request', attachment: file);
    expect(response.statusCode, 200);
    await app.claude.waitForNextRequest();
    final admitted = (await app.runtime.sessionService.getConversationState(sid)).submissions.single;
    expect(admitted.attemptId, isNotEmpty);
    expect((await app.send(sid, 'real-request', attachment: file)).statusCode, 200);
    expect((await app.runtime.sessionService.getConversationState(sid)).submissions.single.toJson(), admitted.toJson());
    expect((await app.send(sid, 'different', submission: 'real-request')).statusCode, 409);
    expect(app.claude.requests, hasLength(1));
    final waiting = await upload('waiting-file');
    final queued = await app.send(sid, 'waiting', attachment: waiting);
    expect(queued.statusCode, 202);
    expect((await app.send(sid, 'waiting', attachment: waiting)).statusCode, 202);
    final temp = await app.runtime.sessionService.createSession(retention: ConversationRetention.process);
    expect((await app.send(temp.id, 'temporary-probe')).statusCode, 200);
    await app.claude.waitForNextRequest();
    expect(await observer.query('SELECT * FROM turn_markers WHERE session_id=?', [temp.id]), isEmpty);
    expect(await observer.query('SELECT id FROM sessions WHERE id=?', [temp.id]), isEmpty);
    expect(await observer.query("SELECT content FROM messages WHERE content LIKE '%temporary-probe%'"), isEmpty);
    expect(await observer.query("SELECT text FROM conversation_chunks WHERE text LIKE '%temporary-probe%'"), isEmpty);
    final claims = (await app.runtime.sessionService.getConversationState(sid)).submissions;
    final rows = await observer.query(
      'SELECT m.id,m.cursor,m.created_at,m.metadata,m.content,w.submission_id,w.claim FROM messages m JOIN conversation_work w ON (w.session_id,w.lifetime,w.request_id)=(m.session_id,m.lifetime,m.id) WHERE m.session_id=? ORDER BY cursor',
      [sid],
    );
    expect(rows, hasLength(2));
    for (final (i, claim) in claims.indexed) {
      final row = rows[i];
      expect(row['id'], claim.messageId);
      expect(row['content'], claim.message);
      expect(row['cursor'], i + 1);
      expect(row['submission_id'], claim.submissionId);
      expect(jsonDecode(row['claim']! as String), claim.toJson());
      expect(claim.admittedContext, isNotNull);
      final manifest = claim.attachments.single;
      expect(manifest.id, i == 0 ? file : waiting);
      expect(
        utf8.decode((await app.runtime.messageService.conversations!.attachments!.open(sid, manifest.id)).bytes),
        i == 0 ? 'rollback-file' : 'waiting-file',
      );
      expect(
        await observer.query('SELECT message_id FROM attachment_uses WHERE message_id=? AND attachment_id=?', [
          claim.messageId,
          manifest.id,
        ]),
        hasLength(1),
      );
      expect(DateTime.parse(row['created_at']! as String), claim.createdAt);
    }
    await app.claude.replyNext('first-response');
    await app.claude.replyNext('temporary-response');
    await app.claude.replyNext('second-response');
    await app.idle(temp.id);
    await app.idle(sid);
    await app.runtime.sessionService.getSession(sid);
    await app.close();
    final restored = await fixture.launch(initialize: false);
    expect(await restored.runtime.sessionService.getSession(temp.id), isNull);
    expect((await restored.send(sid, 'real-request', attachment: file)).statusCode, 200);
    expect((await restored.send(sid, 'conflicting', submission: 'real-request')).statusCode, 409);
    expect(await observer.query('SELECT id FROM messages WHERE session_id=?', [sid]), hasLength(4));
    await restored.message('channel fixture request');
    await restored.reply('channel result');
    final channel = (await restored.session(firstThread)).id;
    final operator = restored.callerFor(
      restored.claude.contexts.firstWhere((context) => context.provenance?.admittingRow != null),
    );
    final result = toolResult(await callTool(operator, 'workflow_run', arguments: {'definition': 'decision-check'}));
    expect(result['isError'], isNot(true), reason: resultText(result));
    await restored.claude.waitForNextRequest();
    final pending = (await observer.query(
      'SELECT session_id,turn_id,request_id FROM conversation_attempts WHERE session_id NOT IN (?,?) AND answer_id IS NULL',
      [sid, channel],
    )).single;
    final sender = pending['session_id']! as String;
    expect(
      (await observer.query('SELECT session_id FROM provider_operations WHERE turn_id=?', [
        pending['turn_id'],
      ])).single['session_id'],
      sender,
    );
    await restored.claude.replyNext('step completed', inputTokens: 10, outputTokens: 4);
    await awaitTeamState(
      () async => (await observer.query('SELECT answer_id FROM conversation_attempts WHERE turn_id=?', [
        pending['turn_id'],
      ])).single['answer_id'],
      'worker settlement',
    );
    final post = await restored.call('POST', '/api/sessions/$channel/send', body: {'message': 'operator direct'});
    expect(post.statusCode, 200, reason: await post.readAsString());
    await restored.claude.replyNext('direct answer');
    await awaitTeamState(
      () async => (await observer.query(
        "SELECT request_id FROM conversation_attempts a JOIN messages m ON m.session_id=a.session_id AND m.id=a.request_id AND m.lifetime=a.lifetime WHERE m.content='operator direct' AND a.answer_id IS NOT NULL",
      )).singleOrNull,
      'direct settlement',
    );
    expect(
      (await observer.query('SELECT answer_id FROM conversation_attempts WHERE session_id=?', [
        channel,
      ])).every((row) => row['answer_id'] != null),
      isTrue,
    );
    await restored.runtime.sessionService.getSession(channel);
  });
  test('protects queue revisions', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch();
    final sid = await app.newSoloSession();
    await app.send(sid, 'active');
    await app.claude.waitForNextRequest();
    for (final input in ['queued', 'removed', 'survivor']) {
      expect((await app.send(sid, input)).statusCode, 202);
    }
    Future<ConversationState> state() => app.runtime.sessionService.getConversationState(sid);
    final prior = await state();
    final first = prior.queue.first;
    final path = '/api/sessions/$sid/queue/${first.queueId}';
    final draft = await app.call(
      'POST',
      '/api/sessions/$sid/attachments',
      body: {
        'filename': 'edit.txt',
        'mediaType': 'text/plain',
        'size': 4,
        'contentBase64': base64Encode(utf8.encode('edit')),
      },
    );
    final file = (jsonDecode(await draft.readAsString()) as Map)['id'] as String;
    final edited = {
      'attachments': [
        {'id': file},
      ],
      'conversation_revision': prior.revision,
      'message': 'accepted replacement',
      'revision_id': 'unique-edit',
    };
    final updated = await app.call('PATCH', path, body: edited);
    expect(updated.statusCode, 200, reason: await updated.readAsString());
    final next = await state();
    final accepted = next.queue.first;
    expect(accepted.messageId, first.messageId);
    expect(accepted.revisionId, 'unique-edit');
    expect(accepted.queueId, first.queueId);
    expect(accepted.attachments.single.id, file);
    expect(
      await app.db.query('SELECT message_id FROM attachment_uses WHERE attachment_id=? ORDER BY message_id', [file]),
      unorderedEquals([
        {'message_id': first.messageId},
        {'message_id': 'pending:${first.submissionId}'},
      ]),
    );
    expect(accepted.references, first.references);
    expect((await app.call('PATCH', path, body: edited)).statusCode, 409);
    expect((await state()).toJson(), next.toJson());
    final observer = await fixture.observe();
    final originals = await observer.query(
      'SELECT content,cursor,id FROM messages WHERE session_id=? ORDER BY cursor',
      [sid],
    );
    expect(originals[1], {'content': 'accepted replacement', 'cursor': 2, 'id': first.messageId});
    expect(await observer.query("SELECT text FROM conversation_chunks WHERE text='queued'"), isEmpty);
    expect(
      await observer.query("SELECT text FROM conversation_chunks WHERE text='accepted replacement'"),
      hasLength(1),
    );
    expect(
      (await app.call(
        'DELETE',
        '/api/sessions/$sid/queue/${next.queue[1].queueId}',
        body: {'conversation_revision': next.revision},
      )).statusCode,
      200,
    );
    await app.claude.replyNext('first-answer');
    await app.claude.waitForNextRequest();
    final running = await state();
    expect(
      (await app.call('PATCH', path, body: {...edited, 'conversation_revision': running.revision})).statusCode,
      409,
    );
    expect((await state()).toJson(), running.toJson());
    final request = await app.claude.replyNext('second-answer');
    expect(request.text, contains('accepted replacement'));
    expect(request.text, isNot(contains('removed')));
    expect((await app.claude.replyNext('third-answer')).text, contains('survivor'));
    await awaitTeamState(
      () async => (await state()).submissions.last.workState == ConversationWorkState.completed ? true : null,
      'queue settled',
    );
    await app.runtime.sessionService.getSession(sid);
    expect(app.claude.requests, hasLength(3));
  });
  test('reopens exact retry and fork boundaries', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch();
    final sid = await app.newSoloSession();
    final observer = await fixture.observe();
    final draft = await app.call(
      'POST',
      '/api/sessions/$sid/attachments',
      body: {
        'filename': 'shared.txt',
        'mediaType': 'text/plain',
        'size': 6,
        'contentBase64': base64Encode(utf8.encode('shared')),
      },
    );
    final file = (jsonDecode(await draft.readAsString()) as Map)['id'] as String;
    for (final input in ['first-history', 'second-history']) {
      await app.webExchange(
        sid,
        input,
        'answer-$input',
        attachments: input == 'first-history'
            ? [
                {'id': file},
              ]
            : [],
      );
      await app.idle(sid);
    }
    await app.send(sid, 'failed-input', attachment: file);
    await app.claude.loseProcessDuringRequest();
    final state = await awaitTeamState(() async {
      final stored = await app.runtime.sessionService.getConversationState(sid);
      return stored.submissions.last.workState == ConversationWorkState.failed ? stored : null;
    }, 'failed request');
    final failed = state.submissions.last;
    final originals = await app.runtime.messageService.getMessages(sid);
    final second = state.submissions[1];
    final boundary = originals.firstWhere((m) => m.id == second.messageId);
    final answer = originals[boundary.cursor];
    Future<Response> branch(TeamServe instance, String kind, String mutation, {String? text, String? source}) =>
        instance.call(
          'POST',
          '/api/sessions/$sid/messages/${source ?? (kind == 'fork' ? answer.id : boundary.id)}/branch',
          body: {'kind': kind, 'mutation_id': mutation, 'conversation_revision': state.revision, 'message': ?text},
        );
    await observer.execute("ALTER TABLE messages ADD CONSTRAINT branch_refusal CHECK (content<>'blocked-copy')");
    final before = await observer.query('SELECT id FROM sessions');
    await expectLater(
      branch(app, 'edit', 'cut', text: 'blocked-copy'),
      throwsA(isA<Object>().having((e) => e.toString(), 'check constraint', contains('23514'))),
    );
    expect(await observer.query('SELECT id FROM sessions'), unorderedEquals(before));
    expect((await app.runtime.sessionService.getConversationState(sid)).findBranch('cut'), isNull);
    await observer.execute('ALTER TABLE messages DROP CONSTRAINT branch_refusal');
    expect((await branch(app, 'fork', 'missing', source: failed.messageId)).statusCode, 409);
    final fork = await branch(app, 'fork', 'fork-key');
    final body = await fork.readAsString();
    expect(fork.statusCode, 201, reason: body);
    final child = (jsonDecode(body) as Map)['destinationSessionId'] as String;
    final copies = await app.runtime.messageService.getMessages(child);
    expect(copies.map((m) => m.id), originals.take(4).map((m) => m.id));
    expect(copies.map((m) => m.createdAt), originals.take(4).map((m) => m.createdAt));
    expect(copies.map((m) => m.cursor), [1, 2, 3, 4]);
    expect(
      await observer.query('SELECT turn_id FROM conversation_attempts WHERE session_id=? AND answer_id IS NOT NULL', [
        child,
      ]),
      hasLength(2),
    );
    expect(await observer.query("SELECT text FROM conversation_chunks WHERE text='first-history'"), hasLength(2));
    Future<Response> retry(TeamServe target) => target.call(
      'POST',
      '/api/sessions/$sid/attempts/${failed.attemptId}/retry',
      body: {'mutation_id': 'retry-operation'},
    );
    final replay = await retry(app);
    expect(replay.statusCode, 202, reason: await replay.readAsString());
    expect((await app.claude.replyNext('repaired')).text, contains('failed-input'));
    final retried = await awaitTeamState(() async {
      final updated = await app.runtime.sessionService.getConversationState(sid);
      return updated.submissions.last.workState == ConversationWorkState.completed ? updated : null;
    }, 'retry completed');
    expect(retried.submissions.last.attemptId, isNot(failed.attemptId));
    expect(retried.submissions.last.attachments.single.id, file);
    expect(failed.attachments.single.id, file);
    expect(retried.submissions.last.admittedContext!.toJson(), failed.admittedContext!.toJson());
    final edit = await app.call(
      'POST',
      '/api/sessions/$sid/messages/${boundary.id}/branch',
      body: {
        'kind': 'edit',
        'mutation_id': 'edit-key',
        'message': 'revised-turn',
        'conversation_revision': retried.revision,
      },
    );
    expect(edit.statusCode, 201);
    final edited = (jsonDecode(await edit.readAsString()) as Map)['destinationSessionId'] as String;
    final wire = await app.claude.replyNext('edited-answer');
    expect(wire.text, contains('revised-turn'));
    expect(wire.text, isNot(contains('second-history')));
    await app.idle(edited);
    expect((await app.runtime.messageService.getMessages(edited)).map((m) => m.content), [
      'first-history',
      'answer-first-history',
      'revised-turn',
      'edited-answer',
    ]);
    await app.runtime.sessionService.getSession(edited);
    await app.close();
    final restored = await fixture.launch(initialize: false);
    expect((await retry(restored)).statusCode, 200);
    expect((await branch(restored, 'fork', 'fork-key')).statusCode, 201);
    expect((await branch(restored, 'edit', 'edit-key', text: 'revised-turn')).statusCode, 201);
    expect((await branch(restored, 'edit', 'edit-key', text: 'different')).statusCode, 409);
    await restored.runtime.sessionService.deleteSession(child);
    expect((await branch(restored, 'fork', 'fork-key')).statusCode, 409);
    expect(await restored.runtime.sessionService.getSession(child), isNull);
    final files = restored.runtime.messageService.conversations!.attachments!;
    expect(utf8.decode((await files.open(edited, file)).bytes), 'shared');
    await expectLater(files.open(child, file), throwsStateError);
    expect(restored.claude.requests, isEmpty);
    expect((await restored.runtime.messageService.getMessages(edited)).first.id, originals.first.id);
  });
  test('recovers the exact turn', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch();
    final sid = await app.newSoloSession();
    final observer = await fixture.observe();
    final store = TurnStateStore.postgres(app.db);
    final start = DateTime.now().toUtc();
    await store.set(sid, 'old', start);
    await store.set(sid, 'next', start);
    await store.delete(sid, turnId: 'old', startedAt: start);
    await store.delete(sid, turnId: 'next', startedAt: start.add(const Duration(seconds: 1)));
    expect((await store.getAll())[sid], (turnId: 'next', startedAt: start));
    await app.send(sid, 'interrupted');
    await app.claude.waitForNextRequest();
    final claim = (await app.runtime.sessionService.getConversationState(sid)).submissions.single;
    expect((await store.getAll())[sid]!.turnId, claim.turnId);
    await app.send(sid, 'unsent');
    final unsent = (await app.runtime.sessionService.getConversationState(sid)).queue.single;
    final initial = await observer.query('SELECT submission_id,claim FROM conversation_work WHERE session_id=?', [sid]);
    await observer.execute(
      "ALTER TABLE turn_markers ADD CONSTRAINT refuse_reservation CHECK (turn_id='${claim.turnId}')",
    );
    await app.claude.replyNext('ok');
    await awaitTeamState(
      () async =>
          (await app.runtime.sessionService.getConversationState(sid)).findSubmission(unsent.submissionId)!.workState ==
              ConversationWorkState.held
          ? true
          : null,
      'reservation refused',
    );
    expect(app.claude.requests, hasLength(1));
    expect(
      await observer.query('SELECT turn_id FROM conversation_attempts WHERE request_id=?', [unsent.messageId]),
      isEmpty,
    );
    await observer.execute('ALTER TABLE turn_markers DROP CONSTRAINT refuse_reservation');
    await app.runtime.sessionService.getSession(sid);
    await store.set(sid, 'orphan', start);

    await app.close();
    for (final record in initial) {
      await observer.execute('UPDATE conversation_work SET claim=? WHERE session_id=? AND submission_id=?', [
        record['claim'],
        sid,
        record['submission_id'],
      ]);
    }
    await observer.execute(
      "CREATE FUNCTION fail_ack() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RAISE EXCEPTION ''ack failed''; END'",
    );
    await observer.execute(
      'CREATE TRIGGER refuse_ack BEFORE DELETE ON turn_markers FOR EACH ROW EXECUTE FUNCTION fail_ack()',
    );
    final restarted = await fixture.launch(initialize: false);
    expect(await observer.query("SELECT * FROM turn_markers WHERE turn_id='orphan'"), hasLength(1));
    await observer.execute('DROP TRIGGER refuse_ack ON turn_markers');
    final awakened = await restarted.call('GET', '/api/sessions/$sid/conversation-state');
    expect(awakened.statusCode, 200);
    final recovered = await restarted.runtime.sessionService.getConversationState(sid);
    expect(recovered.findSubmission(claim.submissionId)!.workState, ConversationWorkState.completed);
    final held = recovered.findSubmission(unsent.submissionId)!;
    expect(held.workState, ConversationWorkState.held);
    expect(held.messageId, unsent.messageId);
    expect(restarted.claude.requests, isEmpty);
    expect(restarted.runtime.server!.turns.consumeRecoveryNotice(sid), isTrue);
    expect(restarted.runtime.server!.turns.consumeRecoveryNotice(sid), isFalse);
    await restarted.close();
    final ready = await fixture.launch(initialize: false);
    expect(await observer.query('SELECT * FROM turn_markers'), isEmpty);
    expect(ready.runtime.server!.turns.consumeRecoveryNotice(sid), isTrue);
    expect((await ready.call('GET', '/api/sessions/$sid/conversation-state')).statusCode, 200);
    final state = await ready.runtime.sessionService.getConversationState(sid);
    final release = {'conversation_revision': state.revision};
    final path = '/api/sessions/$sid/queue/release';
    expect((await ready.call('POST', path, body: release)).statusCode, 202);
    await ready.claude.waitForNextRequest();
    expect((await ready.call('POST', path, body: release)).statusCode, 409);
    final observed = await ready.claude.replyNext('explicit survivor');
    expect(observed.text, contains('unsent'));
    await awaitTeamState(
      () async =>
          (await ready.runtime.sessionService.getConversationState(sid))
                  .findSubmission(unsent.submissionId)!
                  .workState ==
              ConversationWorkState.completed
          ? true
          : null,
      'explicit settlement',
    );
    expect(ready.claude.requests, hasLength(1));
    expect(ready.directory.listSync(recursive: true).where((file) => file.path.endsWith('/turn_state.json')), isEmpty);
  });
  test('settles by attempt through the web observer without loading historical submissions or display records', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final proxy = await PostgresWireCut.listen(PostgresCut.commitReply);
    addTearDown(proxy.close);
    final backend = await fixture.open(
      initialize: true,
      dsn: Uri.parse(fixture.dsn).replace(port: proxy.port).toString(),
    );
    final observer = await fixture.observe();
    final app = TeamServe(fixture.root);
    addTearDown(app.close);
    await app.restart(dreaming: false, backend: backend, operatorApprovals: true);
    for (final (pairs, records) in [(100, 0), (100, 1000), (10000, 1000)]) {
      final tag = '$pairs-$records';
      final sid = await app.newSoloSession();
      expect((await app.send(sid, 'active$tag')).statusCode, 200);
      await app.claude.waitForNextRequest();
      expect((await app.send(sid, 'next$tag')).statusCode, 202);
      await app.retainEarlierRecords(sid, records);
      // Put the admitted requests after the synthetic history so queue dispatch can recover them from the tail.
      await observer.execute('UPDATE messages SET cursor=cursor+? WHERE session_id=?', [pairs * 2, sid]);
      await observer.execute(
        """INSERT INTO messages(session_id,lifetime,id,cursor,role,content,created_at)
           SELECT ?,0,'older'||i,i,case when i%2=1 then 'user' else 'assistant' end,
           repeat(md5(i::text),case when i=1 then 262145 else 32 end),'2026-01-01T00:00:00.000000Z'
           FROM generate_series(1,?::int) i""",
        [sid, pairs * 2],
      );
      await observer.execute('UPDATE sessions SET last_cursor=? WHERE id=?', [pairs * 2 + 2, sid]);
      await observer.execute('ANALYZE messages');
      await observer.execute(
        """INSERT INTO conversation_attempts(turn_id,session_id,lifetime,request_id,submission_id,revision_id,intent,answer_id,completion_position)
           SELECT 'other'||i,?,0,'older'||(2*i-1),'prior'||i,'before','loaded','older'||(2*i),i
           FROM generate_series(1,?::int) i""",
        [sid, pairs],
      );
      await observer.execute(
        """WITH seed AS MATERIALIZED (SELECT claim::jsonb AS body FROM conversation_work
             WHERE session_id=? AND submission_id=?)
           INSERT INTO conversation_work(session_id,lifetime,submission_id,request_id,claim)
           SELECT ?,0,'prior'||i,'older'||(2*i-1),(body || jsonb_build_object(
             'submissionId','prior'||i,'messageId','older'||(2*i-1),'turnId','other'||i,'workState','completed',
             'message',repeat(md5((2*i-1)::text),case when i=1 then 262145 else 32 end)))::text
           FROM seed CROSS JOIN generate_series(1,?::int) i""",
        [sid, 'active$tag', sid, pairs],
      );
      final original = await observer.query(
        "SELECT octet_length(claim) AS bytes FROM conversation_work WHERE session_id=? AND submission_id='prior1'",
        [sid],
      );
      expect(original.single['bytes'], greaterThan(8 * 1024 * 1024));
      await observer.execute('ANALYZE conversation_work');
      final plan = await observer.query(
        """EXPLAIN (ANALYZE,BUFFERS,COSTS OFF)
           SELECT (SELECT claim FROM conversation_work
             WHERE session_id=s.id AND lifetime=s.lifetime AND submission_id=live.id)
           FROM sessions s CROSS JOIN LATERAL
           jsonb_array_elements_text(conversation_state::jsonb->'dispatchIds') live(id) WHERE s.id=?""",
        [sid],
      );
      final access = plan.map((row) => row.values.single as String).join('\n');
      expect(access, contains('Index Scan using conversation_work_pkey'));
      expect(access, contains('rows=1 loops=2'));
      expect(access, isNot(contains('Seq Scan on conversation_work')));
      final start = proxy.responseBytes;
      final dispatch = await app.runtime.sessionService.getDispatchState(sid);
      expect(dispatch.submissions.map((item) => item.submissionId), ['active$tag', 'next$tag']);
      final before = proxy.responseBytes;
      final claimRead = before - start;
      expect(claimRead, inInclusiveRange(1, 16 * 1024));
      await app.claude.replyNext('settled-$tag');
      await app.claude.waitForNextRequest();
      final dispatched = proxy.responseBytes;
      final next = await app.claude.replyNext(
        'queued-$tag',
        beforeReply: (process) => app.completeToolsAndApproval(process, sid, 'next$tag', observer),
      );
      expect(next.text, contains('next$tag'));
      await awaitTeamState(() async {
        final rows = await observer.query(
          "SELECT claim::jsonb->>'workState' AS state FROM conversation_work WHERE session_id=? AND submission_id=?",
          [sid, 'next$tag'],
        );
        return rows.single['state'] == 'completed' ? true : null;
      }, 'web observer finished queued delivery');
      final bytes = proxy.responseBytes - before;
      final settlement = proxy.responseBytes - dispatched;
      print(
        'Pairs=$pairs earlier records=$records dispatch view $claimRead bytes, both web settlements and queued dispatch $bytes bytes, '
        'final callbacks and settlement $settlement bytes. Plan: $access',
      );
      expect(settlement, inInclusiveRange(1, 64 * 1024));
      // Dispatching a second turn also reads the bounded automatic provider recovery window.
      expect(bytes, lessThan(2 * 1024 * 1024));
      final statuses = await observer.query(
        "SELECT count(*) AS completed FROM conversation_work WHERE session_id=? AND claim::jsonb->>'workState'='completed'",
        [sid],
      );
      expect(statuses.single['completed'], pairs + 2);
      if (records == 0) {
        expect((await app.send(sid, 'active$tag')).statusCode, 200);
        expect((await app.send(sid, 'conflicting', submission: 'active$tag')).statusCode, 409);
        expect(app.claude.requests, hasLength(2));
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a turn transfers the same bytes however much tool output the conversation already holds', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final proxy = await PostgresWireCut.listen(PostgresCut.commitReply);
    addTearDown(proxy.close);
    final backend = await fixture.open(
      initialize: true,
      dsn: Uri.parse(fixture.dsn).replace(port: proxy.port).toString(),
    );
    final observer = await fixture.observe();
    final app = TeamServe(fixture.root);
    addTearDown(app.close);
    await app.restart(dreaming: false, backend: backend, operatorApprovals: true);
    final transferred = <int, int>{};
    for (final records in [0, 1000]) {
      final sid = await app.newSoloSession();
      expect((await app.send(sid, 'first$records')).statusCode, 200);
      await app.claude.replyNext('answered first');
      await app.idle(sid);
      await app.retainEarlierRecords(sid, records);
      final before = proxy.responseBytes + proxy.requestBytes;
      expect((await app.send(sid, 'measured$records')).statusCode, 200);
      await app.claude.replyNext(
        'answered',
        beforeReply: (process) => app.completeToolsAndApproval(process, sid, 'measured$records', observer),
      );
      await awaitTeamState(() async {
        final rows = await observer.query(
          "SELECT claim::jsonb->>'workState' AS state FROM conversation_work WHERE session_id=? AND submission_id=?",
          [sid, 'measured$records'],
        );
        return rows.single['state'] == 'completed' ? true : null;
      }, 'measured turn settled');
      transferred[records] = proxy.responseBytes + proxy.requestBytes - before;
      final state = await app.idle(sid);
      final ids = state.records.map((record) => record.id);
      expect(ids.take(records), [for (var i = 0; i < records; i++) 'earlier$i']);
      expect(
        ids.skip(records),
        unorderedEquals([
          for (final step in ['first', 'second', 'approval']) 'measured$records-$step',
        ]),
      );
      if (records == 0) continue;
      final measured = state.submissions.last;
      await expectLater(
        ConversationService(
          sessions: app.runtime.sessionService,
          messages: app.runtime.messageService,
          turns: app.runtime.server!.turns,
          mutations: SessionMutationCoordinator(),
          ownerWorkspaceDir: app.directory.path,
        ).recordToolTransition(
          sessionId: sid,
          attemptId: measured.attemptId!,
          turnId: measured.turnId!,
          toolId: 'earlier0',
          toolName: 'Bash',
          state: ConversationRecordState.running,
        ),
        throwsA(isA<ConversationMutationException>().having((e) => e.code, 'code', 'HISTORY_IDENTITY_CONFLICT')),
      );
      expect((await app.idle(sid)).toJson(), state.toJson());
    }
    print('Bytes for one turn by earlier display records: $transferred');
    expect(transferred[1000]! - transferred[0]!, lessThan(32 * 1024));
  });

  test('ends an unconfirmed approval on restart and leaves earlier display records unchanged', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch();
    final sid = await app.newSoloSession();
    expect((await app.send(sid, 'first')).statusCode, 200);
    await app.claude.replyNext('answered first');
    await app.idle(sid);
    await app.retainEarlierRecords(sid, 2);
    final sessions = app.runtime.sessionService;
    final settled = await sessions.getConversationState(sid);
    final owner = settled.submissions.single;
    await sessions.updateConversationState(
      sid,
      settled.putRecord(
        ConversationDisplayRecord(
          id: 'approval',
          attemptId: owner.attemptId!,
          turnId: owner.turnId!,
          kind: ConversationRecordKind.approval,
          state: ConversationRecordState.resolving,
          label: 'Bash',
          createdAt: owner.createdAt,
          updatedAt: owner.updatedAt,
        ),
      ),
    );
    await app.close();

    final restarted = await fixture.launch(initialize: false);
    expect((await restarted.call('GET', '/api/sessions/$sid/conversation-state')).statusCode, 200);
    final recovered = await restarted.runtime.sessionService.getConversationState(sid);
    expect(recovered.records.last.state, ConversationRecordState.unavailable);
    expect(recovered.records.last.result, 'Decision delivery could not be confirmed after restart');
    expect(
      recovered.records.take(2).map((record) => record.toJson()),
      settled.records.map((record) => record.toJson()),
    );
    expect(recovered.records, hasLength(3));
  });

  test('retains tool and approval callbacks arriving after cancellation', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch();
    final observer = await fixture.observe();
    final sid = await app.newSoloSession();
    expect((await app.send(sid, 'cancelled')).statusCode, 200);
    await app.claude.waitForNextRequest();
    expect((await app.send(sid, 'waiting')).statusCode, 202);
    app.claude.requests.single.process.useTool('open', input: {'command': 'sleep 60'});
    await observer.awaitRecords(sid, {'open': 'running'});
    final sessions = app.runtime.sessionService;
    final turns = app.runtime.server!.turns;
    final turn = (await sessions.getDispatchState(sid)).findSubmission('cancelled')!.turnId!;
    await turns.executions.runners
        .singleWhere((runner) => runner.isActiveTurn(sid, turn))
        .cancelTurnById(sid, turn, TurnCancelReason.automationCancel, enforceCanCancel: false);
    await observer.awaitRecords(sid, {'open': 'failed'});
    final live = await sessions.getDispatchState(sid);
    expect(
      live.submissions.single.submissionId,
      'waiting',
      reason: 'the live view no longer holds the cancelled claim',
    );

    final callbacks = ConversationService(
      sessions: sessions,
      messages: app.runtime.messageService,
      turns: turns,
      mutations: SessionMutationCoordinator(),
      ownerWorkspaceDir: app.directory.path,
    );
    await callbacks.retainRuntimeToolEvent(
      sid,
      turn,
      ToolResultEvent(toolId: 'open', output: 'too late', isError: false),
    );
    await callbacks.retainRuntimeToolEvent(
      sid,
      turn,
      ToolUseEvent(toolId: 'late', toolName: 'Bash', input: {'command': 'ls'}),
    );
    await callbacks.retainRuntimeToolEvent(
      sid,
      turn,
      ToolResultEvent(toolId: 'late', output: 'finished anyway', isError: false),
    );
    await callbacks.retainRuntimeApproval(
      RuntimeToolApprovalRequest(
        sessionId: sid,
        turnId: turn,
        requestId: 'late-approval',
        action: 'Bash',
        target: const {'command': 'git push'},
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
      ),
    );
    await callbacks.closeRuntimeApproval(sid, turn, 'late-approval', false, false);
    await callbacks.retainRuntimeToolEvent(
      sid,
      'unknown-turn',
      ToolUseEvent(toolId: 'foreign', toolName: 'Bash', input: const {}),
    );

    final state = await sessions.getConversationState(sid);
    expect(state.submissions.map((item) => item.workState), [
      ConversationWorkState.cancelled,
      ConversationWorkState.held,
    ]);
    expect(
      {for (final record in state.records) record.id: record.state},
      {
        'open': ConversationRecordState.failed,
        'late': ConversationRecordState.succeeded,
        'late-approval': ConversationRecordState.rejected,
      },
    );
    expect(state.findRecord('late')!.result, contains('finished anyway'));
    expect(
      {for (final record in state.records) (record.turnId, record.attemptId)},
      {(turn, state.submissions.first.attemptId)},
    );
    expect((await sessions.getDispatchState(sid)).submissions.single.submissionId, 'waiting');
  });

  for (final (name, output, stored) in [
    ('a NUL', 'a\u0000b', 'a\uFFFDb'),
    ('half a surrogate pair', 'a\uD83Db', 'a\uFFFDb'),
    ('an emoji across the display limit', '${'x' * (64 * 1024 - 1)}\u{1F600}', 'x\uFFFD\n[Display payload truncated]'),
  ]) {
    test('settles and dispatches the next message after a tool prints $name', () async {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final app = await fixture.launch();
      final observer = await fixture.observe();
      final sid = await app.newSoloSession();
      expect((await app.send(sid, 'binary')).statusCode, 200);
      await app.claude.waitForNextRequest();
      app.claude.requests.single.process
        ..useTool('first', input: {'command': 'print $output'})
        ..finishTool('first', output)
        ..useTool('second', input: {'command': 'pwd'})
        ..finishTool('second', 'printed');
      await observer.awaitRecords(sid, {'first': 'succeeded', 'second': 'succeeded'});
      await app.claude.replyNext('answered');
      final state = await app.idle(sid);
      expect(state.findRecord('first')!.result, contains(stored));
      expect((await app.send(sid, 'following')).statusCode, 200);
      await app.claude.waitForNextRequest();
      await app.claude.replyNext('answered again');
      expect((await app.idle(sid)).submissions, hasLength(2));
    });
  }

  test('settles by attempt', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch();
    final sid = await app.newSoloSession();
    final observer = await fixture.observe();
    final counted = _CountingBackend(app.db);
    final messages = MessageService(
      baseDir: app.directory.path,
      conversations: PostgresConversations(counted, language: 'simple'),
    );
    Future<String> admit(String turn) async => (await TurnCompletion.admit(
      messages,
      sessionId: sid,
      turnId: turn,
      content: 'input-$turn',
      metadata: null,
      submissionId: turn,
      replayScope: null,
    )).id;
    Future<void> settle(String turn, String request, {String? answer}) async {
      await TurnCompletion.persistSuccess(
        messages,
        sessionId: sid,
        requestId: request,
        turnId: turn,
        answer: answer ?? 'answer-$turn',
      );
    }

    for (final pairs in [100, 10000]) {
      final early = await admit('early$pairs');
      await observer.execute(
        """INSERT INTO messages(session_id,lifetime,id,cursor,role,content,created_at)
      SELECT ?,0,'older'||i,i+?::bigint,'assistant',repeat(md5(i::text),32),'2026-01-01T00:00:00.000000Z'
      FROM generate_series(?::int,?::int) i""",
        [sid, pairs == 100 ? 1 : 6, pairs == 100 ? 1 : 201, pairs * 2],
      );
      await observer.execute('UPDATE sessions SET last_cursor=? WHERE id=?', [pairs * 2 + (pairs == 100 ? 1 : 6), sid]);
      await observer.execute(
        """INSERT INTO conversation_attempts(turn_id,session_id,lifetime,request_id,submission_id,revision_id,intent,answer_id,completion_position)
      SELECT 'other'||i,?,0,'older'||(2*i-1),'prior'||i,'before','loaded','older'||(2*i),case when i<=100 then i else i+2 end FROM generate_series(?::int,?::int) i""",
        [sid, pairs == 100 ? 1 : 101, pairs],
      );
      final late = await admit('late$pairs');
      expect(
        (await observer.query('SELECT sum(octet_length(content)) AS bytes FROM messages')).single['bytes'] as int,
        greaterThan(pairs == 100 ? 0 : 8 * 1024 * 1024),
      );
      await observer.execute('ANALYZE messages');
      await observer.execute('ANALYZE conversation_attempts');
      final selection = await observer.query(
        'EXPLAIN (ANALYZE,BUFFERS,COSTS OFF) SELECT coalesce(max(completion_position),0)+1 FROM conversation_attempts WHERE session_id=? AND lifetime=0',
        [sid],
      );
      final allocator = selection.map((row) => row.values.single as String).join('\n');
      expect(allocator, contains('attempt_completion_idx'));
      expect(allocator, isNot(contains('Seq Scan')));
      expect(allocator, contains('rows=1 loops=1'));
      final plan = await observer.query(
        'EXPLAIN (ANALYZE,BUFFERS,COSTS OFF) SELECT id,content FROM messages WHERE session_id=? AND lifetime=0 AND id=?',
        [sid, early],
      );
      final lines = plan.map((row) => row.values.single as String).join('\n');
      expect(lines, contains('Index Scan'));
      expect(lines, isNot(contains('Seq Scan')));
      expect(lines, contains('rows=1 loops=1'));
      expect(lines, isNot(contains('Rows Removed by Filter')));
      final before = counted.reads;
      await expectLater(
        TurnCompletion.persistSuccess(
          messages,
          sessionId: sid,
          requestId: late,
          turnId: 'late$pairs',
          answer: 'stale',
          expectedLifetime: 1,
        ),
        throwsStateError,
      );
      await settle('late$pairs', late);
      await settle('early$pairs', early);
      final selects = counted.reads - before;
      expect(selects, inInclusiveRange(1, 23));
      final payloads = await observer.query(
        'SELECT sum(octet_length(content)) AS bytes,count(*) AS rows FROM messages WHERE session_id=? AND id IN (?,?,(SELECT answer_id FROM conversation_attempts WHERE session_id=? AND turn_id=?),(SELECT answer_id FROM conversation_attempts WHERE session_id=? AND turn_id=?))',
        [sid, early, late, sid, 'early$pairs', sid, 'late$pairs'],
      );
      expect(payloads.single['rows'], 4);
      expect(payloads.single['bytes'] as int, lessThan(100));
      print(
        'Pairs=$pairs reverse settlement reads=$selects selected originals=${payloads.single} endpoint plan=$lines allocator=$allocator',
      );
      await settle('early$pairs', early);
      await expectLater(settle('early$pairs', early, answer: 'conflict'), throwsStateError);
      await expectLater(settle('late$pairs', early), throwsStateError);
      final rows = await observer.query(
        "SELECT * FROM conversation_attempts WHERE session_id=? AND turn_id NOT LIKE 'other%' ORDER BY completion_position",
        [sid],
      );
      expect(rows.last['request_id'], early);
      expect(rows[rows.length - 2]['request_id'], late);
      for (final (i, row) in rows.indexed) {
        expect(row['completion_position'], (i < 2 ? 100 : 10000) + i + 1);
        final id = row['answer_id']! as String;
        final msg = (await messages.getMessage(sid, id))!;
        expect(TurnCompletion.decode(msg.metadata)!.requestId, row['request_id']);
        expect((await messages.getMessage(sid, row['request_id']! as String))!.content, 'input-${row['turn_id']}');
      }
    }
    for (final status in [TurnStatus.cancelled, TurnStatus.failed]) {
      final turn = status.name;
      final request = await admit(turn);
      for (var i = 0; i < 2; i++) {
        await TurnCompletion.persistFailure(
          messages,
          sessionId: sid,
          requestId: request,
          turnId: turn,
          status: status,
          content: 'refused-$turn',
        );
      }
      await expectLater(settle(turn, request), throwsStateError);
    }
    expect(await observer.query("SELECT id FROM messages WHERE content LIKE 'refused-%'"), hasLength(2));
    expect(
      await observer.query(
        'SELECT * FROM conversation_attempts WHERE completion_position IS NOT NULL AND revision_id!=?',
        ['before'],
      ),
      hasLength(4),
    );
    final refusing = await admit('index-refusal');
    await observer.execute(
      "ALTER TABLE conversation_chunks ADD CONSTRAINT refuse_terminal CHECK (text<>'not-indexable')",
    );
    await expectLater(
      settle('index-refusal', refusing, answer: 'not-indexable'),
      throwsA(isA<Object>().having((e) => e.toString(), 'constraint', contains('23514'))),
    );
    expect(await observer.query("SELECT id FROM messages WHERE content='not-indexable'"), isEmpty);
    expect(await observer.query("SELECT text FROM conversation_chunks WHERE text='not-indexable'"), isEmpty);
    expect(
      (await observer.query("SELECT answer_id FROM conversation_attempts WHERE turn_id='index-refusal'"))
          .single['answer_id'],
      isNull,
    );
    for (final cut in [PostgresCut.commitRequest, PostgresCut.commitReply]) {
      final installation = await TestPostgresInstallation.create(addTearDown);
      final proxy = await PostgresWireCut.listen(cut);
      addTearDown(proxy.close);
      final validated = Completer<void>();
      final lock = PostgresInterlock(
        reconcile: (db) async {
          await PostgresConversations.reconcileSettlements(db);
          if (proxy.intercepted.isCompleted && !validated.isCompleted) validated.complete();
        },
      );
      final backend = await installation.open(
        initialize: true,
        dsn: Uri.parse(installation.dsn).replace(port: proxy.port).toString(),
        writer: lock,
      );
      final independent = await installation.observe();
      final server = TeamServe(installation.root);
      addTearDown(server.close);
      await server.restart(dreaming: false, backend: backend);
      final id = await server.newSoloSession();
      await server.send(id, 'cut-request');
      await server.claude.waitForNextRequest();
      proxy.armAfter = 'UPDATE conversation_attempts SET answer_id';
      await server.claude.replyNext('cut-original');
      await proxy.intercepted.future.timeout(const Duration(seconds: 10));
      proxy.disconnect();
      await validated.future.timeout(const Duration(seconds: 10));
      await awaitTeamState(() async => lock.isReady ? true : null, 'successor owner');
      final linked = cut == PostgresCut.commitReply;
      final row = (await independent.query(
        'SELECT * FROM conversation_attempts JOIN provider_operations USING(session_id,lifetime,turn_id) WHERE session_id=?',
        [id],
      )).single;
      expect(row['answer_id'], linked ? isNotNull : isNull);
      expect(row['completion_position'], linked ? 1 : null);
      expect(row['dispatch'], linked ? 'confirmed' : 'uncertain');
      expect(
        await independent.query("SELECT id FROM messages WHERE content='cut-original'"),
        hasLength(linked ? 1 : 0),
      );
      expect(
        await independent.query("SELECT text FROM conversation_chunks WHERE text='cut-original'"),
        hasLength(linked ? 1 : 0),
      );
      expect(await independent.query('SELECT id FROM usage_events WHERE session_id=?', [id]), hasLength(1));
      await PostgresConversations.reconcileSettlements(backend);
      expect(server.claude.requests, hasLength(1));
      await server.close();
    }
  });
  test('isolates a pending provider effect', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch();
    final sid = await app.newSoloSession();
    final observer = await fixture.observe();
    final owner = PostgresConversations(app.db, language: 'simple');
    await app.send(sid, 'effect-private-prompt');
    await app.claude.waitForNextRequest();
    final claim = (await app.runtime.sessionService.getConversationState(sid)).submissions.single;
    final id = claim.turnId!;
    final pending = (await owner.inspectProvider(id))!;
    expect(pending.state, 'claimed');
    expect(pending.toString(), isNot(contains(claim.message)));
    expect(
      (await observer.query('SELECT target FROM provider_operations WHERE turn_id=?', [id])).single['target'],
      pending.target,
    );
    await expectLater(owner.claimProvider(sid, id, claim.messageId, 'changed'), throwsStateError);
    await owner.reconcileProviders();
    final unknown = (await owner.inspectProvider(id))!;
    expect(unknown.state, 'uncertain');
    Future<Object> resolve({String? proof, String? target, bool noEffect = false, bool fenced = false}) =>
        owner.resolveProvider(
          unknown,
          operationId: id,
          target: target ?? unknown.target,
          receipt: proof,
          noEffect: noEffect,
          excludedLateCompletion: fenced,
        );
    await expectLater(resolve(), throwsStateError);
    await expectLater(resolve(noEffect: true), throwsStateError);
    await expectLater(resolve(proof: 'receipt', target: 'different'), throwsStateError);
    expect(await owner.inspectProvider(id), unknown);
    await expectLater(app.runtime.sessionService.deleteSession(sid), throwsStateError);
    expect(await owner.inspectProvider(id), unknown);
    final other = await app.newSoloSession();
    final independent = await TurnCompletion.admit(
      app.runtime.messageService,
      sessionId: other,
      turnId: 'other',
      content: 'other-request',
    );
    await owner.claimProvider(other, 'other', independent.id, 'independent');
    await owner.reconcileProviders();
    final interrupted = (await owner.inspectProvider('other'))!;
    final released = await owner.resolveProvider(
      interrupted,
      operationId: 'other',
      target: interrupted.target,
      noEffect: true,
      excludedLateCompletion: true,
    );
    expect(released.state, 'resumable');
    expect((await owner.inspectProvider(id)), unknown);
    await expectLater(
      TurnCompletion.persistSuccess(
        app.runtime.messageService,
        sessionId: other,
        turnId: 'other',
        requestId: independent.id,
        answer: 'delayed',
      ),
      throwsStateError,
    );

    const delayedId = 'd5e634c3-5680-47d0-81d0-a208504dff48';
    final accepted = await resolve(proof: delayedId);
    await expectLater(
      app.runtime.messageService.insertMessageWithIdentity(
        sessionId: sid,
        messageId: delayedId,
        role: 'assistant',
        content: 'too-late',
        createdAt: DateTime.now(),
        expectedLifetime: 0,
        settlement: (
          requestId: claim.messageId,
          turnId: id,
          completed: true,
          findingsScope: 'personal',
          encode: (position) => TurnCompletion.encode(claim.messageId, id, TurnStatus.completed, position: position),
        ),
      ),
      throwsStateError,
    );
    expect(await resolve(proof: delayedId), accepted);
    await expectLater(resolve(proof: 'conflicting'), throwsStateError);
    await expectLater(resolve(noEffect: true, fenced: true), throwsStateError);
    await app.claude.replyNext('too-late');
    await awaitTeamState(
      () async =>
          (await app.runtime.sessionService.getConversationState(sid)).submissions.single.workState ==
              ConversationWorkState.failed
          ? true
          : null,
      'stale callback',
    );
    expect(await observer.query("SELECT id FROM messages WHERE content='too-late'"), isEmpty);
    final stale = await app.call(
      'POST',
      '/api/sessions/$sid/attempts/${claim.attemptId}/retry',
      body: {'mutation_id': 'do-not-repeat'},
    );
    expect(stale.statusCode, 409);
    expect(await owner.inspectProvider(id), accepted);
    expect((await app.send(other, 'fresh')).statusCode, 200);
    await app.claude.replyNext('fresh-answer');
    await app.idle(other);
    expect(app.claude.requests, hasLength(2));
    expect(await observer.query("SELECT id FROM messages WHERE content='delayed'"), isEmpty);
    expect(await owner.inspectProvider('other'), released);
    final gated = await app.newSoloSession();
    Future<void>? stopping;
    await observer.transaction((tx) async {
      await tx.execute('LOCK TABLE provider_operations IN ACCESS EXCLUSIVE MODE');
      expect((await app.send(gated, 'cancel before dispatch')).statusCode, 200);
      await awaitTeamState(
        () async =>
            (await tx.query(
              "SELECT true FROM pg_locks WHERE relation='provider_operations'::regclass AND NOT granted LIMIT 1",
            )).isEmpty
            ? null
            : true,
        'claim delivery barrier',
      );
      final turn =
          (await tx.query('SELECT turn_id FROM conversation_attempts WHERE session_id=?', [gated])).single['turn_id']
              as String;
      stopping = app.runtime.server!.turns.executions.runners
          .singleWhere((runner) => runner.isActiveTurn(gated, turn))
          .cancelTurnById(gated, turn, TurnCancelReason.automationCancel, enforceCanCancel: false)
          .then((_) {});
      await Future<void>.delayed(Duration.zero);
    });
    await stopping!;
    await awaitTeamState(
      () async =>
          (await app.runtime.sessionService.getConversationState(gated)).submissions.single.workState ==
              ConversationWorkState.cancelled
          ? true
          : null,
      'cancelled reservation',
    );
    expect(app.claude.requests, hasLength(2));
    expect(
      (await observer.query('SELECT answer_id,completion_position FROM conversation_attempts WHERE session_id=?', [
        gated,
      ])).single['completion_position'],
      isNull,
    );
    expect(
      await observer.query("SELECT id FROM messages WHERE session_id=? AND role='assistant'", [gated]),
      hasLength(1),
    );
  });
  test('rechecks grants during continuity', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.launch();
    await app.message('current thread only');
    final turn = await app.reply('authorized private original');
    final observer = await fixture.observe();
    expect(
      (await observer.query(
        "SELECT count(*) AS total FROM messages m JOIN conversation_attempts a ON (m.session_id,m.lifetime,m.id)=(a.session_id,a.lifetime,a.request_id) WHERE content LIKE '%current thread only%' AND a.answer_id IS NOT NULL",
      )).single['total'],
      1,
    );
    final channel = await app.session(firstThread);
    expect(turn.text, contains(alexOne));
    await app.message('next from another member', sender: alexTwo);
    final hot = await app.reply('second answer');
    expect(hot.text, contains(alexTwo));
    expect(hot.text, isNot(contains('current thread only')));
    await app.runtime.sessionService.getSession(channel.id);
    await app.close();
    final restored = await fixture.launch(initialize: false);
    restored.nativeId = app.nativeId;
    final provenance = restored.channels.findingsProvenance(channel, alexOne)!;
    final grant = restored.channels.currentReplayScope(provenance)!;
    final wire = ContinuityClaudeWire(restored.directory);
    var allowed = true;
    Future<({TurnOutcome outcome, String text, List<Map<String, dynamic>> blocks})> dispatch(
      String input, {
      String? native,
      bool revoke = false,
    }) async {
      final harness = wire.harness();
      try {
        final runner = TurnRunner(
          harness: harness,
          sessions: restored.runtime.sessionService,
          messages: restored.runtime.messageService,
          behavior: BehaviorFileService(workspaceDir: restored.directory.path, personalMemoryEnabled: false),
          turnLimits: const TurnLimitsConfig.defaults(),
          providerId: 'claude',
          currentChannelReplayScope: (context) => allowed ? restored.channels.currentReplayScope(context) : null,
        );
        final turn = await runner.reserveTurn(
          channel.id,
          provenance: provenance,
          requestProviderSessionResume: native == null,
          providerSessionId: native,
        );
        final service = restored.runtime.messageService;
        final message = await TurnCompletion.admit(
          service,
          sessionId: channel.id,
          turnId: turn,
          content: input,
          metadata: channelMessageMetadata(alexOne, 'Alex', []),
          replayScope: grant,
        );
        final entry = await channelTurnEntry(service, active: message, staged: [], replayScope: grant);
        runner.executeTurn(channel.id, turn, [entry], source: 'channel');
        if (revoke) {
          await wire.waitForNextRequest();
          allowed = false;
        }
        final result = runner.waitForOutcome(channel.id, turn);
        if (native == 'different' || !allowed && !revoke) {
          final outcome = await result;
          await runner.waitForExecutionSettled(channel.id, turn);
          return (outcome: outcome, text: '', blocks: <Map<String, dynamic>>[]);
        }
        final recorded = await wire.drive(result, 'response-$input', inputTokens: 10, outputTokens: 4);
        await runner.waitForExecutionSettled(channel.id, turn);
        return recorded;
      } finally {
        await harness.dispose();
      }
    }

    final fresh = await dispatch('fresh request');
    expect(fresh.outcome.status, TurnStatus.completed, reason: fresh.outcome.errorMessage);
    expect(fresh.text, allOf(contains('authorized private original'), contains(alexOne), contains(alexTwo)));
    final native = fresh.outcome.providerSessionId!;
    final active = await dispatch('native follow-up', native: native);
    expect(active.text, allOf(contains('native follow-up'), isNot(contains('current thread only'))));
    expect(wire.arguments.last, containsAllInOrder(['--resume', native]));
    final stale = await dispatch('incompatible', native: 'different');
    expect(stale.outcome.status, TurnStatus.failed);
    expect(wire.requests, hasLength(2));
    final revoked = await dispatch('revoked', revoke: true);
    expect(revoked.outcome.status, TurnStatus.failed);
    expect(revoked.outcome.responseText, isNull);
    expect((await dispatch('denied')).outcome.status, TurnStatus.failed);
    expect(wire.requests, hasLength(3));
    final summaryApp = restored;
    await summaryApp.message('release changed to Friday', thread: secondThread);
    await summaryApp.reply('Friday recorded');
    final synthetic = await summaryApp.session(secondThread);
    final first = (await summaryApp.runtime.messageService.getMessages(synthetic.id)).first;
    for (final detail in ['earlier', 'later']) {
      await summaryApp.message(List.filled(700, detail).join(' '), thread: secondThread, sender: alexTwo);
      await summaryApp.reply('recorded $detail');
    }
    var sequence = summaryApp.nativeId;
    await summaryApp.runtime.sessionService.getSession(synthetic.id);
    await summaryApp.close();
    Future<TeamServe> cold(String subject) async {
      final next = await fixture.launch(initialize: false);
      next.nativeId = sequence;
      await next.message(subject, thread: secondThread);
      sequence = next.nativeId;
      await next.claude.waitForNextRequest();
      return next;
    }

    final prompt = await cold('which day now?');
    expect(jsonEncode(prompt.claude.requests.single.frame), contains('previous_summary'));
    await prompt.claude.replyNext(
      '',
      structured: {
        'statements': [
          {
            'kind': 'decision',
            'text': 'trusted-Friday',
            'source_ids': [first.id],
          },
        ],
      },
      inputTokens: 10,
      outputTokens: 5,
    );
    final summarized = await prompt.reply('Friday');
    expect(summarized.text, contains('trusted-Friday'));
    expect(prompt.claude.requests, hasLength(2));
    await prompt.runtime.sessionService.getSession(synthetic.id);
    await prompt.close();
    final known = await cold('confirm date later');
    final replayed = await known.reply('still Friday');
    expect(replayed.text, contains('trusted-Friday'));
    expect(known.claude.requests, hasLength(1));
    await known.runtime.messageService.replaceMessageWithIdentity(
      sessionId: synthetic.id,
      messageId: first.id,
      content: 'revised source Monday',
      metadata: first.metadata,
      expectedLifetime: 0,
    );
    await known.close();
    final changed = await cold('what changed?');
    final synthesis = jsonEncode(changed.claude.requests.single.frame);
    expect(
      synthesis,
      allOf(contains('previous_summary'), contains('revised source Monday'), isNot(contains('trusted-Friday'))),
    );
    await observer.execute(
      "ALTER TABLE conversation_artifacts ADD CONSTRAINT refuse_summary CHECK (payload NOT LIKE '%new-Monday%')",
    );
    await changed.claude.replyNext(
      '',
      structured: {
        'statements': [
          {
            'kind': 'decision',
            'text': 'new-Monday',
            'source_ids': [first.id],
          },
        ],
      },
      inputTokens: 10,
      outputTokens: 5,
    );
    final failed = await changed.reply('Missing coverage.');
    expect(failed.text, isNot(anyOf(contains('trusted-Friday'), contains('new-Monday'))));
    expect(failed.text, contains('Recovery gap'));
    expect(changed.claude.requests, hasLength(2));
    expect(
      await observer.query("SELECT session_id FROM conversation_artifacts WHERE payload LIKE '%new-Monday%'"),
      isEmpty,
    );
    await observer.execute('ALTER TABLE conversation_artifacts DROP CONSTRAINT refuse_summary');
    final solo = await changed.newSoloSession();
    final work = await changed.directory.createTemp('admitted-project-');
    final project = await changed.runtime.projectService.create(name: 'deferred-context', localPath: work.path);
    Future<ConversationState> state() => changed.runtime.sessionService.getConversationState(solo);
    Future<int> stage(int revision, String? id, String directory) async => (await changed.call(
      'PATCH',
      '/api/sessions/$solo/context',
      body: {'conversation_revision': revision, 'project_id': id, 'directory': directory, 'provider': 'claude'},
    )).statusCode;
    expect(await stage((await state()).revision, project.id, work.path), 200);
    expect((await changed.send(solo, 'active grant')).statusCode, 200);
    await changed.claude.waitForNextRequest();
    expect((await changed.send(solo, 'deferred grant')).statusCode, 202);
    final queued = await state();
    expect(await stage(queued.revision, null, changed.directory.path), 409);
    expect((await state()).toJson(), queued.toJson());
    expect(queued.queue.single.admittedContext!.directory, work.resolveSymbolicLinksSync());
    await work.rename('${work.path}-moved');
    await changed.claude.replyNext('active done');
    final held = await awaitTeamState(() async {
      final s = await state();
      return s.submissions.last.workState == ConversationWorkState.held ? s : null;
    }, 'missing directory held');
    expect(held.submissions.last.turnId, isNull);
    expect(changed.claude.requests, hasLength(3));
    expect(
      (await changed.call(
        'POST',
        '/api/sessions/$solo/queue/release',
        body: {'conversation_revision': held.revision},
      )).statusCode,
      409,
    );
    expect(changed.claude.requests, hasLength(3));
    expect((await state()).toJson(), held.toJson());
    await changed.runtime.sessionService.getSession(synthetic.id);
    expect(
      (await changed.runtime.messageService.getMessages(channel.id)).map((m) => m.content),
      isNot(contains('response-revoked')),
    );
  });
}

final class _CountingBackend implements DatabaseBackend {
  new(this._inner);

  final PostgresBackend _inner;
  int reads = 0;

  @override
  Future<void> close() => _inner.close();

  @override
  Future<int> execute(String sql, [List<Object?> args = const []]) => _inner.execute(sql, args);

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> args = const []]) {
    reads++;
    return _inner.query(sql, args);
  }

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend) action) => _inner.transaction((_) => action(this));

  @override
  Future<DatabaseStatement> prepare(String sql) => _inner.prepare(sql);
}
