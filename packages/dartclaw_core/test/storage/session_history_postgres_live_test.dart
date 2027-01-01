@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show RecordingDatabaseBackend, TestPostgresInstallation;
import 'package:test/test.dart';

void main() {
  late TestPostgresInstallation fixture;
  late PostgresBackend writer;
  late PostgresBackend reader;
  late SessionService sessions;
  late MessageService messages;
  late String baseDir;
  final rowsRead = <Map<String, Object?>>[];

  Future<void> open({bool initialize = false}) async {
    writer = await fixture.open(initialize: initialize);
    final observed = RecordingDatabaseBackend(writer, onRows: rowsRead.addAll);
    final conversations = PostgresConversations(observed, language: 'simple');
    sessions = SessionService(baseDir: baseDir, conversations: conversations);
    messages = MessageService(
      baseDir: baseDir,
      conversations: conversations,
      retentionForSession: sessions.retentionFor,
    );
    addTearDown(messages.dispose);
  }

  Future<void> restart() async {
    await writer.close();
    await open();
  }

  setUp(() async {
    rowsRead.clear();
    fixture = await TestPostgresInstallation.create(addTearDown);
    baseDir = '${fixture.root.path}/sessions';
    await open(initialize: true);
    reader = await fixture.observe();
  });

  test('finds the group thread any member or agent holds, until its route is retired', () async {
    const group = 'spaces/A_B';
    const thread = 'spaces/A_B/threads/T%1';
    final key = SessionKey.groupPerMember(
      agentId: 'ana',
      channelType: 'googlechat',
      groupId: group,
      peerId: 'users/1',
      threadId: thread,
    );
    await sessions.getOrCreateMainSession();
    await sessions.getOrCreateByKey(key, type: SessionType.channel);
    Future<bool> has(String groupId, String threadId) =>
        sessions.hasGroupThread(channelType: 'googlechat', groupId: groupId, threadId: threadId);

    await restart();
    expect(await has(group, thread), isTrue);
    expect(await has('spaces/OTHER', thread), isFalse);
    expect(await has(group, 'spaces/A_B/threads/T'), isFalse);
    await sessions.removeKeyMapping(key);
    expect(await has(group, thread), isFalse);
  });

  // ADR-073 requires all durable originals and private state to reopen without the session tree.
  test('checks session storage authority', () async {
    final session = await sessions.getOrCreateMainSession();
    final created = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'Cinnabar');
    await restart();
    expect((await sessions.getByKey('main'))?.id, session.id);
    expect((await messages.getMessage(session.id, created.id))?.createdAt.toUtc(), created.createdAt.toUtc());
    expect((await reader.query('SELECT lifetime,last_cursor FROM sessions')).single, {'lifetime': 0, 'last_cursor': 1});
    expect((await reader.query('SELECT message_id,session_id,user_id FROM conversation_chunks')).single, {
      'message_id': ConversationIndexProjection.documentId(session.id, created.id),
      'session_id': ConversationIndexProjection.scopeId(session.id, 0),
      'user_id': 'owner',
    });
    final sentinel = File('$baseDir/00000000-0000-4000-8000-000000000001/meta.json');
    await sentinel.parent.create(recursive: true);
    await sentinel.writeAsString('legacy');
    expect(await sessions.getSession('00000000-0000-4000-8000-000000000001'), isNull);
    expect((await sessions.listSessions()).single.id, session.id);
    expect(await sentinel.readAsString(), 'legacy');
    expect(Directory('$baseDir/${session.id}').existsSync(), isFalse);

    for (final ddl in [
      'ALTER TABLE conversation_artifacts DROP CONSTRAINT conversation_artifacts_session_id_fkey',
      'ALTER TABLE messages DROP CONSTRAINT messages_pkey CASCADE',
      'DROP INDEX sessions_route_idx',
      'DROP INDEX messages_position_idx',
      'DROP INDEX conversation_chunks_scope_idx',
      'ALTER TABLE conversation_attempts DROP CONSTRAINT conversation_attempts_session_id_lifetime_request_id_fkey',
      'ALTER TABLE sessions ALTER COLUMN lifetime DROP NOT NULL',
      'ALTER TABLE messages ALTER COLUMN cursor DROP NOT NULL',
    ]) {
      await writer.close();
      await reader.execute(ddl);
      final before = await reader.query('SELECT * FROM sessions');
      await expectLater(fixture.open(), throwsA(isA<SchemaIncompatibleException>()));
      expect(await reader.query('SELECT * FROM sessions'), before);
      await reader.close();
      fixture = await TestPostgresInstallation.create(addTearDown);
      await open(initialize: true);
      reader = await fixture.observe();
    }
  });

  test('resolves active keys', () async {
    final keys = {
      'main': SessionType.main,
      SessionKey.dmShared(): SessionType.channel,
      SessionKey.dmPerContact(peerId: 'a'): SessionType.channel,
      SessionKey.dmPerChannelContact(channelType: 'slack', peerId: 'a'): SessionType.channel,
      SessionKey.groupShared(channelType: 'slack', groupId: 'g'): SessionType.channel,
      SessionKey.groupPerMember(channelType: 'slack', groupId: 'g', peerId: 'a'): SessionType.channel,
      for (final thread in ['t1', 't2'])
        SessionKey.groupShared(channelType: 'slack', groupId: 'g', threadId: thread): SessionType.channel,
      SessionKey.cronSession(jobId: 'job'): SessionType.cron,
      SessionKey.taskSession(taskId: 'work'): SessionType.task,
      SessionKey.logicalAgentSession(agentId: 'first', conversationId: 'handle'): SessionType.logicalAgent,
    };
    final ids = <String, String>{};
    await Future.wait([
      for (final key in keys.keys)
        () async {
          final results = await Future.wait(List.generate(4, (_) => sessions.getOrCreateByKey(key, type: keys[key]!)));
          expect(results.map((s) => s.id).toSet(), hasLength(1));
          ids[key] = results.first.id;
        }(),
    ]);
    expect(ids.values.toSet(), hasLength(keys.length));
    final web = await sessions.createSession();
    const branchId = '00000000-0000-4000-8000-000000000022';
    final branches = await Future.wait(List.generate(3, (_) => sessions.createSessionWithIdentity(id: branchId)));
    final branch = branches.first;
    expect(branches.map((s) => s.createdAt).toSet(), hasLength(1));
    final retry = await sessions.createSessionWithIdentity(id: branch.id);
    expect(web.id, isNot(branch.id));
    expect(retry.id, branch.id);
    await expectLater(sessions.createSessionWithIdentity(id: branch.id, provider: 'other'), throwsStateError);
    final handle = keys.keys.last;
    await sessions.removeKeyMapping(handle);
    await restart();
    expect(await sessions.getByKey('absent'), isNull);
    expect(await sessions.getByKey(handle), isNull);
    for (final key in keys.keys.where((key) => key != handle)) {
      expect((await sessions.getOrCreateByKey(key, type: keys[key]!)).id, ids[key]);
    }
    final hidden = {ids[handle], ids[SessionKey.taskSession(taskId: 'work')]};
    expect(
      (await sessions.listSessions()).map((s) => s.id),
      unorderedEquals({...ids.values, web.id, branch.id}..removeAll(hidden)),
    );
    expect(
      (await sessions.listSessions(types: [SessionType.logicalAgent, SessionType.task])).map((s) => s.id),
      unorderedEquals(hidden),
    );
    final held = (await reader.query('SELECT id FROM sessions')).length;
    await reader.execute("ALTER TABLE sessions ADD CONSTRAINT reject_route CHECK (route_key <> 'reject')");
    await expectLater(sessions.getOrCreateByKey('reject'), throwsA(isA<StorageQueryException>()));
    expect(await sessions.getByKey('reject'), isNull);
    expect(await reader.query('SELECT id FROM sessions'), hasLength(held));
  });

  test('preserves metadata and route evidence', () async {
    const workspace = AgentWorkspace(agentId: 'amber', directory: '/srv/agents/amber/workspace');
    final key = SessionKey.dmShared(agentId: 'amber');
    const first = (row: AllowlistRowRef(ChannelType.slack, AllowlistKind.dm, 'alpha'), recipientId: 'U8');
    const second = (row: AllowlistRowRef(ChannelType.slack, AllowlistKind.dm, 'beta'), recipientId: 'U8');
    Future<Session> resolve(ChannelDmRoute route) => sessions.getOrCreateCollapsedDm(
      key,
      route: route,
      workspace: workspace,
      provider: 'synthetic',
      securityProfile: 'restricted',
      executionMode: ExecutionMode.container,
    );
    final id = (await resolve(first)).id;
    await sessions.setAutomaticTitleFallback(id, 'draft');
    final claimed = (await sessions.claimAutomaticTitle(id))!;
    await sessions.updateTitleWithProvenance(id, 'Pinned', provenance: SessionTitleProvenance.manual);
    final now = DateTime.utc(2026, 1, 1);
    final next = await sessions.updateInboxMetadata(
      id: id,
      expectedConversationRevision: 0,
      settledAt: now,
      readMessageCursor: 7,
      attentionReadEventId: 'event',
      dismissedAttentionEventIds: ['ignored'],
    );
    await restart();
    expect(await sessions.applyAutomaticTitle(id, 'obsolete', expectedRevision: claimed.titleRevision), isFalse);
    await expectLater(
      sessions.updateInboxMetadata(id: id, expectedConversationRevision: 0, clearSettledAt: true),
      throwsA(isA<ConversationRevisionMismatch>()),
    );
    final current = (await sessions.getSession(id))!;
    expect(current.toJson(), next.session.toJson());
    expect(current.title, 'Pinned');
    expect(current.titleRevision, 2);
    expect(current.titleProvenance, SessionTitleProvenance.manual);
    expect(current.readMessageCursor, 7);
    expect(current.attentionReadEventId, 'event');
    expect(current.dismissedAttentionEventIds, ['ignored']);
    expect(current.settledAt, now);
    expect(current.workspace, workspace);
    expect(current.executionMode, ExecutionMode.container);
    expect(current.securityProfile, 'restricted');
    expect(current.provider, 'synthetic');
    expect(SessionService.persistedPrincipal(current), 'agent:amber');
    expect((await sessions.getConversationState(id)).revision, 1);
    await expectLater(
      sessions.getOrCreateByKey(
        key,
        type: SessionType.channel,
        workspace: const AgentWorkspace(agentId: 'amber', directory: '/other'),
      ),
      throwsStateError,
    );
    expect(await sessions.readChannelDmRoute(id), first);
    expect((await resolve(second)).id, id);
    expect(await sessions.readChannelDmRoute(id), isNull);
    await restart();
    expect((await resolve(first)).id, id);
    expect(await sessions.readChannelDmRoute(id), isNull);
    expect((await sessions.getSession(id))!.workspace, workspace);
  });

  test('rotates only the expected route', () async {
    final key = SessionKey.groupShared(channelType: 'slack', groupId: 'g', threadId: 'native');
    const workspace = AgentWorkspace(agentId: 'amber', directory: '/srv/agents/amber/workspace');
    final active = await sessions.getOrCreateByKey(
      key,
      type: SessionType.channel,
      workspace: workspace,
      provider: 'synthetic',
      securityProfile: 'strict',
      executionMode: ExecutionMode.container,
    );
    final other = await sessions.getOrCreateMainSession();
    final original = await messages.insertMessage(sessionId: active.id, role: 'user', content: 'Turnstone');
    final pinned = await sessions.getSession(active.id);
    Future<bool> rotate(Session expected, int revision) => sessions.rotateCurrent(expected, expectedRevision: revision);
    Future<void> checkCurrent() async {
      expect((await sessions.getByKey(key))?.id, active.id);
      expect((await sessions.getSession(active.id))?.type, SessionType.channel);
      expect((await reader.query('SELECT id FROM sessions WHERE route_key = ?', [key])).single['id'], active.id);
      expect((await messages.getMessage(active.id, original.id))?.content, 'Turnstone');
      expect(
        await reader.query('SELECT message_id FROM conversation_chunks WHERE session_id=?', ['${active.id}/0']),
        hasLength(1),
      );
    }

    await expectLater(rotate(pinned!, 1), throwsA(isA<ConversationRevisionMismatch>()));
    await expectLater(
      rotate(
        pinned.copyWith(
          workspace: const AgentWorkspace(agentId: 'orange', directory: '/wrong'),
        ),
        0,
      ),
      throwsStateError,
    );
    await checkCurrent();
    await reader.execute(
      "ALTER TABLE sessions ADD CONSTRAINT refuse_replacement CHECK (route_key IS NULL OR id = '${active.id}' OR route_key='main')",
    );
    await expectLater(rotate(pinned, 0), throwsA(isA<StorageQueryException>()));
    await checkCurrent();
    await reader.execute('ALTER TABLE sessions DROP CONSTRAINT refuse_replacement');
    expect(await rotate(pinned, 0), isTrue);
    final successor = (await sessions.getByKey(key))!;
    expect(successor.id, isNot(active.id));
    expect(successor.workspace, workspace);
    expect(successor.provider, active.provider);
    expect(successor.securityProfile, active.securityProfile);
    expect(successor.executionMode, active.executionMode);
    expect(await messages.getMessages(successor.id), isEmpty);
    await expectLater(rotate(pinned, 0), throwsStateError);
    for (final type in [SessionType.cron, SessionType.task, SessionType.logicalAgent]) {
      final scheduled = await sessions.getOrCreateByKey('excluded-${type.name}', type: type);
      await messages.insertMessage(sessionId: scheduled.id, role: 'assistant', content: 'private job');
      await sessions.updateSessionType(scheduled.id, SessionType.archive);
      expect(await sessions.getByKey(scheduled.channelKey!), isNull);
      expect(
        await sessions.readConversationArtifact(scheduled.id, 0, ConversationArtifact.conversationRecovery),
        isNull,
      );
      expect((await sessions.getSession(scheduled.id))!.originType, type);
    }
    await restart();
    expect((await sessions.getByKey(key))?.id, successor.id);
    final prior = (await sessions.getSession(active.id))!;
    expect(prior.type, SessionType.archive);
    expect(prior.originType, SessionType.channel);
    expect(prior.channelKey, key);
    expect(prior.workspace, workspace);
    expect((await messages.getMessages(active.id)).single.id, original.id);
    await expectLater(messages.insertMessage(sessionId: active.id, role: 'user', content: 'late'), throwsStateError);
    expect(await reader.query('SELECT session_id,user_id FROM conversation_chunks'), [
      {'session_id': '${active.id}/0', 'user_id': 'agent:amber'},
    ]);
    expect((await sessions.getByKey('main'))?.id, other.id);

    // Queue rotation between key lookup and a host binding refresh on the same writer.
    final race = await sessions.getOrCreateByKey('race', type: SessionType.channel, provider: 'first');
    Future<bool>? rotating;
    final watched = RecordingDatabaseBackend(
      writer,
      onRows: (_) => rotating ??= sessions.rotateCurrent(race, expectedRevision: 0),
    );
    final competing = SessionService(
      baseDir: baseDir,
      conversations: PostgresConversations(watched, language: 'simple'),
    );
    await expectLater(
      competing.getOrCreateByKey('race', type: SessionType.channel, provider: 'second'),
      throwsStateError,
    );
    expect(await rotating, isTrue);
    expect((await sessions.getSession(race.id))!.type, SessionType.archive);
    expect((await sessions.getByKey('race'))!.id, isNot(race.id));
  });

  test('preserves original identity and cursor order', () async {
    final session = await sessions.createSession();
    final unrelated = await sessions.createSession();
    final id = session.id;
    final at = DateTime.parse('2026-04-04T20:32:00.031521-04:00');
    await reader.execute("ALTER TABLE messages ADD CONSTRAINT refuse_original CHECK (content <> 'Amber')");
    await expectLater(
      messages.insertMessage(sessionId: id, role: 'user', content: 'Amber'),
      throwsA(isA<StorageQueryException>()),
    );
    expect(await reader.query('SELECT id FROM messages'), isEmpty);
    await reader.execute('ALTER TABLE messages DROP CONSTRAINT refuse_original');
    final observer = _Observer();
    messages.registerObserver(observer);
    final original = await messages.insertMessage(sessionId: id, role: 'user', content: 'Amber');
    expect(original.cursor, 1);
    Future<Message> write(String body) => messages.insertMessageWithIdentity(
      sessionId: id,
      messageId: unrelated.id,
      role: 'assistant',
      content: body,
      metadata: '{"sender":"alex","attachmentId":"ref-one","turnId":"turn","requestId":"request"}',
      createdAt: at,
    );
    final second = await write('Blue');
    expect((await write('Blue')).toJson(), second.toJson());
    expect(observer.added, [original.id, second.id]);
    await expectLater(write('conflict'), throwsA(isA<MessageIdentityConflict>()));
    expect((await messages.getMessage(id, unrelated.id))!.content, 'Blue');
    final replacement = await messages.replaceMessageWithIdentity(
      sessionId: id,
      messageId: second.id,
      content: 'Violet',
      metadata: second.metadata,
    );
    expect(replacement.createdAt, at);
    expect(replacement.metadata, second.metadata);
    expect(replacement.cursor, 2);
    expect(replacement.id, second.id);
    expect(replacement.role, 'assistant');
    final rows = [original, replacement];
    for (var i = 3; i <= 7; i++) {
      rows.add(await messages.insertMessage(sessionId: id, role: i.isOdd ? 'user' : 'system', content: 'entry $i'));
    }
    await messages.insertMessage(sessionId: unrelated.id, role: 'user', content: 'private');
    await restart();
    expect((await messages.getMessages(id)).map((row) => row.toJson()), rows.map((row) => row.toJson()));
    expect(await messages.getMessage(unrelated.id, second.id), isNull);
    expect(await messages.getMessagesAfterCursor(id, 7), isEmpty);
    expect(await messages.getMessagesBefore(id, 1), isEmpty);
    expect((await messages.getMessagesPrefix(id, count: 2)).map((m) => m.cursor), [1, 2]);
    expect((await messages.getMessagesTail(id, count: 2)).map((m) => m.cursor), [6, 7]);
    expect((await messages.getMessagesAfterCursor(id, 4)).map((m) => m.cursor), [5, 6, 7]);
    expect((await messages.getMessagesBefore(id, 6, count: 2)).map((m) => m.cursor), [4, 5]);
    bool included(Message value) => value.role != 'system';
    expect((await messages.getMessagesTailWhere(id, count: 2, include: included)).map((m) => m.cursor), [5, 7]);
    expect((await messages.getMessagesBeforeWhere(id, 5, count: 2, include: included)).map((m) => m.cursor), [2, 3]);
    expect(
      (await messages.getMessagesAroundWhere(
        id,
        rows[4].id,
        before: 1,
        after: 1,
        include: included,
      )).map((m) => m.cursor),
      [3, 5, 7],
    );
    expect(await messages.getMessagesAroundWhere(id, rows[3].id, include: included), isEmpty);
    final longId = (await sessions.createSession()).id;
    for (final content in ['head', 'X' * (1024 * 1024), 'tail']) {
      await messages.insertMessage(sessionId: longId, role: 'system', content: content);
    }
    final recovery = await messages.getRecoveryOriginals(longId);
    expect(recovery.complete, isFalse);
    expect(recovery.head.single.content, 'head');
    expect(recovery.tail.single.content, 'tail');
    await expectLater(messages.scanMessages(longId, maxBytes: 512).toList(), throwsStateError);

    // A paused reader must never continue from the same cursor in a replacement lifetime.
    final resetId = (await sessions.createSession()).id;
    Future<void> populate(String label, int size) async {
      for (var i = 0; i < size; i++) {
        await messages.insertMessage(sessionId: resetId, role: 'system', content: label);
      }
    }

    await populate('original', 32);
    final pending = StreamIterator(messages.scanMessages(resetId, maxBytes: 1024 * 1024));
    addTearDown(pending.cancel);
    expect(await pending.moveNext(), isTrue);
    expect(pending.current.content, 'original');
    await sessions.clearCurrentLifetime(resetId, ConversationState(), at);
    await populate('replacement', 33);
    while (await pending.moveNext()) {
      expect(pending.current.content, 'original');
    }
    Future<void> checkRowsRead() async {
      rowsRead.clear();
      expect((await messages.getMessage(id, second.id))!.content, 'Violet');
      expect((await messages.getMessagesBefore(id, 4, count: 2)).map((row) => row.cursor), [2, 3]);
      expect(rowsRead.where((row) => row.containsKey('content')).map((row) => row['id']), [
        second.id,
        rows[2].id,
        second.id,
      ]);
    }

    await checkRowsRead();
    for (var i = 0; i < 32; i++) {
      await messages.insertMessage(sessionId: unrelated.id, role: 'system', content: 'private-$i');
    }
    await checkRowsRead();
    // A decoded unrelated row would throw, even when its content cannot affect the requested window.
    await reader.execute("UPDATE messages SET created_at='unreadable' WHERE session_id <> ? OR cursor=1", [id]);
    expect((await messages.getMessage(id, second.id))?.content, 'Violet');
    expect(
      (await messages.getMessagesAroundWhere(
        id,
        rows[4].id,
        before: 1,
        after: 1,
        include: included,
      )).map((m) => m.cursor),
      [3, 5, 7],
    );
    expect((await messages.getMessagesBeforeWhere(id, 6, count: 1, include: included)).single.id, rows[4].id);
    expect((await messages.getMessagesTailWhere(id, count: 1, include: included)).single.id, rows.last.id);
  });

  test('commits originals with lexical results', () async {
    final session = await sessions.createSession(
      workspace: const AgentWorkspace(agentId: 'amber', directory: '/srv/agents/amber/workspace'),
    );
    final id = session.id;
    final observer = _Observer();
    messages.registerObserver(observer);
    final old = await messages.insertMessage(sessionId: id, role: 'user', content: 'sunstone');
    final lexical = PostgresFtsIndex(reader, table: PostgresFtsTable.conversationChunks, language: 'simple');
    Future<List<String>> hits(String q, {String principal = 'agent:amber'}) async => [
      for (final hit in await lexical.search(q, userId: principal)) hit.id,
    ];
    Future<List<Map<String, Object?>>> originals() =>
        reader.query('SELECT id,cursor,content FROM messages WHERE session_id=? ORDER BY cursor', [id]);
    Future<Message> append() => messages.insertMessage(sessionId: id, role: 'assistant', content: 'moonstone');
    Future<Message> replace() =>
        messages.replaceMessageWithIdentity(sessionId: id, messageId: old.id, content: 'garnet');
    final oldKey = ConversationIndexProjection.documentId(id, old.id);
    expect(await hits('sunstone'), [oldKey]);
    expect(await hits('sunstone', principal: 'owner'), isEmpty);
    await reader.execute("ALTER TABLE conversation_chunks ADD CONSTRAINT refuse_copy CHECK (text='sunstone')");
    await expectLater(append(), throwsA(isA<StorageQueryException>()));
    await expectLater(replace(), throwsA(isA<StorageQueryException>()));
    expect(await originals(), [
      {'id': old.id, 'cursor': 1, 'content': 'sunstone'},
    ]);
    expect(await hits('sunstone'), [oldKey]);
    expect(await hits('garnet'), isEmpty);
    expect(await hits('moonstone'), isEmpty);
    expect(observer.added, [old.id]);
    await reader.execute('ALTER TABLE conversation_chunks DROP CONSTRAINT refuse_copy');
    final next = await append();
    expect(next.cursor, 2);
    expect(await hits('moonstone'), [ConversationIndexProjection.documentId(id, next.id)]);
    expect(observer.added, [old.id, next.id]);
    final replaced = await replace();
    expect(await hits('sunstone'), isEmpty);
    expect(await hits('garnet'), [oldKey]);
    expect((await messages.getMessage(id, replaced.id))!.content, 'garnet');
    expect((await originals()).first['content'], 'garnet');
    final hidden = await messages.insertMessage(sessionId: id, role: 'system', content: 'systemonly');
    expect(await hits('systemonly'), isEmpty);
    expect((await messages.getMessage(id, hidden.id))!.role, 'system');
    final other = await sessions.createSession();
    expect(await messages.getMessage(other.id, replaced.id), isNull);
  });
  test('retires selected lifetimes and branch memberships', () async {
    final source = await sessions.createSession();
    final branch = await sessions.createSession();
    final unrelated = await sessions.createSession();
    final clock = DateTime.utc(2026, 1, 1);
    const next = EffectiveConversationContext(
      projectId: 'work',
      directory: '/srv/project',
      referenceRoot: '/srv/project',
      provider: 'synthetic',
    );
    final before = ConversationState(revision: 4, currentContext: next);
    await sessions.updateConversationState(source.id, before);
    await sessions.updateTitle(source.id, 'Kept');
    await sessions.recordProviderContext(source.id, 0, 'native-proof');
    final first = await messages.insertMessage(
      sessionId: source.id,
      role: 'user',
      content: 'Pangolin',
      metadata: '{"sender":"alex"}',
    );
    final answer = await messages.insertMessage(
      sessionId: source.id,
      role: 'assistant',
      content: 'Osprey',
      metadata: '{"references":["ref"]}',
    );
    Future<Message> copy(Message value) => messages.insertMessageWithIdentity(
      sessionId: branch.id,
      messageId: value.id,
      createdAt: value.createdAt,
      metadata: value.metadata,
      role: value.role,
      content: value.content,
    );
    for (final original in [first, answer]) {
      await copy(original);
      await copy(original);
    }
    await messages.insertMessage(sessionId: source.id, role: 'assistant', content: 'Late');
    final safe = await messages.insertMessage(sessionId: unrelated.id, role: 'assistant', content: 'Otherthread');
    Future<List<String>> targets() async => [
      for (final row in await reader.query('SELECT message_id FROM conversation_chunks ORDER BY id'))
        row['message_id']! as String,
    ];
    Future<void> checkMembership(String id) async {
      final rows = await messages.getMessages(id);
      expect(rows.map((item) => item.id), [first.id, answer.id]);
      expect(rows.map((item) => item.metadata), [first.metadata, answer.metadata]);
      expect(rows.map((item) => item.createdAt.toUtc()), [first.createdAt.toUtc(), answer.createdAt.toUtc()]);
      expect(rows.map((item) => item.cursor), [1, 2]);
      for (final original in rows) {
        expect((await messages.getMessage(id, original.id))?.sessionId, id);
        expect(await targets(), contains(ConversationIndexProjection.documentId(id, original.id)));
      }
    }

    await restart();
    await checkMembership(branch.id);
    final oldTargets = await targets();
    expect(oldTargets, hasLength(6));
    Future<void> clear(ConversationState expected) => sessions.clearCurrentLifetime(source.id, expected, clock);
    await reader.execute('''CREATE FUNCTION reject_retirement() RETURNS trigger LANGUAGE plpgsql AS \$\$
        BEGIN RAISE EXCEPTION 'fixture refused retirement'; END; \$\$''');
    await reader.execute(
      'CREATE TRIGGER refuse_clear BEFORE DELETE ON conversation_chunks FOR EACH ROW EXECUTE FUNCTION reject_retirement()',
    );
    await expectLater(clear(before), throwsA(isA<StorageQueryException>()));
    expect(await targets(), oldTargets);
    expect((await sessions.getConversationState(source.id)).toJson(), before.toJson());
    expect((await messages.getMessages(source.id)).map((m) => m.cursor), [1, 2, 3]);
    await reader.execute('DROP TRIGGER refuse_clear ON conversation_chunks');
    await expectLater(clear(ConversationState(revision: 4, lifetime: 1)), throwsStateError);
    await expectLater(clear(ConversationState(revision: 3)), throwsA(isA<ConversationRevisionMismatch>()));
    expect(await targets(), oldTargets);
    void checkRetirement() {
      expect(rowsRead, isNotEmpty);
      expect(rowsRead.expand((row) => row.keys), isNot(contains(anyOf('content', 'text', 'content_tsv'))));
      expect(rowsRead.toString(), isNot(contains('Otherthread')));
    }

    rowsRead.clear();
    await clear(before);
    checkRetirement();
    final current = await sessions.getConversationState(source.id);
    expect(current.nextContext!.toJson(), next.toJson());
    expect(current.lifetime, 1);
    expect(current.revision, 5);
    expect((await sessions.getSession(source.id))?.title, 'Kept');
    expect(await sessions.takeProviderContext(source.id, 0), isNull);
    expect(await messages.getMessages(source.id), isEmpty);
    expect(await reader.query('SELECT id FROM messages WHERE session_id=?', [source.id]), isEmpty);
    await expectLater(
      messages.insertMessageWithIdentity(
        sessionId: source.id,
        messageId: first.id,
        role: 'user',
        content: 'late',
        createdAt: clock,
        expectedLifetime: 0,
      ),
      throwsStateError,
    );
    await expectLater(sessions.updateConversationState(source.id, before), throwsStateError);
    await expectLater(clear(before), throwsA(isA<ConversationRevisionMismatch>()));
    final fresh = await messages.insertMessage(sessionId: source.id, role: 'user', content: 'freshstart');
    expect(fresh.cursor, 1);
    expect(
      await targets(),
      unorderedEquals([
        ConversationIndexProjection.documentId(branch.id, first.id),
        ConversationIndexProjection.documentId(branch.id, answer.id),
        ConversationIndexProjection.documentId(source.id, fresh.id, lifetime: 1),
        ConversationIndexProjection.documentId(unrelated.id, safe.id),
      ]),
    );
    expect((await messages.getMessages(unrelated.id)).single.id, safe.id);
    await checkMembership(branch.id);

    for (final deleteOriginal in [false, true]) {
      final original = await sessions.createSession();
      final fork = await sessions.createSession();
      for (final dest in [original, fork]) {
        for (final message in [first, answer]) {
          await messages.insertMessageWithIdentity(
            sessionId: dest.id,
            messageId: message.id,
            role: message.role,
            content: message.content,
            metadata: message.metadata,
            createdAt: message.createdAt,
          );
        }
      }
      final removed = deleteOriginal ? original.id : fork.id;
      final kept = deleteOriginal ? fork.id : original.id;
      rowsRead.clear();
      expect(await sessions.deleteSession(removed), 1);
      checkRetirement();
      expect(await reader.query('SELECT id FROM messages WHERE session_id = ?', [removed]), isEmpty);
      expect(await reader.query('SELECT id FROM conversation_chunks WHERE session_id = ?', ['$removed/0']), isEmpty);
      await restart();
      expect(await sessions.getSession(removed), isNull);
      await checkMembership(kept);
    }
    final main = await sessions.getOrCreateMainSession();
    final kept = await messages.insertMessage(sessionId: main.id, role: 'user', content: 'protected');
    await expectLater(sessions.deleteSession(main.id), throwsStateError);
    expect((await sessions.getByKey('main'))?.id, main.id);
    expect((await messages.getMessages(main.id)).single.id, kept.id);
  });
  test('commits display records with their revision and retires them with their lifetime', () async {
    final session = await sessions.createSession();
    final other = await sessions.createSession();
    final at = DateTime.utc(2026, 1, 1);
    ConversationDisplayRecord record(
      String id, {
      ConversationRecordKind kind = ConversationRecordKind.tool,
      ConversationRecordState state = ConversationRecordState.succeeded,
      String turn = 'turn',
    }) => ConversationDisplayRecord(
      id: id,
      attemptId: 'attempt',
      turnId: turn,
      kind: kind,
      state: state,
      label: id,
      result: 'output of $id',
      createdAt: at,
      updatedAt: at,
    );
    Future<bool> waiting() async =>
        (await sessions.inboxSummaries()).singleWhere((row) => row.session.id == session.id).summary.waiting;
    Future<int> stored(String id) async =>
        (await reader.query('SELECT count(*) AS n FROM conversation_records WHERE session_id=?', [id])).single['n']!
            as int;

    // Neither the IDs nor the equal timestamps give the insertion order.
    final pending = record('b', kind: ConversationRecordKind.approval, state: ConversationRecordState.pending);
    var state = ConversationState().putRecord(record('c')).putRecord(pending).putRecord(record('a'));
    await sessions.updateConversationState(session.id, state);
    await sessions.updateConversationState(other.id, ConversationState().putRecord(record('a', turn: 'other')));
    await restart();
    expect((await sessions.getConversationState(session.id)).toJson(), state.toJson());
    expect(await waiting(), isTrue);

    Future<List<String>> read(Iterable<String> named) async => [
      for (final item in (await sessions.getDispatchState(
        session.id,
        recordIds: named,
        pendingApprovals: true,
      )).records)
        item.id,
    ];
    expect(await read([]), ['b']);
    expect(await read(['a']), ['b', 'a']);
    final partial = await sessions.getDispatchState(session.id, recordIds: ['a']);
    expect(partial.records.single.toJson(), record('a').toJson());
    await sessions.updateConversationState(session.id, partial.putRecord(record('d')));
    expect(await waiting(), isTrue, reason: 'the written view did not hold the pending approval');
    state = await sessions.getConversationState(session.id);
    expect(state.records.map((item) => item.id), ['c', 'b', 'a', 'd']);
    final approval = await sessions.getDispatchState(session.id, recordIds: ['b']);
    await sessions.updateConversationState(
      session.id,
      approval.putRecord(pending.copyWith(state: ConversationRecordState.approved)),
    );
    expect(await waiting(), isFalse);
    expect(await read([]), isEmpty);
    state = await sessions.getConversationState(session.id);
    expect(state.records.map((item) => item.state.name), ['succeeded', 'approved', 'succeeded', 'succeeded']);

    await reader.execute("ALTER TABLE conversation_records ADD CONSTRAINT refuse_record CHECK (id<>'refused')");
    await expectLater(
      sessions.updateConversationState(session.id, state.putRecord(record('kept')).putRecord(record('refused'))),
      throwsA(isA<StorageQueryException>()),
    );
    await reader.execute('ALTER TABLE conversation_records DROP CONSTRAINT refuse_record');
    expect((await sessions.getConversationState(session.id)).toJson(), state.toJson());

    await sessions.clearCurrentLifetime(session.id, state, at);
    expect(await stored(session.id), 0);
    await expectLater(sessions.updateConversationState(session.id, state.putRecord(record('late'))), throwsStateError);
    expect((await sessions.getConversationState(session.id)).records, isEmpty);
    expect(await stored(other.id), 1);
    await sessions.deleteSession(other.id);
    expect(await stored(other.id), 0);
  });
  test('fences private and temporary state', () async {
    final session = await sessions.createSession();
    await messages.insertMessage(sessionId: session.id, role: 'user', content: 'visible');
    final retired = await sessions.createSession();
    const recovery = ConversationArtifact.conversationRecovery;
    const findings = ConversationArtifact.conversationFindings;
    Future<bool> write(
      String id,
      int lifetime,
      ConversationArtifact kind,
      String next, {
      String? generation,
      bool allowed = true,
    }) => sessions.writeConversationArtifact(
      id,
      lifetime,
      kind,
      generation: generation,
      next: {'generation': next, 'private': 'retained-token-$next'},
      stillAllowed: () => allowed,
    );
    expect(await write(session.id, 0, recovery, 'one'), isTrue);
    expect(await write(session.id, 0, findings, 'two'), isTrue);
    expect(await write(retired.id, 0, recovery, 'retired'), isTrue);
    expect(await sessions.recordProviderContext(session.id, 0, 'opaque-proof'), isTrue);
    await restart();
    expect((await sessions.readConversationArtifact(session.id, 0, recovery))?['private'], 'retained-token-one');
    expect((await sessions.readConversationArtifact(session.id, 0, findings))?['private'], 'retained-token-two');
    expect(await sessions.takeProviderContext(session.id, 0), 'opaque-proof');
    expect(await sessions.takeProviderContext(session.id, 0), isNull);
    expect(await write(session.id, 0, recovery, 'new', generation: 'one'), isTrue);
    expect(await write(session.id, 0, recovery, 'bad', generation: 'one'), isFalse);
    expect(await write(session.id, 0, recovery, 'bad', generation: 'new', allowed: false), isFalse);
    expect((await sessions.readConversationArtifact(session.id, 0, recovery))?['private'], 'retained-token-new');
    expect(
      await reader.query('SELECT lifetime,kind FROM conversation_artifacts WHERE session_id=?', [session.id]),
      unorderedEquals([
        {'lifetime': 0, 'kind': recovery.name},
        {'lifetime': 0, 'kind': findings.name},
      ]),
    );
    expect(
      (await reader.query('SELECT metadata FROM sessions WHERE id=?', [session.id])).single['metadata'],
      isNot(contains('retained-token')),
    );
    expect((await messages.getMessages(session.id)).single.content, 'visible');
    expect((await reader.query('SELECT text FROM conversation_chunks')).single['text'], 'visible');
    await sessions.updateSessionType(retired.id, SessionType.archive);
    expect(await sessions.readConversationArtifact(retired.id, 0, recovery), isNull);
    expect(await write(retired.id, 0, recovery, 'unsafe'), isFalse);
    await sessions.clearCurrentLifetime(session.id, ConversationState(), DateTime.now());
    expect(await write(session.id, 0, recovery, 'late'), isFalse);
    expect(await sessions.recordProviderContext(session.id, 0, 'late'), isFalse);
    expect(await sessions.readConversationArtifact(session.id, 0, recovery), isNull);
    expect(await write(session.id, 1, findings, 'live'), isTrue);
    expect(await sessions.readConversationArtifact(session.id, 1, recovery), isNull);
    await sessions.deleteSession(session.id);
    expect(await write(session.id, 1, findings, 'orphan'), isFalse);
    expect(await reader.query('SELECT * FROM conversation_artifacts'), isEmpty);

    final durable = await sessions.createSession();
    final known = await messages.insertMessage(sessionId: durable.id, role: 'user', content: 'keep');
    final store = messages.conversations!;
    final ram = SessionService(baseDir: baseDir, conversations: store, maxProcessSessions: 2);
    final cache = MessageService(
      baseDir: baseDir,
      conversations: store,
      retentionForSession: ram.retentionFor,
      maxProcessMessagesPerSession: 2,
    );
    addTearDown(cache.dispose);
    final local = await ram.createSession(retention: ConversationRetention.process);
    final copy = await ram.createSession(retention: ConversationRetention.process);
    await expectLater(ram.createSession(retention: ConversationRetention.process), throwsStateError);
    final private = await cache.insertMessage(sessionId: local.id, role: 'user', content: 'secretbranch');
    await cache.insertMessageWithIdentity(
      sessionId: copy.id,
      messageId: private.id,
      role: private.role,
      content: private.content,
      createdAt: private.createdAt,
    );
    await cache.insertMessage(sessionId: local.id, role: 'assistant', content: 'secretanswer');
    await expectLater(cache.insertMessage(sessionId: local.id, role: 'user', content: 'overflow'), throwsStateError);
    expect((await cache.getMessages(copy.id)).single.id, private.id);
    expect(
      await ram.writeConversationArtifact(
        local.id,
        0,
        recovery,
        generation: null,
        next: {'generation': 'private'},
        stillAllowed: () => true,
      ),
      isFalse,
    );
    await expectLater(ram.updateSessionType(local.id, SessionType.archive), throwsStateError);
    await ram.updateTitle(local.id, 'process-only');
    await cache.clearMessages(local.id);
    await ram.deleteSession(local.id);
    await expectLater(cache.insertMessage(sessionId: local.id, role: 'user', content: 'late'), throwsStateError);
    expect(await reader.query('SELECT id FROM sessions WHERE id IN (?,?)', [local.id, copy.id]), isEmpty);
    expect(await reader.query('SELECT id FROM messages WHERE id=?', [private.id]), isEmpty);
    expect((await reader.query('SELECT text FROM conversation_chunks')).single['text'], 'keep');
    await restart();
    expect(await sessions.getSession(local.id), isNull);
    expect(await sessions.getSession(copy.id), isNull);
    expect((await messages.getMessages(durable.id)).single.id, known.id);
  });
}

final class _Observer implements MessageServiceObserver {
  final added = <String>[];

  @override
  void onMessageAppended(Message message) => added.add(message.id);

  @override
  void onMessagesCleared(String sessionId, List<String> messageIds) => added.removeWhere(messageIds.contains);
}
