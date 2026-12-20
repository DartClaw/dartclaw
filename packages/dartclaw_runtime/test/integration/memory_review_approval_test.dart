import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_core/src/memory/memory_corpus_service.dart' show MemoryCorpusTransition;
import 'package:test/test.dart';

import '../web/pages/memory_review_page_support.dart';
import 'memory_review_fixture.dart';

void main() {
  test('refuses a stale or altered decision at commit', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    expect((await fixture.decide(pending, patch: {'decision': 'yes'})).status, 409);
    expect((await fixture.decide(pending, patch: {'content': 'Sunday'})).status, 400);
    expect((await fixture.decide(pending, authenticated: false)).status, 401);
    expect(fixture.calls, 1);
    await fixture.exchange('Corrected again after the preview.');
    final stale = await fixture.decide(pending);
    expect(stale.json['status'], 'sourceChanged');
    expect(await fixture.values, ['Monday']);
    expect(fixture.calls, 1);
    final fresh = await fixture.prepare();
    expect(fresh['id'], isNot(pending['id']));
    expect((await fixture.decide(fresh)).json['status'], 'saved');
    expect(await fixture.values, ['Book the room', 'Thursday']);
  });

  test('refuses a stale or altered decision at commit after corpus editing', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    final entered = Completer<void>();
    final proceed = Completer<void>();
    fixture.onTransition = (transition) async {
      if (transition == MemoryCorpusTransition.beforeCommitMarker) {
        entered.complete();
        await proceed.future;
      }
    };
    final edit = fixture.otherEdit();
    await entered.future.timeout(const Duration(seconds: 5));
    final approval = fixture.decide(pending);
    proceed.complete();
    await edit;
    expect((await approval).json['status'], 'baseChanged');
    expect(await fixture.values, ['Monday', 'Unrelated edit']);
    expect(fixture.calls, 1);
  });

  test('refuses a stale or altered decision at commit and a cancellation is notes only', () async {
    final fixture = await ReviewFixture.open();
    final old = await fixture.prepare();
    final sibling = (await fixture.sessions.createSession()).id;
    await fixture.exchange('Unrelated sibling activity', inSession: sibling);
    expect((await fixture.call('GET', fixture.reviewPath(old['id'] as String))).json['status'], 'pending');
    await fixture.exchange('Thursday is cancelled. There is no confirmed date.');
    fixture.notesOnly = true;
    final refreshed = await fixture.service.prepare(fixture.sessionId);
    expect(refreshed.summary?.reviewId, isNull);
    expect(refreshed.summary?.findings.single.text, 'Which venue?');
    expect((await fixture.decide(old)).json['status'], 'sourceChanged');
    expect(await fixture.values, ['Monday']);
  });

  for (final change in ['original', 'destination']) {
    test('refuses a stale or altered decision at commit when the $change changes at the marker', () async {
      final fixture = await ReviewFixture.open();
      final pending = await fixture.prepare();
      final arrived = Completer<void>();
      final released = Completer<void>();
      fixture.onTransition = (transition) async {
        if (transition == MemoryCorpusTransition.beforeCommitMarker) {
          arrived.complete();
          await released.future;
        }
      };
      final action = fixture.decide(pending);
      await arrived.future.timeout(const Duration(seconds: 5));
      try {
        if (change == 'original') {
          final original = (await fixture.messages.getMessages(fixture.sessionId)).first;
          await fixture.messages.replaceMessageWithIdentity(
            sessionId: fixture.sessionId,
            messageId: original.id,
            content: 'No replacement date was confirmed.',
          );
        } else {
          fixture.destinationAvailable = false;
        }
      } finally {
        released.complete();
      }
      expect((await action).json['status'], 'unavailable');
      expect(await fixture.values, ['Monday']);
      expect((await fixture.corpus.manifest()).collectionRevision, fixture.base);
      expect(fixture.calls, 1);
    });
  }

  test('refuses a stale or altered decision at commit after revocation inside the last completion scan', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    fixture.onTransition = (transition) async {
      if (transition == MemoryCorpusTransition.beforeCommitMarker) {
        fixture.onScan = () async => fixture.destinationAvailable = false;
      }
    };
    expect((await fixture.decide(pending)).json['status'], 'unavailable');
    expect(await fixture.values, ['Monday']);
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base);
  });

  test('refuses a stale or altered decision at commit when completion settles first', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    final release = Completer<void>();
    final waiting = Completer<void>();
    final occupied = fixture.service.mutations.run(fixture.sessionId, () async {
      waiting.complete();
      await release.future;
    });
    await waiting.future;
    final action = fixture.decide(pending);
    try {
      await fixture.exchange('Eligible completion before the decision lock is released.');
    } finally {
      release.complete();
    }
    await occupied;
    expect((await action).json['status'], 'sourceChanged');
    expect(await fixture.values, ['Monday']);
    expect(fixture.calls, 1);
  });

  test('commits one reviewed set and excludes pending review data', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    expect(await fixture.values, ['Monday']);
    expect(
      (await fixture.messages.getMessages(fixture.sessionId)).map((item) => item.content),
      isNot(contains('Book the room')),
    );
    final results = await Future.wait([fixture.decide(pending), fixture.decide(pending)]);
    expect(results.map((result) => result.json['status']), ['saved', 'saved']);
    expect(results.first.json['receipt'], results.last.json['receipt']);
    final receipt = results.first.json['receipt'] as Map;
    expect(receipt['effective_changes'], 2);
    expect(receipt['proposal_id'], pending['id']);
    final state = await fixture.sessions.getConversationState(fixture.sessionId);
    final protected = await fixture.sessions.readConversationArtifact(
      fixture.sessionId,
      state.lifetime,
      ConversationArtifact.conversationFindings,
    );
    final approval = ((protected!['reviews'] as Map)[pending['id']] as Map)['approval'] as Map;
    final inverse = (approval['inverse'] as List).cast<Map<String, dynamic>>();
    expect(inverse, hasLength(2));
    expect(inverse.where((change) => change.containsKey('before')).single['before'], contains('Monday'));
    expect(inverse.map((change) => change['entry_revision']), [2, 1]);
    expect(receipt, isNot(contains('inverse')));
    final manifest = File('${fixture.corpus.workspaceDir}/.dartclaw-memory-corpus.json').readAsStringSync();
    expect(manifest, isNot(contains('Wednesday')));
    expect(manifest, isNot(contains('Monday')));
    expect(await fixture.values, ['Book the room', 'Thursday']);
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 1);
    expect(fixture.calls, 1);
  });

  test('recovers a committed approval without applying it again and renews a proven rollback', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    fixture.crashAt = MemoryCorpusTransition.beforeCommitMarker;
    expect((await fixture.decide(pending)).json['status'], 'outcomeUnknown');
    await fixture.reopen();
    expect((await fixture.decide(pending, action: 'check')).json['status'], 'pending');
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base);
    await fixture.exchange('Another eligible completion leaves the cited Thursday decision intact.');
    fixture.useEarlierSource = true;
    final renewed = await fixture.prepare();
    expect(renewed['id'], isNot(pending['id']));
    expect(renewed['reviewed_position'], 2);
    expect((await fixture.decide(renewed)).json['status'], 'saved');
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 1);
  });

  for (final journal in [false, true]) {
    test(
      'recovers a committed approval without applying it again when the ${journal ? 'journal' : 'manifest'} witness is unreadable',
      () async {
        final fixture = await ReviewFixture.open();
        final pending = await fixture.prepare();
        if (journal) fixture.crashAt = MemoryCorpusTransition.commitMarkerReplaced;
        expect((await fixture.decide(pending)).json['status'], journal ? 'outcomeUnknown' : 'saved');
        final workspace = fixture.corpus.workspaceDir;
        final file = File(
          '$workspace/${journal ? '.dartclaw-memory-transaction.json' : '.dartclaw-memory-corpus.json'}',
        );
        final data = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        final field = journal ? 'commitWitness' : 'commitWitnesses';
        expect(data[field], isNotNull);
        data[field] = 4;
        file.writeAsStringSync(jsonEncode(data));
        await fixture.reopen();
        for (final action in ['check', 'approve']) {
          final response = await fixture.decide(pending, action: action);
          expect(response.status, 503);
          expect(response.json, {'status': 'outcomeUnknown'});
        }
        expect(jsonDecode(file.readAsStringSync()), data);
      },
    );
  }

  for (final boundary in [MemoryCorpusTransition.commitMarkerReplaced, MemoryCorpusTransition.beforeCommitMarker]) {
    test('recovers a committed approval without applying it again at ${boundary.name}', () async {
      final fixture = await ReviewFixture.open();
      final pending = await fixture.prepare();
      fixture.crashAt = boundary;
      final interrupted = await fixture.decide(pending);
      expect(interrupted.json['status'], 'outcomeUnknown');
      await fixture.reopen();
      await fixture.exchange('A later correction is eligible.');
      await fixture.otherEdit();
      final repeated = await fixture.decide(pending);
      if (boundary == MemoryCorpusTransition.commitMarkerReplaced) {
        expect(repeated.json['status'], 'saved');
        expect(repeated.json['search_current'], false);
        expect((repeated.json['receipt'] as Map)['committed_revision'], fixture.base + 1);
        expect(await fixture.values, ['Book the room', 'Thursday', 'Unrelated edit']);
        expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 2);
        final runtime = await wireReviewMemoryPage(fixture);
        await fixture.corpus.authenticate(await fixture.corpus.manifest());
        final indexed = await fixture.decide(pending, action: 'check');
        expect(indexed.json['receipt'], repeated.json['receipt']);
        expect(indexed.json['search_current'], true);
        final index = runtime.storage.memoryIndex;
        expect(
          (await index.search('Thursday', userId: 'owner')).map((hit) => hit.chunk).join(' '),
          contains('Thursday'),
        );
        expect(await index.search('Monday', userId: 'owner'), isEmpty);
        expect(await index.search('Thursday', userId: 'agent:a'), isEmpty);
        expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 2);
      } else {
        expect(repeated.json['status'], 'sourceChanged');
        expect(repeated.json['receipt'], isNull);
        expect(await fixture.values, ['Monday', 'Unrelated edit']);
        expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 1);
      }
      expect(fixture.calls, 1);
    });
  }
}
