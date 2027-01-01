import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/conversation/conversation_clear.dart';
import 'package:dartclaw_runtime/src/conversation/session_findings.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

void main() {
  test('settles bounded completion ranges across interruption and reset', () async {
    final fixture = _Conversation();
    final key = SessionKey.groupShared(agentId: 'main', channelType: 'slack', groupId: 'C0TEAM', threadId: '10');
    final source = await fixture.sessions.createSession(type: SessionType.channel, channelKey: key);
    final provenance = TurnProvenance.channel(
      channelType: ChannelType.slack,
      sessionKey: key,
      recipientId: 'C0TEAM',
      threadId: '10',
      senderId: 'alex',
    );
    final late = await fixture.request(source, 'queued before several other originals');
    final delayedAt = DateTime.utc(2026, 12, 15, 23);
    final firstOfSecondRange = await fixture.request(source, '23:00 exchange', at: delayedAt);
    for (var index = 1; index <= 12; index++) {
      final item = await fixture.request(source, 'normal $index');
      await fixture.complete(item, scope: 'admitted');
    }
    await fixture.complete(firstOfSecondRange, scope: 'admitted');
    final first = await fixture.findings.prepare(source.id, scheduled: true, provenance: provenance);
    expect(first.summary?.first, 1);
    expect(first.summary?.last, 12);
    expect(first.summary?.newlyReviewed, 12);
    expect(first.summary?.skippedAfter, 1);
    expect(await fixture.findings.scheduledPosition(source.id, provenance: provenance), 12);

    // Reopen after a missed day. A late outcome carries its actual completion position.
    await fixture.complete(late, scope: 'admitted');
    final coalesced = await fixture.request(
      source,
      'batch wrapper',
      sources: [
        {'id': 'native-one', 'text': 'first batched original', 'senderId': 'alex'},
        {'id': 'native-two', 'text': 'second batched original', 'senderId': 'alex'},
      ],
    );
    await fixture.complete(coalesced, scope: 'admitted');
    final reopened = fixture.reopen();
    reopened.sessions.stop = _Stop.before;
    expect((await reopened.findings.prepare(source.id, scheduled: true, provenance: provenance)).summary, isNull);
    expect(await reopened.findings.scheduledPosition(source.id, provenance: provenance), 12);
    reopened.sessions.stop = _Stop.after;
    expect((await reopened.findings.prepare(source.id, scheduled: true, provenance: provenance)).summary, isNull);
    final covered = _rows(reopened.inputs.last, 'new_originals');
    expect(covered.where((row) => row['role'] == 'user').map((row) => row['text']), [
      '23:00 exchange',
      'queued before several other originals',
      'first batched original',
      'second batched original',
    ]);
    expect(covered.map((row) => row['position']).toSet(), {13, 14, 15});
    expect(covered.map((row) => row['message_id']).toSet(), hasLength(7));
    final afterStop = reopened.reopen();
    expect(await afterStop.findings.scheduledPosition(source.id, provenance: provenance), 15);
    expect(
      (await afterStop.findings.prepare(source.id, scheduled: true, provenance: provenance)).status,
      FindingsStatus.empty,
    );
    expect(afterStop.inputs, isEmpty);

    final newer = await afterStop.request(source, 'new message arriving after a missed day');
    await afterStop.complete(newer, scope: 'admitted');
    afterStop.payload = (_) => {'findings': 'malformed', 'changes': []};
    expect(
      (await afterStop.findings.prepare(source.id, scheduled: true, provenance: provenance)).status,
      FindingsStatus.failed,
    );
    expect(await afterStop.findings.scheduledPosition(source.id, provenance: provenance), 15);

    var allowed = true;
    afterStop.payload = (_) {
      allowed = false;
      return _empty;
    };
    final refused = await afterStop.findings.prepare(
      source.id,
      scheduled: true,
      provenance: provenance,
      stillRunning: () => allowed,
    );
    expect(refused.summary, isNull);
    expect(await afterStop.findings.scheduledPosition(source.id, provenance: provenance), 15);
    final outstanding = await afterStop.request(source, 'old lifetime late request');
    final calls = afterStop.inputs.length;
    await clearConversation(
      sessions: afterStop.sessions,
      messages: afterStop.messages,
      sessionId: source.id,
      now: DateTime.utc(2026, 12, 18),
    );
    await expectLater(afterStop.complete(outstanding, scope: 'admitted'), throwsStateError);
    expect(afterStop.inputs, hasLength(calls));
    expect(await afterStop.findings.scheduledPosition(source.id, provenance: provenance), 0);
    afterStop.payload = (_) => _empty;
    final replacement = await afterStop.request(source, 'replacement question');
    await afterStop.complete(replacement, scope: 'admitted');
    final clean = await afterStop.findings.prepare(source.id, scheduled: true, provenance: provenance);
    expect(clean.summary?.newlyReviewed, 1);
    expect(clean.summary?.last, 1);
    expect(afterStop.inputs.last, contains('replacement question'));
    expect(afterStop.inputs.last, isNot(contains('old lifetime')));
  });

  test('settles bounded completion ranges across interruption and reset beyond the original lookup prefix', () async {
    final fixture = _Conversation();
    final source = await fixture.sessions.createSession();
    for (var position = 1; position <= 258; position++) {
      final request = await fixture.request(source, 'exchange $position');
      await fixture.complete(request);
    }
    final coverage = <(int?, int?)>[];
    for (var position = 12; position <= 252; position += 12) {
      final range = await fixture.findings.prepare(source.id, scheduled: true);
      expect(range.summary?.last, position);
      expect(range.summary?.newlyReviewed, 12);
      if (position <= 24) {
        final saved = (await fixture.findings.openSummary(source.id, range.summary!.id))!;
        coverage.add((saved.skippedBefore, saved.skippedAfter));
      }
    }
    // The sample cannot count all 246 later exchanges or the eight preceding the second pass's rereads.
    expect(coverage, [(0, null), (null, null)]);
    final reopened = fixture.reopen();
    final tail = await reopened.findings.prepare(source.id, scheduled: true);
    expect(tail.summary?.first, 253);
    expect(tail.summary?.last, 258);
    expect(tail.summary?.newlyReviewed, 6);
    expect(tail.summary?.skippedBefore, isNull);
    expect(tail.summary?.skippedAfter, 0);
    expect(
      _rows(reopened.inputs.single, 'new_originals').where((row) => row['role'] == 'user').last['text'],
      'exchange 258',
    );
    expect(reopened.inputs.single, contains('exchange 252'));
    expect(await reopened.findings.openSummary(source.id, tail.summary!.id), isNotNull);
    expect((await reopened.findings.prepare(source.id, scheduled: true)).status, FindingsStatus.empty);
    expect(reopened.inputs, hasLength(1));
    final recent = (await reopened.findings.prepare(source.id)).summary!;
    expect(recent.first, 247);
    expect(recent.skippedBefore, isNull);
    expect(recent.skippedAfter, 0);
  });

  test('settles bounded completion ranges across interruption and reset with a newly visible queued answer', () async {
    final fixture = _Conversation();
    final source = await fixture.sessions.createSession();
    final queued = await fixture.request(source, 'queued reply');
    final newer = await fixture.request(source, 'newer reply');
    final at = DateTime.utc(2026, 12, 16);
    final submission = ConversationSubmissionClaim(
      submissionId: 'queued',
      revisionId: 'queued-r1',
      messageId: queued.id,
      payloadDigest: 'fixture',
      message: queued.content,
      commitState: SubmissionCommitState.committed,
      workState: ConversationWorkState.queued,
      createdAt: at,
      updatedAt: at,
    );
    final initial = (await fixture.sessions.getConversationState(source.id)).put(submission);
    await fixture.sessions.updateConversationState(source.id, initial);
    fixture.sessions.afterStateRead = () async {
      await fixture.sessions.updateConversationState(
        source.id,
        initial.put(submission.copyWith(workState: ConversationWorkState.running)),
      );
      await fixture.complete(queued);
      await fixture.complete(newer);
    };

    final stale = await fixture.findings.prepare(source.id, scheduled: true);
    expect(stale.status, FindingsStatus.unavailable);
    expect(fixture.inputs, isEmpty);
    expect(await fixture.findings.scheduledPosition(source.id), 0);

    final next = await fixture.request(source, 'next fire reply');
    final seen = await fixture.findings.prepare(
      source.id,
      scheduled: true,
      scheduledExtract: (_, _, input, _, check) async {
        expect(await check(), isTrue);
        expect(_rows(input, 'new_originals').map((row) => row['position']).toSet(), {1, 2});
        await fixture.complete(next);
        return const FindingsExtraction(payload: _empty);
      },
    );
    expect(seen.summary?.newlyReviewed, 2);
    expect(seen.hasUnreviewedLater, isTrue);
    expect(seen.summary?.skippedAfter, isNull);
    expect(seen.summary?.incomplete, isTrue);
    expect(await fixture.findings.scheduledPosition(source.id), 2);
    final tail = await fixture.findings.prepare(source.id, scheduled: true);
    expect(tail.summary?.first, 3);
    expect(tail.summary?.last, 3);
  });

  test('a late completion invalidates even a nonzero exact count of later exchanges', () async {
    final fixture = _Conversation();
    final source = await fixture.sessions.createSession();
    for (var index = 1; index <= 13; index++) {
      await fixture.complete(await fixture.request(source, 'exchange $index'));
    }
    final result = await fixture.findings.prepare(
      source.id,
      scheduled: true,
      scheduledExtract: (_, _, _, _, check) async {
        expect(await check(), isTrue);
        await fixture.complete(await fixture.request(source, 'late'));
        return const FindingsExtraction(payload: _empty);
      },
    );
    expect(result.summary?.last, 12);
    expect(result.summary?.skippedAfter, isNull);
    expect(result.hasUnreviewedLater, isTrue);
    final next = await fixture.findings.prepare(source.id, scheduled: true);
    expect(next.summary?.newlyReviewed, 2);
    expect(next.summary?.last, 14);
  });

  test('a completion beyond the byte window cannot advance the scheduled cursor', () async {
    final fixture = _Conversation();
    final source = await fixture.sessions.createSession();
    await fixture.complete(await fixture.request(source, 'First exchange'));
    expect((await fixture.findings.prepare(source.id, scheduled: true)).summary?.last, 1);
    final queued = await fixture.request(source, 'Queued before the byte limit');
    await fixture.request(source, 'x' * (8 * 1024 * 1024));
    await fixture.complete(queued);

    for (final attempt in [fixture, fixture.reopen()]) {
      final calls = attempt.inputs.length;
      final result = await attempt.findings.prepare(source.id, scheduled: true);
      expect(result.status, FindingsStatus.unavailable);
      expect(result.summary, isNull);
      expect(await attempt.findings.scheduledPosition(source.id), 1);
      expect(attempt.inputs, hasLength(calls));
    }
  });

  test('a requested summary retains incomplete coverage when the extended scan is unavailable', () async {
    final fixture = _Conversation();
    final source = await fixture.sessions.createSession();
    for (var position = 1; position <= 258; position++) {
      await fixture.complete(await fixture.request(source, 'exchange $position'));
    }
    await fixture.request(source, 'x' * (8 * 1024 * 1024));

    final result = await fixture.findings.prepare(source.id);
    expect(result.summary?.last, 256);
    expect(result.summary?.newlyReviewed, 12);
    expect(result.summary?.incomplete, isTrue);
    expect(result.summary?.skippedBefore, 240);
    expect(result.summary?.skippedAfter, isNull);
    expect(await fixture.findings.openSummary(source.id, result.summary!.id), isNotNull);
    expect(await fixture.findings.scheduledPosition(source.id), 0);
  });

  test('rereads earlier originals without advancing progress twice', () async {
    final fixture = _Conversation();
    final source = await fixture.sessions.createSession();
    final monday = await fixture.request(source, 'Propose Monday for launch.');
    await fixture.complete(monday);
    final first = await fixture.findings.prepare(source.id, scheduled: true);
    expect(first.summary?.newlyReviewed, 1);
    final dayTwo = fixture.reopen();
    final thursday = await dayTwo.request(source, 'Move it to Thursday. The dependency arrives Wednesday. Venue open.');
    await dayTwo.complete(thursday);
    dayTwo.payload = (input) => {
      'findings': [
        {
          'kind': 'correction',
          'text': 'Thursday replaces Monday because of the Wednesday dependency.',
          'sources': [monday.id, thursday.id],
        },
        {
          'kind': 'open_question',
          'text': 'Venue open.',
          'sources': [thursday.id],
        },
      ],
      'changes': [
        {
          'entry_id': null,
          'topic': 'launch',
          'summary': 'Confirmed decision',
          'after': 'Thursday after the Wednesday dependency',
          'reason': 'Replace the Monday proposal',
          'sources': [monday.id, thursday.id],
        },
      ],
    };
    final second = await dayTwo.findings.prepare(source.id, scheduled: true);
    expect(second.summary?.newlyReviewed, 1);
    expect(second.summary?.earlier, 1);
    expect(second.summary?.first, 2);
    expect(second.summary?.last, 2);
    expect(_rows(dayTwo.inputs.last, 'earlier_originals').first['message_id'], monday.id);
    expect(second.summary?.findings.map((item) => item.kind), ['correction', 'open_question']);
    final requested = await dayTwo.findings.prepare(source.id);
    final review = second.summary!.reviewId;
    expect(review, isNotNull);
    expect(requested.summary?.reviewId, review);
    expect(await dayTwo.findings.reject(source.id, review!, principal: 'owner'), isTrue);
    expect((await dayTwo.findings.prepare(source.id)).summary?.reviewId, isNull);
    expect(await dayTwo.findings.scheduledPosition(source.id), 2);
    expect(
      (await dayTwo.corpus.curationSnapshot(
        principal: 'owner',
        maxIndexBytes: 4096,
        maxEntryBytes: 4096,
        maxEntries: 8,
        includeObservations: false,
      )).entries,
      isEmpty,
    );

    for (var number = 0; number < 5; number++) {
      final item = await dayTwo.request(source, 'New intervening topic $number');
      await dayTwo.complete(item);
    }
    await dayTwo.findings.prepare(source.id, scheduled: true);
    final unresolved = await dayTwo.request(source, 'Change that date again.');
    await dayTwo.complete(unresolved);
    dayTwo.payload = (input) {
      expect(input, isNot(contains(monday.id)));
      return {
        'findings': [
          {
            'kind': 'unresolved',
            'text': 'Earlier decision is outside the supplied range.',
            'sources': [unresolved.id],
          },
        ],
        'changes': [],
      };
    };
    final bounded = await dayTwo.findings.prepare(source.id, scheduled: true);
    expect(bounded.summary?.findings.single.kind, 'unresolved');
    expect(bounded.summary?.reviewId, isNull);
    expect(bounded.summary?.last, 8);
  });

  test('rereads earlier originals without advancing progress twice after an original is revoked', () async {
    final fixture = _Conversation();
    final source = await fixture.sessions.createSession();
    final monday = await fixture.request(source, 'Propose Monday.');
    await fixture.complete(monday);
    final first = await fixture.findings.prepare(source.id, scheduled: true);
    expect(first.summary?.last, 1);
    final at = DateTime.utc(2026, 12, 16);
    final state = await fixture.sessions.getConversationState(source.id);
    await fixture.sessions.updateConversationState(
      source.id,
      state.put(
        ConversationSubmissionClaim(
          submissionId: 'original',
          revisionId: 'original-r1',
          messageId: monday.id,
          payloadDigest: 'fixture',
          message: monday.content,
          commitState: SubmissionCommitState.committed,
          workState: ConversationWorkState.removed,
          createdAt: at,
          updatedAt: at,
        ),
      ),
    );
    final thursday = await fixture.request(source, 'Move it to Thursday.');
    await fixture.complete(thursday);
    fixture.payload = (_) => {
      'findings': [
        {
          'kind': 'correction',
          'text': 'Thursday replaces Monday.',
          'sources': [monday.id, thursday.id],
        },
      ],
      'changes': [],
    };
    expect((await fixture.findings.prepare(source.id, scheduled: true)).status, FindingsStatus.failed);
    expect(await fixture.findings.scheduledPosition(source.id), 1);
    fixture.payload = (input) {
      expect(input, isNot(contains(monday.id)));
      return {
        'findings': [
          {
            'kind': 'unresolved',
            'text': 'Which decision should move?',
            'sources': [thursday.id],
          },
        ],
        'changes': [],
      };
    };
    expect((await fixture.findings.prepare(source.id)).summary?.findings.single.kind, 'unresolved');
    expect(await fixture.findings.scheduledPosition(source.id), 1);
    final scheduled = await fixture.findings.prepare(source.id, scheduled: true);
    expect(scheduled.summary?.findings.single.kind, 'unresolved');
    expect(scheduled.summary?.reviewId, isNull);
    expect(scheduled.summary?.earlier, 0);
    expect(scheduled.summary?.newlyReviewed, 1);
    expect(await fixture.findings.scheduledPosition(source.id), 2);
  });
}

