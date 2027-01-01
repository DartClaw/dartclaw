@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_core/src/memory/memory_corpus_service.dart' show MemoryCorpusTransition;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/conversation/conversation_clear.dart';
import 'package:dartclaw_runtime/src/conversation/session_findings.dart';
import 'package:dartclaw_runtime/src/knowledge/publication_graph_store.dart';
import 'package:dartclaw_runtime/src/maintenance/session_maintenance_service.dart';
import 'package:dartclaw_runtime/src/runtime/channel_session_summary.dart';
import 'package:dartclaw_runtime/src/scheduling/dreaming_job.dart';
import 'package:dartclaw_runtime/src/session/session_reset_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

import '../web/pages/memory_review_page_support.dart';
import 'dreaming_scheduling_test.dart' show dreamingBoundary;
import 'memory_review_fixture.dart';

void main() {
  late TestPostgresInstallation installation;
  late PostgresBackend writer, observer;
  late String dsn;
  late ReviewFixture fixture;
  final reads = <Map<String, Object?>>[];
  PostgresConversations store() =>
      PostgresConversations(RecordingDatabaseBackend(writer, onRows: reads.addAll), language: 'simple');

  setUp(() async {
    reads.clear();
    installation = await TestPostgresInstallation.create(addTearDown);
    writer = await installation.open(initialize: true);
    observer = await installation.observe();
    fixture = await ReviewFixture.open(conversations: store(), dataDir: installation.root);
  });

  // ADR-073 requires the replacement to have no session or operational cache files.
  Future<void> replaceHost() async {
    final sessionId = fixture.sessionId;
    await fixture.close();
    await writer.close();
    await observer.close();
    final clone = dsn = await installation.database('restored', source: installation.dsn);
    final target = await installation.root.createTemp('replacement-');
    final marker = PostgresInstallation(installation.root).marker;
    await secureWriteFile(PostgresInstallation(target).marker, await marker.readAsString());
    String restoredPath(FileSystemEntity entity) => entity.path.replaceFirst(installation.root.path, target.path);
    for (final workspace in [Directory(fixture.corpus.workspaceDir), Directory(fixture.agentDir)]) {
      if (!workspace.existsSync()) continue;
      await Directory(restoredPath(workspace)).create();
      await for (final entity in workspace.list(recursive: true, followLinks: false)) {
        final path = restoredPath(entity);
        if (entity is Directory) await Directory(path).create(recursive: true);
        if (entity is File) await entity.copy(path);
      }
    }
    expect(await Directory('${target.path}/sessions').exists(), isFalse);
    writer = await installation.open(dsn: clone, dataDir: target);
    observer = await installation.observe(dsn: clone);
    fixture = ReviewFixture.restored(target, sessionId, store());
    addTearDown(fixture.close);
  }

  Future<Directory> snapshotWithoutProof() async {
    final alternate = await installation.root.createTemp('no-proof-');
    final empty = Directory('${alternate.path}/workspace');
    await empty.create();
    for (final item in Directory(fixture.corpus.workspaceDir).listSync(recursive: true)) {
      final target = item.path.replaceFirst(fixture.corpus.workspaceDir, empty.path);
      if (item is Directory) await Directory(target).create(recursive: true);
      if (item is File) await item.copy(target);
    }
    return alternate;
  }

  test('approval journal recovery checks workspace proof on the list after restore', () async {
    final trial = await fixture.prepare();
    final baseline = await snapshotWithoutProof();
    expect((await fixture.decide(trial)).json['status'], 'saved');
    final restored = ReviewFixture.restored(baseline, fixture.sessionId, store());
    addTearDown(restored.close);
    reads.clear();
    final queue = await restored.service.reviewQueue('owner', page: 1, pageSize: 5);
    expect(queue.rows.single['status'], 'outcomeUnknown');
    expect(reads.where((row) => row['seal'] != null || row['detail'] != null), isEmpty);
    expect((await restored.decide(trial)).json['status'], 'outcomeUnknown');
    expect(await restored.values, ['Monday']);
  });

  test('approval journal recovery refuses stale source, approval and workspace', () async {
    final initial = await fixture.prepare();
    expect((await fixture.decide(initial, patch: {'decision': 'outdated'})).json['status'], 'invalid');
    await fixture.exchange('Corrected the agenda');
    expect((await fixture.decide(initial)).json['status'], 'sourceChanged');
    final latest = await fixture.prepare();
    await fixture.otherEdit();
    expect((await fixture.decide(latest)).json['status'], 'baseChanged');
    expect(await observer.query('SELECT id FROM review_operations'), isEmpty);
    expect(await fixture.values, ['Monday', 'Unrelated edit']);
  });

  test('private review identity refuses notes without a bound private workspace', () async {
    fixture.destinationAvailable = false;
    final id = fixture.sessionId;
    final note = (await fixture.service.prepare(id)).summary!;
    fixture.destinationAvailable = true;
    expect(await fixture.service.openPrivateNote(id, note.id, 'owner'), isNull);
    expect(await fixture.service.openSummary(id, note.id), isNull);
  });

  test('private review identity', () async {
    final id = fixture.sessionId;
    final original = (await fixture.messages.getMessages(id)).first;
    final proposal = await fixture.prepare();
    final rid = proposal['id'] as String;
    await seedCanonicalMemory(
      fixture.agentDir,
      topics: const {
        'launch': ['Tuesday'],
      },
    );
    final named = (await fixture.sessions.createSession(
      workspace: AgentWorkspace(agentId: 'amber', directory: fixture.agentDir),
    )).id;
    await fixture.exchange('Named launch update', inSession: named);
    final private = (await fixture.service.prepare(named)).summary!;
    final namedId = private.reviewId!;
    expect(await fixture.service.reviewDetail(named, namedId, principal: 'owner'), isNull);
    final rejected = await freshProposal(fixture);
    expect((await fixture.decide(rejected.review, action: 'reject')).json['status'], 'rejected');
    fixture.sessionId = id;
    final another = await fixture.exchange('New venue chosen');
    final extra = await fixture.prepare();
    final sibling = await fixture.sessions.createSession();
    final key = SessionKey.groupShared(agentId: 'main', channelType: 'slack', groupId: 'C0TEAM', threadId: '10');
    final channel = await fixture.sessions.createSession(type: SessionType.channel, channelKey: key);
    final turn = TurnProvenance.channel(
      channelType: ChannelType.slack,
      sessionKey: key,
      recipientId: 'C0TEAM',
      threadId: '10',
      senderId: 'actor-blair',
    );
    final native = await fixture.exchange('Which room?', inSession: channel.id, scope: 'granted');
    final handoff = (await fixture.service.prepare(channel.id, provenance: turn)).summary!;
    final temporary = await fixture.sessions.createSession(retention: ConversationRetention.process);
    await fixture.exchange('ephemeral', inSession: temporary.id);
    expect((await fixture.service.prepare(temporary.id, scheduled: true)).summary, isNull);
    expect(await observer.query('SELECT 1 FROM conversation_findings WHERE session_id=?', [temporary.id]), isEmpty);
    expect(await observer.query('SELECT id FROM conversation_findings WHERE id=?', [rid]), hasLength(1));
    expect(
      await observer.query(
        "SELECT 1 FROM conversation_artifacts WHERE kind='conversationFindings' AND payload LIKE '%reviews%'",
      ),
      isEmpty,
    );
    expect((await ReviewFixture.open()).messages.conversations, isNull);
    await fixture.reopenServer(store());
    expect((await fixture.call('GET', fixture.reviewPath(rid))).json['decision'], proposal['decision']);
    await replaceHost();

    expect(await fixture.service.openReview(sibling.id, rid), isNull);
    expect(await fixture.service.openReview(id, rid, principal: 'agent:amber'), isNull);
    expect(
      (await fixture.service.reviewDetail(named, namedId, principal: 'agent:amber'))?['changes'],
      contains(containsPair('before', 'Tuesday')),
    );
    final namedReview = await fixture.service.reviewDetail(named, namedId, principal: 'agent:amber');
    expect(namedReview?['id'], namedId);
    expect(await fixture.service.openPrivateNote(named, private.id, 'owner'), isNull);
    final correct = fixture.agentCorpus;
    fixture.agentCorpus = fixture.corpus;
    expect(await fixture.service.reviewDetail(named, namedId, principal: 'agent:amber'), isNull);
    fixture.agentCorpus = correct;
    fixture.destinationAvailable = false;
    expect(await fixture.service.reviewDetail(named, namedId, principal: 'agent:amber'), isNull);
    fixture.destinationAvailable = true;
    final restored = await fixture.call('GET', fixture.reviewPath(rid));
    expect(restored.json['versions'], proposal['versions']);
    expect(restored.json['reviewed_position'], proposal['reviewed_position']);
    expect(
      (await fixture.call('GET', '${fixture.reviewPath(rid)}/sources/${original.id}')).json['text'],
      original.content,
    );
    expect((await fixture.service.openReviewSource(id, extra['id'] as String, another))!.id, another);
    expect(await fixture.service.openSource(channel.id, handoff.id, native, provenance: turn), isNotNull);
    expect(await fixture.service.openSource(sibling.id, handoff.id, native, provenance: turn), isNull);
    fixture.destinationAvailable = false;
    expect(await fixture.service.openSource(channel.id, handoff.id, native, provenance: turn), isNull);
    fixture.destinationAvailable = true;
    final transport = FakeChannel(type: ChannelType.slack);
    final command = ChannelSessionSummary(
      sessions: fixture.sessions,
      findings: fixture.service,
      originFor: (_, _) => RunOrigin(
        surface: 'slack',
        channelType: 'slack',
        sessionKey: key,
        recipientId: turn.recipientId,
        threadId: '10',
        admittingRow: AllowlistRowRef.parse('channel:slack:group:C0TEAM'),
      ),
      currentScope: fixture.service.channelScope!,
      rateLimiter: null,
      redactor: null,
      sourceLinks: null,
    );
    Future<String?> ask(String sender) => command.handle(
      ChannelMessage(channelType: ChannelType.slack, senderJid: sender, text: '/session-source ${handoff.id} $native'),
      transport,
    );
    expect(await ask('actor-blair'), 'executed');
    expect(transport.sentMessages.single.$2.text, contains('Which room?'));
    expect(await ask('revoked'), 'unavailable');
    expect(transport.sentMessages, hasLength(1));
    fixture.sessionId = rejected.id;
    expect((await fixture.service.prepare(rejected.id)).summary!.reviewId, isNull);
    fixture.sessionId = id;
    await observer.execute("UPDATE conversation_findings SET created_at='2099-01-01' WHERE kind='reviews'");
    reads.clear();
    Future<String> page(int page) async =>
        (await fixture.service.reviewQueue('owner', page: page, pageSize: 1)).rows.single['id']! as String;
    expect([await page(1), await page(2)], orderedEquals([rid, extra['id']]..sort()));
    expect(reads.where((row) => row.containsKey('body') || row.containsKey('protected')), isEmpty);
    expect(jsonEncode(reads), isNot(contains('Confirmed launch day')));
    expect(jsonEncode(reads), isNot(contains(original.content)));
    reads.clear();
    await fixture.service.reviewDetail(id, rid, principal: 'owner');
    final opened = reads.where((row) => row['detail'] != null).map((row) => row['id']);
    expect(opened.toSet(), {rid, (proposal['summary'] as Map)['id']});
    expect(jsonEncode(reads.where((row) => row['detail'] != null).toList()), isNot(contains(another)));
    reads.clear();
    expect((await fixture.decide(extra, action: 'reject')).json['status'], 'rejected');
    expect(reads.where((row) => row['id'] == rid && row['detail'] != null), isEmpty);
    await fixture.sessions.clearCurrentLifetime(id, await fixture.sessions.getConversationState(id), DateTime.now());
    expect(await fixture.service.openReview(id, rid), isNull);
    expect(await fixture.service.openSummary(id, (proposal['summary'] as Map)['id'] as String), isNull);
    await writer.close();
    await observer.close();
    final control = await installation.observe(dsn: dsn);
    await control.execute('ALTER TABLE conversation_findings DROP CONSTRAINT conversation_findings_pkey');
    await expectLater(installation.open(dsn: dsn), throwsA(isA<SchemaIncompatibleException>()));
  });
  for (final cut in [MemoryCorpusTransition.beforeCommitMarker, MemoryCorpusTransition.commitMarkerReplaced]) {
    test('approval journal recovery ${cut.name}', () async {
      final review = await fixture.prepare();
      final initial = fixture.base;
      final id = review['id'];
      late String operation;
      fixture.onTransition = (event) async {
        if (event != MemoryCorpusTransition.stageWritten) return;
        final row = (await observer.query("SELECT * FROM review_operations WHERE review_id=? AND kind='approval'", [
          id,
        ])).single;
        operation = row['id'] as String;
        expect(row['status'], 'pending');
        expect(row['expected_revision'], initial);
        expect(row['protected'], contains('entry_fingerprint'));
        expect(
          await observer.query(
            "SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND state='idle in transaction'",
          ),
          isEmpty,
        );
      };
      fixture.crashAt = cut;
      expect((await fixture.decide(review)).json['status'], 'outcomeUnknown');
      await replaceHost();
      final committed = cut == MemoryCorpusTransition.commitMarkerReplaced;
      final restoredPage = committed ? await wireReviewMemoryPage(fixture, preparedBackend: writer) : null;
      if (!committed) await store().bindReviews('owner', fixture.corpus);
      final beforeCheck = await observer.query("SELECT id FROM review_operations WHERE status='pending'");
      expect(beforeCheck, isEmpty);
      final checked = (await fixture.decide(review, action: 'check')).json;
      expect(checked['status'], committed ? 'saved' : 'pending');
      expect(
        (await observer.query('SELECT status FROM review_operations WHERE id=?', [operation])).single['status'],
        committed ? 'committed' : 'rolled_back',
      );
      if (!committed) {
        expect(await fixture.values, ['Monday']);
        expect(checked['receipt'], isNull);
      }
      final saved = (await fixture.decide(review)).json;
      final queue = await fixture.service.reviewQueue('owner', page: 1, pageSize: 5);
      expect(queue.rows.single['status'], 'saved');
      expect(queue.pending, 0);
      expect(saved['status'], 'saved');
      expect(saved['search_current'], committed);
      expect(await fixture.values, ['Book the room', 'Thursday']);
      final page = restoredPage ?? await wireReviewMemoryPage(fixture, preparedBackend: writer);
      await fixture.corpus.authenticate(await fixture.corpus.manifest());
      final indexHits = await page.storage.searchBackend.search('entry_fingerprint');
      expect(indexHits, isEmpty);
      expect(await page.storage.searchBackend.search((await fixture.values).last), isNotEmpty);
      final again = (await fixture.decide(review)).json;
      expect(again['receipt'], saved['receipt']);
      expect(again['search_current'], true);
      await fixture.otherEdit();
      final staleIndex = (await fixture.decide(review)).json;
      expect(staleIndex['receipt'], saved['receipt']);
      expect(staleIndex['search_current'], false);
      expect((await fixture.corpus.manifest()).collectionRevision, initial + 2);
      expect(fixture.calls, 0);
      expect((await fixture.decide(review, patch: {'decision': 'stale'})).json['status'], 'invalid');
      final detail = (await fixture.call('GET', fixture.reviewPath(id as String))).json;
      final index = await observer.query('SELECT body FROM conversation_findings');
      final export = await fixture.messages.getMessages(fixture.sessionId);
      final context = await fixture.corpus.curationSnapshot(maxIndexBytes: 4096, includeObservations: false);
      expect(context.entries.map((entry) => entry.content).join(' '), isNot(contains('entry_fingerprint')));
      expect(await observer.query('SELECT id FROM kg_facts'), isEmpty);
      final diagnostics = await observer.query('SELECT id,witness,status FROM review_operations');
      expect(
        jsonEncode([detail, index, export.map((row) => row.toJson()).toList(), diagnostics]),
        isNot(contains('entry_fingerprint')),
      );
      expect(await observer.query("SELECT 1 FROM conversation_chunks WHERE text LIKE '%entry_fingerprint%'"), isEmpty);
      expect(await observer.query("SELECT 1 FROM conversation_findings WHERE audience!='owner'"), isEmpty);
    });
  }
  for (final cut in [MemoryCorpusTransition.beforeCommitMarker, MemoryCorpusTransition.commitMarkerReplaced]) {
    test('reversal journal recovery ${cut.name}', () async {
      final original = await fixture.values;
      final entry = (await fixture.corpus.readCorpus()).topics.first.entries.first;
      final review = await fixture.prepare();
      final receipt = (await fixture.decide(review)).json['receipt'];
      final id = review['id'] as String;
      final channel = await fixture.sessions.createSession();
      await fixture.exchange('Previously published fact', inSession: channel.id);
      final graph = PostgresPublicationGraphStore(writer);
      final fact = await graph.publish(
        entity: 'Public agenda',
        predicate: 'room',
        base: await graph.publicationBase('Public agenda', 'room'),
        witness: 'approved-by-team',
        stillAllowed: () async => true,
        write: () async =>
            (await writer.query(
                  """INSERT INTO kg_facts(entity,predicate,value,valid_from,source)
          VALUES('Public agenda','room','Boardroom','2026-01-01',?) RETURNING id""",
                  [channel.id],
                )).single['id']
                as int,
      );
      expect(fact, isNotNull);
      await replaceHost();
      Future<MemoryReversal> reverse([String? decision]) =>
          fixture.service.reviewReversal(fixture.sessionId, id, principal: 'owner', decision: decision);
      final cancelled = await reverse();
      expect(cancelled.status, MemoryReversalStatus.preview);
      expect(cancelled.changes, hasLength(2));
      expect(await fixture.values, ['Book the room', 'Thursday']);
      await fixture.otherEdit();
      expect((await reverse(cancelled.decision)).status, MemoryReversalStatus.blocked);
      expect(await fixture.values, ['Book the room', 'Thursday', 'Unrelated edit']);
      final fresh = (await reverse()).decision!;
      fixture.crashAt = cut;
      expect((await reverse(fresh)).status, MemoryReversalStatus.outcomeUnknown);
      await fixture.reopenServer(store());
      final checked = await reverse();
      expect(
        checked.status,
        cut == MemoryCorpusTransition.commitMarkerReplaced
            ? MemoryReversalStatus.reversed
            : MemoryReversalStatus.preview,
      );
      final reversed = await reverse(fresh);
      expect(reversed.status, MemoryReversalStatus.reversed);
      expect((await reverse(fresh)).receipt, reversed.receipt);
      expect((await reverse()).receipt, reversed.receipt);
      expect(await fixture.values, [...original, 'Unrelated edit']);
      final restored = (await fixture.corpus.readCorpus()).topics
          .expand((row) => row.entries)
          .singleWhere((row) => row.id == entry.id);
      expect(restored.revision, greaterThan(entry.revision));
      expect(restored.provenance.sourceLocator, entry.provenance.sourceLocator);
      expect((await fixture.decide(review)).json['receipt'], receipt);
      expect((await fixture.messages.getMessages(channel.id)).first.content, 'Previously published fact');
      expect(await PostgresPublicationGraphStore(observer).publishedFact('approved-by-team'), fact);
      expect((await fixture.messages.getMessages(fixture.sessionId)).first.content, contains('Thursday'));
      expect(
        await observer.query("SELECT id FROM review_operations WHERE review_id=? AND status='committed'", [id]),
        hasLength(2),
      );
    });
  }
  test('unresolved workspace effect', () async {
    final review = await fixture.prepare();
    final initial = fixture.base;
    final id = review['id'] as String;
    final other = await freshProposal(fixture);
    fixture.sessionId = review['session_id'] as String;
    final alternate = await snapshotWithoutProof();
    final paused = Completer<void>();
    final resume = Completer<void>();
    var dispatches = 0;
    fixture.onTransition = (event) async {
      if (event != MemoryCorpusTransition.commitMarkerReplaced) return;
      dispatches++;
      paused.complete();
      await resume.future;
    };
    fixture.crashAt = MemoryCorpusTransition.commitMarkerReplaced;
    final recovery = PostgresConversations(writer, language: 'simple');
    await recovery.bindReviews('owner', fixture.corpus);
    final delayed = fixture.decide(review);
    await paused.future.timeout(const Duration(seconds: 5));
    final operation = (await observer.query("SELECT id,witness FROM review_operations WHERE status='pending'")).single;
    await PostgresConversations.reconcileSettlements(writer);
    expect(await recovery.unresolvedReviews(), hasLength(1));
    final late = Directory(fixture.corpus.workspaceDir);
    await writer.close();
    writer = await installation.open();
    final replacement = store();
    final isolated = ReviewFixture.restored(alternate, fixture.sessionId, replacement);
    addTearDown(isolated.close);
    final unrelated = isolated.corpus;
    try {
      await replacement.bindReviews('owner', unrelated);
      final blocked = await replacement.unresolvedReviews();
      expect(blocked.single['id'], operation['id']);
      final unknown = (await isolated.decide(review)).json;
      expect(unknown['status'], 'outcomeUnknown');
      isolated.sessionId = other.id;
      expect((await isolated.decide(other.review)).json['status'], 'outcomeUnknown');
      isolated.sessionId = fixture.sessionId;
      expect((await isolated.call('GET', isolated.reviewPath(id))).json['operation_id'], operation['id']);
      await isolated.otherEdit(outcome: 'rejected');
      final independent = await ReviewFixture.open();
      await replacement.bindReviews('agent:amber', independent.corpus);
      await independent.otherEdit();
      expect(await independent.values, ['Monday', 'Unrelated edit']);
      expect(blocked.single['expected_revision'], initial);
      expect(blocked.single, isNot(contains('protected')));
      expect(
        await replacement.resolveReview(unrelated, operation['id'] as String, operation['witness'] as String),
        isNull,
      );
      expect(await replacement.unresolvedReviews(), hasLength(1));
      expect(dispatches, 1);
      expect((await unrelated.manifest()).collectionRevision, initial);
      expect(await late.exists(), isTrue);
    } finally {
      resume.complete();
      await delayed;
    }
    await fixture.reopenServer(replacement);
    await replacement.bindReviews('owner', fixture.corpus);
    expect(await replacement.unresolvedReviews(), isEmpty);
    expect((await fixture.decide(review)).json['status'], 'saved');
    expect((await fixture.decide(other.review)).json['status'], isNot('saved'));
    expect(await fixture.values, ['Book the room', 'Thursday']);
    expect((await fixture.corpus.manifest()).collectionRevision, initial + 1);
    expect(dispatches, 1);
  });
  for (final path in ['daily', 'idle', 'manual', 'archive']) {
    test('an unreviewed proposal survives archiving by $path', () async {
      final resets = SessionResetService(
        sessions: fixture.sessions,
        messages: fixture.messages,
        resetHour: -1,
        idleTimeoutMinutes: 1,
      );
      addTearDown(resets.dispose);
      final main = (await fixture.sessions.getOrCreateMainSession()).id;
      fixture.sessionId = main;
      fixture.notesOnly = true;
      await fixture.exchange('Nothing to remember');
      await fixture.service.prepare(main, scheduled: true);
      fixture.notesOnly = false;
      await fixture.exchange('Agreed schedule');
      final overnight = await fixture.service.prepare(main, scheduled: true);
      final proposal = (await fixture.service.reviewDetail(main, overnight.summary!.reviewId!))!;

      switch (path) {
        case 'daily':
          await resets.runDailyReset();
        case 'idle':
          await resets.runIdleReset(main);
        case 'manual':
          await resets.resetSession(main);
        case 'archive':
          await fixture.sessions.updateSessionType(main, SessionType.archive);
          await fixture.sessions.updateTitle(main, 'Yesterday');
      }
      expect((await fixture.sessions.getSession(main))!.type, SessionType.archive);

      final queue = await fixture.service.reviewQueue('owner', page: 1, pageSize: 10);
      expect(queue.pending, 1);
      expect(queue.rows.single, containsPair('id', proposal['id']));
      final kept = await fixture.service.reviewDetail(main, proposal['id']! as String);
      expect(kept, containsPair('archived', true));
      final change = (kept!['changes']! as List).first as Map;
      final original = (change['sources'] as List).first as String;
      expect(await fixture.service.openReviewSource(main, proposal['id']! as String, original), isNotNull);
      // Archiving still ends the handoff, the scan position and new extraction.
      expect(
        (await observer.query('SELECT kind FROM conversation_findings WHERE session_id=? ORDER BY kind', [
          main,
        ])).map((row) => row['kind']),
        ['reviews', 'summaries'],
      );
      expect((await fixture.service.prepare(main)).status, FindingsStatus.unavailable);

      final saved = await fixture.decide(proposal);
      expect(saved.json['status'], 'saved');
      expect(await fixture.values, ['Book the room', 'Thursday']);
      expect((await fixture.decide(proposal, action: 'check')).json['receipt'], saved.json['receipt']);
      expect(
        (await fixture.service.reviewReversal(main, proposal['id']! as String, principal: 'owner')).status,
        MemoryReversalStatus.preview,
      );
      await fixture.sessions.deleteSession(main);
      expect((await fixture.service.reviewQueue('owner', page: 1, pageSize: 10)).rows, isEmpty);
      expect(await observer.query('SELECT id FROM conversation_findings WHERE session_id=?', [main]), isEmpty);
    });
  }
  test('an archived proposal can be rejected and a stale one asks for resume', () async {
    final proposal = await fixture.prepare();
    final first = fixture.sessionId;
    final other = await freshProposal(fixture);
    for (final id in [first, other.id]) {
      await fixture.sessions.updateSessionType(id, SessionType.archive);
    }
    expect((await fixture.decide(other.review)).json['status'], 'saved');
    expect(await fixture.service.reviewDetail(first, proposal['id'] as String), containsPair('status', 'baseChanged'));
    fixture.sessionId = first;
    expect((await fixture.decide(proposal, action: 'reject')).json['status'], 'rejected');
    expect((await fixture.service.reviewQueue('owner', page: 1, pageSize: 10)).pending, 0);
  });
  for (final path in ['clear', 'archive', 'reset', 'delete', 'retention']) {
    test('private review retirement $path', () async {
      final key = await fixture.sessions.getOrCreateMainSession();
      if (path == 'reset') {
        fixture.sessionId = key.id;
        await fixture.exchange('Agreed schedule');
      }
      final first = await fixture.prepare();
      final firstId = first['id'] as String;
      final session = fixture.sessionId;
      expect((await fixture.decide(first)).json['status'], 'saved');
      final preview = await fixture.service.reviewReversal(session, firstId, principal: 'owner');
      final second = await freshProposal(fixture);
      final saved = (await fixture.decide(second.review)).json;
      expect(saved['status'], 'saved');
      expect(sessionResetConfirmation(archives: path == 'reset'), contains('reverse'));
      final values = await fixture.values;
      final pending = await freshProposal(fixture);
      fixture.crashAt = MemoryCorpusTransition.commitMarkerReplaced;
      expect((await fixture.decide(pending.review)).json['status'], 'outcomeUnknown');
      Future<void> retire(String id) async {
        switch (path) {
          case 'clear':
            await clearConversation(
              sessions: fixture.sessions,
              messages: fixture.messages,
              sessionId: id,
              now: DateTime.now(),
            );
          case 'archive':
            await fixture.sessions.updateSessionType(id, SessionType.archive);
          case 'reset' when id == key.id:
            expect(
              await fixture.sessions.rotateCurrent(
                key,
                expectedRevision: (await fixture.sessions.getConversationState(id)).revision,
              ),
              isTrue,
            );
          case 'retention':
            final report = await SessionMaintenanceService(
              sessions: fixture.sessions,
              config: const SessionMaintenanceConfig(maxSessions: 1),
              activeChannelKeys: {},
              activeJobIds: {},
              isSessionActive: (key) => key == second.id,
            ).run(modeOverride: MaintenanceMode.enforce);
            expect(report.sessionsArchived, greaterThan(0));
          default:
            await fixture.sessions.deleteSession(id);
        }
      }

      await retire(session);
      if (path != 'retention') await retire(pending.id);
      expect(await observer.query('SELECT id FROM review_operations WHERE session_id=?', [session]), isEmpty);
      expect(
        await observer.query("SELECT id FROM review_operations WHERE session_id=? AND status='pending'", [pending.id]),
        hasLength(1),
      );
      await replaceHost();
      await store().bindReviews('owner', fixture.corpus);
      expect(await store().unresolvedReviews(), isEmpty);
      expect(await fixture.service.reviewDetail(session, firstId), isNull);
      expect(
        (await fixture.service.reviewReversal(session, firstId, principal: 'owner', decision: preview.decision)).status,
        MemoryReversalStatus.unavailable,
      );
      expect(await fixture.values, containsAll(values));
      fixture.sessionId = second.id;
      expect((await fixture.decide(second.review)).json['receipt'], saved['receipt']);
      expect(
        (await fixture.service.reviewReversal(second.id, second.review['id'] as String, principal: 'owner')).status,
        MemoryReversalStatus.preview,
      );
    });
  }
  test('protected review capacity', () async {
    final source = fixture.sessionId;
    final receipts = <String, Object?>{};
    for (var i = 1; i <= 32; i++) {
      await fixture.exchange('Make decision $i');
      final proposal = await fixture.scheduledDecision(i);
      final saved = (await fixture.decide(proposal)).json;
      expect(saved['status'], 'saved');
      receipts[proposal['id'] as String] = saved['receipt'];
    }
    await fixture.exchange('Decision deferred');
    expect((await fixture.service.prepare(source, scheduled: true)).status.name, 'reviewLimit');
    final manual = await fixture.call('POST', '/api/sessions/$source/summary');
    expect(manual.json['status'], 'reviewLimit');
    expect(fixture.calls, 32);
    await replaceHost();
    expect(await fixture.service.scheduledPosition(source), 33);
    expect((await fixture.service.prepare(source, scheduled: true)).status.name, 'reviewLimit');
    expect(fixture.calls, 0);
    for (final item in receipts.entries) {
      final restored = await fixture.service.reviewDetail(source, item.key);
      expect(restored?['receipt'], item.value);
    }
    final disposable = await freshProposal(fixture);
    for (var i = 1; i <= 32; i++) {
      await fixture.exchange('Newer exchange $i');
      expect((await fixture.service.prepare(disposable.id, scheduled: true)).createdReview, isTrue);
    }
    expect(await fixture.service.reviewDetail(disposable.id, disposable.review['id'] as String), isNull);
    expect(await observer.query('SELECT id FROM review_operations WHERE session_id=?', [source]), hasLength(32));
  });
  test('selective findings progress', () async {
    final key = SessionKey.groupShared(agentId: 'main', channelType: 'slack', groupId: 'C0TEAM', threadId: '10');
    final channel = await fixture.sessions.createSession(type: SessionType.channel, channelKey: key);
    final turn = TurnProvenance.channel(
      channelType: ChannelType.slack,
      sessionKey: key,
      recipientId: 'C0TEAM',
      threadId: '10',
      senderId: 'actor-blair',
    );

    final id = channel.id;
    final late = await fixture.request(id, 'Waiting for the update');
    const unrelated = 'UNRELATED HISTORY';
    await fixture.messages.insertMessage(sessionId: id, role: 'system', content: unrelated * 510000);
    await fixture.exchange('Second native request', inSession: id, scope: 'granted');
    await fixture.complete(id, late, scope: 'granted');
    Future<FindingsOutcome> dream() => fixture.service.prepare(
      id,
      provenance: turn,
      scheduled: true,
      scheduledExtract: (session, state, input, origin, check) async {
        expect(origin, turn);
        expect(await check(), isTrue);
        return fixture.service.extract(session, state, input, origin, check);
      },
    );
    Future<int?> position() => fixture.service.scheduledPosition(id, provenance: turn);
    reads.clear();
    expect(await fixture.service.recentSenders(id, stillReading: () => true), ['actor-blair']);
    fixture.invalidOutput = true;
    expect((await dream()).status, FindingsStatus.failed);
    fixture.invalidOutput = false;
    expect(await position(), 0);
    fixture.onExtract = () async {
      fixture.destinationAvailable = false;
    };
    expect((await dream()).status, FindingsStatus.unavailable);
    fixture.onExtract = null;
    fixture.destinationAvailable = true;
    expect(await position(), 0);
    final constraint = "ALTER TABLE conversation_findings ADD CONSTRAINT refuse_progress CHECK(kind<>'cursors')";
    await observer.execute(constraint);
    try {
      expect((await dream()).status, FindingsStatus.unavailable);
    } on StorageException catch (error) {
      expect(error, isA<StorageException>());
    }
    await observer.execute('ALTER TABLE conversation_findings DROP CONSTRAINT refuse_progress');
    expect(await observer.query('SELECT id FROM conversation_findings WHERE session_id=?', [id]), isEmpty);
    expect(await position(), 0);
    final settled = (await dream()).summary!;
    expect(settled.newlyReviewed, 2);
    expect(settled.last, 2);
    final supplied = fixture.inputs.last['new_originals'] as List;
    expect(supplied, hasLength(4));
    expect(jsonEncode(supplied), contains(late));
    expect(jsonEncode(supplied), contains('Second native request'));
    expect(await position(), 2);
    expect(reads.where((row) => row['content'].toString().contains(unrelated)), isEmpty);
    final bodies = reads.where((row) => row.containsKey('content')).length;
    await replaceHost();
    await fixture.sessions.deleteSession(fixture.sessionId);
    expect((await dream()).status, FindingsStatus.empty);
    expect(fixture.calls, 0);
    await fixture.exchange('New conclusion', inSession: id, scope: 'granted');
    for (var i = 0; i < 40; i++) {
      final original = await fixture.request(id, 'Other audience $i');
      await fixture.messages.replaceMessageWithIdentity(
        sessionId: id,
        messageId: original,
        content: 'Other audience $i',
        metadata: jsonEncode({'senderId': i == 0 ? 'shared-member' : 'former-participant'}),
      );
      await fixture.complete(id, original, scope: 'another');
    }
    reads.clear();
    expect(await fixture.service.recentSenders(id, stillReading: () => true), [
      'former-participant',
      'shared-member',
      'actor-blair',
    ]);
    expect(
      reads.where((row) => row.containsKey('content') || row.containsKey('metadata') && row.containsKey('role')),
      isEmpty,
    );
    reads.clear();
    final root = await fixture.root.createTemp('provider-');
    final (:turns, :wire) = await dreamingBoundary(fixture.sessions, root);
    final hints = KvService(filePath: '${root.path}/kv.json');
    addTearDown(hints.dispose);
    final job = DreamingJob(
      fixture.sessions,
      fixture.service,
      turns,
      (_, sender) => sender == 'actor-blair' ? turn : null,
      hints,
    );
    expect(await hints.get('dreaming:scan_after'), isNull);
    final fire = job.run(Completer<void>().future);
    await wire.waitForNextRequest();
    final frame = jsonEncode(wire.requests.single.frame);
    expect(frame, contains('New conclusion'));
    expect(frame, contains('earlier_originals'));
    expect(frame, isNot(contains('Other audience')));
    expect(wire.contexts.single.source, dreamingJobId);
    await wire.replyNext('empty findings', structured: {'findings': [], 'changes': []});
    expect((await fire).reviewed, 1);
    expect(await position(), 3);
    expect(await hints.get('dreaming:scan_after'), id);
    expect(wire.requests, hasLength(1));
    expect(reads.where((row) => row['content'].toString().startsWith('Other audience')), isEmpty);
    expect(reads.where((row) => row.containsKey('content')).length, lessThanOrEqualTo(bodies));
    expect((await job.run(Completer<void>().future)).calls, 0);
    expect(wire.requests, hasLength(1));
    expect(
      await fixture.sessions.rotateCurrent(
        channel,
        expectedRevision: (await fixture.sessions.getConversationState(id)).revision,
      ),
      isTrue,
    );
    expect(await position(), isNull);
    expect(await observer.query('SELECT id FROM conversation_findings WHERE session_id=?', [id]), isEmpty);
    expect(await fixture.service.openSummary(id, settled.id, provenance: turn), isNull);
  });
}

Future<({String id, Map<String, dynamic> review})> freshProposal(ReviewFixture fixture) async {
  final id = (await fixture.sessions.createSession()).id;
  await fixture.exchange('Choose different tasks', inSession: id);
  fixture.sessionId = id;
  return (id: id, review: await fixture.prepare());
}
