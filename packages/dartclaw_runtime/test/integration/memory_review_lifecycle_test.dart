import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show SessionType;
import 'package:dartclaw_runtime/src/conversation/conversation_clear.dart';
import 'package:dartclaw_runtime/src/conversation/session_findings.dart'
    show FindingsExtraction, MemoryReversalStatus, SessionFindingsReversal, SessionFindingsReview;
import 'package:test/test.dart';

import 'memory_review_fixture.dart';

void main() {
  test('both scheduled handoffs remain visible by exchange range after restart', () async {
    final fixture = await ReviewFixture.open();
    fixture.notesOnly = true;
    final id = fixture.sessionId;
    final first = await fixture.service.prepare(id, scheduled: true);
    await fixture.exchange('Second day');
    final second = await fixture.service.prepare(id, scheduled: true);
    await fixture.reopen();
    final queue = await fixture.service.reviewQueue('owner', page: 1, pageSize: 10);
    expect(queue.rows.map((row) => row['id']), unorderedEquals([first.summary!.id, second.summary!.id]));
    expect(queue.rows.map((row) => row['title']).toSet(), hasLength(2));
    expect(queue.pending, 0);
    expect(await fixture.service.openPrivateNote(id, first.summary!.id, 'owner'), isNotNull);
  });

  for (final retirement in ['clear', 'delete', 'grant']) {
    test('filters reviews before listing and retires lost sources after $retirement', () async {
      final fixture = await ReviewFixture.open();
      final first = await fixture.prepare();
      final firstId = fixture.sessionId;
      final revoked = (await fixture.sessions.createSession()).id;
      await fixture.sessions.updateTitle(revoked, 'Foreign review marker');
      await fixture.exchange('Second source, independent review', inSession: revoked);
      fixture.sessionId = revoked;
      final second = await fixture.prepare();
      final notesId = (await fixture.sessions.createSession()).id;
      await fixture.sessions.updateTitle(notesId, 'Notes only');
      await fixture.exchange('A source-only handoff', inSession: notesId);
      fixture.notesOnly = true;
      final handoff = (await fixture.service.prepare(notesId)).summary!;
      expect(handoff.reviewId, isNull);
      expect(await fixture.service.openPrivateNote(notesId, handoff.id, 'agent:foreign'), isNull);
      expect(await fixture.service.openPrivateNote(notesId, handoff.id, 'owner'), isNotNull);
      final before = await fixture.service.reviewQueue('owner', page: 1, pageSize: 1);
      expect(before.pending, 2);
      expect(before.hasNext, isTrue);

      switch (retirement) {
        case 'clear':
          await fixture.sessions.updateConversationState(revoked, ConversationState(lifetime: 1, clearing: true));
        case 'delete':
          await fixture.sessions.deleteSession(revoked);
        case 'grant':
          fixture.destinationAvailable = false;
      }
      final after = await fixture.service.reviewQueue('owner', page: 1, pageSize: 1);
      expect(after.pending, retirement == 'grant' ? 0 : 1);
      if (retirement != 'grant') {
        final next = await fixture.service.reviewQueue('owner', page: 2, pageSize: 1);
        expect([...after.rows, ...next.rows].map((row) => row['id']), unorderedEquals([first['id'], handoff.id]));
        expect(next.hasNext, isFalse);
      }
      final denied = await fixture.call('GET', fixture.reviewPath(second['id'] as String));
      expect(denied.json, {'status': 'unavailable', 'message': 'Review unavailable'});
      final change = (second['changes'] as List).first as Map;
      final original = (change['sources'] as List).first as String;
      expect(
        (await fixture.call('GET', '${fixture.reviewPath(second['id'] as String)}/sources/$original')).status,
        404,
      );
      expect((await fixture.decide(second)).json, {'status': 'unavailable'});
      expect(await fixture.values, ['Monday']);
      if (retirement != 'grant') {
        fixture.sessionId = firstId;
        expect((await fixture.call('GET', fixture.reviewPath(first['id'] as String))).status, 200);
      }
    });
  }

  test('filters reviews before listing and retires lost sources during a handoff read', () async {
    final fixture = await ReviewFixture.open();
    fixture.notesOnly = true;
    final prepared = await fixture.service.prepare(fixture.sessionId);
    final id = prepared.summary!.id;
    final allowed = await fixture.service.reviewQueue('owner', page: 1, pageSize: 1);
    expect(allowed.rows.single['id'], id);
    fixture.onPrefix = () async => fixture.destinationAvailable = false;
    final revoked = await fixture.service.reviewQueue('owner', page: 1, pageSize: 1);
    expect(revoked.rows, isEmpty);
    fixture.destinationAvailable = true;
    expect(await fixture.service.openPrivateNote(fixture.sessionId, id, 'owner'), isNull);
  });

  for (final listing in [false, true]) {
    test(
      'rejects the exact set across both entries and later scans during ${listing ? 'listing' : 'detail'}',
      () async {
        final fixture = await ReviewFixture.open();
        final preview = await fixture.prepare();
        final path = fixture.reviewPath(preview['id'] as String);
        final reading = Completer<void>();
        final released = Completer<void>();
        var reads = 0;
        fixture.onPrefix = () async {
          if (++reads != (listing ? 1 : 2)) return;
          reading.complete();
          await released.future;
        };
        final pending = listing
            ? fixture.service.reviewQueue('owner', page: 1, pageSize: 1)
            : fixture.call('GET', path);
        try {
          await reading.future.timeout(const Duration(seconds: 5));
          expect((await fixture.decide(preview, action: 'reject')).json['status'], 'rejected');
        } finally {
          released.complete();
        }
        final result = await pending;
        if (listing) {
          expect((result as ({int pending, bool hasNext, List<Map<String, Object?>> rows})).pending, 0);
          expect(result.rows, isEmpty);
        } else {
          expect((result as ({int status, Map<String, dynamic> json})).status, 404);
          expect(result.json, {'status': 'unavailable', 'message': 'Review unavailable'});
        }
        expect(await fixture.values, ['Monday']);
      },
    );
  }

  for (final retirement in ['archive', 'clear', 'delete']) {
    test('a saved approval survives $retirement while its reversal expires', () async {
      final fixture = await ReviewFixture.open();
      final pending = await fixture.prepare();
      final saved = await fixture.decide(pending);
      expect(saved.json['status'], 'saved');
      final id = fixture.sessionId;
      final reviewId = pending['id'] as String;
      List<Object?> witnesses() =>
          (jsonDecode(File('${fixture.corpus.workspaceDir}/.dartclaw-memory-corpus.json').readAsStringSync())
                  as Map)['commitWitnesses']
              as List;
      final proof = witnesses();
      expect(proof, hasLength(1));
      await fixture.reopen();
      expect((await fixture.decide(pending, action: 'check')).json['receipt'], saved.json['receipt']);
      final preview = await fixture.service.reviewReversal(id, reviewId, principal: 'owner');
      expect(preview.status, MemoryReversalStatus.preview);
      expect(preview.decision, isNotNull);
      switch (retirement) {
        case 'archive':
          await fixture.sessions.updateSessionType(id, SessionType.archive);
        case 'clear':
          await clearConversation(
            sessions: fixture.sessions,
            messages: fixture.messages,
            sessionId: id,
            now: DateTime.utc(2026, 12),
          );
        case 'delete':
          await fixture.sessions.deleteSession(id);
      }
      await fixture.reopen();
      final metadata = File('${fixture.sessions.baseDir}/$id/meta.json');
      if (retirement == 'delete') {
        expect(metadata.existsSync(), isFalse);
      } else {
        expect(
          jsonDecode(metadata.readAsStringSync()) as Map,
          isNot(contains(ConversationArtifact.conversationFindings.name)),
        );
      }
      expect(
        (await fixture.service.reviewReversal(id, reviewId, principal: 'owner', decision: preview.decision)).status,
        MemoryReversalStatus.unavailable,
      );
      expect((await fixture.decide(pending, action: 'check')).json['status'], 'unavailable');
      expect((await fixture.service.reviewQueue('owner', page: 1, pageSize: 10)).rows, isEmpty);
      expect(await fixture.values, ['Book the room', 'Thursday']);
      expect(witnesses(), proof);
      expect(fixture.calls, 1);
    });
  }

  test('continues past stale previews without evicting an approval receipt', () async {
    final fixture = await ReviewFixture.open();
    final saved = await fixture.prepare();
    expect((await fixture.decide(saved)).json['status'], 'saved');
    for (var index = 1; index <= 33; index++) {
      await fixture.exchange('Updated decision $index');
      final next = await fixture.service.prepare(fixture.sessionId, scheduled: true);
      expect(next.createdReview, isTrue, reason: 'run $index');
    }
    await fixture.reopen();
    expect(await fixture.service.scheduledPosition(fixture.sessionId), 34);
    expect((await fixture.decide(saved, action: 'check')).json['status'], 'saved');
    final reversal = await fixture.service.reviewReversal(fixture.sessionId, saved['id'] as String, principal: 'owner');
    expect(reversal.status, MemoryReversalStatus.preview);
    final queue = await fixture.service.reviewQueue('owner', page: 1, pageSize: 100);
    expect(queue.rows.length, lessThanOrEqualTo(32));
    expect(queue.rows.where((row) => row['status'] == 'pending'), hasLength(1));
  });

  test('declines further extraction when every slot protects a receipt', () async {
    final fixture = await ReviewFixture.open();
    for (var index = 1; index <= 32; index++) {
      await fixture.exchange('Decision $index');
      final next = await fixture.service.prepare(
        fixture.sessionId,
        scheduled: true,
        scheduledExtract: (session, state, input, provenance, check) async {
          final reply = await fixture.service.extract(session, state, input, provenance, check);
          final changes = (reply.payload!['changes'] as List).cast<Map<String, dynamic>>();
          changes.first['after'] = 'Decision $index';
          return FindingsExtraction(
            payload: {
              ...reply.payload!,
              'changes': [changes.first],
            },
          );
        },
      );
      final current = await fixture.service.reviewDetail(fixture.sessionId, next.summary!.reviewId!);
      expect((await fixture.decide(current!)).json['status'], 'saved', reason: 'decision $index');
    }
    await fixture.exchange('Another decision');
    final next = await fixture.service.prepare(fixture.sessionId, scheduled: true);
    expect(next.status.name, 'reviewLimit');
    final response = await fixture.call('POST', '/api/sessions/${fixture.sessionId}/summary');
    expect(response.json['status'], 'reviewLimit');
    expect(fixture.calls, 32);
    expect(await fixture.service.scheduledPosition(fixture.sessionId), 33);
  });

  for (final alreadyPending in [false, true]) {
    test('rejection covers a regrouped change (already pending: $alreadyPending)', () async {
      final fixture = await ReviewFixture.open();
      final booking = await fixture.exchange('Book the room.');
      fixture.useEarlierSource = true;
      final original = await fixture.prepare();
      Future<void> reject() async {
        expect((await fixture.decide(original, action: 'reject')).json['status'], 'rejected');
        await fixture.reopen();
      }

      if (!alreadyPending) await reject();
      final bundled = await fixture.service.prepare(
        fixture.sessionId,
        scheduled: true,
        scheduledExtract: (session, state, input, provenance, check) async {
          final reply = await fixture.service.extract(session, state, input, provenance, check);
          final changes = (reply.payload!['changes'] as List).cast<Map<String, dynamic>>();
          changes.last['sources'] = [booking];
          return FindingsExtraction(payload: {...reply.payload!, 'changes': changes.reversed.toList()});
        },
      );
      expect(bundled.summary, isNotNull);
      if (alreadyPending) {
        final pending = await fixture.service.reviewDetail(fixture.sessionId, bundled.summary!.reviewId!);
        expect(pending!['status'], 'pending');
        await reject();
        expect((await fixture.decide(pending)).status, 404);
        expect(await fixture.values, ['Monday']);
      } else {
        expect(bundled.summary!.reviewId, isNull);
      }
      expect((await fixture.service.reviewQueue('owner', page: 1, pageSize: 20)).pending, 0);
    });
  }

  test('rejects the exact set across both entries and later scans', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    final started = Completer<void>();
    final proceed = Completer<void>();
    fixture.onExtract = () async {
      started.complete();
      await proceed.future;
    };
    final second = fixture.service.prepare(fixture.sessionId, scheduled: true);
    await started.future;
    try {
      expect((await fixture.call('GET', fixture.reviewPath(pending['id'] as String))).json['status'], 'pending');
      expect(await fixture.values, ['Monday']);
      expect((await fixture.decide(pending, action: 'reject')).json['status'], 'rejected');
    } finally {
      proceed.complete();
    }
    expect((await second).summary?.reviewId, isNull);
    await fixture.reopen();
    fixture.onExtract = null;
    expect((await fixture.call('GET', fixture.reviewPath(pending['id'] as String))).status, 404);
    expect((await fixture.decide(pending)).status, 404);
    expect((await fixture.service.prepare(fixture.sessionId)).summary?.reviewId, isNull);
    expect(await fixture.values, ['Monday']);
    await fixture.exchange('The decision changed, with a new supported reason.');
    final newer = await fixture.prepare();
    expect(newer['id'], isNot(pending['id']));
    expect((await fixture.service.reviewQueue('owner', page: 1, pageSize: 20)).pending, 1);
  });
}
