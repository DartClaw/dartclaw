import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager;
import 'package:dartclaw_runtime/src/conversation/conversation_service.dart' show ConversationMutationException;
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart' show TurnCompletion;
import 'package:dartclaw_runtime/src/runtime/channel_agent_binding.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show FakeAgentHarness, FakeGoogleJwtVerifier, InMemoryTaskRepository;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../runtime/channel_wiring_test_support.dart';

const _space = 'spaces/RESET';
const _threadA = '$_space/threads/A';
const _threadB = '$_space/threads/B';
const _sender = 'users/123';
const _dmSpace = 'spaces/SOLO';
const _gatewayToken = 'reset-fixture-token';

String _key(String? thread) =>
    SessionKey.groupShared(agentId: 'ana', channelType: 'googlechat', groupId: _space, threadId: thread);

void main() {
  late Directory root;
  late EventBus bus;
  late StorageWiring storage;
  late SessionService sessions;
  late MessageService messages;
  late ChannelManager manager;
  late ThreadBindingStore bindings;
  late _ChannelTurns turns;
  late FakeAgentHarness primary;
  late FakeAgentHarness namedAgent;
  late _ObservedReset reset;
  late Handler api;
  late GoogleChatWebhookHandler webhook;
  late AgentWorkspace workspace;
  late GoogleChatRestClient rest;
  final replies = <http.Request>[];

  Future<void> open({DmScope dmScope = DmScope.perChannelContact, bool boundDm = false, bool timers = false}) async {
    bus = EventBus();
    final config = DartclawConfig.load(
      configPath: 'fixture.yaml',
      fileReader: (path) {
        if (path != 'fixture.yaml') return null;
        return '''
data_dir: ${root.path}
sessions:
  dm_scope: ${dmScope.toYaml()}
features:
  thread_binding:
    enabled: true
channels:
  debounce_window_ms: 0
  google_chat:
    enabled: true
    group_access: allowlist
    group_allowlist:
      - id: $_space
        agent: ana
        development: true
    dm_access: open
    dm_allowlist:
      - id: $_sender
        development: true
        ${boundDm ? 'agent: ana' : ''}
      - id: users/456
        development: true
        ${boundDm ? 'agent: ana' : ''}
    require_mention: false
    typing_indicator: disabled
''';
      },
      env: {'HOME': root.path},
    );
    final agent = AgentDefinition(
      id: 'ana',
      description: 'fixture',
      prompt: 'fixture',
      provider: 'claude',
      workspace: workspace,
      execution: ExecutionMode.host,
    );
    final binder = ChannelAgentBinder(
      agents: {'ana': agent},
      policyResolver: ExecutionPolicyResolver(config: config, availableContainerProfiles: const {}),
      defaultProviderId: 'claude',
      behavior: BehaviorFileService(workspaceDir: root.path),
    );
    final wired = await wireTestChannels(
      config,
      runtimeCwd: root.path,
      eventBus: bus,
      turnManagerGetter: () => turns,
      taskRepository: InMemoryTaskRepository(),
      buildAgentBinder: () => binder,
      buildResetService: (storage) => reset = _ObservedReset(storage.sessions, storage.messages, timers: timers),
    );
    storage = wired.storage;
    sessions = storage.sessions;
    messages = storage.messages;
    primary = FakeAgentHarness();
    namedAgent = FakeAgentHarness();
    turns = _ChannelTurns(
      channelTurnCoordinator(
        storage: storage,
        channels: wired.channels,
        workspaceDir: root.path,
        primary: primary,
        agent: namedAgent,
      ),
      sessions,
    );
    manager = wired.channels.channelManager!;
    bindings = wired.channels.taskThreadBindingStore!;
    api = authMiddleware(
      tokenService: TokenService(token: _gatewayToken),
      gatewayToken: _gatewayToken,
    )(sessionRoutes(sessions, messages, turns, ownerWorkspaceDir: root.path, resetService: reset).call);
    final google = resolveChannelConfig<GoogleChatConfig>(config, ChannelType.googlechat);
    rest = GoogleChatRestClient(
      authClient: MockClient((request) async {
        replies.add(request);
        final destination = request.url.path.endsWith('$_dmSpace/messages') ? _dmSpace : _space;
        return http.Response(jsonEncode({'name': '$destination/messages/reply'}), 200);
      }),
    );
    final channel = GoogleChatChannel(config: google, restClient: rest);
    manager.registerChannel(channel);
    webhook = GoogleChatWebhookHandler(
      channel: channel,
      channelManager: manager,
      jwtVerifier: FakeGoogleJwtVerifier(),
      config: google,
      slashCommandParser: const SlashCommandParser(),
      slashCommandHandler: SlashCommandHandler(sessionService: sessions, channelManager: manager, resetService: reset),
    );
  }

  Future<void> close() async {
    reset.dispose();
    manager.queue.dispose();
    await turns.executions.dispose();
    await messages.dispose();
    await storage.dispose();
    await rest.close();
    await bus.dispose();
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('channel-reset-');
    workspace = AgentWorkspace.managed(agentId: 'ana', dataDir: root.path, ownerWorkspaceDir: '${root.path}/workspace');
    Directory(workspace.directory).createSync(recursive: true);
    replies.clear();
    await open();
  });

  tearDown(() async {
    await close();
    await root.delete(recursive: true);
  });

  Future<Response> httpReset(String id, {bool authorized = true}) async => api(
    Request(
      'POST',
      Uri.parse('http://localhost/api/sessions/$id/reset'),
      headers: {if (authorized) 'Authorization': 'Bearer $_gatewayToken'},
    ),
  );

  Future<Response> post(
    String? thread, {
    bool command = false,
    bool appCommand = false,
    bool dm = false,
    bool threadScopeKnown = true,
    String? text,
    String sender = _sender,
  }) => webhook.handle(
    Request(
      'POST',
      Uri.parse('http://localhost/integrations/googlechat'),
      headers: const {'authorization': 'Bearer test'},
      body: jsonEncode({
        'type': appCommand ? 'APP_COMMAND' : 'MESSAGE',
        'space': {
          'name': dm ? _dmSpace : _space,
          'spaceType': dm ? 'DM' : 'SPACE',
          if (!dm && threadScopeKnown) 'spaceThreadingState': 'THREADED_MESSAGES',
        },
        'user': {'name': sender},
        if (appCommand) 'appCommandMetadata': {'appCommandId': 2},
        'message': {
          'name': '${dm ? _dmSpace : _space}/messages/${replies.length}',
          'text': command ? '/reset' : text,
          'sender': {'name': sender},
          if (command && !appCommand) 'slashCommand': {'commandId': 2},
          if (thread != null) 'thread': {'name': thread},
        },
      }),
    ),
  );

  Future<Session> exchange(
    String? thread,
    String text, {
    bool dm = false,
    bool bound = false,
    String sender = _sender,
  }) async {
    final prior = replies.length;
    expect((await post(thread, text: text, dm: dm, sender: sender)).statusCode, 200);
    final provider = dm && !bound ? primary : namedAgent;
    await provider.turnInvoked.timeout(const Duration(seconds: 3));
    provider.completeSuccess(TurnResult(finalText: 'answer to $text'));
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (replies.length == prior && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(replies, hasLength(prior + 1));
    expect((jsonDecode(replies.last.body) as Map)['thread'], thread == null ? isNull : {'name': thread});
    final key = dm
        ? manager.deriveSessionKey(ChannelMessage(channelType: ChannelType.googlechat, senderJid: sender, text: ''))
        : _key(thread);
    final session = (await sessions.getByKey(key))!;
    final originals = await messages.getMessages(session.id);
    final completion = TurnCompletion.decode(originals.last.metadata)!;
    final request = originals[originals.length - 2];
    expect((request.content, completion.requestId, completion.status), (text, request.id, TurnStatus.completed));
    expect(completion.channelReplayScope, isA<String>());
    return session;
  }

  test('restarts only the admitted bound thread', () async {
    final a = await exchange(_threadA, 'original A');
    final b = await exchange(_threadB, 'original B');
    final today = DateTime.utc(2026, 12, 15);
    await bindings.create(
      ThreadBinding.task(
        channelType: 'googlechat',
        threadId: _threadA,
        taskId: 'bound-task',
        createdAt: today,
        lastActivity: today,
      ),
    );
    final originals = (await messages.getMessages(a.id)).map((message) => message.id).toList();
    expect((await httpReset(a.id)).statusCode, 200);
    final replacement = (await sessions.getByKey(_key(_threadA)))!;
    expect(replacement.id, isNot(a.id));
    expect(replacement.workspace, workspace);
    expect(replacement.provider, 'claude');
    expect(replacement.executionMode, ExecutionMode.host);
    expect(await messages.getMessages(replacement.id), isEmpty);

    await close();
    await open();
    expect((await sessions.getByKey(_key(_threadA)))!.id, replacement.id);
    expect((await sessions.getByKey(_key(_threadB)))!.id, b.id);

    final google = await post(_threadA, command: true, appCommand: true);
    expect(google.statusCode, 200);
    expect(await google.readAsString(), contains('Session Reset'));
    final next = await exchange(_threadA, 'fresh A');
    expect(next.id, isNot(replacement.id));
    expect(next.workspace, workspace);
    expect(
      namedAgent.lastMessages!.single['content'],
      allOf(contains('fresh A'), contains('bound-task'), isNot(contains('original A')), isNot(contains('original B'))),
    );
    expect((await exchange(_threadB, 'follow-up B')).id, b.id);
    expect(namedAgent.lastMessages!.map((entry) => entry['content']), [
      endsWith('\noriginal B'),
      'answer to original B',
      endsWith('\nfollow-up B'),
    ]);

    expect(
      (await sessions.listSessions(type: SessionType.archive)).map((s) => s.id),
      unorderedEquals([a.id, replacement.id]),
    );
    expect((await httpReset(a.id)).statusCode, 403);
    expect((await messages.getMessages(a.id)).map((message) => message.id), originals);
    expect(bindings.lookupByThread('googlechat', _threadA)?.targetId, 'bound-task');
  });

  test('refuses unresolved busy or incompatible bound resets', () async {
    final placeholder = await sessions.getOrCreateByKey(
      _key(null),
      type: SessionType.channel,
      workspace: workspace,
      provider: 'claude',
      executionMode: ExecutionMode.host,
    );
    final a = await exchange(_threadA, 'original A');
    final b = await exchange(_threadB, 'original B');
    for (final (thread, appCommand) in [(null, false), ('spaces/OTHER/threads/A', true)]) {
      final result = await post(thread, command: true, appCommand: appCommand);
      expect(result.statusCode, 400);
      expect(await result.readAsString(), contains('thread'));
    }

    final legacy = await post(null, command: true, threadScopeKnown: false);
    expect(legacy.statusCode, 400);
    expect(await legacy.readAsString(), contains('thread'));

    turns.busy = a.id;
    expect((await httpReset(a.id)).statusCode, 409);
    expect(await (await post(_threadA, command: true)).readAsString(), contains('turn in progress'));
    turns.busy = null;
    await sessions.updateProvider(a.id, 'retired-provider');
    expect((await httpReset(a.id)).statusCode, 409);
    await sessions.updateProvider(a.id, 'claude');
    manager.revokeGroup(ChannelType.googlechat, _space);
    expect((await httpReset(a.id)).statusCode, 409);

    expect((await sessions.getByKey(_key(null)))?.id, placeholder.id);
    expect((await sessions.getByKey(_key(_threadA)))?.id, a.id);
    expect((await sessions.getByKey(_key(_threadB)))?.id, b.id);
    expect((await messages.getMessages(a.id)).map((message) => message.content), [
      'original A',
      'answer to original A',
    ]);
    expect(await sessions.listSessions(type: SessionType.archive), isEmpty);

    final dm = await exchange(null, 'DM original', dm: true);
    expect(await (await post(null, command: true, dm: true)).readAsString(), contains('Session Reset'));
    expect((await sessions.getSession(dm.id))?.type, SessionType.archive);
    expect((await exchange(null, 'DM fresh', dm: true)).id, isNot(dm.id));
  });
  for (final scope in [DmScope.shared, DmScope.perContact]) {
    test('resets a bound ${scope.toYaml()} DM using its admitted route after reopen', () async {
      await close();
      await open(dmScope: scope, boundDm: true);
      final original = await exchange(null, 'DM original', dm: true, bound: true);
      await close();
      await open(dmScope: scope, boundDm: true);
      expect((await httpReset(original.id, authorized: false)).statusCode, 401);
      expect((await httpReset(original.id)).statusCode, 200);
      final replacement = (await sessions.getByKey(original.channelKey!))!;
      expect(replacement.id, isNot(original.id));
      expect(replacement.workspace, workspace);
      expect(replacement.provider, 'claude');
      expect(replacement.executionMode, ExecutionMode.host);
      expect((await messages.getMessages(original.id)).map((message) => message.content), [
        'DM original',
        'answer to DM original',
      ]);
      expect(await messages.getMessages(replacement.id), isEmpty);
      expect((await httpReset(replacement.id)).statusCode, 200, reason: 'replacement retains the same evidence');
    });
  }

  for (final scope in [DmScope.shared, DmScope.perContact]) {
    for (final daily in [false, true]) {
      test('${daily ? 'daily' : 'idle'} reset revalidates the ${scope.toYaml()} DM route', () async {
        await close();
        await open(dmScope: scope, boundDm: true, timers: true);
        final original = await exchange(null, 'DM original', dm: true, bound: true);

        Future<Object?> tick(Session target) async {
          final done = reset.watch(target.id);
          // Daily rollover also visits the main session, possibly after the target DM.
          final mainDone = daily ? reset.watch((await sessions.getByKey('main'))!.id) : null;
          // Keep the real scheduling path and shorten its clock delay around file I/O.
          var accelerated = false;
          runZoned(
            () => daily ? reset.start() : reset.touchActivity(target.id),
            zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, duration, callback) {
                if (!accelerated && duration == const Duration(minutes: 1)) {
                  accelerated = true;
                  return parent.createTimer(zone, Duration.zero, callback);
                }
                return parent.createTimer(zone, duration, callback);
              },
            ),
          );
          final results = await Future.wait([done, ?mainDone]).timeout(const Duration(seconds: 3));
          return results.first;
        }

        expect(await tick(original), isNull);
        final replacement = (await sessions.getByKey(original.channelKey!))!;
        expect(replacement.id, isNot(original.id));
        expect(replacement.workspace, workspace);
        expect((await messages.getMessages(original.id)).map((message) => message.content), [
          'DM original',
          'answer to DM original',
        ]);
        if (daily) reset.dispose();

        manager.revokeDmDevelopment(ChannelType.googlechat, _sender);
        expect(await tick(replacement), isA<ConversationMutationException>());
        expect((await httpReset(replacement.id)).statusCode, 409);
        expect((await sessions.getByKey(original.channelKey!))?.id, replacement.id);
      });
    }
  }

  test('a later admission cannot supply missing reset evidence for a legacy DM', () async {
    await close();
    await open(dmScope: DmScope.shared);
    final old = await sessions.getOrCreateByKey(SessionKey.dmShared(), type: SessionType.channel);
    await messages.insertMessage(sessionId: old.id, role: 'user', content: 'Legacy message');
    final observed = await exchange(null, 'New DM message', dm: true);
    expect(observed.id, old.id);
    expect((await httpReset(old.id)).statusCode, 409);
    expect((await post(null, command: true, dm: true)).statusCode, 200);
    expect((await sessions.getSession(old.id))?.type, SessionType.archive);
    final replacement = (await sessions.getByKey(old.channelKey!))!;
    expect((await httpReset(replacement.id)).statusCode, 200);
    expect((await messages.getMessages(old.id)).first.content, 'Legacy message');
  });

  test('refuses a shared DM reset after two different admitted routes', () async {
    await close();
    await open(dmScope: DmScope.shared, boundDm: true);
    final first = await exchange(null, 'DM original', dm: true, bound: true);
    final second = await exchange(null, 'Second route', dm: true, bound: true, sender: 'users/456');
    expect(second.id, first.id);
    expect((await httpReset(first.id)).statusCode, 409);
    expect((await sessions.getByKey(first.channelKey!))?.id, first.id);
    expect((await messages.getMessages(first.id)).map((message) => message.content), [
      'DM original',
      'answer to DM original',
      'Second route',
      'answer to Second route',
    ]);
  });

  test('refuses a reset when its route is revoked during continuity shutdown', () async {
    final session = await exchange(_threadA, 'original A');
    final originalIds = (await messages.getMessages(session.id)).map((message) => message.id).toList();
    final started = Completer<void>();
    final proceed = Completer<void>();
    turns.beforeContinuity = (_) async {
      started.complete();
      await proceed.future;
    };
    final pending = httpReset(session.id);
    await started.future;
    manager.revokeGroup(ChannelType.googlechat, _space);
    proceed.complete();

    expect((await pending).statusCode, 409);
    expect((await sessions.getByKey(_key(_threadA)))?.id, session.id);
    expect(await sessions.listSessions(type: SessionType.archive), isEmpty);
    expect((await messages.getMessages(session.id)).map((message) => message.id), originalIds);
  });
}

