import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show FakeChannel, InMemoryTaskRepository, RecordingMessageQueue, flushAsync;
import 'package:test/test.dart';

void main() {
  group('ChannelManager', () {
    late FakeChannel channel;
    late MessageQueue queue;
    late ChannelManager manager;
    final dispatched = <(String, String)>[];

    setUp(() {
      dispatched.clear();
      channel = FakeChannel(ownedJids: {'sender@s.whatsapp.net'});
      queue = MessageQueue(
        debounceWindow: const Duration(milliseconds: 50),
        dispatcher:
            (
              sessionKey,
              message, {
              required ChannelType channelType,
              String? senderJid,
              String? senderDisplayName,
              String? groupJid,
              String? recipientId,
              String? threadId,
              List<ChannelAttachment> attachments = const [],
              List<ChannelMessage> originals = const [],
            }) async {
              dispatched.add((sessionKey, message));
              return 'ok';
            },
      );
      manager = ChannelManager(
        queue: queue,
        config: const ChannelConfig.defaults(),
        liveScopeConfig: LiveScopeConfig(const SessionScopeConfig.defaults()),
      );
      manager.registerChannel(channel);
    });

    tearDown(() => manager.dispose());

    test('delivery can find only the loaded DM row for a peer', () {
      const dm = GroupEntry(id: 'peer');
      final withRows = ChannelManager(
        queue: queue,
        config: const ChannelConfig.defaults(),
        groupConfigResolver: GroupConfigResolver.fromChannelEntries(
          {
            ChannelType.whatsapp: const [GroupEntry(id: 'group')],
          },
          dms: {
            ChannelType.whatsapp: const [dm],
          },
        ),
      );

      expect(withRows.resolveDmRow(ChannelType.whatsapp, 'peer'), dm);
      expect(withRows.resolveDmRow(ChannelType.whatsapp, 'group'), isNull);
      expect(withRows.resolveDmRow(ChannelType.slack, 'peer'), isNull);
      expect(manager.resolveDmRow(ChannelType.whatsapp, 'peer'), isNull);
    });

    test('registerChannel adds to channels list', () {
      expect(manager.channels, hasLength(1));
      expect(manager.channels.first.name, 'fake');
    });

    test('handleInboundMessage routes to correct session key (DM)', () async {
      final msg = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'sender@s.whatsapp.net', text: 'hello');
      manager.handleInboundMessage(msg);

      // Wait for debounce + dispatch
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(dispatched, hasLength(1));
      expect(dispatched.first.$1, startsWith('agent:main:dm:whatsapp:'));
      expect(dispatched.first.$1, contains(Uri.encodeComponent('sender@s.whatsapp.net')));
      expect(dispatched.first.$2, 'hello');
    });

    test('handleInboundMessage drops unknown JID', () async {
      final msg = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'unknown@s.whatsapp.net', text: 'hello');
      manager.handleInboundMessage(msg);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(dispatched, isEmpty);
    });

    test('handleInboundMessage can resolve channel ownership from metadata spaceName', () async {
      channel = FakeChannel(type: ChannelType.googlechat, ownedJids: {'spaces/AAAA'});
      manager = ChannelManager(
        queue: queue,
        config: const ChannelConfig.defaults(),
        liveScopeConfig: LiveScopeConfig(const SessionScopeConfig.defaults()),
      );
      manager.registerChannel(channel);

      manager.handleInboundMessage(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'users/123',
          text: 'hello',
          metadata: const {'spaceName': 'spaces/AAAA'},
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(dispatched, hasLength(1));
      expect(dispatched.single.$2, 'hello');
    });

    test('session key derivation — DM vs group', () {
      final dm = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'sender@s.whatsapp.net', text: 'dm');
      final group = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'sender@s.whatsapp.net',
        groupJid: 'group@g.us',
        text: 'group msg',
      );

      final dmKey = manager.deriveSessionKey(dm);
      final groupKey = manager.deriveSessionKey(group);

      // Default dmScope is perChannelContact
      expect(dmKey, startsWith('agent:main:dm:whatsapp:'));
      // Default groupScope is shared — sender NOT in key (P0 fix)
      expect(groupKey, startsWith('agent:main:group:'));
      expect(groupKey, contains(Uri.encodeComponent('group@g.us')));
      expect(groupKey, isNot(contains(Uri.encodeComponent('sender@s.whatsapp.net'))));
      expect(dmKey, isNot(groupKey));
    });

    test('connectAll / disconnectAll lifecycle', () async {
      expect(channel.connected, isFalse);
      await manager.connectAll();
      expect(channel.connected, isTrue);
      await manager.disconnectAll();
      expect(channel.connected, isFalse);
    });
  });

  group('scope-driven routing', () {
    ChannelManager buildManager({SessionScopeConfig? scopeConfig, LiveScopeConfig? liveScopeConfig}) {
      final queue = MessageQueue(
        debounceWindow: const Duration(milliseconds: 50),
        dispatcher: (
          sessionKey,
          message, {
          required ChannelType channelType,
          String? senderJid,
          String? senderDisplayName,
          String? groupJid,
          String? recipientId,
          String? threadId,
          List<ChannelAttachment> attachments = const [],
          List<ChannelMessage> originals = const [],
        }) async => 'ok',
      );
      return ChannelManager(
        queue: queue,
        config: const ChannelConfig.defaults(),
        liveScopeConfig: liveScopeConfig ?? LiveScopeConfig(scopeConfig ?? const SessionScopeConfig.defaults()),
      );
    }

    // -----------------------------------------------------------------------
    // DM scope tests
    // -----------------------------------------------------------------------

    test('dmScope: shared — all DM senders route to same key', () {
      final m = buildManager(
        scopeConfig: const SessionScopeConfig(dmScope: DmScope.shared, groupScope: GroupScope.shared),
      );
      final alice = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'alice@s.whatsapp.net', text: 'hi');
      final bob = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'bob@s.whatsapp.net', text: 'hi');

      expect(m.deriveSessionKey(alice), m.deriveSessionKey(bob));
      expect(m.deriveSessionKey(alice), equals('agent:main:dm:shared'));
      m.dispose();
    });

    test('dmScope: perContact — different senders get different keys', () {
      final m = buildManager(
        scopeConfig: const SessionScopeConfig(dmScope: DmScope.perContact, groupScope: GroupScope.shared),
      );
      final alice = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'alice@s.whatsapp.net', text: 'hi');
      final bob = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'bob@s.whatsapp.net', text: 'hi');
      final aliceSignal = ChannelMessage(
        channelType: ChannelType.signal,
        senderJid: 'alice@s.whatsapp.net',
        text: 'hi',
      );

      expect(m.deriveSessionKey(alice), isNot(m.deriveSessionKey(bob)));
      // Same sender on different channels gets SAME key (perContact, not perChannelContact)
      expect(m.deriveSessionKey(alice), m.deriveSessionKey(aliceSignal));
      m.dispose();
    });

    test('dmScope: perChannelContact — same sender on different channels gets different keys', () {
      final m = buildManager(
        scopeConfig: const SessionScopeConfig(dmScope: DmScope.perChannelContact, groupScope: GroupScope.shared),
      );
      final aliceWa = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'alice@s.whatsapp.net', text: 'hi');
      final aliceSignal = ChannelMessage(
        channelType: ChannelType.signal,
        senderJid: 'alice@s.whatsapp.net',
        text: 'hi',
      );

      expect(m.deriveSessionKey(aliceWa), isNot(m.deriveSessionKey(aliceSignal)));
      m.dispose();
    });

    // -----------------------------------------------------------------------
    // Group scope tests
    // -----------------------------------------------------------------------

    test('groupScope: shared — different senders in same group get SAME key (P0 fix)', () {
      final m = buildManager(
        scopeConfig: const SessionScopeConfig(dmScope: DmScope.perContact, groupScope: GroupScope.shared),
      );
      final alice = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'alice@s.whatsapp.net',
        groupJid: 'group@g.us',
        text: 'hi',
      );
      final bob = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'bob@s.whatsapp.net',
        groupJid: 'group@g.us',
        text: 'hi',
      );

      expect(m.deriveSessionKey(alice), m.deriveSessionKey(bob));
      m.dispose();
    });

    test('groupScope: perMember — different senders in same group get DIFFERENT keys', () {
      final m = buildManager(
        scopeConfig: const SessionScopeConfig(dmScope: DmScope.perContact, groupScope: GroupScope.perMember),
      );
      final alice = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'alice@s.whatsapp.net',
        groupJid: 'group@g.us',
        text: 'hi',
      );
      final bob = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'bob@s.whatsapp.net',
        groupJid: 'group@g.us',
        text: 'hi',
      );

      expect(m.deriveSessionKey(alice), isNot(m.deriveSessionKey(bob)));
      m.dispose();
    });

    // -----------------------------------------------------------------------
    // Per-channel override tests
    // -----------------------------------------------------------------------

    test('per-channel override: Signal groupScope overrides global', () {
      final m = buildManager(
        scopeConfig: SessionScopeConfig(
          dmScope: DmScope.perContact,
          groupScope: GroupScope.shared,
          channels: {'signal': const ChannelScopeConfig(groupScope: GroupScope.perMember)},
        ),
      );
      final waAlice = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'alice@s.whatsapp.net',
        groupJid: 'group@g.us',
        text: 'hi',
      );
      final waBob = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'bob@s.whatsapp.net',
        groupJid: 'group@g.us',
        text: 'hi',
      );
      final sigAlice = ChannelMessage(
        channelType: ChannelType.signal,
        senderJid: '+4670111',
        groupJid: 'signal-group-1',
        text: 'hi',
      );
      final sigBob = ChannelMessage(
        channelType: ChannelType.signal,
        senderJid: '+4670222',
        groupJid: 'signal-group-1',
        text: 'hi',
      );

      // WhatsApp uses global shared — same key
      expect(m.deriveSessionKey(waAlice), m.deriveSessionKey(waBob));
      // Signal override perMember — different keys
      expect(m.deriveSessionKey(sigAlice), isNot(m.deriveSessionKey(sigBob)));
      m.dispose();
    });

    test('deriveSessionKey reflects live scope change', () {
      final liveScopeConfig = LiveScopeConfig(
        const SessionScopeConfig(dmScope: DmScope.shared, groupScope: GroupScope.shared),
      );
      final m = buildManager(liveScopeConfig: liveScopeConfig);
      final message = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'alice@s.whatsapp.net', text: 'hi');

      expect(m.deriveSessionKey(message), SessionKey.dmShared());

      liveScopeConfig.update(const SessionScopeConfig(dmScope: DmScope.perContact, groupScope: GroupScope.shared));

      expect(m.deriveSessionKey(message), SessionKey.dmPerContact(peerId: 'alice@s.whatsapp.net'));
      m.dispose();
    });

    test('deriveSessionKey reflects live group scope change', () {
      final liveScopeConfig = LiveScopeConfig(
        const SessionScopeConfig(dmScope: DmScope.perContact, groupScope: GroupScope.shared),
      );
      final m = buildManager(liveScopeConfig: liveScopeConfig);
      final message = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'alice@s.whatsapp.net',
        groupJid: 'group@g.us',
        text: 'hi',
      );

      expect(m.deriveSessionKey(message), SessionKey.groupShared(channelType: 'whatsapp', groupId: 'group@g.us'));

      liveScopeConfig.update(const SessionScopeConfig(dmScope: DmScope.perContact, groupScope: GroupScope.perMember));

      expect(
        m.deriveSessionKey(message),
        SessionKey.groupPerMember(channelType: 'whatsapp', groupId: 'group@g.us', peerId: 'alice@s.whatsapp.net'),
      );
      m.dispose();
    });

    test('per-channel override: WhatsApp dmScope overrides global', () {
      final m = buildManager(
        scopeConfig: SessionScopeConfig(
          dmScope: DmScope.perContact,
          groupScope: GroupScope.shared,
          channels: {'whatsapp': const ChannelScopeConfig(dmScope: DmScope.shared)},
        ),
      );
      final waAlice = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'alice@s.whatsapp.net', text: 'hi');
      final waBob = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'bob@s.whatsapp.net', text: 'hi');
      final sigAlice = ChannelMessage(channelType: ChannelType.signal, senderJid: '+4670111', text: 'hi');
      final sigBob = ChannelMessage(channelType: ChannelType.signal, senderJid: '+4670222', text: 'hi');

      // WhatsApp override shared — same key for all DMs
      expect(m.deriveSessionKey(waAlice), m.deriveSessionKey(waBob));
      // Signal uses global perContact — different keys
      expect(m.deriveSessionKey(sigAlice), isNot(m.deriveSessionKey(sigBob)));
      m.dispose();
    });

    // -----------------------------------------------------------------------
    // Edge cases
    // -----------------------------------------------------------------------

    test('group message with same groupJid but different channelTypes gets different keys', () {
      final m = buildManager();
      final waGroup = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'alice@s.whatsapp.net',
        groupJid: 'group-1',
        text: 'hi',
      );
      final sigGroup = ChannelMessage(
        channelType: ChannelType.signal,
        senderJid: '+4670111',
        groupJid: 'group-1',
        text: 'hi',
      );

      expect(m.deriveSessionKey(waGroup), isNot(m.deriveSessionKey(sigGroup)));
      m.dispose();
    });

    test('default config produces same results as SessionScopeConfig.defaults()', () {
      final defaultManager = buildManager();
      final explicitManager = buildManager(scopeConfig: const SessionScopeConfig.defaults());

      final dm = ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'sender@s.whatsapp.net', text: 'hi');
      final group = ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'sender@s.whatsapp.net',
        groupJid: 'group@g.us',
        text: 'hi',
      );

      expect(defaultManager.deriveSessionKey(dm), explicitManager.deriveSessionKey(dm));
      expect(defaultManager.deriveSessionKey(group), explicitManager.deriveSessionKey(group));
      defaultManager.dispose();
      explicitManager.dispose();
    });
  });

  group('thread-aware session keys', () {
    ChannelManager buildManager(SessionScopeConfig scopeConfig) => ChannelManager(
      queue: MessageQueue(
        dispatcher: (
          sessionKey,
          message, {
          required ChannelType channelType,
          String? senderJid,
          String? senderDisplayName,
          String? groupJid,
          String? recipientId,
          String? threadId,
          List<ChannelAttachment> attachments = const [],
          List<ChannelMessage> originals = const [],
        }) async => 'ok',
      ),
      config: const ChannelConfig.defaults(),
      liveScopeConfig: LiveScopeConfig(scopeConfig),
    );

    ChannelMessage message(String sender, {String? group, String? thread}) => ChannelMessage(
      channelType: ChannelType.signal,
      senderJid: sender,
      groupJid: group,
      text: 'hi',
      metadata: {threadIdMetadataKey: ?thread},
    );

    test('a group thread is one session under shared scope and one per member under per-member scope', () {
      final shared = buildManager(const SessionScopeConfig(dmScope: DmScope.perContact, groupScope: GroupScope.shared));
      final perMember = buildManager(
        const SessionScopeConfig(dmScope: DmScope.perContact, groupScope: GroupScope.perMember),
      );
      addTearDown(shared.dispose);
      addTearDown(perMember.dispose);

      final first = message('alice', group: 'G1', thread: 't1');
      final reply = message('bob', group: 'G1', thread: 't1');
      final otherThread = message('alice', group: 'G1', thread: 't2');

      expect(shared.deriveSessionKey(first), shared.deriveSessionKey(reply));
      expect(shared.deriveSessionKey(first), isNot(shared.deriveSessionKey(otherThread)));
      expect(perMember.deriveSessionKey(first), isNot(perMember.deriveSessionKey(reply)));
      expect(perMember.deriveSessionKey(first), isNot(perMember.deriveSessionKey(otherThread)));
      expect(shared.deriveSessionKey(first), isNot(shared.deriveSessionKey(message('alice', group: 'G1'))));
    });

    test('a DM thread is its own session under every DM scope', () {
      for (final scope in DmScope.values) {
        final manager = buildManager(SessionScopeConfig(dmScope: scope, groupScope: GroupScope.shared));
        addTearDown(manager.dispose);

        final inThread = manager.deriveSessionKey(message('alice', thread: 't1'));
        final otherThread = manager.deriveSessionKey(message('alice', thread: 't2'));
        final unthreaded = manager.deriveSessionKey(message('alice'));

        expect({inThread, otherThread, unthreaded}, hasLength(3), reason: scope.name);
      }
    });

    test('a message without the thread key derives the key it always did', () {
      final manager = buildManager(
        const SessionScopeConfig(dmScope: DmScope.perChannelContact, groupScope: GroupScope.perMember),
      );
      addTearDown(manager.dispose);

      expect(
        manager.deriveSessionKey(message('alice')),
        SessionKey.dmPerChannelContact(channelType: 'signal', peerId: 'alice'),
      );
      expect(
        manager.deriveSessionKey(message('alice', group: 'G1')),
        SessionKey.groupPerMember(channelType: 'signal', groupId: 'G1', peerId: 'alice'),
      );
    });
  });

  // TI10: bridge + manager routing precedence integration tests
  group('ChannelManager + ChannelTaskBridge routing precedence', () {
    late RecordingMessageQueue queue;
    late FakeChannel channel;
    late InMemoryTaskRepository repo;
    late ChannelManager manager;

    setUp(() {
      queue = RecordingMessageQueue();
      channel = FakeChannel(ownedJids: {'sender@s.whatsapp.net'});
      repo = InMemoryTaskRepository();
    });

    tearDown(() async {
      await manager.dispose();
      await repo.dispose();
    });

    test('non-task messages enqueue normally when bridge is wired', () async {
      manager = ChannelManager(queue: queue, config: const ChannelConfig.defaults(), taskBridge: ChannelTaskBridge());
      manager.registerChannel(channel);

      manager.handleInboundMessage(
        ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'sender@s.whatsapp.net', text: 'hello'),
      );
      await flushAsync();

      expect(queue.enqueued, hasLength(1));
    });

    test('all messages enqueue normally when bridge is null', () async {
      manager = ChannelManager(queue: queue, config: const ChannelConfig.defaults());
      manager.registerChannel(channel);

      manager.handleInboundMessage(
        ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'sender@s.whatsapp.net', text: 'task: do it'),
      );
      // No flushAsync needed — synchronous path when no bridge
      expect(queue.enqueued, hasLength(1));
    });

    test('review-shaped text enqueues normally when bridge wired', () async {
      // Insert a task in review state directly
      final task = Task(
        id: 'abc12300-0000-0000-0000-000000000000',
        title: 'Fix login',
        description: 'Fix login',
        status: TaskStatus.review,
        configJson: const {},
        createdAt: DateTime.parse('2026-03-13T10:00:00Z'),
      );
      await repo.insert(task);

      manager = ChannelManager(queue: queue, config: const ChannelConfig.defaults(), taskBridge: ChannelTaskBridge());
      manager.registerChannel(channel);

      manager.handleInboundMessage(
        ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'sender@s.whatsapp.net', text: 'accept'),
      );
      await flushAsync();

      expect(queue.enqueued, hasLength(1));
      expect(queue.enqueued.single.message.text, 'accept');
      expect((await repo.getById(task.id))!.status, TaskStatus.review);
    });

    test('normal routing uses the derived conversation key after the bridge', () async {
      manager = ChannelManager(queue: queue, config: const ChannelConfig.defaults(), taskBridge: ChannelTaskBridge());
      manager.registerChannel(channel);

      manager.handleInboundMessage(
        ChannelMessage(channelType: ChannelType.whatsapp, senderJid: 'sender@s.whatsapp.net', text: 'hello'),
      );
      await flushAsync();

      final receivedSessionKey = queue.enqueued.single.sessionKey;
      expect(receivedSessionKey, contains('whatsapp'));
      expect(receivedSessionKey, contains(Uri.encodeComponent('sender@s.whatsapp.net')));
    });
  });
  group('agent binding', () {
    const boundPeer = '+46700000001';
    const plainPeer = '+46700000002';
    const boundGroup = 'spaces/AAA';
    const plainGroup = 'spaces/BBB';

    final rows = GroupConfigResolver.fromChannelEntries(
      {
        ChannelType.googlechat: [const GroupEntry(id: boundGroup, agent: 'ana'), const GroupEntry(id: plainGroup)],
      },
      dms: {
        ChannelType.signal: [const GroupEntry(id: boundPeer, agent: 'ana'), const GroupEntry(id: plainPeer)],
      },
    );

    ChannelManager buildManager({required SessionScopeConfig scopeConfig, GroupConfigResolver? rows}) {
      final queue = MessageQueue(
        debounceWindow: const Duration(milliseconds: 50),
        dispatcher: (
          sessionKey,
          message, {
          required ChannelType channelType,
          String? senderJid,
          String? senderDisplayName,
          String? groupJid,
          String? recipientId,
          String? threadId,
          List<ChannelAttachment> attachments = const [],
          List<ChannelMessage> originals = const [],
        }) async => 'ok',
      );
      return ChannelManager(
        queue: queue,
        config: const ChannelConfig.defaults(),
        liveScopeConfig: LiveScopeConfig(scopeConfig),
        groupConfigResolver: rows,
      );
    }

    ChannelMessage dm(String peer) => ChannelMessage(channelType: ChannelType.signal, senderJid: peer, text: 'hi');
    ChannelMessage groupMessage(String group) =>
        ChannelMessage(channelType: ChannelType.googlechat, senderJid: 'users/1', groupJid: group, text: 'hi');

    for (final dmScope in DmScope.values) {
      test('dm_scope ${dmScope.name}: a bound row yields the agent key, an unbound sender the key it has today', () {
        final scope = SessionScopeConfig(dmScope: dmScope, groupScope: GroupScope.shared);
        final bound = buildManager(scopeConfig: scope, rows: rows);
        final unwired = buildManager(scopeConfig: scope);

        final boundKey = bound.deriveSessionKey(dm(boundPeer));
        final unwiredBoundKey = unwired.deriveSessionKey(dm(boundPeer));
        expect(SessionKey.parse(boundKey).agentId, 'ana');
        expect(SessionKey.parse(unwiredBoundKey).agentId, 'main');
        expect(boundKey, unwiredBoundKey.replaceFirst('agent:main:', 'agent:ana:'));
        expect(bound.deriveSessionKey(dm(plainPeer)), unwired.deriveSessionKey(dm(plainPeer)));
        expect(SessionKey.parse(bound.deriveSessionKey(dm(plainPeer))).agentId, 'main');

        bound.dispose();
        unwired.dispose();
      });
    }

    for (final groupScope in GroupScope.values) {
      test(
        'group_scope ${groupScope.name}: a bound row yields the agent key, an unbound group the key it has today',
        () {
          final scope = SessionScopeConfig(dmScope: DmScope.perChannelContact, groupScope: groupScope);
          final bound = buildManager(scopeConfig: scope, rows: rows);
          final unwired = buildManager(scopeConfig: scope);

          final boundKey = bound.deriveSessionKey(groupMessage(boundGroup));
          final unwiredBoundKey = unwired.deriveSessionKey(groupMessage(boundGroup));
          expect(SessionKey.parse(boundKey).agentId, 'ana');
          expect(boundKey, unwiredBoundKey.replaceFirst('agent:main:', 'agent:ana:'));
          expect(bound.deriveSessionKey(groupMessage(plainGroup)), unwired.deriveSessionKey(groupMessage(plainGroup)));
          expect(SessionKey.parse(bound.deriveSessionKey(groupMessage(plainGroup))).agentId, 'main');

          bound.dispose();
          unwired.dispose();
        },
      );
    }

    test('dm_scope shared gives one session per agent lane, not per bound peer', () {
      final bound = buildManager(
        scopeConfig: const SessionScopeConfig(dmScope: DmScope.shared, groupScope: GroupScope.shared),
        rows: GroupConfigResolver.fromChannelEntries(
          {},
          dms: {
            ChannelType.signal: [const GroupEntry(id: '+1', agent: 'ana'), const GroupEntry(id: '+2', agent: 'ana')],
          },
        ),
      );
      expect(bound.deriveSessionKey(dm('+1')), 'agent:ana:dm:shared');
      expect(bound.deriveSessionKey(dm('+2')), 'agent:ana:dm:shared');
      expect(bound.deriveSessionKey(dm('+3')), 'agent:main:dm:shared');
      bound.dispose();
    });

    test('a group message never takes the sender DM row', () {
      final bound = buildManager(
        scopeConfig: const SessionScopeConfig.defaults(),
        rows: GroupConfigResolver.fromChannelEntries(
          {},
          dms: {
            ChannelType.googlechat: [const GroupEntry(id: 'users/1', agent: 'ana')],
          },
        ),
      );
      expect(SessionKey.parse(bound.deriveSessionKey(groupMessage(plainGroup))).agentId, 'main');
      expect(bound.resolveRow(groupMessage(plainGroup)), isNull);
      bound.dispose();
    });
  });
}
