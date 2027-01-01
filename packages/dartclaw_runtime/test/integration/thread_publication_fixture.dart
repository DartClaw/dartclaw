import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/config/channel_config_resolver.dart';
import 'package:dartclaw_runtime/src/conversation/session_findings.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/knowledge/publication_graph_store.dart';
import 'package:dartclaw_runtime/src/knowledge/source_link_sharing.dart';
import 'package:dartclaw_runtime/src/mcp/kg_tools.dart';
import 'package:dartclaw_runtime/src/mcp/knowledge_write_gate.dart';
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import '../runtime/channel_wiring_test_support.dart';

const publicationCallerName = 'Blair';
const publicationEntity = 'Öresund';
const publicationPredicate = 'launch';
const privateDiscussion = 'Unpublished gate note PRIVATE-431';
const sourceDecision = 'Launch Monday. The venue is open.';
const correctedDecision = 'Launch Thursday after the Wednesday dependency. The venue is open.';
const discussionOnly = 'unpublished';
const _secret = 'synthetic-publication-slack';
const _space = 'spaces/TEAM';
const _slackGroup = 'C0TEAM';

final class RecordedPublicationPost {
  const new(this.id, this.thread, this.text, this.actions, {this.viewer});
  final String id, thread, text;
  final Map<String, String> actions;
  final String? viewer;

  String get control => actions.values.toSet().single;
}

class PublicationHandoffHarness extends RecordingChannelTurnManager {
  final inputs = <String>[];
  var entity = publicationEntity;
  var fact = sourceDecision;
  var validFrom = '2026-04-06';
  var kind = 'decision';
  var prependDraftOnlyCitation = false;

  @override
  Future<FindingsExtraction> extractSessionFindings(
    Session source,
    ConversationState state,
    String input,
    TurnProvenance? provenance,
    Future<bool> Function() stillAllowed, {
    Duration deadline = const Duration(seconds: 15),
    int outputTokens = 1536,
    double? spendLimit,
    void Function()? onDispatch,
    Future<void>? cancellation,
  }) async {
    inputs.add(input);
    final request = jsonDecode(input) as Map<String, dynamic>;
    final originals = (request['new_originals'] as List).cast<Map<String, dynamic>>();
    final citation = originals.where((row) => row['role'] == 'user').last['message_id'];
    return FindingsExtraction(
      payload: {
        'findings': [
          {
            'kind': kind,
            'text': fact,
            'sources': [citation],
          },
        ],
        'changes': [],
        if (request['publication_review'] == true && kind != 'cancellation')
          'publication': {
            'entity': entity,
            'predicate': publicationPredicate,
            'value': fact,
            'valid_from': validFrom,
            'domains': ['eng'],
            'sources': [
              if (prependDraftOnlyCitation) originals.lastWhere((row) => row['role'] == 'assistant')['message_id'],
              citation,
            ],
          },
      },
    );
  }
}

final class ThreadPublicationFixture {
  new(this.type, this.graph, {PublicationGraphStore? transactions, this.slackDm = false, this.preparedBackend})
    : transactions = transactions ?? _MemoryPublicationTransactions(graph),
      directory = Directory.systemTemp.createTempSync('thread-publication-') {
    addTearDown(() async {
      await close();
      await directory.delete(recursive: true);
    });
  }

  final ChannelType type;
  final PostgresBackend? preparedBackend;
  final Directory directory;
  TemporalKnowledgeGraphService graph;
  PublicationGraphStore transactions;
  final harness = PublicationHandoffHarness();
  final posts = <RecordedPublicationPost>[];
  bool get slackMode => type == ChannelType.slack;
  final bool slackDm;
  String get group => slackDm
      ? 'D0TEAM'
      : slackMode
      ? _slackGroup
      : _space;
  String get filteredGroup => slackMode ? 'C0FILTERED' : 'spaces/FILTERED';
  String get sender => slackMode ? 'U123' : 'users/123';
  String get anotherAdmin => slackMode ? 'U456' : 'users/456';
  String get member => slackMode ? 'U789' : 'users/789';
  String get thread => slackMode ? '10.001' : '$_space/threads/ONE';
  String get sibling => slackMode ? '20.001' : '$_space/threads/TWO';
  late ChannelManager manager;
  late ChannelWiring channels;
  late StorageWiring storage;
  late KnowledgeReadAuthority authority;
  late KgAddTool writer;
  late KnowledgeWriteGate writeGate;
  late Session session;
  late SlackChannel slack;
  late GoogleChatWebhookHandler webhook;
  EventBus? _events;
  int _sequence = 200;
  bool failReceipt = false;
  final refusedGoogleReceipts = <(String, String)>[];
  bool failPreview = false;

