import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late SessionService sessions;
  late MessageService messages;
  late _ControllableFullTextIndex index;
  late ConversationIndexer indexer;
  late List<_VectorSynchronization> vectorSynchronizations;
  late Future<void> Function(Iterable<String> documentIds, {required String userId}) vectorCallback;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('conversation_indexer_');
    sessions = SessionService(baseDir: root.path);
    messages = MessageService(baseDir: root.path);
    index = _ControllableFullTextIndex();
    vectorSynchronizations = [];
    vectorCallback = (documentIds, {required userId}) async {
      final ids = documentIds.toList(growable: false);
      final presentIds = (await index.fetch(
        ids,
        userId: userId,
      )).map((document) => document.id).toList(growable: false);
      vectorSynchronizations.add(_VectorSynchronization(ids: ids, userId: userId, presentIds: presentIds));
    };
    indexer = ConversationIndexer(
      index: index,
      sessions: sessions,
      messages: messages,
      synchronizeVectors: (documentIds, {required userId, required retiring}) async {
        if (documentIds.isNotEmpty) await vectorCallback(documentIds, userId: userId);
      },
    );
    sessions.registerObserver(indexer);
    messages.registerObserver(indexer);
  });

  tearDown(() async {
    await indexer.idle;
    await messages.dispose();
    root.deleteSync(recursive: true);
  });

  test('append indexes user and assistant roles while excluding internal content and session types', () async {
    final chat = await sessions.createSession();
    final task = await sessions.createSession(type: SessionType.task);
    final user = await messages.insertMessage(sessionId: chat.id, role: 'user', content: 'retry policy question');
    final assistant = await messages.insertMessage(
      sessionId: chat.id,
      role: 'assistant',
      content: 'retry policy answer retry policy',
    );
    await messages.insertMessage(sessionId: chat.id, role: 'system', content: 'retry policy hidden');
    await messages.insertMessage(sessionId: task.id, role: 'assistant', content: 'retry policy internal');
    await indexer.idle;

    final hits = await ConversationSearchService(index: index).search('retry policy');
    expect(hits.map((hit) => hit.messageId).toSet(), {user.id, assistant.id});
    expect(hits.every((hit) => hit.sessionId == chat.id), isTrue);
    expect(hits.map((hit) => hit.score).toList(), orderedEquals([...hits.map((hit) => hit.score)]..sort()));
  });

  test('append and delete use the workspace principal pinned in session metadata', () async {
    final owner = await sessions.createSession();
    final agent = await sessions.createSession(
      workspace: AgentWorkspace.pinned(agentId: 'a', directory: '${root.path}/agent-a'),
    );
    await messages.insertMessage(sessionId: owner.id, role: 'user', content: 'owner same marker');
    final agentMessage = await messages.insertMessage(sessionId: agent.id, role: 'user', content: 'agent same marker');
    await indexer.idle;

    expect((await index.search('same marker', userId: 'owner')).single.chunk, 'owner same marker');
    expect((await index.search('same marker', userId: 'agent:a')).single.id, _projected(agentMessage));
    expect(vectorSynchronizations.map((entry) => entry.userId).toSet(), {'owner', 'agent:a'});

    await sessions.deleteSession(agent.id);
    await indexer.idle;
    expect(await index.search('same marker', userId: 'agent:a'), isEmpty);
    expect((await index.search('same marker', userId: 'owner')).single.chunk, 'owner same marker');
  });

  test('queued append followed by delete removes only the deletable session', () async {
    final user = await sessions.createSession();
    final channel = await sessions.createSession(type: SessionType.channel);
    await messages.insertMessage(sessionId: user.id, role: 'user', content: 'delete target');
    final retained = await messages.insertMessage(sessionId: channel.id, role: 'assistant', content: 'keep target');

    await sessions.deleteSession(user.id);
    await expectLater(sessions.deleteSession(channel.id), throwsStateError);
    await indexer.idle;

    expect(Directory('${root.path}/${user.id}').existsSync(), isFalse);
    expect(await index.search('delete', userId: 'owner'), isEmpty);
    expect((await index.search('keep', userId: 'owner')).single.id, _projected(retained));
  });

  test('append and clear synchronize the matching IDs after each lexical mutation', () async {
    final session = await sessions.createSession();
    final message = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'vector lifecycle');
    await indexer.idle;

    expect(vectorSynchronizations, [
      _VectorSynchronization(ids: [_projected(message)], userId: 'owner', presentIds: [_projected(message)]),
    ]);

    await messages.clearMessages(session.id);
    await indexer.idle;

    expect(
      vectorSynchronizations.last,
      _VectorSynchronization(ids: [_projected(message)], userId: 'owner', presentIds: []),
    );
  });

  test('archive and resume retain searchable IDs while delete synchronizes without NDJSON', () async {
    final session = await sessions.createSession();
    final message = await messages.insertMessage(
      sessionId: session.id,
      role: 'assistant',
      content: 'retained transcript',
    );
    final queuedAt = DateTime.utc(2026, 9, 14);
    await messages.insertMessageWithIdentity(
      sessionId: session.id,
      messageId: '33333333-3333-4333-8333-333333333333',
      role: 'user',
      content: 'queued transcript must remain hidden',
      createdAt: queuedAt,
      notifyObserver: false,
    );
    await sessions.updateConversationState(
      session.id,
      ConversationState().put(
        ConversationSubmissionClaim(
          submissionId: 'queued-submission',
          revisionId: 'queued-revision',
          messageId: '33333333-3333-4333-8333-333333333333',
          queueId: 'queued-work',
          payloadDigest: 'sha256:queued',
          message: 'queued transcript must remain hidden',
          commitState: SubmissionCommitState.committed,
          workState: ConversationWorkState.queued,
          createdAt: queuedAt,
          updatedAt: queuedAt,
        ),
      ),
    );
    await indexer.idle;
    vectorSynchronizations.clear();

    await sessions.updateSessionType(session.id, SessionType.archive);
    await indexer.idle;
    expect(vectorSynchronizations, isEmpty);
    expect((await index.search('retained transcript', userId: 'owner')).single.id, _projected(message));

    await sessions.updateSessionType(session.id, SessionType.user);
    await indexer.idle;
    expect(vectorSynchronizations, isEmpty);
    expect((await index.search('retained transcript', userId: 'owner')).single.id, _projected(message));
    expect(await index.search('queued transcript', userId: 'owner'), isEmpty);

    await sessions.deleteSession(session.id);
    await indexer.idle;
    expect(Directory('${root.path}/${session.id}').existsSync(), isFalse);
    expect(
      vectorSynchronizations.single,
      _VectorSynchronization(ids: [_projected(message)], userId: 'owner', presentIds: []),
    );
  });

  test('allowed deletion with malformed metadata still removes indexed rows', () async {
    final session = await sessions.createSession();
    await messages.insertMessage(sessionId: session.id, role: 'user', content: 'malformed cleanup');
    await indexer.idle;
    File('${root.path}/${session.id}/meta.json').writeAsStringSync('{malformed');

    await sessions.deleteSession(session.id);
    await indexer.idle;

    expect(await index.search('malformed', userId: 'owner'), isEmpty);
  });

  test('clear and archive remove rows and restore reprojects retained NDJSON', () async {
    final cleared = await sessions.createSession();
    final resumed = await sessions.createSession();
    await messages.insertMessage(sessionId: cleared.id, role: 'user', content: 'clearable');
    final retained = await messages.insertMessage(sessionId: resumed.id, role: 'assistant', content: 'resumable');
    await indexer.idle;

    await messages.clearMessages(cleared.id);
    await sessions.updateSessionType(resumed.id, SessionType.archive);
    await indexer.idle;
    expect(await index.search('clearable resumable', userId: 'owner'), isEmpty);
    expect(File('${root.path}/${resumed.id}/messages.ndjson').existsSync(), isTrue);

    await sessions.updateSessionType(resumed.id, SessionType.user);
    await indexer.idle;
    expect((await index.search('resumable', userId: 'owner')).single.id, _projected(retained));
  });

  test('owner cleanup cannot remove another tenant or memory corpus row', () async {
    final session = await sessions.createSession();
    final message = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'shared marker');
    await indexer.idle;
    await index.upsert([
      SearchDocument(
        id: _projected(message),
        chunks: const ['other marker'],
        metadata: {'session_id': ConversationIndexProjection.scopeId(session.id, 0), 'role': 'user'},
        timestamp: DateTime.utc(2026),
      ),
    ], userId: 'other');
    final memory = InMemoryFullTextIndex();
    await memory.upsert([
      SearchDocument(
        id: 'memory',
        chunks: const ['memory marker'],
        metadata: const {'source': 'memory', 'role': 'memory', 'provenance': 'unknown'},
        timestamp: DateTime.utc(2026),
      ),
    ], userId: 'owner');

    await sessions.deleteSession(session.id);
    await indexer.idle;

    expect(await index.fetch([_projected(message)], userId: 'owner'), isEmpty);
    expect((await index.fetch([_projected(message)], userId: 'other')).single.chunks, ['other marker']);
    expect((await memory.fetch(['memory'], userId: 'owner')).single.chunks, ['memory marker']);
    expect(vectorSynchronizations.last.ids, [_projected(message)]);
  });

  test('vector failure preserves persistence and lexical state without blocking the queue', () async {
    var attempts = 0;
    vectorCallback = (documentIds, {required userId}) async {
      attempts++;
      if (attempts == 1) throw StateError('vector unavailable');
    };
    final records = <LogRecord>[];
    final priorLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    final subscription = Logger.root.onRecord.listen(records.add);
    addTearDown(() async {
      await subscription.cancel();
      Logger.root.level = priorLevel;
    });
    final session = await sessions.createSession();

    final first = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'durable one');
    final second = await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'durable two');
    await indexer.idle;

    expect((await messages.getMessages(session.id)).map((message) => message.id), [first.id, second.id]);
    expect(
      (await index.fetch([
        _projected(first),
        _projected(second),
      ], userId: 'owner')).map((document) => document.id).toSet(),
      {_projected(first), _projected(second)},
    );
    expect(attempts, 2);
    expect(records.where((record) => record.loggerName == 'ConversationIndexer'), hasLength(1));
  });

  test('lexical failure skips vector synchronization and leaves persistence intact', () async {
    final session = await sessions.createSession();
    index.unavailable = true;

    final message = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'lexical unavailable');
    await indexer.idle;

    expect((await messages.getMessages(session.id)).single.id, message.id);
    expect(vectorSynchronizations, isEmpty);
  });

  group('ConversationSearchService', () {
    test('returns exact provenance fields and degrades to empty', () async {
      final session = await sessions.createSession();
      final message = await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'searchable');
      await indexer.idle;

      final hit = (await ConversationSearchService(index: index).search('searchable')).single;
      expect(hit.messageId, message.id);
      expect(hit.sessionId, session.id);
      expect(hit.role, 'assistant');
      expect(hit.createdAt, message.createdAt.toUtc());
      expect(hit.text, message.content);
      index.unavailable = true;
      expect(await ConversationSearchService(index: index).search('anything'), isEmpty);
    });

    test('injected query preserves provenance, source order, score, owner, limit, and diagnostics', () async {
      final expectedDiagnostics = SearchDiagnostics(candidates: const [], unembeddedCount: 2);
      SearchDiagnostics? receivedDiagnostics;
      late String receivedQuery;
      late String receivedUserId;
      late int receivedLimit;
      late SearchDiagnosticsSink? receivedSink;
      final firstTimestamp = DateTime.parse('2026-01-02T03:04:05+02:00');
      final secondTimestamp = DateTime.utc(2025, 12, 1);
      final sourceResults = [
        SearchResult(
          id: 'message-b',
          chunk: 'second-ranked score shape',
          chunkIndex: 0,
          metadata: const {'session_id': 'session-b', 'role': 'assistant'},
          timestamp: firstTimestamp,
          score: 7,
        ),
        SearchResult(
          id: 'message-a',
          chunk: 'first-ranked score shape',
          chunkIndex: 0,
          metadata: const {'session_id': 'session-a', 'role': 'user'},
          timestamp: secondTimestamp,
          score: -3,
        ),
      ];
      void sink(SearchDiagnostics diagnostics) => receivedDiagnostics = diagnostics;
      final service = ConversationSearchService(
        index: index,
        userId: 'tenant-a',
        query: (query, {required userId, required limit, scope, diagnostics}) async {
          receivedQuery = query;
          receivedUserId = userId;
          receivedLimit = limit;
          receivedSink = diagnostics;
          diagnostics?.call(expectedDiagnostics);
          return sourceResults;
        },
      );

      final hits = await service.search('ranking shape', limit: 2, diagnostics: sink);

      expect(receivedQuery, 'ranking shape');
      expect(receivedUserId, 'tenant-a');
      expect(receivedLimit, 2);
      expect(receivedSink, isNotNull);
      expect(receivedDiagnostics?.unembeddedCount, 2);
      expect(receivedDiagnostics?.candidates, isEmpty);
      expect(hits.map((hit) => hit.messageId), ['message-b', 'message-a']);
      expect(hits.map((hit) => hit.sessionId), ['session-b', 'session-a']);
      expect(hits.map((hit) => hit.role), ['assistant', 'user']);
      expect(hits.map((hit) => hit.createdAt), [firstTimestamp.toUtc(), secondTimestamp]);
      expect(hits.map((hit) => hit.text), ['second-ranked score shape', 'first-ranked score shape']);
      expect(hits.map((hit) => hit.score), [7, -3]);
    });
  });
}

