@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show initEmbeddedTemplates, resetTemplates;
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation, PostgresWireCut, PostgresCut;
import 'package:test/test.dart';

import 'conversation_operations_fixture.dart';
import 'team_conversations_fixture.dart';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('the current conversation view transfers the same bytes however long the history', () async {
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
    final sid = await app.newSoloSession();
    final sessions = app.runtime.sessionService;
    expect((await app.send(sid, 'settled')).statusCode, 200);
    await app.claude.replyNext('answered');
    final settled = (await app.idle(sid)).submissions.single;
    expect((await app.send(sid, 'active')).statusCode, 200);
    await app.claude.waitForNextRequest();
    app.claude.requests.last.process.requestApproval('decision');
    await observer.awaitRecords(sid, {'decision': 'pending'});
    expect((await app.send(sid, 'next')).statusCode, 202);
    for (final (id, message, commit, work) in [
      (
        'uncertain',
        '11111111-1111-4111-8111-111111111111',
        SubmissionCommitState.committed,
        ConversationWorkState.uncertain,
      ),
      (
        'integrity',
        '22222222-2222-4222-8222-222222222222',
        SubmissionCommitState.integrityFailed,
        ConversationWorkState.held,
      ),
    ]) {
      final claim = ConversationSubmissionClaim(
        submissionId: id,
        revisionId: 'rev-$id',
        messageId: message,
        payloadDigest: 'sha256:$id',
        message: id,
        commitState: commit,
        workState: work,
        createdAt: settled.createdAt,
        updatedAt: settled.updatedAt,
      );
      await sessions.updateConversationState(
        sid,
        (await sessions.getConversationState(sid)).put(claim),
        original: (claim: claim, metadata: jsonEncode({'submissionId': id})),
      );
    }

    final read = <({Map<String, dynamic> body, int size, int transferred})>[];
    Future<Map<String, dynamic>> get(String query) async {
      final before = proxy.responseBytes;
      final response = await app.call('GET', '/api/sessions/$sid/conversation-state$query');
      final text = await response.readAsString();
      expect(response.statusCode, 200);
      final body = jsonDecode(text) as Map<String, dynamic>;
      if (query.isNotEmpty) read.add((body: body, size: text.length, transferred: proxy.responseBytes - before));
      return body;
    }

    await get('?view=current');
    await app.retainEarlierRecords(sid, 1000);
    await observer.execute(
      """INSERT INTO messages(session_id,lifetime,id,cursor,role,content,created_at)
         SELECT ?,0,'older'||i,1000+i,'user',repeat('x',2048),'2026-01-01T00:00:00.000000Z'
         FROM generate_series(1,1000) i""",
      [sid],
    );
    await observer.execute(
      """INSERT INTO conversation_work(session_id,lifetime,submission_id,request_id,claim)
         SELECT session_id,0,'prior'||i,'older'||i,(claim::jsonb || jsonb_build_object(
           'submissionId','prior'||i,'messageId','older'||i,'message',repeat('x',2048)))::text
         FROM conversation_work CROSS JOIN generate_series(1,1000) i WHERE session_id=? AND submission_id='settled'""",
      [sid],
    );
    await get('?view=current');

    final [short, long] = read;
    print(
      'Current view: ${short.size} and ${long.size} characters, ${short.transferred} and ${long.transferred} bytes',
    );
    for (final field in ['submissions', 'queue', 'records', 'next_context', 'current_context', 'telemetry']) {
      expect(long.body[field], short.body[field], reason: field);
    }
    expect(long.body.keys, short.body.keys);
    expect(
      {for (final item in long.body['submissions'] as List) (item as Map)['submissionId']: item['workState']},
      {'active': 'running', 'next': 'queued', 'uncertain': 'uncertain', 'integrity': 'held'},
    );
    expect((long.body['records'] as List).map((item) => (item as Map)['id']), ['decision']);
    expect(long.size - short.size, lessThan(64));
    expect(long.transferred - short.transferred, lessThan(1024));

    final full = await get('');
    expect(full['submissions'], hasLength(1005));
    expect(full['records'], hasLength(1001));
  });
}