  Future<void> start({bool permitSender = true, List<McpClientConfig> clients = const []}) async {
    final events = EventBus();
    final governance = GovernanceConfig(adminSenders: [if (permitSender) sender, anotherAdmin]);
    final config = DartclawConfig(
      server: ServerConfig(dataDir: directory.path),
      governance: governance,
      channels: ChannelConfig(
        debounceWindow: Duration.zero,
        channelConfigs: {
          if (slackMode)
            'slack': {
              'enabled': true,
              'mode': 'events',
              if (slackDm) ...{
                'dm_access': 'allowlist',
                'dm_allowlist': [
                  {'id': sender, 'development': true},
                ],
              },
              'group_access': 'allowlist',
              'group_allowlist': [
                {'id': group, 'development': true},
                {
                  'id': filteredGroup,
                  'domains': ['eng'],
                },
              ],
            },
          if (!slackMode)
            'google_chat': {
              'enabled': true,
              'group_access': 'allowlist',
              'require_mention': false,
              'group_allowlist': [
                {'id': group, 'development': true},
                {
                  'id': filteredGroup,
                  'domains': ['eng'],
                },
              ],
            },
        },
      ),
    );
    final wired = await wireTestChannels(
      config,
      preparedBackend: preparedBackend,
      runtimeCwd: directory.path,
      eventBus: events,
      turnManagerGetter: () => harness,
      sourceLinks: SourceLinkSharing(baseUrl: 'https://publication.example', signed: false, key: null),
    );
    channels = wired.channels;
    storage = wired.storage;
    manager = channels.channelManager!;
    _events = events;
    authority = KnowledgeReadAuthority(
      kg: graph,
      mcpClients: clients,
      allowlistRows: channels.allowlistRows,
      readerRowAllowed: channels.readerRowAllowed,
    );
    final audit = GuardAuditLogger(dataDir: directory.path);
    writeGate = KnowledgeWriteGate(isAdmin: governance.isAdmin, auditLogger: audit, refuseFirst: (_) async => null);
    writer = KgAddTool(
      kg: graph,
      authority: authority,
      contextualWriteGuard: writeGate.guardFor('kg_add'),
      auditLogger: audit,
    );
    channels.bindPublicationWriter(writer, transactions);
    if (slackMode) {
      slack = SlackChannel(
        config: resolveChannelConfig<SlackConfig>(config, ChannelType.slack),
        mode: 'events',
        signingSecret: _secret,
        api: SlackWebApiClient(botToken: 'fake-token', delay: (_) async {}, httpClient: MockClient(_slackPost)),
        dmAccess: DmAccessController(mode: DmAccessMode.open),
        mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
        channelManager: manager,
        publicationHandler: channels.handlePublication,
      );
      manager.registerChannel(slack);
      await slack.connect();
    } else {
      const settings = GoogleChatConfig(enabled: true, groupAccess: GroupAccessMode.open, requireMention: false);
      final google = GoogleChatChannel(
        config: settings,
        restClient: GoogleChatRestClient(authClient: MockClient(_googlePost)),
      );
      manager.registerChannel(google);
      webhook = GoogleChatWebhookHandler(
        channel: google,
        channelManager: manager,
        config: settings,
        jwtVerifier: FakeGoogleJwtVerifier(onVerify: (header) async => header == 'Bearer synthetic-publication'),
        publicationHandler: channels.handlePublication,
      );
    }
    session = await sessionFor(thread);
  }

  Future<void> close() async {
    final events = _events;
    if (events == null) return;
    _events = null;
    await manager.dispose();
    await storage.messages.dispose();
    await storage.dispose();
    await events.dispose();
  }

  Future<Session> sessionFor(String thread, {String? recipient}) => storage.sessions.getOrCreateByKey(
    manager.deriveSessionKey(
      ChannelMessage(
        channelType: type,
        senderJid: sender,
        groupJid: slackDm ? null : recipient ?? group,
        text: '',
        metadata: {'spaceName': recipient ?? group, threadIdMetadataKey: thread},
      ),
    ),
    type: SessionType.channel,
  );

  Future<Session> filteredSession() =>
      sessionFor(slackMode ? '30.001' : '$filteredGroup/threads/THREE', recipient: filteredGroup);