final class _ControllableFullTextIndex implements ScopedFullTextIndex {
  final InMemoryFullTextIndex _delegate = InMemoryFullTextIndex();
  var unavailable = false;

  void _check() {
    if (unavailable) throw StateError('lexical index unavailable');
  }

  @override
  Future<int> count({required String userId, Map<String, String> metadata = const {}}) {
    _check();
    return _delegate.count(userId: userId, metadata: metadata);
  }

  @override
  Future<void> delete(Iterable<String> ids, {required String userId}) {
    _check();
    return _delegate.delete(ids, userId: userId);
  }

  @override
  Future<List<SearchDocument>> fetch(Iterable<String> ids, {required String userId}) {
    _check();
    return _delegate.fetch(ids, userId: userId);
  }

  @override
  Future<List<SearchResult>> listRecent({required String userId, int limit = 20}) {
    _check();
    return _delegate.listRecent(userId: userId, limit: limit);
  }

  @override
  Future<void> replaceAll(Iterable<SearchDocument> documents, {required String userId}) {
    _check();
    return _delegate.replaceAll(documents, userId: userId);
  }

  @override
  Future<List<SearchResult>> search(String naturalLanguageQuery, {required String userId, int limit = 20}) {
    _check();
    return _delegate.search(naturalLanguageQuery, userId: userId, limit: limit);
  }

