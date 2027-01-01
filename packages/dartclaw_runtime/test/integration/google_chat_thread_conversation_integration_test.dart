import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/config/channel_config_resolver.dart';
import 'package:dartclaw_runtime/src/config/config_load.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart' show channelReplayScopeKey;
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show CapturingFakeProcess, FakeGoogleJwtVerifier, FakeGuard, InMemoryTaskRepository;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../runtime/channel_wiring_test_support.dart';

const _space = 'spaces/TEAM';
const _threadOne = '$_space/threads/ONE';
const _threadTwo = '$_space/threads/TWO';
const _bot = 'users/999';
const _alexOne = 'users/123';
const _alexTwo = 'users/456';
const _label = 'Alex';
const _blocked = 'provider-produced blocked answer';

void main() {
  late Directory state;
  _ChatRuntime? opened;
  final replies = <http.Request>[];

  setUp(() {
    state = Directory.systemTemp.createTempSync('google-chat-thread-test-');
    replies.clear();
  });

  tearDown(() async {
    await opened?.close();
    opened = null;
    await state.delete(recursive: true);
  });

  Future<_ChatRuntime> restart({
    bool rejectDelivery = false,
    bool typing = false,
    int debounceMs = 0,
    bool requireMention = false,
    String groupScope = 'shared',
  }) async {
    await opened?.close();
    return opened = await _ChatRuntime.open(
      state,
      replies,
      rejectDelivery: rejectDelivery,
      typing: typing,
      debounceMs: debounceMs,
      requireMention: requireMention,
      groupScope: groupScope,
    );
  }

  for (final groupScope in ['shared', 'per-member']) {
    test('a mention-gated thread keeps taking replies from anyone after a restart ($groupScope)', () async {
      var runtime = await restart(requireMention: true, groupScope: groupScope);
      await runtime.exchange(id: 'mention', sender: _alexOne, thread: _threadOne, reply: 'answer', mention: true);

      runtime = await restart(requireMention: true, groupScope: groupScope);
      expect(await runtime.event(id: 'other', sender: _alexTwo, thread: _threadTwo, text: 'not for the bot'), isTrue);
      final reply = await runtime.exchange(
        id: 'reply',
        sender: _alexTwo,
        thread: _threadOne,
        text: 'and then?',
        reply: 'more',
        viaEvents: true,
      );

      expect(reply.request, contains('and then?'));
      final keys = (await runtime.storage.sessions.listSessions(type: SessionType.channel)).map((s) => s.channelKey!);
      expect(keys.map((key) => SessionKey.parse(key).channelThreadId).toSet(), {_threadOne});
    });
  }

  test('a thread that holds a run takes unmentioned replies after a restart', () async {
    final store = RunThreadBindingStore(File('${state.path}/thread-bindings.json'));
    await store.create(const RunThreadBinding(channelType: 'googlechat', threadId: _threadOne, runId: 'run-1'));

    final runtime = await restart(requireMention: true);
    await runtime.event(id: 'other', sender: _alexOne, thread: _threadTwo, text: 'not for the bot');
    await runtime.exchange(id: 'reply', sender: _alexOne, thread: _threadOne, reply: 'answer', viaEvents: true);

    expect(runtime.provider.requests, hasLength(1));
  });

  test('a coalesced Google Chat turn owns one typing placeholder', () async {
    final runtime = await restart(typing: true, debounceMs: 200);
    await runtime.post(id: 'first', sender: _alexOne, thread: _threadOne, text: 'first part');
    final turn = await runtime.exchange(
      id: 'second',
      sender: _alexOne,
      thread: _threadOne,
      text: 'second part',
      reply: 'answer',
    );
    expect(turn.request, allOf(contains('first part'), contains('second part')));
    await _waitUntil(() => replies.any((request) => request.method == 'PATCH'), 'final reply edits its placeholder');
    expect(replies.map((request) => request.method), ['POST', 'PATCH']);
    expect(_capturedThread(replies.first), _threadOne);
    expect(replies.last.url.path, '/v1/$_space/messages/reply-1');
  });

  test('a coalesced turn keeps both native originals under one persisted completion', () async {
    var runtime = await restart(debounceMs: 200);
    await runtime.post(id: 'native-one', sender: _alexOne, thread: _threadOne, text: 'first fragment', attachment: 'a');
    final turn = await runtime.exchange(
      id: 'native-two',
      sender: _alexOne,
      thread: _threadOne,
      text: 'second fragment',
      reply: 'one batch answer',
      attachment: 'b',
    );
    final stored = await runtime.storage.messages.getMessages(turn.sessionId);
    expect(stored.map((message) => message.role), ['user', 'assistant']);
    final sources = (_metadata(stored.first)['channelSources'] as List<Object?>).cast<Map<String, dynamic>>();
    expect(sources.map((source) => (source['id'], source['senderId'], source['senderDisplayName'])), [
      ('$_space/messages/native-one', _alexOne, _label),
      ('$_space/messages/native-two', _alexOne, _label),
    ]);
    expect(sources.map((source) => ((source['attachments'] as List<Object?>).single as Map)['filename']), [
      'a.txt',
      'b.txt',
    ]);
    expect(_metadata(stored.last)['turnCompletion'], {
      'requestId': stored.first.id,
      'turnId': turn.outcome.turnId,
      'status': 'completed',
      'position': 1,
      channelReplayScopeKey: matches(RegExp(r'^[0-9a-f]{64}$')),
    });
    runtime = await restart();
    final next = await runtime.exchange(
      id: 'native-next',
      sender: _alexTwo,
      thread: _threadOne,
      text: 'next request',
      reply: 'next reply',
    );
    for (final marker in ['first fragment', 'second fragment', 'one batch answer', 'next request']) {
      expect(_occurrences(next.request, marker), 1);
    }
    expect(next.request.indexOf('first fragment'), lessThan(next.request.indexOf('second fragment')));
    final after = await runtime.storage.messages.getMessages(next.sessionId);
    expect(_metadata(after.first)['channelSources'], sources);
    expect((_metadata(after.last)['turnCompletion'] as Map)['position'], 2);
  });

  test('keeps interleaved Google transports and feedback in their threads', () async {
    final runtime = await restart(typing: true);
    for (final (index, thread) in [null, 'spaces/OTHER/threads/ONE'].indexed) {
      expect(await runtime.event(id: 'invalid-$index', sender: _alexOne, thread: thread, text: 'skip this'), isTrue);
    }
    expect(await runtime.storage.sessions.listSessions(type: SessionType.channel), isEmpty);
    expect(runtime.provider.processes, isEmpty);
    expect(replies, isEmpty);

    final threadSessions = <String, Set<String>>{};
    for (final (index, (thread, sender, viaEvents)) in [
      (_threadOne, _alexOne, false),
      (_threadTwo, _alexTwo, true),
      (_threadOne, _alexTwo, true),
      (_threadTwo, _alexOne, false),
    ].indexed) {
      final before = replies.length;
      final turn = await runtime.exchange(
        id: 'interop-$index',
        sender: sender,
        thread: thread,
        text: 'message $index',
        reply: 'answer $index',
        viaEvents: viaEvents,
        attachment: index < 2 ? 'file-$index' : null,
      );
      threadSessions.putIfAbsent(thread, () => {}).add(turn.sessionId);
      expect(turn.provenance?.threadId, thread);
      final ownFile = thread == _threadOne ? 'file-0' : 'file-1';
      final otherFile = thread == _threadOne ? 'file-1' : 'file-0';
      expect(turn.request, contains('$ownFile.txt'));
      expect(turn.request, isNot(contains('$otherFile.txt')));
      expect(turn.request, isNot(contains('skip this')));
      final failsEdit = index == 1;
      await _waitUntil(() => replies.length == before + (failsEdit ? 3 : 2), 'threaded typing and final delivery');
      final requests = replies.sublist(before);
      expect(requests.map((request) => request.method), ['POST', 'PATCH', if (failsEdit) 'POST']);
      expect(_capturedThread(requests.first), thread);
      expect(requests[1].url.path, '/v1/$_space/messages/reply-${before + 1}');
      expect(_body(requests[1])['text'], 'answer $index');
      if (failsEdit) {
        expect(_capturedThread(requests.last), thread);
        expect(requests.last.url.queryParameters['messageReplyOption'], 'REPLY_MESSAGE_OR_FAIL');
      }
    }
    expect(threadSessions.values.map((sessions) => sessions.length), [1, 1]);
    expect(threadSessions.values.expand((sessions) => sessions).toSet(), hasLength(2));
  });

  test('refuses missing or invalid threads without redirecting replies', () async {
    final runtime = await restart(rejectDelivery: true);
    for (final (index, thread) in [null, 'spaces/OTHER/threads/ONE', '$_space/threads/a/b'].indexed) {
      final refusal = await runtime.post(
        id: 'bad-$index',
        sender: _alexOne,
        thread: thread,
        text: 'Do not dispatch me',
      );
      expect(refusal.statusCode, 400);
      expect(await refusal.readAsString(), contains('thread'));
    }
    expect(await runtime.storage.sessions.listSessions(type: SessionType.channel), isEmpty);
    expect(runtime.provider.processes, isEmpty);
    expect(replies, isEmpty);

    await runtime.exchange(id: 'valid-thread', sender: _alexOne, thread: _threadOne, reply: 'cannot deliver');
    await runtime.close();
    opened = null;
    final reply = replies.single;
    expect(reply.url.path, '/v1/$_space/messages');
    expect(_capturedThread(reply), _threadOne);
    expect(reply.url.queryParameters['messageReplyOption'], 'REPLY_MESSAGE_OR_FAIL');
  });

  test('excludes a retained blocked exchange from cold input', () async {
    var runtime = await restart();
    final success = await runtime.exchange(
      id: 'good',
      sender: _alexOne,
      thread: _threadOne,
      text: 'admitted successful request',
      reply: '[Turn failed: a quoted example]',
    );
    final blocked = await runtime.exchange(
      id: 'blocked',
      sender: _alexTwo,
      thread: _threadOne,
      text: 'admitted blocked request',
      reply: _blocked,
    );
    expect(blocked.outcome.status, TurnStatus.failed);

    runtime = await restart();
    final next = await runtime.exchange(
      id: 'next',
      sender: _alexTwo,
      thread: _threadOne,
      text: 'current follow-up',
      reply: 'done',
    );
    final history = await runtime.storage.messages.getMessages(next.sessionId);
    expect(next.sessionId, success.sessionId);
    expect(history[0].content, 'admitted successful request');
    expect(history[1].content, '[Turn failed: a quoted example]');
    expect(_metadata(history[0])['senderId'], _alexOne);
    expect(_metadata(history[1])['turnCompletion'], {
      'requestId': history[0].id,
      'turnId': success.outcome.turnId,
      'status': 'completed',
      'position': 1,
      channelReplayScopeKey: matches(RegExp(r'^[0-9a-f]{64}$')),
    });
    expect(history[2].content, 'admitted blocked request');
    expect(history[3].content, '[Response blocked by guard: recorded test refusal]');
    expect(_metadata(history[3])['turnCompletion'], {
      'requestId': history[2].id,
      'turnId': blocked.outcome.turnId,
      'status': 'failed',
    });
    for (final text in ['admitted successful request', '[Turn failed: a quoted example]', 'current follow-up']) {
      expect(_occurrences(next.request, text), 1);
    }
    expect(next.request, isNot(contains('admitted blocked request')));
    expect(next.request, isNot(contains(_blocked)));
  });

  test('replays only the admitted thread after a restart', () async {
    var runtime = await restart();
    final legacyKey = SessionKey.groupShared(agentId: 'main', channelType: 'googlechat', groupId: _space).toString();
    final legacy = await runtime.storage.sessions.getOrCreateByKey(legacyKey, type: SessionType.channel);
    await runtime.storage.messages.insertMessage(sessionId: legacy.id, role: 'user', content: 'Legacy space original');

    final first = await runtime.exchange(
      id: 'one',
      sender: _alexOne,
      thread: _threadOne,
      text: 'THREAD ONE Thursday request',
      reply: 'THREAD ONE Thursday answer',
    );
    final sibling = await runtime.exchange(
      id: 'two',
      sender: _alexTwo,
      thread: _threadTwo,
      text: 'SIBLING Friday request',
      reply: 'SIBLING Friday answer',
    );
    expect(
      {first.sessionId, sibling.sessionId},
      hasLength(2),
      reason: 'two native thread names must yield two sessions',
    );
    final priorOne = await runtime.storage.messages.getMessages(first.sessionId);
    final priorTwo = await runtime.storage.messages.getMessages(sibling.sessionId);

    runtime = await restart();
    final followUp = await runtime.exchange(
      id: 'three',
      sender: _alexTwo,
      thread: _threadOne,
      text: 'Which day did we choose?',
      reply: 'Thursday remains the answer.',
    );
    expect(followUp.sessionId, first.sessionId);
    expect(followUp.outcome.status, TurnStatus.completed);
    expect(runtime.provider.processes, hasLength(1));
    final priorRequest = followUp.request.indexOf('THREAD ONE Thursday request');
    final priorReply = followUp.request.indexOf('THREAD ONE Thursday answer');
    final current = followUp.request.indexOf('Which day did we choose?');
    expect(priorRequest, greaterThanOrEqualTo(0));
    expect(priorReply, greaterThan(priorRequest));
    expect(current, greaterThan(priorReply));
    for (final text in ['THREAD ONE Thursday request', 'THREAD ONE Thursday answer', 'Which day did we choose?']) {
      expect(_occurrences(followUp.request, text), 1);
    }
    expect(followUp.request.substring(0, priorRequest), allOf(contains(_alexOne), contains(_label)));
    expect(followUp.request.substring(priorReply, current), allOf(contains(_alexTwo), contains(_label)));
    expect(followUp.request, isNot(contains('SIBLING')));
    expect(followUp.request, isNot(contains('Legacy space original')));
    expect((await runtime.storage.messages.getMessages(legacy.id)).single.content, 'Legacy space original');
    final args = runtime.provider.arguments.single;
    expect(args, isNot(contains('--resume')));
    expect(args, contains('--append-system-prompt'));
    final prompt = args[args.indexOf('--append-system-prompt') + 1];
    for (final userData in [_label, _alexTwo, 'Which day did we choose?']) {
      expect(prompt, isNot(contains(userData)));
    }

    final t1 = await runtime.storage.sessions.getSession(first.sessionId);
    final t2 = await runtime.storage.sessions.getSession(sibling.sessionId);
    expect(SessionKey.parse(t1!.channelKey!).channelRoute?.threadId, _threadOne);
    expect(SessionKey.parse(t2!.channelKey!).channelRoute?.threadId, _threadTwo);
    for (final (turn, session, thread, sender, request) in [
      (first, t1, _threadOne, _alexOne, 'one'),
      (sibling, t2, _threadTwo, _alexTwo, 'two'),
      (followUp, t1, _threadOne, _alexTwo, 'three'),
    ]) {
      expect(
        turn.provenance,
        TurnProvenance.channel(
          channelType: ChannelType.googlechat,
          sessionKey: session.channelKey,
          recipientId: _space,
          threadId: thread,
          senderId: sender,
          requestId: '$_space/messages/$request',
          admittingRow: const AllowlistRowRef(ChannelType.googlechat, AllowlistKind.group, _space),
        ),
      );
    }
    final t1Messages = await runtime.storage.messages.getMessages(t1.id);
    final t2Messages = await runtime.storage.messages.getMessages(t2.id);
    expect(t1Messages.take(2).map((message) => message.id), priorOne.map((message) => message.id));
    expect(t2Messages.map((message) => message.id), priorTwo.map((message) => message.id));
    expect(t1Messages.map((message) => message.content), [
      'THREAD ONE Thursday request',
      'THREAD ONE Thursday answer',
      'Which day did we choose?',
      'Thursday remains the answer.',
    ]);
    expect(t2Messages.map((message) => message.content), ['SIBLING Friday request', 'SIBLING Friday answer']);
    expect({
      t1Messages[0].id,
      t1Messages[1].id,
      t1Messages[2].id,
      t1Messages[3].id,
      t2Messages[0].id,
      t2Messages[1].id,
    }, hasLength(6));
    expect(_metadata(t1Messages[0])['senderId'], _alexOne);
    expect(_metadata(t2Messages[0])['senderId'], _alexTwo);
    expect(_metadata(t1Messages[2])['senderId'], _alexTwo);
    await _waitUntil(() => replies.length == 3, 'all reply HTTP requests');
    expect(replies.map((reply) => reply.url.path), everyElement('/v1/$_space/messages'));
    expect(replies.map(_capturedThread), [_threadOne, _threadTwo, _threadOne]);
  });
}

