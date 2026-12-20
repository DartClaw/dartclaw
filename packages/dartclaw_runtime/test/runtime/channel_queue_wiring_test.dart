import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/concurrency/session_lock_manager.dart';
import 'package:dartclaw_runtime/src/config/config_load.dart';
import 'package:dartclaw_runtime/src/execution_policy_resolver.dart';
import 'package:dartclaw_runtime/src/runtime/channel_agent_binding.dart';
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../turn_manager_test_support.dart' show FakeWorkerService;
import 'channel_wiring_test_support.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw-channel-wiring-test-');
  });

  tearDown(() {
    tempDir.deleteSync(recursive: true);
  });

  group('global turn cap', () {
    const sessionKey = 'agent:main:signal:dm:alice';
    late SessionService sessions;
    late MessageService messages;

    setUp(() {
      sessions = SessionService(baseDir: tempDir.path);
      messages = MessageService(baseDir: tempDir.path);
    });

    Future<String> dispatch(TurnManager turns) => dispatchChannelTurn(
      sessions: sessions,
      messages: messages,
      turnManagerGetter: () => turns,
      sessionKey: sessionKey,
      message: 'hello',
      channelType: ChannelType.signal,
      senderJid: '+46701234567',
      senderDisplayName: 'Alice',
      provenance: _signalProvenance,
    );

    Future<List<String>> userMessages() async {
      final session = await sessions.getByKey(sessionKey);
      final history = await messages.getMessages(session!.id);
      return [
        for (final message in history)
          if (message.role == 'user') message.content,
      ];
    }

    test('a message deferred on the full cap waits for a slot and persists once', () async {
      final lockManager = SessionLockManager(maxParallel: 1);
      final worker = FakeWorkerService();
      final turns = TurnManager(
        turnLimits: const TurnLimitsConfig.defaults(),
        messages: messages,
        sessions: sessions,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        lockManager: lockManager,
      );
      addTearDown(turns.executions.dispose);
      await lockManager.acquire('another-session');

      var settled = false;
      final dispatched = dispatch(turns).then<Object?>((response) => response, onError: (Object error) => error);
      unawaited(dispatched.whenComplete(() => settled = true));
      while ((await userMessages().catchError((_) => const <String>[])).isEmpty) {
        await pumpEventQueue();
      }
      await pumpEventQueue(times: 200);

      expect(settled, isFalse, reason: 'a full global cap defers the turn instead of failing the dispatch');

      lockManager.release('another-session');
      await worker.turnInvoked;
      worker.emit(DeltaEvent('Pong'));
      worker.completeSuccess();

      expect(await dispatched, 'Pong');
      expect(await userMessages(), ['hello']);
    });

    test('a bound turn deferred on the cap re-reserves once capacity frees', () async {
      final turns = RecordingChannelTurnManager();
      addTearDown(turns.executions.dispose);
      final binding = ChannelAgentBinder(
        agents: const {
          'ana': AgentDefinition(id: 'ana', description: 'Ana', prompt: 'You are Ana.', provider: 'claude'),
        },
        policyResolver: ExecutionPolicyResolver(
          config: DartclawConfig.defaults(),
          availableContainerProfiles: const {},
        ),
        defaultProviderId: 'claude',
        behavior: BehaviorFileService(workspaceDir: tempDir.path),
      ).bind(const GroupEntry(id: 'alice', agent: 'ana'))!;
      turns.busyOnReserve.addAll([
        BusyTurnException('Global concurrency limit reached (1)', isSameSession: false),
        BusyTurnException('Global concurrency limit reached (1)', isSameSession: false),
      ]);

      final response = await dispatchChannelTurn(
        sessions: sessions,
        messages: messages,
        turnManagerGetter: () => turns,
        sessionKey: SessionKey.dmPerChannelContact(agentId: 'ana', channelType: 'signal', peerId: 'alice'),
        message: 'hello',
        channelType: ChannelType.signal,
        senderJid: 'alice',
        binding: binding,
        provenance: _signalProvenance,
      );

      expect(response, 'reply');
      expect(turns.capacityWaits, 2);
      expect(turns.reserved, hasLength(1));
      expect(turns.executed, hasLength(1));
    });

    test('a same-session busy is not a capacity wait and still propagates', () async {
      final turns = RecordingChannelTurnManager();
      addTearDown(turns.executions.dispose);
      turns.busyOnStart.add(BusyTurnException('Session is busy', isSameSession: true));

      await expectLater(dispatch(turns), throwsA(isA<BusyTurnException>()));

      expect(turns.capacityWaits, 0);
    });
  });

  test('ChannelWiring pause replay retains the bound agent policy through the production queue', () async {
    final config = loadDartclawConfig(
      configPath: 'dartclaw.yaml',
      fileReader: (path) => path == 'dartclaw.yaml'
          ? '''
data_dir: ${tempDir.path}
container:
  enabled: true
channels:
  debounce_window_ms: 0
  signal:
    enabled: true
    dm_allowlist:
      - id: "+46700000001"
        agent: ana
        model: row-model
        effort: high
agent:
  agents:
    ana:
      description: Ana
      prompt: You are Ana.
      provider: codex
      execution: container
      security_profile: restricted
'''
          : null,
      env: {'HOME': tempDir.path},
    );
    final eventBus = EventBus();
    addTearDown(eventBus.dispose);
    final turns = RecordingChannelTurnManager()..reservation = Completer<void>();
    addTearDown(turns.executions.dispose);
    final (:channels, :storage) = await wireTestChannels(
      config,
      runtimeCwd: tempDir.path,
      eventBus: eventBus,
      turnManagerGetter: () => turns,
      buildAgentBinder: () {
        final ownerWorkspace = Directory(p.join(tempDir.path, 'workspace'))..createSync();
        File(p.join(ownerWorkspace.path, 'SOUL.md')).writeAsStringSync('PAUSE OWNER SOUL MARKER');
        File(p.join(ownerWorkspace.path, 'USER.md')).writeAsStringSync('PAUSE OWNER USER MARKER');
        File(p.join(ownerWorkspace.path, 'TOOLS.md')).writeAsStringSync('PAUSE OWNER TOOLS MARKER');
        File(p.join(ownerWorkspace.path, 'MEMORY.md')).writeAsStringSync('PAUSE OWNER MEMORY MARKER');
        final agent = config.agent.definitions.single;
        return ChannelAgentBinder(
          agents: {agent.id: agent},
          policyResolver: ExecutionPolicyResolver(config: config, availableContainerProfiles: const {'restricted'}),
          defaultProviderId: 'claude',
          behavior: BehaviorFileService(workspaceDir: ownerWorkspace.path),
        );
      },
    );
    final manager = channels.channelManager!;
    expect(channels.signalChannel, isNotNull);
    expect(manager.channels, isNotEmpty);
    final pause = channels.pauseController!..pause('admin');
    final inbound = ChannelMessage(
      channelType: ChannelType.signal,
      senderJid: '+46700000001',
      text: 'hello while paused',
      metadata: const {'sourceName': 'Alice'},
    );
    final sessionKey = manager.deriveSessionKey(inbound);
    final replyChannel = FakeChannel(type: ChannelType.signal, ownedJids: const {'+46700000001'});
    pause.enqueue(inbound, replyChannel, sessionKey);

    manager.handleInboundMessage(
      ChannelMessage(channelType: ChannelType.signal, senderJid: '+46700000999', text: '/resume'),
    );
    await turns.reservation!.future.timeout(const Duration(seconds: 2));
    expect(pause.isPaused, isFalse);

    final session = await storage.sessions.getByKey(sessionKey);
    expect(session?.provider, 'codex');
    expect(session?.securityProfile, 'restricted');
    expect(session?.executionMode, ExecutionMode.container);
    expect(turns.started, isEmpty);
    expect(turns.reserved.single.agentName, 'ana');
    expect(turns.reserved.single.model, 'row-model');
    expect(turns.reserved.single.effort, 'high');
    expect(turns.reserved.single.promptScope, PromptScope.restricted);
    final prompt = await turns.reserved.single.behaviorOverride!.composeSystemPrompt(
      scope: turns.reserved.single.promptScope!,
    );
    expect(prompt, contains('You are Ana.'));
    expect(prompt, isNot(contains('PAUSE OWNER SOUL MARKER')));
    expect(prompt, isNot(contains('PAUSE OWNER USER MARKER')));
    expect(prompt, isNot(contains('PAUSE OWNER TOOLS MARKER')));
    expect(prompt, isNot(contains('PAUSE OWNER MEMORY MARKER')));
    expect(turns.executed.single.agentName, 'ana');
    expect(turns.executed.single.source, 'channel');
  });
}

final _signalProvenance = TurnProvenance.channel(
  channelType: ChannelType.signal,
  recipientId: 'alice',
  sessionKey: 'agent:main:signal:dm:alice',
  senderId: 'alice',
);