final class _ObservedReset extends SessionResetService {
  new(SessionService sessions, MessageService messages, {required bool timers})
    : super(
        sessions: sessions,
        messages: messages,
        resetHour: timers ? 4 : -1,
        idleTimeoutMinutes: timers ? 1 : 0,
        clock: () => DateTime(2026, 12, 15, 3, 59),
      );

  final _watched = <String, Completer<Object?>>{};

  Future<Object?> watch(String sessionId) => (_watched[sessionId] = Completer<Object?>()).future;

  @override
  Future<String?> resetSession(
    String sessionId, {
    int? expectedRevision,
    String? expectedKey,
    ChannelMessage? command,
  }) async {
    final completion = _watched.remove(sessionId);
    try {
      final result = await super.resetSession(
        sessionId,
        expectedRevision: expectedRevision,
        expectedKey: expectedKey,
        command: command,
      );
      completion?.complete(null);
      return result;
    } catch (error) {
      completion?.complete(error);
      rethrow;
    }
  }
}

final class _ChannelTurns extends TurnManager {
  new(ExecutionCoordinator coordinator, SessionService sessions)
    : super.fromCoordinator(
        coordinator: coordinator,
        sessions: sessions,
        turnLimits: const TurnLimitsConfig.defaults(),
      );

  String? busy;
  Future<void> Function(String)? beforeContinuity;

  @override
  Future<void> resetSessionContinuity(String sessionId) async {
    if (busy == sessionId) throw BusyTurnException('Turn in progress', isSameSession: true);
    await beforeContinuity?.call(sessionId);
    await super.resetSessionContinuity(sessionId);
  }
}
