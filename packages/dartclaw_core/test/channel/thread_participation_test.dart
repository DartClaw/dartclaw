import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

void main() {
  const bot = 'users/bot';
  final gating = MentionGating(requireMention: true, mentionPatterns: const [], ownJid: bot);

  Future<ChannelInboundDecision> evaluate(
    ThreadParticipation threads, {
    String? group = 'C1',
    String? thread = 'T1',
    bool mentioned = false,
    bool isReply = true,
    GroupAccessMode groupAccess = GroupAccessMode.open,
    DmAccessController? dmAccess,
  }) => threads.evaluate(
    ChannelMessage(
      channelType: ChannelType.slack,
      senderJid: 'U1',
      groupJid: group,
      text: 'hello',
      mentionedJids: [if (mentioned) bot],
      metadata: {threadIdMetadataKey: ?thread},
    ),
    dmAccess: dmAccess,
    mentionGating: gating,
    groupAccess: groupAccess,
    groupAllowlist: const [],
    isReply: isReply,
  );

  test('a mention admits later replies in its thread only', () async {
    final threads = ThreadParticipation((_, _) async => false);

    expect(await evaluate(threads), ChannelInboundDecision.mentionRequired);
    expect(await evaluate(threads, mentioned: true), ChannelInboundDecision.admitted);
    expect(await evaluate(threads), ChannelInboundDecision.admitted);
    expect(await evaluate(threads, thread: 'T2'), ChannelInboundDecision.mentionRequired);
    expect(await evaluate(threads, group: 'C2'), ChannelInboundDecision.mentionRequired);
  });

  test('participation overrides the mention rule and no access rule', () async {
    final threads = ThreadParticipation((_, _) async => true)..note('C1', 'T1');

    expect(
      await evaluate(threads, groupAccess: GroupAccessMode.disabled, mentioned: true),
      ChannelInboundDecision.groupAccessDisabled,
    );
    expect(await evaluate(threads, groupAccess: GroupAccessMode.allowlist), ChannelInboundDecision.groupNotAllowlisted);
    expect(
      await evaluate(threads, group: null, dmAccess: DmAccessController(mode: DmAccessMode.disabled)),
      ChannelInboundDecision.dmDenied,
    );
  });

  test('a message that opens or has no thread is never looked up', () async {
    final threads = ThreadParticipation((_, _) async => fail('looked up'));

    expect(await evaluate(threads, isReply: false), ChannelInboundDecision.mentionRequired);
    expect(await evaluate(threads, thread: null), ChannelInboundDecision.mentionRequired);
  });

  test('concurrent replies share one lookup, and a post made meanwhile outranks its no', () async {
    final answer = Completer<bool>();
    var lookups = 0;
    final threads = ThreadParticipation((_, _) {
      lookups++;
      return answer.future;
    });

    final replies = [evaluate(threads), evaluate(threads)];
    await pumpEventQueue();
    threads.note('C1', 'T1');
    answer.complete(false);

    expect(await Future.wait(replies), everyElement(ChannelInboundDecision.admitted));
    expect(await evaluate(threads), ChannelInboundDecision.admitted);
    expect(lookups, 1);
  });

  test('a failed lookup is not remembered as a no', () async {
    var fail = true;
    final threads = ThreadParticipation((_, _) async => fail ? throw StateError('away') : true);

    await expectLater(evaluate(threads), throwsStateError);
    fail = false;
    expect(await evaluate(threads), ChannelInboundDecision.admitted);
  });

  test('the record forgets the oldest of more than 2000 threads and asks again', () async {
    final asked = <String>[];
    final threads = ThreadParticipation((_, thread) async {
      asked.add(thread);
      return false;
    });
    for (var i = 0; i <= 2000; i++) {
      threads.note('C1', 'T$i');
    }

    expect(await evaluate(threads, thread: 'T1'), ChannelInboundDecision.admitted);
    expect(await evaluate(threads, thread: 'T0'), ChannelInboundDecision.mentionRequired);
    expect(asked, ['T0']);
  });
}