int _occurrences(String content, String literal) => literal.allMatches(content).length;

Map<String, dynamic> _metadata(Message message) => jsonDecode(message.metadata ?? '{}') as Map<String, dynamic>;

Map<String, dynamic> _body(http.Request request) => jsonDecode(request.body) as Map<String, dynamic>;

Object? _capturedThread(http.Request request) => (_body(request)['thread'] as Map<String, dynamic>?)?['name'];

class _ChatRuntime(
  final StorageWiring storage,
  final ChannelManager manager,
  final TurnManager turns,
  final EventBus eventBus,
  final GoogleChatWebhookHandler webhook,
  final GoogleChatSpaceEventsWiring events,
  final GoogleChatRestClient rest,
  final _RecordingClaude provider,
  final List<http.Request> replies,
) {
  static Future<_ChatRuntime> open(
    Directory state,
    List<http.Request> replies, {
    required bool rejectDelivery,
    required bool typing,
    required int debounceMs,
    required bool requireMention,
    required String groupScope,
  }) async {
    final config = loadDartclawConfig(
      configPath: 'dartclaw.yaml',
      fileReader: (path) => path == 'dartclaw.yaml'
          ? '''
data_dir: ${state.path}
sessions:
  group_scope: $groupScope
workflow:
  chat_notifications:
    channel: googlechat
    recipient: $_space
channels:
  debounce_window_ms: $debounceMs
  google_chat:
    enabled: true
    group_access: allowlist
    group_allowlist:
      - id: $_space
        development: true
    bot_user: $_bot
    require_mention: $requireMention
    typing_indicator: ${typing ? 'message' : 'disabled'}
'''
          : null,
      env: {'HOME': state.path},
    );
    final eventBus = EventBus();
    final provider = _RecordingClaude();
    late final TurnManager turns;
    final wired = await wireTestChannels(
      config,
      runtimeCwd: state.path,
      eventBus: eventBus,
      turnManagerGetter: () => turns,
      taskRepository: InMemoryTaskRepository(),
    );
    final storage = wired.storage;
    turns = TurnManager(
      messages: storage.messages,
      sessions: storage.sessions,
      behavior: BehaviorFileService(workspaceDir: state.path, personalMemoryEnabled: false),
      worker: provider.harness(state),
      eventBus: eventBus,
      turnLimits: const TurnLimitsConfig.defaults(),
      guardChain: GuardChain(
        guards: [
          FakeGuard(
            evaluator: (context) => context.hookPoint == 'beforeAgentSend' && context.messageContent == _blocked
                ? GuardVerdict.block('recorded test refusal')
                : GuardVerdict.pass(),
          ),
        ],
      ),
    );
    final manager = wired.channels.channelManager!;
    final googleConfig = resolveChannelConfig<GoogleChatConfig>(config, ChannelType.googlechat);
    final rest = GoogleChatRestClient(
      authClient: MockClient((request) async {
        if (request.method == 'GET' && request.url.path.startsWith('/v1/media/')) {
          expect(request.url.queryParameters['alt'], 'media');
          return http.Response('contents of ${request.url.pathSegments.last}', 200);
        }
        replies.add(request);
        if (request.method == 'PATCH' && request.url.path.endsWith('/reply-3')) {
          return http.Response('removed placeholder', 404);
        }
        if (rejectDelivery) return http.Response('unknown thread', 404);
        return http.Response(jsonEncode({'name': '$_space/messages/reply-${replies.length}'}), 200);
      }),
      delay: (_) async {},
    );
    final gating = MentionGating(
      requireMention: googleConfig.requireMention,
      mentionPatterns: const [],
      ownJid: googleConfig.botUser!,
    );
    final channel = GoogleChatChannel(
      config: googleConfig,
      restClient: rest,
      mentionGating: gating,
      tookPartInThread: wired.channels.tookPartInGoogleChatThread,
    );
    manager.registerChannel(channel);
    final dedup = MessageDeduplicator();
    final webhook = GoogleChatWebhookHandler(
      channel: channel,
      channelManager: manager,
      jwtVerifier: FakeGoogleJwtVerifier(onVerify: (header) async => header == 'Bearer synthetic-token'),
      config: googleConfig,
      mentionGating: gating,
      deduplicator: dedup,
    );
    final transport = MockClient((request) async => throw StateError('Unexpected background request'));
    final events = GoogleChatSpaceEventsWiring(
      pubSubClient: PubSubClient(
        authClient: transport,
        projectId: 'test',
        subscription: 'test',
        onMessage: (_) async => true,
      ),
      subscriptionManager: WorkspaceEventsManager(
        authClient: transport,
        config: const SpaceEventsConfig(enabled: true),
        dataDir: state.path,
      ),
      adapter: CloudEventAdapter(),
      deduplicator: dedup,
      channelManager: manager,
      channel: channel,
    );
    return _ChatRuntime(storage, manager, turns, eventBus, webhook, events, rest, provider, replies);
  }

  Future<Response> post({
    required String id,
    required String sender,
    required String? thread,
    required String text,
    String? attachment,
    bool mention = false,
  }) => webhook.handle(
    Request(
      'POST',
      Uri.parse('http://localhost/integrations/googlechat'),
      headers: const {'authorization': 'Bearer synthetic-token'},
      body: jsonEncode({
        'type': 'MESSAGE',
        'space': _spaceResource,
        'user': {'name': sender, 'displayName': _label},
        'message': _messageResource(id, sender, thread, text, attachment, mention),
      }),
    ),
  );

  Future<bool> event({
    required String id,
    required String sender,
    required String? thread,
    required String text,
    String? attachment,
    bool mention = false,
  }) => events.processMessage(
    ReceivedMessage(
      ackId: id,
      messageId: id,
      publishTime: '2026-12-15T13:00:00Z',
      data: base64Encode(
        utf8.encode(jsonEncode({'message': _messageResource(id, sender, thread, text, attachment, mention)})),
      ),
      attributes: {'ce-type': 'google.workspace.chat.message.v1.created'},
    ),
  );

  static const _spaceResource = {'name': _space, 'spaceType': 'SPACE', 'spaceThreadingState': 'THREADED_MESSAGES'};

  static Map<String, Object> _messageResource(
    String id,
    String sender,
    String? thread,
    String text,
    String? attachment,
    bool mention,
  ) => {
    if (mention)
      'annotations': [
        {
          'type': 'USER_MENTION',
          'userMention': {
            'user': {'name': _bot},
          },
        },
      ],
    'name': '$_space/messages/$id',
    'space': _spaceResource,
    'sender': {'name': sender, 'type': 'HUMAN', 'displayName': _label},
    'text': text,
    if (thread != null) 'thread': {'name': thread},
    if (attachment != null)
      'attachment': [
        {
          'contentName': '$attachment.txt',
          'contentType': 'text/plain',
          'attachmentDataRef': {'resourceName': '$_space/messages/$id/attachments/$attachment'},
        },
      ],
  };

  Future<({String sessionId, TurnOutcome outcome, String request, TurnProvenance? provenance})> exchange({
    required String id,
    required String sender,
    required String thread,
    String? text,
    required String reply,
    bool viaEvents = false,
    String? attachment,
    bool mention = false,
  }) async {
    final received = provider.requests.length;
    final replyCount = replies.length;
    final content = text ?? 'request $id';
    if (viaEvents) {
      expect(
        await event(id: id, sender: sender, thread: thread, text: content, attachment: attachment, mention: mention),
        isTrue,
      );
    } else {
      expect(
        (await post(
          id: id,
          sender: sender,
          thread: thread,
          text: content,
          attachment: attachment,
          mention: mention,
        )).statusCode,
        200,
      );
    }
    await _waitUntil(() => provider.requests.length > received, 'Claude user frame for $id');
    final (process, payload) = provider.requests[received];
    final sessionId = turns.activeSessionIds.single;
    final turnId = turns.activeTurnId(sessionId)!;
    final provenance = provider.context?.provenance;
    process.emitStdout(
      jsonEncode({
        'type': 'result',
        'subtype': 'success',
        'result': reply,
        'usage': {'input_tokens': 10, 'output_tokens': 5},
        'session_id': 'synthetic-claude-session',
      }),
    );
    final outcome = await turns.waitForOutcome(sessionId, turnId);
    if (outcome.status == TurnStatus.completed) {
      await _waitUntil(() => replies.length > replyCount, 'Google Chat reply for $id');
    }
    final request = (payload['message'] as Map<String, dynamic>)['content'] as String;
    return (sessionId: sessionId, outcome: outcome, request: request, provenance: provenance);
  }

  Future<void> close() async {
    manager.queue.dispose();
    await events.dispose();
    await turns.executions.dispose();
    await storage.messages.dispose();
    await storage.dispose();
    await rest.close();
    await eventBus.dispose();
  }
}