  Future<void> exchange(String text, {Session? target}) async {
    final selected = target ?? session;
    final origin = channels.findingsProvenance(selected, sender)!;
    final scope = channels.currentReplayScope(origin);
    expect(scope, isNotNull);
    final requestId = const Uuid().v4();
    final original = await storage.messages.insertMessageWithIdentity(
      messageId: requestId,
      createdAt: DateTime.timestamp(),
      admission: (turnId: 'published-$requestId', submissionId: requestId, revisionId: requestId, intent: 'message'),
      sessionId: selected.id,
      role: 'user',
      content: text,
      metadata: jsonEncode({'senderId': sender, 'senderDisplayName': publicationCallerName}),
    );
    await TurnCompletion.persistSuccess(
      storage.messages,
      sessionId: selected.id,
      requestId: original.id,
      turnId: 'published-${original.id}',
      answer: 'Recorded for the team.',
      channelReplayScope: scope,
    );
  }

  Future<RecordedPublicationPost> summary({String? actor}) =>
      _postAfter(() => message('/session-summary', actor: actor));

  Future<RecordedPublicationPost> preview() async {
    final handoff = await summary();
    return action(handoff, ThreadPublicationAction.review);
  }

  Future<RecordedPublicationPost> action(
    RecordedPublicationPost post,
    ThreadPublicationAction action, {
    String? actor,
    String? clickedPost,
    String? thread,
  }) => _postAfter(() => click(post, action, actor: actor, clickedPost: clickedPost, thread: thread ?? this.thread));

  Future<RecordedPublicationPost> edit(RecordedPublicationPost handoff, Map<String, Object> replacement) {
    final summary = RegExp(r'/session-source ([^ ]+) ').firstMatch(handoff.text)!.group(1);
    return _postAfter(() => message('/publication-preview $summary ${jsonEncode(replacement)}'));
  }

  Future<RecordedPublicationPost> askChat(String text) => _postAfter(() => message(text));

  Future<RecordedPublicationPost> _postAfter(Future<void> Function() event) async {
    final count = posts.length;
    await event();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (posts.length <= count) {
      if (DateTime.now().isAfter(deadline)) {
        fail('No publication post after event. Delivered: ${posts.map((p) => p.text)}');
      }
      await pumpEventQueue();
    }
    await pumpEventQueue();
    return posts[count];
  }

  Future<void> message(String text, {String? actor}) async {
    final id = ++_sequence;
    final user = actor ?? sender;
    if (slackMode) {
      await _signedSlack({
        'type': 'event_callback',
        'event_id': 'event-$id',
        'event': {
          'type': 'message',
          'text': text,
          'user': user,
          'channel': group,
          'ts': '$id.0001',
          'channel_type': slackDm ? 'im' : 'channel',
          'thread_ts': thread,
        },
      });
    } else {
      await _googleEvent({
        'type': 'MESSAGE',
        'user': {'name': user, 'displayName': publicationCallerName},
        'space': _googleSpace,
        'message': {
          'name': '$group/messages/input-$id',
          'text': text,
          'thread': {'name': thread},
        },
      });
    }
  }

  Future<void> click(
    RecordedPublicationPost post,
    ThreadPublicationAction action, {
    String? actor,
    String? clickedPost,
    String? thread,
    bool signed = true,
  }) async {
    final identity = clickedPost ?? post.id;
    final user = actor ?? sender;
    final lookup = post.actions[action.id];
    expect(lookup, isNotNull);
    if (slackMode) {
      await _signedSlack(
        {
          'type': 'block_actions',
          'user': {'id': user, 'name': publicationCallerName},
          'container': {'channel_id': group, 'message_ts': identity},
          'channel': {'id': group},
          'message': {'ts': identity, 'thread_ts': ?thread},
          'actions': [
            {'action_id': action.id, 'value': lookup},
          ],
        },
        interaction: true,
        signed: signed,
      );
    } else {
      await _googleEvent({
        'type': 'CARD_CLICKED',
        'user': {'name': user, 'displayName': publicationCallerName},
        'space': _googleSpace,
        'common': {
          'invokedFunction': action.id,
          'parameters': {'lookup': lookup},
        },
        'message': {
          'name': identity,
          if (thread != null) 'thread': {'name': thread},
        },
      }, signed: signed);
    }
    await pumpEventQueue();
  }

  Map<String, Object> get _googleSpace => {
    'name': group,
    'spaceType': 'SPACE',
    'spaceThreadingState': 'THREADED_MESSAGES',
  };

