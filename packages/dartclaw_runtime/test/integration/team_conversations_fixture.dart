import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../conversation/provider_continuity_fixture.dart';
import '../mcp/mcp_test_support.dart';

const team = 'C0TEAM';
const filtered = 'C0READ';
const hidden = 'C0HIDE';
const patGroup = 'C0PAT';
const alexOne = 'U0ALEXONE';
const alexTwo = 'U0ALEXTWO';
const pat = 'U0PAT';
const firstThread = '100.0001';
const secondThread = '200.0001';
const patThread = '300.0001';
const _token = 'team-qualification-gateway';
const _slackSecret = 'team-qualification-slack';

typedef SlackPost = ({String method, String recipient, String? thread, String text, String ts, List<dynamic> blocks});

final class TeamServe {
  new(this.directory);

  final Directory directory;
  late ContinuityClaudeWire claude;
  late ContinuityCodexWire codex;
  late DartclawRuntime runtime;
  late ChannelWiring channels;
  late PostgresBackend db;
  Future<void> Function(SlackPost post)? beforeDelivery;
  bool Function(SlackPost post)? refuseDelivery;
  WorkflowChatNotificationsConfig? chatNotifications;
  late DatabaseWorkflowRunRepository runs;
  late TemporalKnowledgeGraphService graph;
  final posts = <SlackPost>[];
  List<int> Function(String filename)? slackDownload;
  final changeForms = <Map<String, dynamic>>[];
  int nativeId = 400;
  TestPostgresInstallation? _installed;
  bool _open = false;

  /// Serves a fresh installation, which every [restart] without a backend reopens.
  static Future<TeamServe> start({bool? dreaming = true}) async {
    final installed = await TestPostgresInstallation.create(addTearDown);
    await (await installed.open(initialize: true)).close();
    final fixture = TeamServe(installed.root).._installed = installed;
    addTearDown(fixture.close);
    await fixture.restart(dreaming: dreaming);
    return fixture;
  }

  Future<void> close() async {
    if (!_open) return;
    _open = false;
    await runtime.shutdown();
  }