class _RecordingClaude {
  final processes = <CapturingFakeProcess>[];
  final arguments = <List<String>>[];
  HarnessTurnContext? context;

  List<(CapturingFakeProcess, Map<String, dynamic>)> get requests => [
    for (final process in processes)
      for (final frame in process.capturedStdinJson)
        if (frame['type'] == 'user') (process, frame),
  ];

  ClaudeCodeHarness harness(Directory state) => _ClaudeWithContext(
    setContext: (value) => context = value,
    cwd: state.path,
    environment: const {'ANTHROPIC_API_KEY': 'synthetic-key'},
    commandProbe: (_, _) async => ProcessResult(0, 0, '2.1.346', ''),
    delayFactory: (_) async {},
    processFactory: (_, args, {workingDirectory, environment, includeParentEnvironment = true}) async {
      final process = CapturingFakeProcess(stdoutController: StreamController<List<int>>(), completeExitOnKill: true);
      processes.add(process);
      arguments.add(List.of(args));
      process.answerClaudeInitialize();
      return process;
    },
  );
}

class _ClaudeWithContext extends ClaudeCodeHarness implements HarnessTurnContextSink {
  new({
    required this.setContext,
    required super.cwd,
    required super.environment,
    required super.commandProbe,
    required super.delayFactory,
    required super.processFactory,
  });

  final void Function(HarnessTurnContext?) setContext;

  @override
  void setTurnContext(HarnessTurnContext? context) => setContext(context);
}

Future<void> _waitUntil(bool Function() satisfied, String event) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!satisfied()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for $event');
    await Future<void>.delayed(Duration.zero);
  }
}
