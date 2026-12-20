import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late SessionService sessions;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_test_sessions_');
    sessions = SessionService(baseDir: tempDir.path);
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('createSession', () {
    test('creates session with UUID id', () async {
      final session = await sessions.createSession();
      expect(session.id, matches(RegExp(r'^[0-9a-f-]{36}$')));
      expect(session.title, isNull);
      expect(session.createdAt, isA<DateTime>());
      expect(session.updatedAt, isA<DateTime>());
    });

    test('creates directory and meta.json', () async {
      final session = await sessions.createSession();
      final dir = Directory('${tempDir.path}/${session.id}');
      expect(dir.existsSync(), isTrue);
      final meta = File('${dir.path}/meta.json');
      expect(meta.existsSync(), isTrue);
    });

    test('persists provider when supplied', () async {
      final session = await sessions.createSession(provider: 'codex');

      expect(session.provider, 'codex');

      final fetched = await sessions.getSession(session.id);
      expect(fetched, isNotNull);
      expect(fetched!.provider, 'codex');
    });
  });

  group('getSession', () {
    test('returns session by id', () async {
      final created = await sessions.createSession();
      final fetched = await sessions.getSession(created.id);
      expect(fetched, isNotNull);
      expect(fetched!.id, equals(created.id));
    });

    test('returns null for non-existent id', () async {
      final result = await sessions.getSession('00000000-0000-0000-0000-000000000000');
      expect(result, isNull);
    });

    test('returns null for invalid UUID (path traversal defense)', () async {
      final result = await sessions.getSession('../etc/passwd');
      expect(result, isNull);
    });
  });

  group('conversation state', () {
    test('survives shared session metadata updates', () async {
      final session = await sessions.createSession();
      final now = DateTime.utc(2026, 9, 14);
      final state = ConversationState().put(
        ConversationSubmissionClaim(
          submissionId: 'submission-1',
          revisionId: 'revision-1',
          messageId: '11111111-1111-4111-8111-111111111111',
          attemptId: 'attempt-1',
          payloadDigest: 'sha256:payload',
          message: 'hello',
          commitState: SubmissionCommitState.committed,
          workState: ConversationWorkState.running,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await sessions.updateConversationState(session.id, state);
      await sessions.touchUpdatedAt(session.id);
      await sessions.updateExecutionMode(session.id, ExecutionMode.container);
      await sessions.updateProvider(session.id, 'codex');

      final restored = await sessions.getConversationState(session.id);
      expect(restored.revision, 1);
      expect(restored.findSubmission('submission-1')?.message, 'hello');
    });

    test('serializes a claim update with an ordinary metadata update', () async {
      final session = await sessions.createSession();
      final now = DateTime.utc(2026, 9, 14);
      final state = ConversationState().put(
        ConversationSubmissionClaim(
          submissionId: 'submission-race',
          revisionId: 'revision-race',
          messageId: '22222222-2222-4222-8222-222222222222',
          attemptId: 'attempt-race',
          payloadDigest: 'sha256:race',
          message: 'kept',
          commitState: SubmissionCommitState.committed,
          workState: ConversationWorkState.running,
          createdAt: now,
          updatedAt: now,
        ),
      );

      await Future.wait([
        sessions.updateConversationState(session.id, state),
        sessions.updateTitle(session.id, 'Also kept'),
      ]);

      expect((await sessions.getSession(session.id))?.title, 'Also kept');
      expect((await sessions.getConversationState(session.id)).findSubmission('submission-race')?.message, 'kept');
    });
  });

  group('listSessions', () {
    test('returns empty list when no sessions', () async {
      final list = await sessions.listSessions();
      expect(list, isEmpty);
    });

    test('returns sessions sorted by updatedAt DESC', () async {
      final s1 = await sessions.createSession();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final s2 = await sessions.createSession();

      final list = await sessions.listSessions();
      expect(list.length, equals(2));
      expect(list.first.id, equals(s2.id));
      expect(list.last.id, equals(s1.id));
    });
  });

  group('updateTitle', () {
    test('updates title and updatedAt', () async {
      final session = await sessions.createSession();
      final result = await sessions.updateTitle(session.id, 'New Title');
      expect(result, equals(1));

      final updated = await sessions.getSession(session.id);
      expect(updated!.title, equals('New Title'));
      expect(updated.updatedAt.isAfter(session.updatedAt) || updated.updatedAt == session.updatedAt, isTrue);
    });

    test('returns 0 for non-existent session', () async {
      final result = await sessions.updateTitle('00000000-0000-0000-0000-000000000000', 'Title');
      expect(result, equals(0));
    });
  });

  group('touchUpdatedAt', () {
    test('updates only updatedAt', () async {
      final session = await sessions.createSession();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await sessions.touchUpdatedAt(session.id);

      final updated = await sessions.getSession(session.id);
      expect(updated!.title, isNull);
      expect(updated.updatedAt.isAfter(session.updatedAt) || updated.updatedAt == session.updatedAt, isTrue);
    });
  });

  group('shared metadata mutation', () {
    test('retains durable and process sessions', () async {
      for (final retention in ConversationRetention.values) {
        final session = await sessions.createSession(
          retention: retention,
          provider: 'claude',
          executionMode: ExecutionMode.host,
        );

        await sessions.touchUpdatedAt(session.id);
        await sessions.updateExecutionMode(session.id, ExecutionMode.container);
        await sessions.updateProvider(session.id, 'codex');

        final updated = await sessions.getSession(session.id);
        expect(updated?.retention, retention);
        expect(updated?.executionMode, ExecutionMode.container);
        expect(updated?.provider, 'codex');
        expect(Directory('${tempDir.path}/${session.id}').existsSync(), retention.isDurable);
      }
    });

    test('unchanged execution mode keeps durable timestamp but touches process timestamp', () async {
      final durable = await sessions.createSession(executionMode: ExecutionMode.host);
      final process = await sessions.createSession(
        retention: ConversationRetention.process,
        executionMode: ExecutionMode.host,
      );
      await Future<void>.delayed(const Duration(milliseconds: 2));

      final durableResult = await sessions.updateExecutionMode(durable.id, ExecutionMode.host);
      final processResult = await sessions.updateExecutionMode(process.id, ExecutionMode.host);

      expect(durableResult?.updatedAt, durable.updatedAt);
      expect(processResult!.updatedAt.isAfter(process.updatedAt), isTrue);
    });
  });

  test('persisted conversation access resolves owner and matching workspace only', () async {
    final unconfigured = await sessions.createSession();
    final configured = await sessions.createSession(
      workspace: AgentWorkspace.pinned(agentId: 'a', directory: '${tempDir.path}/agent-a'),
    );

    expect(SessionService.persistedPrincipal(unconfigured), 'owner');
    expect(SessionService.persistedPrincipal(unconfigured, fallbackUserId: 'fallback'), 'fallback');
    expect(SessionService.persistedPrincipal(configured), 'agent:a');
    expect(SessionService.isVisibleToPrincipal(unconfigured, 'owner'), isTrue);
    expect(SessionService.isVisibleToPrincipal(configured, 'owner'), isTrue);
    expect(SessionService.isVisibleToPrincipal(configured, 'agent:a'), isTrue);
    expect(SessionService.isVisibleToPrincipal(configured, 'agent:b'), isFalse);
    expect(SessionService.isVisibleToPrincipal(unconfigured, 'agent:a'), isFalse);
  });

  group('getOrCreateByKey', () {
    test('creates new session for unknown key', () async {
      final session = await sessions.getOrCreateByKey('cron:daily-summary');
      expect(session.id, matches(RegExp(r'^[0-9a-f-]{36}$')));
    });

    test('returns same session for same key', () async {
      final first = await sessions.getOrCreateByKey('cron:daily-summary');
      final second = await sessions.getOrCreateByKey('cron:daily-summary');
      expect(second.id, equals(first.id));
    });

    test('getByKey returns only an existing active mapping', () async {
      final created = await sessions.getOrCreateByKey('agent:search:logical:known');

      expect((await sessions.getByKey('agent:search:logical:known'))?.id, created.id);
      expect(await sessions.getByKey('agent:search:logical:unknown'), isNull);

      await sessions.updateSessionType(created.id, SessionType.archive);
      expect(await sessions.getByKey('agent:search:logical:known'), isNull);
    });

    test('getByKey reloads the persisted type, provider, and security profile after service reconstruction', () async {
      final created = await sessions.getOrCreateByKey(
        'agent:search:logical:persisted',
        type: SessionType.logicalAgent,
        provider: 'codex',
        securityProfile: 'restricted',
      );

      final restarted = SessionService(baseDir: tempDir.path);
      final loaded = await restarted.getByKey('agent:search:logical:persisted');

      expect(loaded?.id, created.id);
      expect(loaded?.type, SessionType.logicalAgent);
      expect(loaded?.provider, 'codex');
      expect(loaded?.securityProfile, 'restricted');
    });

    test('removeKeyMapping invalidates the handle without deleting the session', () async {
      final created = await sessions.getOrCreateByKey('agent:search:logical:discarded', type: SessionType.logicalAgent);

      await sessions.removeKeyMapping('agent:search:logical:discarded');

      expect(await sessions.getByKey('agent:search:logical:discarded'), isNull);
      expect((await sessions.getSession(created.id))?.id, created.id);
    });

    test('getByKey rejects an index entry pointing at another session key', () async {
      final expected = await sessions.getOrCreateByKey('agent:search:logical:expected');
      final other = await sessions.getOrCreateByKey('agent:search:logical:other');
      final indexFile = File('${tempDir.path}/.session_keys.json');
      final index = jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
      index[expected.channelKey!] = other.id;
      indexFile.writeAsStringSync(jsonEncode(index));

      expect(await sessions.getByKey(expected.channelKey!), isNull);
    });

    test('a misdirected group key cannot adopt a private conversation', () async {
      final owner = await sessions.createSession();
      final messages = MessageService(baseDir: tempDir.path);
      await messages.insertMessage(sessionId: owner.id, role: 'user', content: 'private');
      final meta = File('${tempDir.path}/${owner.id}/meta.json');
      final before = await meta.readAsString();
      final key = SessionKey.groupShared(channelType: 'slack', groupId: 'group');
      await File('${tempDir.path}/.session_keys.json').writeAsString(jsonEncode({key: owner.id}));

      expect(await sessions.getByKey(key), isNull);
      await expectLater(sessions.getOrCreateByKey(key, type: SessionType.channel), throwsFormatException);
      expect(await meta.readAsString(), before);
      expect((await messages.getMessages(owner.id)).single.content, 'private');
    });

    test('a key cannot resolve metadata that names another directory', () async {
      final session = await sessions.getOrCreateByKey('thread', type: SessionType.channel);
      final other = await sessions.createSession();
      final meta = File('${tempDir.path}/${session.id}/meta.json');
      await meta.writeAsString(jsonEncode({...session.toJson(), 'id': other.id}));

      expect(await sessions.getByKey('thread'), isNull);
      await expectLater(sessions.getOrCreateByKey('thread', type: SessionType.channel), throwsFormatException);
    });

    for (final invalid in ['{"cut":', '[]', '{"key":1}', '{"key":"bad-id"}']) {
      test('refuses keyed mutations and deletion on unreadable index $invalid', () async {
        final existing = await sessions.getOrCreateByKey('original');
        final index = File('${tempDir.path}/.session_keys.json');
        await index.writeAsString(invalid);
        await expectLater(sessions.getOrCreateByKey('other'), throwsFormatException);
        await expectLater(sessions.removeKeyMapping('key'), throwsFormatException);
        await expectLater(sessions.deleteSession(existing.id), throwsFormatException);
        expect(await index.readAsString(), invalid);
        expect((await sessions.listSessions()).single.id, existing.id);
      });
    }

    test('recovers only unique active keys from a missing register without reviving discarded handles', () async {
      final old = await sessions.getOrCreateByKey('thread', type: SessionType.channel);
      await sessions.updateSessionType(old.id, SessionType.archive);
      final active = await sessions.getOrCreateByKey('thread', type: SessionType.channel);
      await sessions.getOrCreateByKey('discarded', type: SessionType.logicalAgent);
      await sessions.removeKeyMapping('discarded');
      final index = File('${tempDir.path}/.session_keys.json');
      await index.delete();
      final reopened = SessionService(baseDir: tempDir.path);
      await reopened.getOrCreateByKey('new');
      expect((await reopened.getByKey('thread'))?.id, active.id);
      expect(await reopened.getByKey('discarded'), isNull);
      await sessions.createSession(channelKey: 'thread', type: SessionType.channel);
      await index.delete();
      await expectLater(reopened.getOrCreateByKey('thread', type: SessionType.channel), throwsFormatException);
      expect(await index.exists(), isFalse);
    });

    test('never changes the key of a different live session to repair a misdirected mapping', () async {
      final other = await sessions.getOrCreateByKey('other', type: SessionType.channel);
      final index = File('${tempDir.path}/.session_keys.json');
      await index.writeAsString(jsonEncode({'thread': other.id}));
      await expectLater(sessions.getOrCreateByKey('thread', type: SessionType.channel), throwsFormatException);
      expect((await sessions.getSession(other.id))?.channelKey, 'other');
    });

    test('returns different sessions for different keys', () async {
      final a = await sessions.getOrCreateByKey('cron:job-a');
      final b = await sessions.getOrCreateByKey('cron:job-b');
      expect(a.id, isNot(equals(b.id)));
    });

    test('recreates session if mapped UUID was deleted (stale mapping)', () async {
      final first = await sessions.getOrCreateByKey('cron:stale');
      await sessions.deleteSession(first.id);

      final second = await sessions.getOrCreateByKey('cron:stale');
      expect(second.id, isNot(equals(first.id)));
    });

    test('session is retrievable via getSession', () async {
      final keyed = await sessions.getOrCreateByKey('agent:main');
      final fetched = await sessions.getSession(keyed.id);
      expect(fetched, isNotNull);
      expect(fetched!.id, equals(keyed.id));
    });

    test('persists provider for keyed sessions', () async {
      final session = await sessions.getOrCreateByKey('cron:provider', provider: 'codex');

      expect(session.provider, 'codex');

      final fetched = await sessions.getSession(session.id);
      expect(fetched, isNotNull);
      expect(fetched!.provider, 'codex');
    });

    test('persists immutable workspace ownership in meta.json while messages remain NDJSON', () async {
      const workspace = AgentWorkspace(agentId: 'researcher', directory: '/srv/agents/researcher');
      final session = await sessions.getOrCreateByKey(
        'agent:researcher:logical:owned',
        type: SessionType.logicalAgent,
        workspace: workspace,
      );
      final messages = MessageService(baseDir: tempDir.path);
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'retained marker');

      final meta = jsonDecode(File('${tempDir.path}/${session.id}/meta.json').readAsStringSync());
      expect(meta, containsPair('workspaceAgentId', 'researcher'));
      expect(meta, containsPair('workspaceDir', '/srv/agents/researcher'));
      expect(File('${tempDir.path}/${session.id}/messages.ndjson').readAsLinesSync(), hasLength(1));

      final restarted = SessionService(baseDir: tempDir.path);
      expect((await restarted.getByKey('agent:researcher:logical:owned'))?.workspace, workspace);
    });

    test('refuses changed, removed, and newly configured ownership without rewriting history', () async {
      const original = AgentWorkspace(agentId: 'researcher', directory: '/srv/agents/researcher');
      const changed = AgentWorkspace(agentId: 'researcher', directory: '/srv/agents/researcher-v2');
      final owned = await sessions.getOrCreateByKey(
        'agent:researcher:logical:owned',
        type: SessionType.logicalAgent,
        workspace: original,
      );
      final legacy = await sessions.getOrCreateByKey('agent:researcher:logical:legacy', type: SessionType.logicalAgent);
      final messages = MessageService(baseDir: tempDir.path);
      await messages.insertMessage(sessionId: owned.id, role: 'user', content: 'owned marker');
      await messages.insertMessage(sessionId: legacy.id, role: 'user', content: 'legacy marker');

      for (final current in <AgentWorkspace?>[changed, null]) {
        await expectLater(
          sessions.getOrCreateByKey(
            'agent:researcher:logical:owned',
            type: SessionType.logicalAgent,
            workspace: current,
          ),
          throwsA(isA<StateError>().having((error) => error.message, 'message', contains('Create a new conversation'))),
        );
      }
      await expectLater(
        sessions.getOrCreateByKey(
          'agent:researcher:logical:legacy',
          type: SessionType.logicalAgent,
          workspace: original,
        ),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('Create a new conversation'))),
      );

      expect((await sessions.getSession(owned.id))?.workspace, original);
      expect((await sessions.getSession(legacy.id))?.workspace, isNull);
      expect((await messages.getMessages(owned.id)).single.content, 'owned marker');
      expect((await messages.getMessages(legacy.id)).single.content, 'legacy marker');
    });

    test('migrates provider on existing keyed session', () async {
      final first = await sessions.getOrCreateByKey('cron:migrate-provider');
      expect(first.provider, isNull);

      final migrated = await sessions.getOrCreateByKey('cron:migrate-provider', provider: 'codex');

      expect(migrated.id, first.id);
      expect(migrated.provider, 'codex');

      final fetched = await sessions.getSession(first.id);
      expect(fetched, isNotNull);
      expect(fetched!.provider, 'codex');
    });

    test('clears provider on existing keyed session', () async {
      final first = await sessions.getOrCreateByKey('cron:clear-provider', provider: 'codex');
      expect(first.provider, 'codex');

      final migrated = await sessions.getOrCreateByKey('cron:clear-provider', provider: null);

      expect(migrated.id, first.id);
      expect(migrated.provider, isNull);

      final fetched = await sessions.getSession(first.id);
      expect(fetched, isNotNull);
      expect(fetched!.provider, isNull);
    });

    test('50 parallel calls for the same key create one mapping', () async {
      final results = await Future.wait(List.generate(50, (_) => sessions.getOrCreateByKey('agent:same-key')));

      final ids = results.map((session) => session.id).toSet();
      expect(ids, hasLength(1));

      final indexFile = File('${tempDir.path}/.session_keys.json');
      final index = jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
      expect(index, {'agent:same-key': ids.single});
    });
  });

  group('updateProvider', () {
    test('can clear an existing provider override', () async {
      final session = await sessions.createSession(provider: 'codex');

      final updated = await sessions.updateProvider(session.id, null);

      expect(updated, isNotNull);
      expect(updated!.provider, isNull);

      final fetched = await sessions.getSession(session.id);
      expect(fetched, isNotNull);
      expect(fetched!.provider, isNull);
    });
  });

  group('session types', () {
    test('createSession defaults to user type', () async {
      final session = await sessions.createSession();
      expect(session.type, equals(SessionType.user));
    });

    test('createSession accepts type parameter', () async {
      final session = await sessions.createSession(type: SessionType.channel, channelKey: 'wa:alice');
      expect(session.type, equals(SessionType.channel));
      expect(session.channelKey, equals('wa:alice'));

      final fetched = await sessions.getSession(session.id);
      expect(fetched!.type, equals(SessionType.channel));
      expect(fetched.channelKey, equals('wa:alice'));
    });

    test('getOrCreateMainSession creates main session', () async {
      final main = await sessions.getOrCreateMainSession();
      expect(main.type, equals(SessionType.main));

      final again = await sessions.getOrCreateMainSession();
      expect(again.id, equals(main.id));
    });

    test('getOrCreateByKey passes type through', () async {
      final session = await sessions.getOrCreateByKey('wa:bob', type: SessionType.channel);
      expect(session.type, equals(SessionType.channel));
      expect(session.channelKey, equals('wa:bob'));
    });

    test('listSessions filters by type', () async {
      await sessions.createSession(type: SessionType.user);
      await sessions.createSession(type: SessionType.channel, channelKey: 'wa:test');
      await sessions.getOrCreateMainSession();
      await sessions.createSession(type: SessionType.task);

      final all = await sessions.listSessions();
      expect(all.length, equals(3));

      final users = await sessions.listSessions(type: SessionType.user);
      expect(users.length, equals(1));

      final channels = await sessions.listSessions(type: SessionType.channel);
      expect(channels.length, equals(1));

      final mains = await sessions.listSessions(type: SessionType.main);
      expect(mains.length, equals(1));

      final taskSessions = await sessions.listSessions(type: SessionType.task);
      expect(taskSessions.length, equals(1));
    });

    test('listSessions filters by multiple types', () async {
      await sessions.createSession(type: SessionType.user);
      await sessions.createSession(type: SessionType.archive);
      await sessions.getOrCreateMainSession();

      final sidebarSessions = await sessions.listSessions(types: [SessionType.user, SessionType.archive]);
      expect(sidebarSessions.length, equals(2));
    });

    test('listSessions excludes task sessions by default', () async {
      await sessions.createSession(type: SessionType.user);
      await sessions.createSession(type: SessionType.task);

      final all = await sessions.listSessions();
      expect(all.map((session) => session.type), isNot(contains(SessionType.task)));
    });

    test('listSessions can include task sessions explicitly', () async {
      await sessions.createSession(type: SessionType.user);
      await sessions.createSession(type: SessionType.task);

      final all = await sessions.listSessions(includeTaskSessions: true);
      expect(all.map((session) => session.type), contains(SessionType.task));
    });

    test('logical-agent sessions are hidden by default and explicitly queryable', () async {
      final logicalAgent = await sessions.createSession(type: SessionType.logicalAgent);

      expect(
        await sessions.listSessions(),
        isNot(contains(predicate<Session>((session) => session.id == logicalAgent.id))),
      );
      expect(await sessions.listSessions(type: SessionType.logicalAgent), [
        isA<Session>().having((session) => session.id, 'id', logicalAgent.id),
      ]);
    });

    test('updateSessionType changes type', () async {
      final session = await sessions.createSession(type: SessionType.archive);
      final updated = await sessions.updateSessionType(session.id, SessionType.user);
      expect(updated!.type, equals(SessionType.user));

      final fetched = await sessions.getSession(session.id);
      expect(fetched!.type, equals(SessionType.user));
    });

    test('updateSessionType returns null for non-existent id', () async {
      final result = await sessions.updateSessionType('00000000-0000-0000-0000-000000000000', SessionType.user);
      expect(result, isNull);
    });
  });

  group('backward compatibility', () {
    test('Session.fromJson defaults missing type to user', () {
      final json = {
        'id': '00000000-0000-0000-0000-000000000001',
        'title': 'Old session',
        'createdAt': '2025-01-01T00:00:00.000',
        'updatedAt': '2025-01-01T00:00:00.000',
      };
      final session = Session.fromJson(json);
      expect(session.type, equals(SessionType.user));
      expect(session.channelKey, isNull);
    });

    test('Session.toJson includes type', () {
      final session = Session(
        id: 'test',
        type: SessionType.channel,
        channelKey: 'wa:alice',
        createdAt: DateTime(2025),
        updatedAt: DateTime(2025),
      );
      final json = session.toJson();
      expect(json['type'], equals('channel'));
      expect(json['channelKey'], equals('wa:alice'));
    });

    test('Session.fromJson defaults missing provider to null', () {
      final json = {
        'id': '00000000-0000-0000-0000-000000000002',
        'title': 'Old session',
        'type': 'user',
        'createdAt': '2025-01-01T00:00:00.000',
        'updatedAt': '2025-01-01T00:00:00.000',
      };
      final session = Session.fromJson(json);
      expect(session.provider, isNull);
    });
  });

  group('deleteSession', () {
    test('registered observer sees persisted type changes and allowed deletes only', () async {
      final observer = _SessionObserver();
      sessions.registerObserver(observer);
      final user = await sessions.createSession();
      final channel = await sessions.createSession(type: SessionType.channel);

      await sessions.updateSessionType(user.id, SessionType.archive);
      await sessions.deleteSession(user.id);
      await expectLater(sessions.deleteSession(channel.id), throwsStateError);

      expect(observer.typeChanges, [(user.id, SessionType.user, SessionType.archive)]);
      expect(observer.deleting, [user.id]);
    });

    test('deletes session directory', () async {
      final session = await sessions.createSession();
      final result = await sessions.deleteSession(session.id);
      expect(result, equals(1));
      expect(await sessions.getSession(session.id), isNull);
    });

    test('returns 0 for non-existent session', () async {
      final result = await sessions.deleteSession('00000000-0000-0000-0000-000000000000');
      expect(result, equals(0));
    });

    test('rejects invalid UUID', () async {
      final result = await sessions.deleteSession('not-a-uuid');
      expect(result, equals(0));
    });

    test('throws StateError for main session', () async {
      final session = await sessions.createSession(type: SessionType.main, channelKey: 'main');
      expect(() => sessions.deleteSession(session.id), throwsStateError);
    });

    test('throws StateError for channel session', () async {
      final session = await sessions.createSession(type: SessionType.channel, channelKey: 'wa:123');
      expect(() => sessions.deleteSession(session.id), throwsStateError);
    });

    test('throws StateError for task session', () async {
      final session = await sessions.createSession(type: SessionType.task);
      expect(() => sessions.deleteSession(session.id), throwsStateError);
    });

    test('allows deleting archive session', () async {
      final session = await sessions.createSession(type: SessionType.archive);
      final result = await sessions.deleteSession(session.id);
      expect(result, equals(1));
    });

    test('removes every deterministic key mapping for the deleted session', () async {
      final session = await sessions.getOrCreateByKey('agent:search:logical:retained', type: SessionType.logicalAgent);
      await sessions.updateSessionType(session.id, SessionType.archive);

      expect(await sessions.deleteSession(session.id), 1);

      final index = jsonDecode(File('${tempDir.path}/.session_keys.json').readAsStringSync()) as Map<String, dynamic>;
      expect(index, isNot(contains('agent:search:logical:retained')));
    });

    test('allows deleting user session', () async {
      final session = await sessions.createSession(type: SessionType.user);
      final result = await sessions.deleteSession(session.id);
      expect(result, equals(1));
    });
  });
}

final class _SessionObserver implements SessionServiceObserver {
  final typeChanges = <(String, SessionType, SessionType)>[];
  final deleting = <String>[];

  @override
  void onSessionDeleting(String sessionId, Session? session) => deleting.add(sessionId);

  @override
  void onSessionTypeChanged(String sessionId, SessionType oldType, SessionType newType) {
    typeChanges.add((sessionId, oldType, newType));
  }
}