const _empty = <String, dynamic>{'findings': [], 'changes': []};
List<Map<String, dynamic>> _rows(String input, String section) =>
    ((jsonDecode(input) as Map<String, dynamic>)[section] as List).cast<Map<String, dynamic>>();

enum _Stop { before, after }

final class _SessionFaults extends SessionService {
  new({required super.baseDir});
  _Stop? stop;
  Future<void> Function()? afterStateRead;

  @override
  Future<ConversationState> getConversationState(String id, {bool withRecords = true}) async {
    final state = await super.getConversationState(id, withRecords: withRecords);
    final afterRead = afterStateRead;
    afterStateRead = null;
    await afterRead?.call();
    return state;
  }

  @override
  Future<bool> writeConversationArtifact(
    String id,
    int lifetime,
    ConversationArtifact kind, {
    required String? generation,
    required Map<String, dynamic> next,
    required bool Function() stillAllowed,
    bool archived = false,
  }) async {
    final fault = stop;
    stop = null;
    if (fault == _Stop.before) throw const FileSystemException('Interrupted before settlement');
    final written = await super.writeConversationArtifact(
      id,
      lifetime,
      kind,
      generation: generation,
      next: next,
      stillAllowed: stillAllowed,
      archived: archived,
    );
    if (fault == _Stop.after) throw const FileSystemException('Interrupted after settlement');
    return written;
  }
}

