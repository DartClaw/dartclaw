import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/api/channel_access_service.dart';
import 'package:dartclaw_runtime/src/config/config_load.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/execution_policy_resolver.dart';
import 'package:dartclaw_runtime/src/governance/pause_controller.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/mcp/task_tools.dart';
import 'package:dartclaw_runtime/src/runtime/channel_agent_binding.dart';
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/feedback_observer_factory.dart';
import 'package:dartclaw_runtime/src/runtime/reserved_command_handler.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/session/group_session_initializer.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_slack/testing.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';
import 'package:path/path.dart' as p;

import '../mcp/mcp_test_support.dart';
import 'channel_wiring_test_support.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw-channel-wiring-test-');
  });

  tearDown(() {
    tempDir.deleteSync(recursive: true);
  });

  test('channel dispatch selects the conversational prompt scope', () async {
    final turns = RecordingChannelTurnManager();
    addTearDown(turns.executions.dispose);

    final response = await dispatchChannelTurn(
      sessions: SessionService(baseDir: tempDir.path),
      messages: MessageService(baseDir: tempDir.path),
      turnManagerGetter: () => turns,
      sessionKey: 'signal:dm:alice',
      message: 'hello',
      channelType: ChannelType.signal,
      senderJid: '+46701234567',
      senderDisplayName: 'Alice',
      provenance: _signalProvenance,
    );

    expect(response, 'reply');
    expect(turns.started, hasLength(1));
    final turn = turns.started.single;
    expect(turn.source, 'channel');
    expect(turn.isHumanInput, isTrue);
    expect(turn.promptScope, PromptScope.primary);
    expect(turn.origin, (channel: 'signal', contact: null, group: false));
  });

  group('bound channel turn', () {
    const origin = (channel: 'signal', contact: null, group: false);
    late SessionService sessions;
    late MessageService messages;
    late BehaviorFileService behavior;
    late RecordingChannelTurnManager turns;

    setUp(() {
      sessions = SessionService(baseDir: tempDir.path);
      messages = MessageService(baseDir: tempDir.path);
      final ownerWorkspace = Directory(p.join(tempDir.path, 'workspace'))..createSync();
      File(p.join(ownerWorkspace.path, 'SOUL.md')).writeAsStringSync('OWNER SOUL MARKER');
      File(p.join(ownerWorkspace.path, 'USER.md')).writeAsStringSync('OWNER USER MARKER');
      File(p.join(ownerWorkspace.path, 'TOOLS.md')).writeAsStringSync('OWNER TOOLS MARKER');
      File(p.join(ownerWorkspace.path, 'MEMORY.md')).writeAsStringSync('OWNER MEMORY MARKER');
      behavior = BehaviorFileService(workspaceDir: ownerWorkspace.path);
      turns = RecordingChannelTurnManager();
      addTearDown(turns.executions.dispose);
    });

    ChannelAgentBinder binderFor(AgentDefinition agent) => ChannelAgentBinder(
      agents: {agent.id: agent},
      policyResolver: ExecutionPolicyResolver(
        config: DartclawConfig.defaults().copyWith(container: const ContainerConfig(enabled: true)),
        availableContainerProfiles: const {'workspace', 'restricted'},
      ),
      defaultProviderId: 'claude',
      behavior: behavior,
    );

    Future<String> dispatch({ChannelAgentBinding? binding, String? model, String? effort}) => dispatchChannelTurn(
      sessions: sessions,
      messages: messages,
      turnManagerGetter: () => turns,
      sessionKey: SessionKey.dmPerChannelContact(
        agentId: binding?.definition.id ?? 'main',
        channelType: 'signal',
        peerId: '+1',
      ),
      message: 'hello',
      channelType: ChannelType.signal,
      senderJid: '+1',
      senderDisplayName: 'Alice',
      model: model,
      effort: effort,
      binding: binding,
      provenance: _signalProvenance,
    );

    test('a reserved owner workspace binding is refused before channel dispatch', () {
      final owner = Directory(p.join(tempDir.path, 'workspace'))..createSync();
      final configured = AgentDefinition.fromYaml(
        'main',
        const {
          'tools': ['Read'],
        },
        <String>[],
        dataDir: tempDir.path,
        ownerWorkspaceDir: owner.path,
      );

      expect(
        () => binderFor(configured).bind(const GroupEntry(id: '+1', agent: 'main')),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains(p.join('agents', 'main', 'workspace')), contains('reserved for the owner workspace')),
          ),
        ),
      );
      expect(turns.reserved, isEmpty);
      expect(turns.executed, isEmpty);
    });

    test('precreates and admits a group with the same bound execution', () async {
      final workspace = AgentWorkspace.managed(
        agentId: 'ana',
        dataDir: tempDir.path,
        ownerWorkspaceDir: behavior.workspaceDir,
      );
      Directory(workspace.directory).createSync(recursive: true);
      final binder = binderFor(
        AgentDefinition(
          id: 'ana',
          description: 'Ana',
          prompt: 'Bound persona',
          provider: 'codex',
          workspace: workspace,
          execution: ExecutionMode.container,
          securityProfile: 'restricted',
          profileIsOperatorConfigured: true,
        ),
      );
      const row = GroupEntry(id: 'test-group', agent: 'ana');
      final eventBus = EventBus();
      addTearDown(eventBus.dispose);
      final initializer = GroupSessionInitializer(
        sessions: sessions,
        eventBus: eventBus,
        bind: binder.bind,
        channelConfigs: const [
          ChannelGroupConfig(channelType: 'signal', groupAccessEnabled: true, groupEntries: [row]),
        ],
      );
      addTearDown(initializer.dispose);
      await initializer.initialize();

      final key = SessionKey.groupShared(agentId: 'ana', channelType: 'signal', groupId: row.id);
      final precreated = (await sessions.getByKey(key))!;
      expect(precreated.workspace, workspace);
      expect(precreated.provider, 'codex');
      expect(precreated.executionMode, ExecutionMode.container);
      expect(precreated.securityProfile, 'restricted');

      Future<String> admit(String key) => dispatchChannelTurn(
        sessions: sessions,
        messages: messages,
        turnManagerGetter: () => turns,
        sessionKey: key,
        message: 'request',
        channelType: ChannelType.signal,
        senderJid: '+1',
        groupJid: row.id,
        provenance: _signalProvenance,
        binding: binder.bind(row),
      );
      expect(await admit(key), 'reply');
      expect(turns.reserved.single.sessionId, precreated.id);
      expect(turns.reserved.single.agentName, 'ana');
      expect(turns.reserved.single.behaviorOverride?.workspaceDir, workspace.directory);
      expect(turns.reserved.single.promptScope, PromptScope.restricted);

      final threadKey = SessionKey.groupShared(
        agentId: 'ana',
        channelType: 'signal',
        groupId: row.id,
        threadId: 'native-thread',
      );
      expect(await sessions.getByKey(threadKey), isNull);
      await admit(threadKey);
      expect(turns.reserved.last.sessionId, isNot(precreated.id));
      expect(turns.executed.last.messageCount, 1);

      eventBus.fire(
        ConfigChangedEvent(
          changedKeys: ['channels.signal.group_allowlist'],
          oldValues: const {},
          newValues: const {
            'channels.signal.group_allowlist': [
              {'id': 'new-group', 'agent': 'ana'},
            ],
          },
          requiresRestart: true,
          timestamp: DateTime.now(),
        ),
      );
      final reloadKey = SessionKey.groupShared(agentId: 'ana', channelType: 'signal', groupId: 'new-group');
      Session? reloaded;
      for (var attempt = 0; attempt < 50 && reloaded == null; attempt++) {
        reloaded = await sessions.getByKey(reloadKey);
        if (reloaded == null) await pumpEventQueue();
      }
      expect(reloaded?.workspace, workspace);
      expect(reloaded?.provider, 'codex');
    });

    test(
      "the session is pinned to the agent's provider, profile and mode; the turn carries its name and persona",
      () async {
        const ana = AgentDefinition(
          id: 'ana',
          description: 'Ana',
          prompt: 'You are Ana.',
          provider: ' Codex ',
          execution: ExecutionMode.host,
          model: 'sonnet',
          effort: ' high ',
        );
        final binding = binderFor(ana).bind(const GroupEntry(id: '+1', agent: 'ana'));

        // The row's model arrives already resolved through the channel chain; the agent supplies what it left null.
        final response = await dispatch(binding: binding, model: 'opus');

        expect(response, 'reply');
        final session = (await sessions.listSessions(type: SessionType.channel)).single;
        expect(session.provider, 'codex');
        expect(session.executionMode, ExecutionMode.host);
        expect(session.securityProfile, isNull);

        expect(turns.started, isEmpty);
        final reservedTurn = turns.reserved.single;
        expect(reservedTurn.sessionId, session.id);
        expect(reservedTurn.agentName, 'ana');
        expect(reservedTurn.model, 'opus');
        expect(reservedTurn.effort, 'high');
        expect(reservedTurn.isHumanInput, isTrue);
        expect(reservedTurn.promptScope, PromptScope.task);
        expect(reservedTurn.origin, origin);
        expect(reservedTurn.systemPromptOverride, isNull);
        expect(reservedTurn.workerPolicy, isNull, reason: 'the pinned session supplies its own policy');
        expect(reservedTurn.behaviorOverride?.agentPrompt, 'You are Ana.');
        expect(reservedTurn.behaviorOverride?.workspaceDir, behavior.workspaceDir);

        final executedTurn = turns.executed.single;
        expect(executedTurn.agentName, 'ana');
        expect(executedTurn.source, 'channel');
        expect(executedTurn.messageCount, 1);
      },
    );

    test('a restricted agent gets its scoped persona without owner workspace content', () async {
      const sandboxed = AgentDefinition(
        id: 'sandboxed',
        description: 'Sandboxed',
        prompt: 'You are sandboxed.',
        securityProfile: 'restricted',
        profileIsOperatorConfigured: true,
        execution: ExecutionMode.container,
      );
      final binding = binderFor(sandboxed).bind(const GroupEntry(id: '+1', agent: 'sandboxed'));

      await dispatch(binding: binding);

      final session = (await sessions.listSessions(type: SessionType.channel)).single;
      expect(session.provider, 'claude');
      expect(session.executionMode, ExecutionMode.container);
      expect(session.securityProfile, 'restricted');
      final reservedTurn = turns.reserved.single;
      expect(reservedTurn.promptScope, PromptScope.restricted);
      final prompt = await reservedTurn.behaviorOverride!.composeSystemPrompt(scope: reservedTurn.promptScope!);
      expect(prompt, contains('You are sandboxed.'));
      expect(prompt, isNot(contains('OWNER SOUL MARKER')));
      expect(prompt, isNot(contains('OWNER USER MARKER')));
      expect(prompt, isNot(contains('OWNER TOOLS MARKER')));
      expect(prompt, isNot(contains('OWNER MEMORY MARKER')));
      expect(reservedTurn.agentName, 'sandboxed');
    });

    test('an unconfigured blank-prompt agent gets the default prompt without owner workspace content', () async {
      const quiet = AgentDefinition(id: 'quiet', description: 'Quiet', prompt: '  ', execution: ExecutionMode.host);
      final binding = binderFor(quiet).bind(const GroupEntry(id: '+1', agent: 'quiet'));

      await dispatch(binding: binding);

      final reservedTurn = turns.reserved.single;
      final prompt = await reservedTurn.behaviorOverride!.composeSystemPrompt(scope: reservedTurn.promptScope!);
      expect(reservedTurn.promptScope, PromptScope.task);
      expect(prompt, contains(BehaviorFileService.defaultPrompt));
      expect(prompt, isNot(contains('OWNER SOUL MARKER')));
      expect(prompt, isNot(contains('OWNER USER MARKER')));
      expect(prompt, isNot(contains('OWNER TOOLS MARKER')));
      expect(prompt, isNot(contains('OWNER MEMORY MARKER')));
    });

    test('an unbound row takes the pre-change call: an unpinned session and startTurn', () async {
      final binder = binderFor(const AgentDefinition(id: 'ana', description: 'Ana', prompt: 'x'));

      await dispatch(
        binding: binder.bind(const GroupEntry(id: '+1', model: 'haiku')),
        model: 'haiku',
        effort: 'low',
      );

      final session = (await sessions.listSessions(type: SessionType.channel)).single;
      expect(session.provider, isNull);
      expect(session.executionMode, isNull);
      expect(turns.reserved, isEmpty);
      expect(turns.started.single, (
        sessionId: session.id,
        source: 'channel',
        isHumanInput: true,
        model: 'haiku',
        effort: 'low',
        promptScope: PromptScope.primary,
        origin: origin,
        provenance: _signalProvenance,
      ));
    });

    test('an undeclared agent is a wiring defect, never a fallback to the primary lane', () {
      final binder = binderFor(const AgentDefinition(id: 'ana', description: 'Ana', prompt: 'x'));

      expect(() => binder.bind(const GroupEntry(id: '+1', agent: 'nope')), throwsStateError);
    });

    test('Google Chat feedback cannot clear a bound session policy before reservation', () async {
      const agent = AgentDefinition(
        id: 'ana',
        description: 'Ana',
        prompt: 'You are Ana.',
        provider: 'codex',
        securityProfile: 'restricted',
        profileIsOperatorConfigured: true,
        execution: ExecutionMode.container,
      );
      final binding = binderFor(agent).bind(const GroupEntry(id: 'users/alice', agent: 'ana'));
      final channel = GoogleChatChannel(
        config: const GoogleChatConfig(
          typingIndicatorMode: TypingIndicatorMode.disabled,
          feedback: GoogleChatFeedbackConfig(enabled: true, statusStyle: GoogleChatFeedbackStatusStyle.silent),
        ),
        restClient: GoogleChatRestClient(authClient: MockClient((_) async => http.Response('{}', 200))),
      );
      final observer = FeedbackObserverFactory.build(
        googleChatConfig: channel.config,
        sessions: sessions,
        turnManagerGetter: () => turns,
      )!;
      final sessionKey = SessionKey.dmPerChannelContact(
        agentId: 'ana',
        channelType: 'googlechat',
        peerId: 'users/alice',
      );
      final inbound = ChannelMessage(
        id: 'spaces/AAA/messages/1',
        channelType: ChannelType.googlechat,
        senderJid: 'users/alice',
        text: 'hello',
      );

      final response = await dispatchChannelTurn(
        sessions: sessions,
        messages: messages,
        turnManagerGetter: () => turns,
        sessionKey: sessionKey,
        message: inbound.text,
        channelType: ChannelType.googlechat,
        senderJid: inbound.senderJid,
        binding: binding,
        provenance: _signalProvenance,
      );
      await observer(sessionKey, inbound, channel, 'spaces/AAA', Future.value(response));

      final session = await sessions.getByKey(sessionKey);
      expect(session?.provider, 'codex');
      expect(session?.securityProfile, 'restricted');
      expect(session?.executionMode, ExecutionMode.container);
      expect(turns.started, isEmpty);
      expect(turns.reserved.single.agentName, 'ana');
      expect(turns.reserved.single.promptScope, PromptScope.restricted);
    });

    test('Slack feedback started before the dispatch leaves the bound session to the dispatch', () async {
      const agent = AgentDefinition(
        id: 'ana',
        description: 'Ana',
        prompt: 'You are Ana.',
        provider: 'codex',
        securityProfile: 'restricted',
        profileIsOperatorConfigured: true,
        execution: ExecutionMode.container,
      );
      final binding = binderFor(agent).bind(const GroupEntry(id: 'C1', agent: 'ana'));
      final slackApi = FakeSlackWebApi();
      final channel = SlackChannel(
        config: const SlackConfig(enabled: true),
        api: slackApi,
        dmAccess: DmAccessController(mode: DmAccessMode.open),
        mentionGating: MentionGating(requireMention: false, mentionPatterns: const [], ownJid: ''),
        channelManager: ChannelManager(queue: RecordingMessageQueue(), config: const ChannelConfig.defaults()),
      );
      final observer = FeedbackObserverFactory.build(
        googleChatConfig: const GoogleChatConfig(),
        slackConfig: const SlackConfig(enabled: true),
        sessions: sessions,
        turnManagerGetter: () => turns,
      )!;
      const sessionKey = 'agent:ana:slack:group:C1:thread:1.1';
      final inbound = ChannelMessage(
        id: 'C1:1.1',
        channelType: ChannelType.slack,
        senderJid: 'U1',
        groupJid: 'C1',
        text: 'hello',
        metadata: const {'spaceName': 'C1', threadIdMetadataKey: '1.1'},
      );
      final response = Completer<String>();

      // The queue starts the observer right after invoking the dispatcher, before the session exists.
      final observed = observer(sessionKey, inbound, channel, 'C1', response.future);
      await pumpEventQueue();
      expect(await sessions.getByKey(sessionKey), isNull, reason: 'feedback must not create the session');
      response.complete(
        await dispatchChannelTurn(
          sessions: sessions,
          messages: messages,
          turnManagerGetter: () => turns,
          sessionKey: sessionKey,
          message: inbound.text,
          channelType: ChannelType.slack,
          senderJid: inbound.senderJid,
          groupJid: 'C1',
          binding: binding,
          provenance: _signalProvenance,
        ),
      );
      await observed;

      final session = await sessions.getByKey(sessionKey);
      expect(session?.provider, 'codex');
      expect(session?.securityProfile, 'restricted');
      expect(session?.executionMode, ExecutionMode.container);
      expect(
        await sessions.listSessions(type: SessionType.channel),
        hasLength(1),
        reason: 'created once, by the dispatch',
      );
      expect(turns.started, isEmpty);
      expect(turns.reserved.single.agentName, 'ana', reason: 'the turn runs on the logical-agent surface');
      expect(slackApi.statuses.map((status) => status.status), [
        SlackSessionStatus.processing,
        SlackSessionStatus.active,
      ]);
    });

    test('pause replay does not reconstruct a bound session as a primary turn', () async {
      final sessionKey = SessionKey.dmPerChannelContact(agentId: 'ana', channelType: 'signal', peerId: '+1');
      const agent = AgentDefinition(
        id: 'ana',
        description: 'Ana',
        prompt: 'You are Ana.',
        provider: 'codex',
        securityProfile: 'restricted',
        profileIsOperatorConfigured: true,
        execution: ExecutionMode.container,
      );
      final binding = binderFor(agent)
          .bind(const GroupEntry(id: '+1', model: 'row-model', effort: 'high', agent: 'ana'));
      final completed = Completer<void>();
      final queue = MessageQueue(
        debounceWindow: Duration.zero,
        dispatcher:
            (
              queuedSessionKey,
              queuedMessage, {
              required channelType,
              senderJid,
              senderDisplayName,
              groupJid,
              recipientId,
              threadId,
              attachments = const [],
              originals = const [],
            }) async {
              try {
                return await dispatchChannelTurn(
                  sessions: sessions,
                  messages: messages,
                  turnManagerGetter: () => turns,
                  sessionKey: queuedSessionKey,
                  message: queuedMessage,
                  channelType: channelType,
                  senderJid: senderJid,
                  senderDisplayName: senderDisplayName,
                  groupJid: groupJid,
                  model: 'row-model',
                  effort: 'high',
                  binding: binding,
                  provenance: _signalProvenance,
                );
              } finally {
                completed.complete();
              }
            },
      );
      addTearDown(queue.dispose);
      final channel = FakeChannel(ownedJids: const {'+1'});
      final pause = PauseController()..pause('admin');
      pause.enqueue(
        ChannelMessage(
          channelType: ChannelType.signal,
          senderJid: '+1',
          text: 'hello',
          metadata: const {'sourceName': 'Alice'},
        ),
        channel,
        sessionKey,
      );

      await ReservedCommandHandler.drainPauseQueue(drained: pause.drain()!, queue: queue);
      await completed.future.timeout(const Duration(seconds: 2));

      final session = await sessions.getByKey(sessionKey);
      expect(session?.provider, 'codex');
      expect(session?.securityProfile, 'restricted');
      expect(session?.executionMode, ExecutionMode.container);
      expect(turns.started, isEmpty);
      expect(turns.reserved.single.agentName, 'ana');
      expect(turns.reserved.single.promptScope, PromptScope.restricted);
      expect(turns.reserved.single.model, 'row-model');
      expect(turns.reserved.single.effort, 'high');
      expect(turns.executed.single.source, 'channel');
      expect(channel.sentMessages.single.$2.text, 'reply');
    });
  });

  group('trusted turn context', () {
    late ChannelWiring channels;
    late StorageWiring storage;
    late RecordingChannelTurnManager turns;
    late TurnManager channelTurns;
    late ExecutionPolicyResolver policyResolver;
    late ChannelAgentBinder binder;

    setUp(() async {
      final config = loadDartclawConfig(
        configPath: 'dartclaw.yaml',
        fileReader: (path) => path == 'dartclaw.yaml'
            ? '''
data_dir: ${tempDir.path}
container:
  enabled: true
features:
  thread_binding:
    enabled: true
channels:
  debounce_window_ms: 0
  signal:
    enabled: true
    dm_allowlist:
      - id: "+46700000002"
        development: true
      - id: "+46700000001"
        agent: ana
  slack:
    enabled: true
    mode: events
    bot_token_credential: slack-bot
    signing_secret_credential: slack-signing
    group_access: open
    group_allowlist:
      - id: C0ENG
        agent: ana
        domains: [eng]
  google_chat:
    dm_allowlist:
      - id: users/42
        development: true
    group_allowlist:
      - id: spaces/team
        development: true
      - id: spaces/legacy
        agent: ana
        domains: [eng]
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
        // The loaded row is real. Only the test fixture supplies a transport.
        resolveStoredCredentials: false,
      );
      final eventBus = EventBus();
      addTearDown(eventBus.dispose);
      channelTurns = turns = RecordingChannelTurnManager();
      addTearDown(turns.executions.dispose);
      policyResolver = ExecutionPolicyResolver(
        config: config,
        availableContainerProfiles: const {'restricted', 'workspace'},
      );
      final wired = await wireTestChannels(
        config,
        runtimeCwd: tempDir.path,
        eventBus: eventBus,
        taskRepository: InMemoryTaskRepository(),
        turnManagerGetter: () => channelTurns,
        buildAgentBinder: () {
          final ownerWorkspace = Directory(p.join(tempDir.path, 'workspace'))..createSync();
          for (final file in ['SOUL.md', 'USER.md', 'TOOLS.md', 'MEMORY.md']) {
            File(p.join(ownerWorkspace.path, file)).writeAsStringSync(file);
          }
          final agent = config.agent.definitions.single;
          return binder = ChannelAgentBinder(
            agents: {agent.id: agent},
            policyResolver: policyResolver,
            defaultProviderId: 'claude',
            behavior: BehaviorFileService(workspaceDir: ownerWorkspace.path),
          );
        },
      );
      channels = wired.channels;
      storage = wired.storage;
      addTearDown(channels.channelManager!.queue.dispose);
    });

    Future<void> untilDispatched() async {
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (turns.started.isEmpty && turns.reserved.isEmpty) {
        if (DateTime.now().isAfter(deadline)) fail('No turn was dispatched');
        await pumpEventQueue();
      }
    }

    final googleChatThread = ChannelMessage(
      channelType: ChannelType.googlechat,
      senderJid: 'users/42',
      text: 'run the release check',
      metadata: const {'spaceName': 'spaces/AAA', threadIdMetadataKey: 'spaces/AAA/threads/T1'},
    );

    TurnProvenance expectedFor(String sessionKey) => TurnProvenance.channel(
      channelType: ChannelType.googlechat,
      recipientId: 'spaces/AAA',
      threadId: 'spaces/AAA/threads/T1',
      sessionKey: sessionKey,
      senderId: 'users/42',
      requestId: googleChatThread.id,
      workBindingProof: binder.workBindingProof(null),
      admittingRow: const AllowlistRowRef(ChannelType.googlechat, AllowlistKind.dm, 'users/42'),
    );

    test('run origin thread: the queue route builds the provenance for a Google Chat thread message', () async {
      final manager = channels.channelManager!;
      final sessionKey = manager.deriveSessionKey(googleChatThread);
      manager.registerChannel(
        GoogleChatChannel(config: const GoogleChatConfig(enabled: true), restClient: FakeGoogleChatRestClient()),
      );

      manager.handleInboundMessage(googleChatThread);
      await untilDispatched();

      expect(turns.started.single.provenance, expectedFor(sessionKey));
    });

    test('run origin thread: a channel declaring no capability yields none, and a bound agent turn keeps its logical-agent reservation', () async {
      final manager = channels.channelManager!;
      final inbound = ChannelMessage(
        channelType: ChannelType.signal,
        senderJid: '+46700000001',
        text: 'hello',
        metadata: const {'threadName': 'threads/T9'},
      );
      final sessionKey = manager.deriveSessionKey(inbound);

      manager.handleInboundMessage(inbound);
      await untilDispatched();

      expect(turns.started, isEmpty);
      expect(turns.reserved.single.agentName, 'ana');
      expect(
        turns.reserved.single.provenance,
        TurnProvenance.channel(
          channelType: ChannelType.signal,
          recipientId: '+46700000001',
          threadId: null,
          sessionKey: sessionKey,
          senderId: '+46700000001',
          requestId: inbound.id,
          workBindingProof: binder.workBindingProof(binder.bind(manager.resolveRow(inbound))),
          admittingRow: const AllowlistRowRef(ChannelType.signal, AllowlistKind.dm, '+46700000001'),
        ),
      );
    });

    test('a granted loaded DM receives a reference without binding an agent', () async {
      final manager = channels.channelManager!;
      manager.handleInboundMessage(
        ChannelMessage(channelType: ChannelType.signal, senderJid: '+46700000002', text: 'hi'),
      );
      await untilDispatched();
      expect(turns.reserved, isEmpty);
      expect(turns.started.single.provenance?.admittingRow?.id, 'channel:signal:dm:+46700000002');
    });

    test('an open group with no matching loaded row cannot start a turn', () async {
      final manager = channels.channelManager!;
      final slack = FakeChannel(type: ChannelType.slack, ownsAllJids: true);
      manager.registerChannel(slack);
      manager.handleInboundMessage(
        ChannelMessage(channelType: ChannelType.slack, senderJid: 'U0ANA', groupJid: 'C0OPEN', text: 'hi'),
      );
      await pumpEventQueue();
      expect(turns.reserved, isEmpty);
      expect(turns.started, isEmpty);
      expect(slack.sentMessages.single.$2.text, allOf(contains('development: true'), contains('restricted')));
    });

    const thread = '1732190400.000100';
    const boundTaskId = 'bound-task';
    const reader = AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0ENG');
    final boundReply = ChannelMessage(
      channelType: ChannelType.slack,
      senderJid: 'U0ANA',
      groupJid: 'C0ENG',
      text: 'Please include the latest release note.',
      metadata: const {'spaceName': 'C0ENG', threadIdMetadataKey: thread},
    );

    Future<void> reloadLegacyBinding(String taskSessionId) async {
      final now = DateTime.utc(2025).toIso8601String();
      await File(p.join(tempDir.path, 'thread-bindings.json')).writeAsString(
        jsonEncode([
          {
            'channelType': 'slack',
            'threadId': 'C0ENG:$thread',
            'taskId': boundTaskId,
            'sessionKey': taskSessionId,
            'createdAt': now,
            'lastActivity': now,
          },
        ]),
      );
      await channels.taskThreadBindingStore!.load();
    }

    for (final (caseName, inReview, legacyBinding) in [
      ('a reloaded binding to a task in review', true, true),
      ('an explicit binding to a task in review', true, false),
      ('an explicit binding to a queued task', false, false),
    ]) {
      test('$caseName keeps Slack thread history and reader', () async {
        final manager = channels.channelManager!;
        final (:api, :primary, :provider, :turnManager, :exchange) = slackBindingTurnFixture(
          storage: storage,
          channels: channels,
          workspaceDir: p.join(tempDir.path, 'workspace'),
          policyResolver: policyResolver,
        );
        final channelKey = manager.deriveSessionKey(boundReply);
        channelTurns = turnManager;
        addTearDown(channelTurns.executions.dispose);

        final taskSession = inReview
            ? await storage.sessions.getOrCreateByKey(
                SessionKey.taskSession(taskId: boundTaskId),
                type: SessionType.task,
              )
            : null;
        await storage.taskService.create(
          id: boundTaskId,
          title: 'Release notes',
          description: 'Check the release notes.',
          sessionId: taskSession?.id,
          autoStart: true,
          origin: RunOrigin(
            surface: 'slack',
            channelType: 'slack',
            sessionKey: channelKey,
            recipientId: 'C0ENG',
            admittingRow: reader,
          ),
        );
        if (taskSession != null) {
          await storage.taskService.transition(boundTaskId, TaskStatus.running);
          await storage.taskService.transition(boundTaskId, TaskStatus.review);
          await storage.messages.insertMessage(
            sessionId: taskSession.id,
            role: 'assistant',
            content: 'Private task output',
          );
        }
        if (legacyBinding) {
          await reloadLegacyBinding(taskSession!.id);
        } else {
          final handler = McpProtocolHandler()
            ..registerTool(
              TaskBindTool(
                tasks: storage.taskService,
                bindings: channels.taskThreadBindingStore,
                channels: manager,
                isAdmin: (_) => true,
              ),
            );
          final bound = toolResult(
            await callTool(
              handler,
              'task_bind',
              arguments: {'task_id': boundTaskId, 'channel_type': 'slack', 'thread_id': 'C0ENG:$thread'},
            ),
          );
          expect(resultPayload(bound)['created'], isTrue);
        }
        final earlier = await exchange(
          ChannelMessage(
            channelType: ChannelType.slack,
            senderJid: boundReply.senderJid,
            groupJid: boundReply.groupJid,
            text: 'Earlier channel discussion',
            metadata: boundReply.metadata,
          ),
        );
        final channelSession = (await storage.sessions.getByKey(channelKey))!;
        final originals = await storage.messages.getMessages(channelSession.id);
        final completion = TurnCompletion.decode(originals.last.metadata)!;
        expect(
          (completion.requestId, completion.turnId, completion.status),
          (originals.first.id, earlier.turnId, TurnStatus.completed),
        );
        expect(completion.channelReplayScope, isA<String>());
        final before = channels.taskThreadBindingStore!.lookupByThread('slack', 'C0ENG:$thread')!.lastActivity;

        final turn = await exchange(boundReply);

        expect(api.posts.last.text, 'reply');
        expect(api.posts.last.threadTs, thread);
        expect(turn.sessionId, channelSession.id);
        expect(turn.agentName, 'ana');
        expect(primary.turnCallCount, 0);
        expect(provider.lastSystemPrompt, 'You are Ana.');
        final session = await storage.sessions.getSession(turn.sessionId);
        expect(
          (session?.provider, session?.executionMode, session?.securityProfile),
          ('codex', ExecutionMode.container, 'restricted'),
        );
        expect(turn.provenance?.admittingRow, reader);
        expect(turn.provenance?.sessionKey, channelKey);
        expect(turn.provenance?.threadId, 'C0ENG:$thread');
        expect(provider.lastMessages!.map((entry) => entry['role']), ['user', 'assistant', 'user']);
        expect(provider.lastMessages!.map((entry) => entry['content']), [
          allOf(contains('U0ANA'), endsWith('\nEarlier channel discussion')),
          'reply',
          allOf(contains(boundReply.text), contains(boundTaskId)),
        ]);
        expect(
          provider.lastMessages!.map((entry) => entry['content']).join('\n'),
          isNot(contains('Private task output')),
        );
        expect((await storage.messages.getMessages(channelSession.id)).map((item) => item.content), [
          'Earlier channel discussion',
          'reply',
          boundReply.text,
          'reply',
        ]);
        final task = await storage.taskService.get(boundTaskId);
        expect(task?.sessionId, taskSession?.id);
        expect(task?.status, inReview ? TaskStatus.review : TaskStatus.queued);
        if (taskSession != null) {
          expect((await storage.messages.getMessages(taskSession.id)).single.content, 'Private task output');
        }
        final binding = channels.taskThreadBindingStore!.lookupByThread('slack', 'C0ENG:$thread');
        expect(binding?.lastActivity.isBefore(before), isFalse);

        if (legacyBinding) {
          await channels.taskThreadBindingStore!.delete('slack', 'C0ENG:$thread');
          final unbound = await exchange(
            ChannelMessage(
              channelType: ChannelType.slack,
              senderJid: 'U0ANA',
              groupJid: 'C0ENG',
              text: 'One more thing',
              metadata: const {'spaceName': 'C0ENG', threadIdMetadataKey: thread},
            ),
          );
          expect(unbound.sessionId, channelSession.id);
          expect(unbound.provenance?.admittingRow, reader);
          expect(api.posts.last.threadTs, thread);
          expect(provider.lastMessages!.map((entry) => entry['content']), [
            endsWith('\nEarlier channel discussion'),
            'reply',
            endsWith('\n${boundReply.text}'),
            'reply',
            endsWith('\nOne more thing'),
          ]);
          final input = provider.lastMessages!.map((entry) => entry['content']).join('\n');
          expect(input, allOf(isNot(contains(boundTaskId)), isNot(contains('Private task output'))));
        }
      });
    }

    test('keeps old space history and resolves only the current native thread binding', () async {
      const space = 'spaces/legacy';
      const one = '$space/threads/one';
      const two = '$space/threads/two';
      final manager = channels.channelManager!;
      final rest = FakeGoogleChatRestClient();
      manager.registerChannel(GoogleChatChannel(config: const GoogleChatConfig(enabled: true), restClient: rest));
      final legacyKey = SessionKey.groupShared(agentId: 'ana', channelType: 'googlechat', groupId: space).toString();
      final old = await getOrCreateChannelSession(
        storage.sessions,
        legacyKey,
        channels.bindingFor(
          manager.resolveRow(
            ChannelMessage(channelType: ChannelType.googlechat, senderJid: 'users/alice', groupJid: space, text: ''),
          ),
        ),
        dmRoute: null,
      );
      await storage.messages.insertMessage(sessionId: old.id, role: 'user', content: 'Old space transcript');
      final task = await storage.sessions.getOrCreateByKey(
        SessionKey.taskSession(taskId: 'original'),
        type: SessionType.task,
      );
      await storage.messages.insertMessage(sessionId: task.id, role: 'assistant', content: 'Private task transcript');

      final when = DateTime.utc(2025).toIso8601String();
      await File(p.join(tempDir.path, 'thread-bindings.json')).writeAsString(
        jsonEncode([
          {
            'channelType': 'googlechat',
            'threadId': one,
            'taskId': 'original',
            'sessionKey': task.id,
            'createdAt': when,
            'lastActivity': when,
          },
        ]),
      );
      final store = channels.taskThreadBindingStore!;
      await store.load();
      Future<String> reply(String text, String thread, {String recipient = space}) async {
        final count = turns.reserved.length;
        manager.handleInboundMessage(
          ChannelMessage(
            channelType: ChannelType.googlechat,
            senderJid: 'users/alice',
            groupJid: space,
            text: text,
            metadata: {'spaceName': recipient, threadIdMetadataKey: thread},
          ),
        );
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (turns.reserved.length == count) {
          if (DateTime.now().isAfter(deadline)) fail('Expected dispatch for $text');
          await pumpEventQueue();
        }
        return turns.turnEntries.last.last['content'] as String;
      }

      final first = await reply('bound request', one);
      expect(first, contains('original'));
      expect('original'.allMatches(first), hasLength(1));
      expect(
        turns.reserved.last.provenance?.admittingRow,
        const AllowlistRowRef(ChannelType.googlechat, AllowlistKind.group, space),
      );
      expect(turns.reserved.last.agentName, 'ana');
      final sibling = await reply('sibling request', two);
      expect(sibling, 'sibling request');
      await store.create(
        ThreadBinding.task(
          channelType: 'googlechat',
          threadId: one,
          taskId: 'replacement',
          createdAt: DateTime.utc(2025),
          lastActivity: DateTime.utc(2025),
        ),
      );
      final updated = await reply('updated request', one);
      expect('replacement'.allMatches(updated), hasLength(1));
      expect(updated, isNot(contains('original')));
      expect(updated, isNot(contains('Private task transcript')));
      expect(updated, isNot(contains('Old space transcript')));
      final mismatched = await reply('different destination', one, recipient: 'spaces/elsewhere');
      expect(mismatched, 'different destination');
      expect((await storage.messages.getMessages(old.id)).single.content, 'Old space transcript');
      expect(turns.reserved.take(3).map((turn) => turn.provenance?.recipientId), [space, space, space]);
      expect(turns.reserved.take(3).map((turn) => turn.sessionId).toSet(), hasLength(2));
    });

    test('resuming a Google Chat space uses the current binding of each queued thread', () async {
      final manager = channels.channelManager!;
      manager.registerChannel(
        GoogleChatChannel(config: const GoogleChatConfig(enabled: true), restClient: FakeGoogleChatRestClient()),
      );
      final store = channels.taskThreadBindingStore!;
      Future<void> bind(String thread, String task) => store.create(
        ThreadBinding.task(
          channelType: 'googlechat',
          threadId: 'spaces/team/threads/$thread',
          taskId: task,
          createdAt: DateTime.utc(2025),
          lastActivity: DateTime.utc(2025),
        ),
      );
      ChannelMessage input(String text, [String? thread]) => ChannelMessage(
        channelType: ChannelType.googlechat,
        senderJid: 'users/alice',
        groupJid: 'spaces/team',
        text: text,
        metadata: {'spaceName': 'spaces/team', if (thread != null) threadIdMetadataKey: 'spaces/team/threads/$thread'},
      );
      await bind('one', 'original-task');
      await bind('two', 'second-task');
      final pause = channels.pauseController!..pause('admin');
      manager.handleInboundMessage(input('Message in one', 'one'));
      manager.handleInboundMessage(input('Message in two', 'two'));
      expect(pause.queueDepth, 2);
      expect(turns.started, isEmpty);
      await bind('one', 'replacement-task');

      manager.handleInboundMessage(input('/resume'));
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (turns.turnEntries.length < 2) {
        if (DateTime.now().isAfter(deadline)) {
          fail('Expected two resumed thread turns, got ${turns.turnEntries.length}');
        }
        await pumpEventQueue();
      }

      expect(pause.isPaused, isFalse);
      expect(turns.started.map((turn) => turn.sessionId).toSet(), hasLength(2));
      final activeContextByThread = {
        for (final (index, turn) in turns.started.indexed)
          turn.provenance?.threadId: turns.turnEntries[index].last['content'] as String,
      };
      expect(activeContextByThread, {
        'spaces/team/threads/one': allOf(
          contains('Message in one'),
          contains('replacement-task'),
          isNot(contains('original-task')),
          isNot(contains('Message in two')),
        ),
        'spaces/team/threads/two': allOf(
          contains('Message in two'),
          contains('second-task'),
          isNot(contains('Message in one')),
        ),
      });
    });
  });

  test('a reloaded max_parallel_turns reaches the channel queue', () async {
    // The queue copies the cap at construction; without a registration with the
    // notifier the documented-reloadable key kept the boot value here.
    DartclawConfig loadWithCap(int cap) => loadDartclawConfig(
      configPath: 'dartclaw.yaml',
      fileReader: (path) => path == 'dartclaw.yaml'
          ? 'data_dir: ${tempDir.path}\n'
                'concurrency:\n'
                '  max_parallel_turns: $cap\n'
                'channels:\n'
                '  signal:\n'
                '    enabled: true\n'
          : null,
      env: {'HOME': tempDir.path},
    );
    final config = loadWithCap(2);
    final notifier = ConfigNotifier(config);
    final eventBus = EventBus();
    addTearDown(eventBus.dispose);
    final (:channels, storage: _) = await wireTestChannels(
      config,
      runtimeCwd: tempDir.path,
      eventBus: eventBus,
      configNotifier: notifier,
    );
    final queue = channels.channelManager!.queue;
    addTearDown(queue.dispose);
    expect(queue.maxConcurrentTurns, 2);

    notifier.reload(loadWithCap(5));

    expect(queue.maxConcurrentTurns, 5);
  });

  for (final (strategy, paused, adminFirst) in [
    ('fifo', false, true),
    ('fifo', true, false),
    ('fair', false, false),
    ('fair', true, true),
  ]) {
    test(
      'preserves original speakers and grants across debounce and resume ($strategy, $paused, $adminFirst)',
      () async {
        final config = loadDartclawConfig(
          configPath: 'dartclaw.yaml',
          fileReader: (path) => path == 'dartclaw.yaml'
              ? '''
data_dir: ${tempDir.path}
channels:
  debounce_window_ms: 10
  signal:
    enabled: true
  google_chat:
    group_allowlist:
      - id: spaces/team
        development: true
governance:
  queue_strategy: $strategy
  admin_senders: [users/admin]
'''
              : null,
          env: {'HOME': tempDir.path},
        );
        final bus = EventBus();
        addTearDown(bus.dispose);
        final turns = RecordingChannelTurnManager();
        addTearDown(turns.executions.dispose);
        final (:channels, :storage) = await wireTestChannels(
          config,
          runtimeCwd: tempDir.path,
          eventBus: bus,
          turnManagerGetter: () => turns,
          taskRepository: InMemoryTaskRepository(),
        );
        final manager = channels.channelManager!;
        addTearDown(manager.queue.dispose);
        final rest = FakeGoogleChatRestClient();
        manager.registerChannel(GoogleChatChannel(config: const GoogleChatConfig(enabled: true), restClient: rest));
        final pause = channels.pauseController!;
        if (paused) pause.pause('Alex');

        const operator = 'users/admin';
        const regular = 'users/member';
        final first = adminFirst ? operator : regular;
        final second = adminFirst ? regular : operator;
        void admit(String id, String who, String text, {String label = 'Alex', bool attach = true}) {
          manager.handleInboundMessage(
            ChannelMessage(
              id: id,
              channelType: ChannelType.googlechat,
              groupJid: 'spaces/team',
              senderJid: who,
              text: text,
              metadata: {
                'spaceName': 'spaces/team',
                'senderDisplayName': label,
                threadIdMetadataKey: 'spaces/team/threads/one',
              },
              attachments: attach
                  ? [ChannelAttachment(filename: '$id.txt', mediaType: 'text/plain', bytes: utf8.encode(text))]
                  : [],
            ),
          );
        }

        admit('a', first, 'first request');
        admit('b', first, 'second request', label: 'New name');
        admit('c', second, 'third request');
        admit('d', first, 'fourth request');
        if (paused) {
          expect(pause.queueDepth, 4);
          admit('denied', regular, '/resume', attach: false);
          final deadline = DateTime.now().add(const Duration(seconds: 2));
          while (!rest.sentMessages.any((post) => post.$2.toLowerCase().contains('admin'))) {
            if (DateTime.now().isAfter(deadline)) fail('Expected the admin gate to refuse the regular sender');
            await pumpEventQueue();
          }
          expect(pause.isPaused, isTrue);
          expect(turns.started, isEmpty);
          admit('resume', operator, '/resume', attach: false);
        }

        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (turns.started.length < 3) {
          if (DateTime.now().isAfter(deadline)) fail('Expected three queued turns, got ${turns.started.length}');
          await pumpEventQueue();
        }
        expect(turns.started.map((turn) => turn.provenance?.senderId), [first, second, first]);
        final sessionId = turns.started.first.sessionId;
        final originals = await storage.messages.getMessages(sessionId);
        expect(originals.map((message) => message.content), [
          'first request\nsecond request',
          'third request',
          'fourth request',
        ]);
        final sources = [
          for (final message in originals)
            ...(jsonDecode(message.metadata!) as Map<String, dynamic>)['channelSources'] as List<dynamic>,
        ].cast<Map<String, dynamic>>();
        expect(sources.map((source) => (source['id'], source['senderId'], source['senderDisplayName'])), [
          ('a', first, 'Alex'),
          ('b', first, 'New name'),
          ('c', second, 'Alex'),
          ('d', first, 'Alex'),
        ]);
        expect(turns.turnEntries.first.last['content'], allOf(contains('Alex'), contains('New name')));
        expect(sources.map((source) => (source['attachments'] as List<dynamic>).single['filename']), [
          'a.txt',
          'b.txt',
          'c.txt',
          'd.txt',
        ]);
      },
    );
  }

  // dev/adrs/072-research-source-revalidation.md#decision
  for (final group in [true, false]) {
    test('withholds direct delivery after the route is revoked (${group ? 'group' : 'DM'})', () async {
      const peer = 'users/alice';
      const space = 'spaces/private';
      const thread = '$space/threads/one';
      final configFile = File(p.join(tempDir.path, 'dartclaw.yaml'));
      await configFile.writeAsString('''
data_dir: ${tempDir.path}
channels:
  debounce_window_ms: 0
  signal:
    enabled: true
  google_chat:
    dm_access: allowlist
    dm_allowlist:
      - id: $peer
        development: true
    group_access: allowlist
    group_allowlist:
      - id: $space
        development: true
    typing_indicator: message
    feedback:
      enabled: true
''');
      final config = loadDartclawConfig(configPath: configFile.path, env: {'HOME': tempDir.path});
      final bus = EventBus();
      addTearDown(bus.dispose);
      final turns = _WaitingChannelTurnManager();
      addTearDown(turns.executions.dispose);
      final (:channels, storage: _) = await wireTestChannels(
        config,
        runtimeCwd: tempDir.path,
        eventBus: bus,
        turnManagerGetter: () => turns,
        taskRepository: InMemoryTaskRepository(),
      );
      final manager = channels.channelManager!;
      addTearDown(manager.queue.dispose);
      final rest = FakeGoogleChatRestClient();
      final channel = GoogleChatChannel(
        config: const GoogleChatConfig(
          enabled: true,
          typingIndicatorMode: TypingIndicatorMode.message,
          groupAccess: GroupAccessMode.allowlist,
          groupAllowlist: [GroupEntry(id: space)],
        ),
        restClient: rest,
        dmAccess: DmAccessController(mode: DmAccessMode.allowlist, allowlist: {peer}),
      );
      manager.registerChannel(channel);
      channel.setPlaceholder(spaceName: space, turnId: 'native-message', messageName: '$space/messages/placeholder');
      final access = ChannelAccessService(
        writer: ConfigWriter(configPath: configFile.path),
        dataDir: tempDir.path,
        googleChatChannel: channel,
        eventBus: bus,
        channelManager: manager,
      );
      final refusal = Completer<void>();
      final logs = Logger.root.onRecord.listen((record) {
        if (record.message.contains('Direct channel delivery refused') && !refusal.isCompleted) refusal.complete();
      });
      addTearDown(logs.cancel);
      manager.handleInboundMessage(
        ChannelMessage(
          id: 'native-message',
          channelType: ChannelType.googlechat,
          senderJid: peer,
          groupJid: group ? space : null,
          text: 'request a private reply',
          metadata: {'spaceName': space, threadIdMetadataKey: thread},
        ),
      );
      await turns.waiting.future;
      expect(
        await access.removeAllowlist('google_chat', group ? 'group' : 'dm', group ? space : peer),
        isA<ChannelAccessApplied>(),
      );
      turns.finish.complete();
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (!refusal.isCompleted && rest.editedMessages.isEmpty && rest.sentMessages.isEmpty) {
        if (DateTime.now().isAfter(deadline)) fail('Neither a refusal nor a result was recorded');
        await pumpEventQueue();
      }
      expect(rest.editedMessages, isEmpty);
      expect(rest.sentMessages, isEmpty);
      expect(refusal.isCompleted, isTrue);
      expect(turns.started, hasLength(1));
    });
  }

  test('a live sessions.dm_scope change reaches channel session-key derivation', () async {
    final config = loadDartclawConfig(
      configPath: 'dartclaw.yaml',
      fileReader: (path) => path == 'dartclaw.yaml'
          ? 'data_dir: ${tempDir.path}\n'
                'sessions:\n'
                '  dm_scope: per-contact\n'
                'channels:\n'
                '  signal:\n'
                '    enabled: true\n'
          : null,
      env: {'HOME': tempDir.path},
    );
    final eventBus = EventBus();
    addTearDown(eventBus.dispose);
    final (:channels, storage: _) = await wireTestChannels(config, runtimeCwd: tempDir.path, eventBus: eventBus);
    addTearDown(() => channels.scopeReconciler?.cancel());
    final manager = channels.channelManager!;
    addTearDown(manager.queue.dispose);
    ChannelMessage dm(String sender) => ChannelMessage(channelType: ChannelType.signal, senderJid: sender, text: 'hi');
    expect(manager.deriveSessionKey(dm('alice')), isNot(manager.deriveSessionKey(dm('bob'))));

    eventBus.fire(
      ConfigChangedEvent(
        changedKeys: ['sessions.dm_scope'],
        oldValues: {'sessions.dm_scope': 'per-contact'},
        newValues: {'sessions.dm_scope': 'shared'},
        requiresRestart: false,
        timestamp: DateTime.now(),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(manager.deriveSessionKey(dm('alice')), manager.deriveSessionKey(dm('bob')));
  });

  test('parses each channel section through the shared channel config resolver', () async {
    // A config built by `DartclawConfig.load` has no channel section primed, so
    // the section warnings reach `config.warnings` only if wiring resolves the
    // sections through `resolveChannelConfig` instead of parsing them itself.
    final config = DartclawConfig.load(
      configPath: 'dartclaw.yaml',
      fileReader: (path) => path == 'dartclaw.yaml'
          ? 'data_dir: ${tempDir.path}\n'
                'channels:\n'
                '  signal:\n'
                '    port: nope\n'
                '  whatsapp:\n'
                '    gowa_port: invalid\n'
          : null,
      env: {'HOME': tempDir.path},
    );
    expect(config.warnings, isEmpty);

    await wireTestChannels(config, runtimeCwd: tempDir.path, eventBus: EventBus());

    expect(config.warnings.where((w) => w.contains('Invalid type for signal.port')), hasLength(1));
    expect(config.warnings.where((w) => w.contains('Invalid type for whatsapp.gowa_port')), hasLength(1));
  });
}

final _signalProvenance = TurnProvenance.channel(
  channelType: ChannelType.signal,
  recipientId: 'alice',
  sessionKey: 'agent:main:signal:dm:alice',
  senderId: 'alice',
);

class _WaitingChannelTurnManager extends RecordingChannelTurnManager {
  final waiting = Completer<void>();
  final finish = Completer<void>();

  @override
  Future<TurnOutcome> waitForOutcome(String sessionId, String turnId) async {
    waiting.complete();
    await finish.future;
    return super.waitForOutcome(sessionId, turnId);
  }
}