  Future<void> _signedSlack(Map<String, Object?> event, {bool interaction = false, bool signed = true}) async {
    final json = jsonEncode(event);
    final body = interaction ? 'payload=${Uri.encodeQueryComponent(json)}' : json;
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final sig = Hmac(sha256, utf8.encode(_secret)).convert(utf8.encode('v0:$ts:$body'));
    final response = await slack.eventsHandler!.handle(Uint8List.fromList(utf8.encode(body)), {
      'content-type': interaction ? 'application/x-www-form-urlencoded' : 'application/json',
      'x-slack-request-timestamp': '$ts',
      'x-slack-signature': signed ? 'v0=$sig' : 'v0=invalid',
    });
    expect(response.statusCode, signed ? 200 : 401);
  }

  Future<void> _googleEvent(Map<String, Object?> event, {bool signed = true}) async {
    final response = await webhook.handle(
      Request(
        'POST',
        Uri.parse('http://localhost/integrations/googlechat'),
        headers: {'authorization': signed ? 'Bearer synthetic-publication' : 'Bearer invalid'},
        body: jsonEncode(event),
      ),
    );
    expect(response.statusCode, signed ? 200 : 401);
  }

  Future<http.Response> _slackPost(http.Request request) async {
    final method = request.url.pathSegments.last;
    switch (method) {
      case 'auth.test':
        return http.Response('{"ok":true,"user_id":"UBOT"}', 200);
      case 'users.info':
        return http.Response('{"ok":true,"user":{"real_name":"Blair"}}', 200);
      case 'chat.postMessage':
      case 'chat.postEphemeral':
        final body = request.bodyFields;
        if (failReceipt && method == 'chat.postEphemeral') {
          return http.Response('{"ok":false,"error":"not_in_channel"}', 200);
        }
        final identity = '${++_sequence}.001';
        final blocks = body['blocks'] == null ? const [] : jsonDecode(body['blocks']!) as List;
        final elements = blocks.where((item) => item['type'] == 'actions').expand((item) => item['elements'] as List);
        posts.add(
          RecordedPublicationPost(identity, body['thread_ts']!, body['text']!, {
            for (final item in elements) item['action_id'] as String: item['value'] as String,
          }, viewer: body['user']),
        );
        return http.Response(jsonEncode({'ok': true, 'ts': identity}), 200);
      default:
        fail('Unexpected Slack API method $method');
    }
  }

  Future<http.Response> _googlePost(http.Request request) async {
    final body = jsonDecode(request.body) as Map;
    expect(request.url.queryParameters['messageReplyOption'], 'REPLY_MESSAGE_OR_FAIL');
    final native = body['thread']['name'] as String;
    if (failPreview && body.containsKey('cardsV2')) {
      return http.Response('{}', 403);
    }
    if (failReceipt && body.containsKey('privateMessageViewer')) {
      refusedGoogleReceipts.add((native, body['privateMessageViewer']['name'] as String));
      return http.Response('{}', 403);
    }
    final id = '$group/messages/posted-${++_sequence}';
    final cards = body['cardsV2'] as List?;
    final widgets = cards?.single['card']['sections'].expand((section) => section['widgets'] as List) as Iterable?;
    final controls = widgets?.where((w) => w['buttonList'] != null).expand((w) => w['buttonList']['buttons'] as List);
    posts.add(
      RecordedPublicationPost(
        id,
        native,
        body['text'] as String? ?? (widgets!.first['textParagraph']['text'] as String).replaceAll('<br>', '\n'),
        {
          for (final button in controls ?? const [])
            button['onClick']['action']['function'] as String:
                button['onClick']['action']['parameters'].single['value'] as String,
        },
        viewer: body['privateMessageViewer']?['name'] as String?,
      ),
    );
    return http.Response(
      jsonEncode({
        'name': id,
        'thread': {'name': native},
      }),
      200,
    );
  }
}

final class _MemoryPublicationTransactions implements PublicationGraphStore {
  new(this._graph);

  final TemporalKnowledgeGraphService _graph;
  final _witnesses = <String, int>{};

  @override
  Future<String> publicationBase(String entity, String predicate) async =>
      jsonEncode((await _graph.timeline(entity: entity, predicate: predicate)).map((row) => row.toJson()).toList());

  @override
  Future<int?> publishedFact(String witness) async => _witnesses[witness];

  @override
  Future<int?> publish({
    required String entity,
    required String predicate,
    required String base,
    required String witness,
    required Future<int?> Function() write,
    required Future<bool> Function() stillAllowed,
  }) async {
    if (_witnesses[witness] case final id?) return id;
    if (await publicationBase(entity, predicate) != base || !await stillAllowed()) return null;
    final id = await write();
    if (id != null) _witnesses[witness] = id;
    return id;
  }
}