final class _Conversation {
  factory() {
    final root = Directory.systemTemp.createTempSync('dreaming-progress-');
    addTearDown(() => root.delete(recursive: true));
    return _Conversation.onDisk(root);
  }

  new onDisk(this.root) {
    addTearDown(() async {
      await corpus.close();
      await messages.dispose();
    });
  }

  final Directory root;
  late final sessions = _SessionFaults(baseDir: p.join(root.path, 'sessions'));
  late final messages = MessageService(baseDir: sessions.baseDir);
  late final corpus = MemoryCorpusService(workspaceDir: p.join(root.path, 'workspace'));
  final inputs = <String>[];
  Map<String, dynamic> Function(String) payload = (_) => _empty;
  _Conversation reopen() => _Conversation.onDisk(root)..payload = payload;

  late final findings = SessionFindings(
    sessions: sessions,
    messages: messages,
    corpusFor: (_) => corpus,
    channelScope: (source, turn) => source.channelKey == turn.sessionKey ? 'admitted' : null,
    extract: (_, _, input, _, check) async {
      if (!await check()) return const FindingsExtraction(unavailable: true);
      inputs.add(input);
      return FindingsExtraction(payload: payload(input));
    },
  );

  Future<Message> request(Session source, String text, {DateTime? at, List<Map<String, String>>? sources}) =>
      messages.insertMessageWithIdentity(
        sessionId: source.id,
        messageId: const Uuid().v4(),
        role: 'user',
        content: text,
        createdAt: at ?? DateTime.now(),
        metadata: jsonEncode({'senderId': 'alex', 'channelSources': ?sources}),
      );

  Future<Message> complete(Message request, {String? scope}) => TurnCompletion.persistSuccess(
    messages,
    sessionId: request.sessionId,
    requestId: request.id,
    turnId: 'turn-${request.id}',
    answer: 'Confirmed receipt',
    channelReplayScope: scope,
  );
}
