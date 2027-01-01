@Tags(['integration'])
library;

import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/concurrency/session_mutation_coordinator.dart';
import 'package:dartclaw_runtime/src/conversation/inbox_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show PostgresCut, PostgresWireCut, TestPostgresInstallation;
import 'package:test/test.dart';

void main() {
  test('lists attention and changes the inbox without loading stored request text', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final proxy = await PostgresWireCut.listen(PostgresCut.commitReply);
    addTearDown(proxy.close);
    final conversations = PostgresConversations(
      await fixture.open(initialize: true, dsn: Uri.parse(fixture.dsn).replace(port: proxy.port).toString()),
      language: 'english',
    );
    final observer = await fixture.observe();
    final sessions = SessionService(baseDir: fixture.root.path, conversations: conversations);
    final inbox = ConversationInboxService(
      sessions: sessions,
      messages: MessageService(baseDir: fixture.root.path, conversations: conversations),
      mutations: SessionMutationCoordinator(),
    );
    final at = DateTime.utc(2026);
    ConversationSubmissionClaim claim(String detail, ConversationWorkState state) => ConversationSubmissionClaim(
      submissionId: 'original',
      revisionId: 'revision',
      messageId: '11111111-1111-4111-8111-111111111111',
      attemptId: 'attempt',
      payloadDigest: 'sha256:original',
      message: 'request',
      detail: detail,
      commitState: SubmissionCommitState.committed,
      workState: state,
      createdAt: at,
      updatedAt: at,
    );
    final measured = <({int events, int bytes})>[];
    var known = 0;
    for (final prior in [100, 2000]) {
      final session = await sessions.createSession();
      final running = claim('', ConversationWorkState.running);
      await sessions.updateConversationState(
        session.id,
        (await sessions.getConversationState(session.id)).put(running),
        original: (claim: running, metadata: jsonEncode({'submissionId': 'original'})),
      );
      await sessions.updateConversationState(
        session.id,
        (await sessions.getConversationState(session.id))
            .put(claim('provider refused', ConversationWorkState.failed))
            .putRecord(
              ConversationDisplayRecord(
                id: 'approval-$prior',
                attemptId: 'attempt',
                turnId: 'turn',
                kind: ConversationRecordKind.approval,
                label: 'Write a file',
                state: ConversationRecordState.expired,
                createdAt: at,
                updatedAt: at.add(const Duration(minutes: 1)),
              ),
            ),
      );
      await observer.execute(
        """INSERT INTO messages(session_id,lifetime,id,cursor,role,content,created_at)
           SELECT ?,0,md5(i::text)::uuid::text,i+1,'user',repeat('older',400),'2026-01-01T00:00:00.000000Z' FROM generate_series(1,?::int) i""",
        [session.id, prior],
      );
      await observer.execute(
        """INSERT INTO conversation_work(session_id,lifetime,submission_id,request_id,claim)
           SELECT session_id,0,'prior'||i,md5(i::text)::uuid::text,(claim::jsonb || jsonb_build_object(
             'submissionId','prior'||i,'messageId',md5(i::text)::uuid::text,'attemptId','other'||i,'workState','completed',
             'message',repeat(md5(i::text),case when i=1 then 262145 else 32 end)))::text
           FROM conversation_work CROSS JOIN generate_series(1,?::int) i WHERE session_id=? AND submission_id='original'""",
        [prior, session.id],
      );
      // Dart stores a NUL and half an emoji as escapes that PostgreSQL refuses to decode, returned field or not.
      final cut = claim('provider\u0000refused', ConversationWorkState.failed).copyWith(message: 'cut \ud83d \u0000');
      await observer.execute("UPDATE conversation_work SET claim=? WHERE session_id=? AND submission_id='original'", [
        jsonEncode(cut.toJson()),
        session.id,
      ]);
      known += prior + 2;

      final before = proxy.responseBytes;
      final page = await inbox.attention(limit: 200);
      measured.add((events: known, bytes: proxy.responseBytes - before));
      print('Attention events=$known page ${measured.last.bytes} bytes');
      final view = await sessions.getAttentionView(session.id);
      final full = (await sessions.getConversationState(session.id)).attentionView;
      expect(view.submissions, [
        for (final item in full.submissions)
          (
            submissionId: item.submissionId,
            attemptId: item.attemptId,
            messageId: item.messageId,
            workState: item.workState,
            detail: item.detail?.replaceAll('\u0000', '\ufffd'),
            updatedAt: item.updatedAt,
          ),
      ]);
      expect(view.records.single.toJson(), full.records.single.toJson());
      expect(view.revision, full.revision);
      expect((page.total, page.unreadTotal), (known, prior + 2));
      final record = page.items.singleWhere((item) => item.recordId == 'approval-$prior');
      expect((record.messageId, record.status), (running.messageId, 'expired'));
      final failed = page.items.singleWhere(
        (item) => item.sessionId == session.id && item.eventId == 'submission:original',
        orElse: () => fail('The failed request is not listed'),
      );
      expect((failed.title, failed.detail, failed.occurredAt), ('Conversation failed', 'provider\ufffdrefused', at));
      final marking = proxy.responseBytes;
      final marked = await inbox.markAttentionRead(
        sessionId: session.id,
        expectedRevision: record.revision,
        eventId: record.eventId,
      );
      final dismissing = proxy.responseBytes;
      final dismissed = await inbox.dismissAttention(
        sessionId: session.id,
        expectedRevision: marked.revision,
        eventId: 'submission:prior1',
      );
      final dismissedAt = proxy.responseBytes;
      expect((marked.code, dismissed.code), ('ATTENTION_READ', 'ATTENTION_DISMISSED'));
      final after = await inbox.attention();
      expect((after.total, after.unreadTotal), (known - 1, 0));
      known -= 1;

      await sessions.updateConversationState(
        session.id,
        (await sessions.getConversationState(
          session.id,
        )).put(claim('done', ConversationWorkState.completed).copyWith(updatedAt: at.add(const Duration(seconds: 1)))),
      );
      await observer.execute('UPDATE sessions SET last_cursor=? WHERE id=?', [prior + 1, session.id]);
      final newest =
          (await observer.query('SELECT id FROM messages WHERE session_id=? AND cursor=?', [
                session.id,
                prior + 1,
              ])).single['id']!
              as String;
      final reading = proxy.responseBytes;
      final read = await inbox.advanceRead(
        sessionId: session.id,
        expectedRevision: dismissed.revision + 1,
        visibleMessageId: newest,
        foreground: true,
      );
      final settling = proxy.responseBytes;
      final settled = await inbox.settleMany([(sessionId: session.id, expectedRevision: read.revision)]);
      final restoring = proxy.responseBytes;
      final restored = await inbox.restore(session.id, settled.single.revision);
      final restoredAt = proxy.responseBytes;
      expect((read.code, settled.single.code, restored.code), ('READ_ADVANCED', 'SETTLED', 'RESTORED'));
      final changes = [
        (name: 'mark read', bytes: dismissing - marking, limit: 16 * 1024 + 512 * prior),
        (name: 'dismiss', bytes: dismissedAt - dismissing, limit: 16 * 1024 + 512 * prior),
        (name: 'advance read', bytes: settling - reading, limit: 16 * 1024),
        (name: 'settle', bytes: restoring - settling, limit: 16 * 1024 + 512 * prior),
        (name: 'restore', bytes: restoredAt - restoring, limit: 16 * 1024),
      ];
      print('Inbox changes prior=$prior $changes');
      for (final (:name, :bytes, :limit) in changes) {
        expect(bytes, inInclusiveRange(1, limit), reason: name);
      }
      expect((await sessions.getConversationState(session.id)).submissions, hasLength(prior + 1));
      expect((await sessions.getConversationState(session.id)).records, hasLength(1));
    }
    for (final (:events, :bytes) in measured) {
      expect(bytes, inInclusiveRange(1, 16 * 1024 + 512 * events));
    }
  });
}