  Future<void> restart({
    bool authorizeTeam = true,
    Duration debounce = Duration.zero,
    String? workspaceRoot,
    bool? dreaming = true,
    bool permitPat = true,
    bool operatorApprovals = false,
    PostgresBackend? backend,
    DartclawConfig? installation,
  }) async {
    await close();
    claude = ContinuityClaudeWire(directory);
    codex = ContinuityCodexWire(directory);
    final configFile = File(p.join(directory.path, 'dartclaw.yaml'));
    if (!configFile.existsSync()) await configFile.writeAsString('# Joined conversation qualification\n');
    db = backend ?? await _installed!.open();
    graph = TemporalKnowledgeGraphService(db);
    runs = DatabaseWorkflowRunRepository(db);
    final baseConfig = DartclawConfig(
      agent: const AgentConfig(
        history: HistoryConfig(maxTotalChars: 5000),
        provider: 'claude',
        definitions: [AgentDefinition(id: 'pat', description: 'Pat', prompt: '', provider: 'codex')],
      ),
      credentials: const CredentialsConfig(
        entries: {
          'anthropic': CredentialEntry(apiKey: 'fixture-claude'),
          'openai': CredentialEntry(apiKey: 'fixture-codex'),
          'bot': CredentialEntry(apiKey: 'fixture-slack-bot'),
          'slack-signing': CredentialEntry(apiKey: _slackSecret),
        },
      ),
      providers: ProvidersConfig(
        entries: {
          'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 4),
          'codex': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 2),
        },
      ),
      channels: ChannelConfig(
        debounceWindow: debounce,
        channelConfigs: {
          'google_chat': {
            'enabled': true,
            'group_access': 'allowlist',
            'require_mention': false,
            'group_allowlist': [
              {'id': 'spaces/LEGACY', 'development': true},
            ],
          },
          'slack': {
            'enabled': true,
            'mode': 'events',
            'bot_token_credential': 'bot',
            'signing_secret_credential': 'slack-signing',
            'webhook_path': '/integrations/slack',
            'group_access': 'allowlist',
            'require_mention': false,
            'group_allowlist': [
              {'id': team, 'development': authorizeTeam},
              {
                'id': filtered,
                'domains': ['eng'],
              },
              {
                'id': hidden,
                'domains': ['sales'],
              },
              if (permitPat) const {'id': patGroup, 'agent': 'pat', 'development': true},
            ],
            'dm_access': 'allowlist',
            'dm_allowlist': [
              {'id': pat, 'development': true},
            ],
          },
        },
      ),
      workflow: WorkflowConfig(chatNotifications: chatNotifications),
      governance: const GovernanceConfig(adminSenders: [alexOne, alexTwo, pat]),
      gateway: GatewayConfig(
        token: _token,
        mcpClients: [
          for (final name in ['eng', 'sales'])
            McpClientConfig(
              name: name,
              tokenReference: name,
              token: 'reader-$name',
              domains: DomainLabels.parse([name], field: 'domains'),
            ),
        ],
      ),
      server: ServerConfig(dataDir: workspaceRoot ?? directory.path, baseUrl: 'http://localhost'),
      security: const SecurityConfig(contentGuardEnabled: false),
    );
    final config =
        installation ??
        (dreaming == null ? baseConfig : baseConfig.copyWith(memory: MemoryConfig(dreamingEnabled: dreaming)));
    final definitions = Directory(customWorkflowsDir(directory.path));
    await definitions.create(recursive: true);
    await File(p.join(definitions.path, 'decision-check.yaml')).writeAsString(_workflow);
    try {
      runtime = await http.runWithClient(
        () => DartclawRuntime.build(
          config,
          dataDir: directory.path,
          runtimeCwd: directory.path,
          port: 0,
          harnessFactory: HarnessFactory()
            ..register(
              'claude',
              (config) => claude.harness(
                allowedTools: config.declaredCanonicalTools,
                environment: config.environment,
                guards: config.guardChain,
                operatorApprovals: operatorApprovals,
              ),
            )
            ..register('codex', (_) => codex.harness()),
          taskBackendFactory: installation == null ? (_) async => db : null,
          stderrLine: (_) {},
          exitFn: (code) => fail('Unexpected serve exit($code)'),
          resolvedConfigPath: configFile.path,
          messageRedactor: MessageRedactor(),
          resolvedAssets: const ResolvedAssets.embedded(),
          postMcpStartupHook: (wiring) async => channels = wiring,
          providerAuthPreflight: FakeProviderAuthPreflight(),
        ),
        () => MockClient(_slackApi),
      );
      _open = true;
      await runtime.channelManager?.connectAll();
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  Future<http.Response> _slackApi(http.Request request) async {
    expect(request.url.host, 'slack.com');
    final method = request.url.pathSegments.last;
    if (request.method == 'GET' && request.url.path.startsWith('/synthetic-files/')) {
      return http.Response.bytes(slackDownload!(method), 200);
    }
    if (method == 'auth.test') return http.Response('{"ok":true,"user_id":"UBOT","team_id":"T0TEAM"}', 200);
    if (method == 'users.info') {
      return http.Response(
        jsonEncode({
          'ok': true,
          'user': {'real_name': request.bodyFields['user'] == pat ? 'Pat' : 'Alex'},
        }),
        200,
      );
    }
    if (method == 'conversations.open') return http.Response('{"ok":true,"channel":{"id":"D0PAT"}}', 200);
    if (method == 'views.open') {
      changeForms.add(jsonDecode(request.bodyFields['view']!) as Map<String, dynamic>);
      return http.Response('{"ok":true,"view":{"id":"fixture-modal"}}', 200);
    }
    expect(method, isIn(['chat.postMessage', 'chat.postEphemeral', 'chat.update']));
    final fields = request.bodyFields;
    final ts = fields['ts'] ?? '${++nativeId}.0001';
    final post = (
      method: method,
      recipient: fields['channel']!,
      thread: fields['thread_ts'],
      text: fields['text']!,
      ts: ts,
      blocks: jsonDecode(fields['blocks'] ?? '[]') as List,
    );
    await beforeDelivery?.call(post);
    if (refuseDelivery?.call(post) ?? false) return http.Response('{"ok":false,"error":"not_in_channel"}', 200);
    posts.add(post);
    return http.Response(jsonEncode({'ok': true, 'ts': ts, 'message_ts': ts, 'channel': fields['channel']}), 200);
  }

  Future<String> message(
    String text, {
    String sender = alexOne,
    String recipient = team,
    String? thread = firstThread,
    List<Map<String, Object>> files = const [],
  }) async {
    final id = '${++nativeId}.0001';
    await _slack({
      'type': 'event_callback',
      'event_id': 'event-$id',
      'event': {
        'type': 'message',
        'text': text,
        'user': sender,
        'channel': recipient,
        'ts': id,
        'channel_type': thread == null ? 'im' : 'channel',
        'thread_ts': ?thread,
        if (files.isNotEmpty) 'files': files,
      },
    });
    return id;
  }

  Future<void> click(SlackPost post, String action, {String actor = alexOne, String? thread, String? postId}) async {
    final elements = post.blocks
        .where((block) => block['type'] == 'actions')
        .expand((block) => block['elements'] as List);
    final control = elements.singleWhere((button) => button['action_id'] == action);
    final ts = postId ?? post.ts;
    await _slack({
      'type': 'block_actions',
      'trigger_id': 'fixture-click',
      'user': {'id': actor, 'name': 'Alex'},
      'container': {'channel_id': post.recipient, 'message_ts': ts},
      'channel': {'id': post.recipient},
      'message': {'ts': ts, 'thread_ts': thread ?? post.thread},
      'actions': [control],
    }, interaction: true);
  }

  Future<void> submitChanges(Map<String, dynamic> modal, String feedback) => _slack({
    'type': 'view_submission',
    'user': {'id': alexOne, 'name': 'Alex'},
    'view': {
      'callback_id': modal['callback_id'],
      'private_metadata': modal['private_metadata'],
      'state': {
        'values': {
          'run_request_changes_feedback': {
            'feedback': {'value': feedback},
          },
        },
      },
    },
  }, interaction: true);

  Future<void> _slack(Map<String, Object?> event, {bool interaction = false}) async {
    final response = await slackDelivery(event, interaction: interaction);
    expect(response.statusCode, 200, reason: await response.readAsString());
  }

  Future<Response> slackDelivery(Map<String, Object?> event, {bool interaction = false, bool valid = true}) async {
    final json = jsonEncode(event);
    final body = interaction ? 'payload=${Uri.encodeQueryComponent(json)}' : json;
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final signature = Hmac(sha256, utf8.encode(_slackSecret)).convert(utf8.encode('v0:$ts:$body'));
    return runtime.server!.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/integrations/slack'),
        headers: {
          'content-type': interaction ? 'application/x-www-form-urlencoded' : 'application/json',
          'x-slack-request-timestamp': '$ts',
          'x-slack-signature': valid ? 'v0=$signature' : 'v0=invalid',
        },
        body: body,
      ),
    );
  }

  Future<Response> call(String method, String path, {Object? body, String token = _token}) async =>
      runtime.server!.handler(
        Request(
          method,
          Uri.parse('http://localhost$path'),
          headers: {'Authorization': 'Bearer $token', if (body != null) 'Content-Type': 'application/json'},
          body: body == null ? null : jsonEncode(body),
        ),
      );

  Future<Map<String, dynamic>> rpc(String name, Map<String, Object?> arguments, {String token = _token}) async {
    final response = await call(
      'POST',
      '/mcp',
      token: token,
      body: {
        'jsonrpc': '2.0',
        'id': 42,
        'method': 'tools/call',
        'params': {'name': name, 'arguments': arguments},
      },
    );
    expect(response.statusCode, 200);
    return toolResult(jsonDecode(await response.readAsString()) as Map<String, dynamic>);
  }

  McpProtocolHandler callerFor(HarnessTurnContext context) =>
      runtime.server!.mcpHandler.forCaller(harnessRunning(() => context.provenance, sessionId: context.sessionId));

  Future<String> newSoloSession() async {
    final response = await call('POST', '/api/sessions');
    expect(response.statusCode, 201);
    final id = (jsonDecode(await response.readAsString()) as Map)['id'] as String;
    await runtime.sessionService.updateTitle(id, 'Solo qualification');
    return id;
  }

  Future<({String text, List<Map<String, dynamic>> blocks})> webExchange(
    String id,
    String input,
    String text, {
    List<Object?> attachments = const [],
  }) async {
    final response = await call(
      'POST',
      '/api/sessions/$id/send',
      body: {'message': input, if (attachments.isNotEmpty) 'attachments': jsonEncode(attachments)},
    );
    expect(response.statusCode, 200);
    final frame = await claude.replyNext(text);
    expect(frame.text, contains(input));
    await awaitTeamState(
      () async =>
          (await runtime.messageService.getMessages(id)).where((message) => message.content == text).firstOrNull,
      'web reply for $id',
    );
    return frame;
  }

  Future<McpProtocolHandler> caller(Session source, String sender) async {
    final turn = channels.findingsProvenance(source, sender);
    expect(turn, isNotNull);
    return runtime.server!.mcpHandler.forCaller(harnessRunning(() => turn, sessionId: source.id));
  }

  Future<Session> session(String thread, {String recipient = team}) => awaitTeamState(
    () async => (await runtime.sessionService.listSessions(type: SessionType.channel)).where((session) {
      final route = SessionKey.parse(session.channelKey!).channelRoute;
      return route?.threadId == thread && route?.recipientId == recipient;
    }).firstOrNull,
    'session for $recipient/$thread',
  );

  Future<SlackPost> postMatching(int since, bool Function(SlackPost) matches) =>
      awaitTeamState(() async => posts.skip(since).where(matches).firstOrNull, 'recorded Slack reply after $since');

  Future<({String text, SlackPost post})> reply(String answer, {bool compact = false}) async {
    final since = posts.length;
    final frame = await claude.replyNext(answer, compact: compact, inputTokens: 10, outputTokens: 5);
    final post = await postMatching(since, (post) => post.text.contains(answer));
    return (text: frame.text, post: post);
  }
}