  @override
  Future<int> countMatches(
    String naturalLanguageQuery, {
    required String userId,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
  }) {
    _check();
    return _delegate.countMatches(naturalLanguageQuery, userId: userId, scope: scope, anyLabelOf: anyLabelOf);
  }

  @override
  Future<List<SearchDocument>> fetchScoped(
    Iterable<String> ids, {
    required String userId,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
  }) {
    _check();
    return _delegate.fetchScoped(ids, userId: userId, scope: scope, anyLabelOf: anyLabelOf);
  }

  @override
  Future<List<SearchResult>> searchScoped(
    String naturalLanguageQuery, {
    required String userId,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
    int limit = 20,
  }) {
    _check();
    return _delegate.searchScoped(
      naturalLanguageQuery,
      userId: userId,
      scope: scope,
      anyLabelOf: anyLabelOf,
      limit: limit,
    );
  }

  @override
  Future<void> upsert(Iterable<SearchDocument> documents, {required String userId, Set<String> retire = const {}}) {
    _check();
    return _delegate.upsert(documents, userId: userId, retire: retire);
  }

  @override
  Future<void> verifyIntegrity() {
    _check();
    return _delegate.verifyIntegrity();
  }
}

final class _VectorSynchronization {
  const new({required this.ids, required this.userId, required this.presentIds});

  final List<String> ids;
  final String userId;
  final List<String> presentIds;

  @override
  bool operator ==(Object other) =>
      other is _VectorSynchronization &&
      _listEquals(ids, other.ids) &&
      userId == other.userId &&
      _listEquals(presentIds, other.presentIds);

  @override
  int get hashCode => Object.hash(Object.hashAll(ids), userId, Object.hashAll(presentIds));
}

bool _listEquals(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}

String _projected(Message message) => ConversationIndexProjection.documentId(message.sessionId, message.id);