extension WebAttachments on TeamServe {
  // The fake provider can reply before the outcome observer commits and starts the title claim.
  Future<ConversationState> settled(String sid) => awaitTeamState(() async {
    final state = await runtime.sessionService.getConversationState(sid);
    if (state.submissions.single.workState != ConversationWorkState.completed) return null;
    await runtime.sessionService.getSession(sid);
    return state;
  }, 'settled web request');

  Future<Response> upload(
    String sid,
    List<int> bytes, {
    String filename = 'items.txt',
    String mediaType = 'text/plain',
  }) => call(
    'POST',
    '/api/sessions/$sid/attachments',
    body: {'filename': filename, 'mediaType': mediaType, 'size': bytes.length, 'contentBase64': base64Encode(bytes)},
  );

  Future<Response> submit(String sid, String body, List<Map<String, dynamic>> attachments) =>
      call('POST', '/api/sessions/$sid/send', body: {'message': body, 'attachments': jsonEncode(attachments)});
}

Future<T> awaitTeamState<T>(Future<T?> Function() get, String name) async {
  final deadline = DateTime.now().add(const Duration(seconds: 8));
  while (DateTime.now().isBefore(deadline)) {
    if (await get() case final value?) return value;
    await Future<void>.delayed(const Duration(milliseconds: 8));
  }
  fail('Timed out waiting for $name');
}

const _workflow = '''
name: decision-check
description: Review the proposed launch and its dependency.
steps:
  - id: draft
    name: Draft launch check
    type: agent
    provider: claude
    prompt: Draft the decision check.
    allowedTools: [file_read]
  - id: gate
    name: Confirm launch check
    type: approval
    prompt: Is this launch check ready?
    revise: draft
    maxRevisions: 1
  - id: finish
    name: Record check
    type: agent
    provider: claude
    prompt: Record the decision check.
    allowedTools: [file_write]
''';
