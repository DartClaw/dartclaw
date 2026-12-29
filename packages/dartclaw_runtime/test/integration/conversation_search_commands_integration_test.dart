@Tags(['integration'])
library;

import 'dart:io';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show PluginState, SkillIntrospector;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../api/api_test_helpers.dart';
import '_fixtures/conversation_search_fixture.dart';
import '../test_utils.dart';
import '_fixtures/conversation_loop_browser_process.dart' show seedSearchCommandFixture;

void main() {
  const gatewayToken = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);

  test('preserves original and fork targets across archive and rebuild', () async {
    final fixture = await ConversationSearchFixture.create();
    final source = await fixture.sessions.createSession(provider: 'claude');
    final timestamp = DateTime.utc(2026, 12, 14, 12);
    final original = await fixture.messages.insertMessageWithIdentity(
      sessionId: source.id,
      messageId: '00000000-0000-4000-8000-000000000081',
      content: 'Thursday release provenance',
      role: 'user',
      metadata: '{"senderId":"alex","senderDisplayName":"Alex"}',
      createdAt: timestamp,
    );
    await fixture.messages.insertMessage(
      sessionId: source.id,
      role: 'assistant',
      content: 'Thursday remains the release day.',
      metadata: TurnCompletion.encode(original.id, 'release-attempt', TurnStatus.completed, position: 1),
    );
    final client = fixture.client;
    final action = await _action(
      client,
      await _catalog(client, source.id),
      'built-in:fork',
      source.id,
      extra: {'source_message_id': original.id, 'mutation_id': 'search-provenance-fork'},
    );
    final forkId = Uri.parse(action['href'] as String).pathSegments.last;
    final fork = (await fixture.sessions.getSession(forkId))!;
    expect((await fixture.messages.getMessages(fork.id)).first.id, original.id);
    final state = await fixture.sessions.getConversationState(source.id);
    await fixture.sessions.updateInboxMetadata(
      id: source.id,
      expectedConversationRevision: state.revision,
      settledAt: timestamp,
    );
    final settled = await client.expectJsonObject('GET', '/api/conversation-search?q=provenance&lifecycle=settled');
    expect((settled['results'] as List).single, containsPair('session_id', source.id));
    await fixture.sessions.updateInboxMetadata(
      id: source.id,
      expectedConversationRevision: (await fixture.sessions.getConversationState(source.id)).revision,
      clearSettledAt: true,
    );
    expect((await fixture.sessions.getSession(source.id))!.settledAt, isNull);
    await fixture.sessions.updateSessionType(source.id, SessionType.archive);
    await fixture.restart();
    await fixture.rebuild();

    final both = await client.expectJsonObject('GET', '/api/conversation-search?q=provenance');
    expect(both['total'], 2);
    expect((both['results'] as List).map((row) => (row as Map)['session_id']), unorderedEquals([source.id, fork.id]));
    for (final session in [source, fork]) {
      final result = await client.expectJsonObject(
        'GET',
        '/api/conversation-search?q=provenance&scope=current&session_id=${session.id}',
      );
      expect(result['total'], 1);
      expect((result['results'] as List).single, containsPair('message_id', original.id));
      final target = await client.expectJsonObject(
        'GET',
        '/api/conversation-search/target?session_id=${session.id}&message_id=${original.id}',
      );
      expect(target['href'], '/sessions/${session.id}?message=${original.id}#message-${original.id}');
      expect(target['snippet'], original.content);
      expect(target['sender_id'], 'alex');
      expect(target['sender_display_name'], 'Alex');
      expect(target['created_at'], timestamp.toIso8601String());
    }
    final replacement = await fixture.sessions.createSession();
    final isolated = await client.expectJsonObject(
      'GET',
      '/api/conversation-search?q=provenance&scope=current&session_id=${replacement.id}',
    );
    expect(isolated['total'], 0);
  });

  test('retires cleared and deleted originals during index failure', () async {
    final fixture = await ConversationSearchFixture.create();
    for (final clearParent in [true, false]) {
      final parent = await fixture.sessions.createSession();
      final fork = await fixture.sessions.createSession();
      final original = await fixture.messages.insertMessage(
        sessionId: parent.id,
        role: 'user',
        content: 'retirementneedle ${clearParent ? 'parentfirst' : 'forkfirst'}',
      );
      await fixture.messages.insertMessageWithIdentity(
        sessionId: fork.id,
        messageId: original.id,
        content: original.content,
        role: original.role,
        createdAt: original.createdAt,
      );
      await fixture.rebuild();
      final client = fixture.client;
      Future<Map<String, dynamic>> find() =>
          client.expectJsonObject('GET', '/api/conversation-search?q=retirementneedle');
      expect((await find())['total'], 2);
      fixture.retirementUnavailable = true;
      final (retired, retained) = clearParent ? (parent, fork) : (fork, parent);
      if (clearParent) {
        expect((await client.request('POST', '/api/sessions/${retired.id}/reset')).statusCode, 200);
      } else {
        expect((await client.request('POST', '/api/sessions/${retired.id}/archive')).statusCode, 200);
        expect((await client.request('DELETE', '/api/sessions/${retired.id}')).statusCode, 204);
      }
      expect(await fixture.index.count(userId: 'owner'), 2);
      final target = await client.request(
        'GET',
        '/api/conversation-search/target?session_id=${retired.id}&message_id=${original.id}',
      );
      expect(target.statusCode, 404);
      if (clearParent) {
        expect(await fixture.messages.getMessages(retired.id), isEmpty);
      } else {
        expect(await fixture.sessions.getSession(retired.id), isNull);
      }
      final current = await find();
      expect(current['total'], 1);
      expect((current['results'] as List).single, containsPair('session_id', retained.id));
      await fixture.restart();
      expect((await find())['total'], 1);
      expect(
        (await client.request(
          'GET',
          '/api/conversation-search/target?session_id=${retired.id}&message_id=${original.id}',
        )).statusCode,
        404,
      );
      await fixture.rebuild();
      expect(await fixture.index.count(userId: 'owner'), 1);
      expect((await find())['total'], 1);
      fixture.retirementUnavailable = false;
      expect((await client.request('DELETE', '/api/sessions/${retained.id}')).statusCode, 204);
      await fixture.rebuild();
    }
    expect(fixture.turnCallCount, 0);
  });

  test('production runtime wires scoped search, refreshed skills, typed actions, and exact navigation', () async {
    final root = Directory.systemTemp.createTempSync('conversation_search_commands_production_');
    final configFile = File(p.join(root.path, 'dartclaw.yaml'))..writeAsStringSync('# fixture\n');
    final config = DartclawConfig(
      agent: const AgentConfig(provider: 'claude'),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture-key')}),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      gateway: const GatewayConfig(token: gatewayToken),
      projects: ProjectConfig(
        definitions: {'fixture-project': ProjectDefinition(id: 'fixture-project', localPath: root.path)},
      ),
      server: ServerConfig(dataDir: root.path, claudeExecutable: Platform.resolvedExecutable),
    );
    final seeded = await _seedProductionState(config, root);
    final introspector = _MutableSkillIntrospector({'dartclaw-review'});
    final worker = _NativeFakeHarness();
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    final harnessFactory = HarnessFactory()
      ..register('claude', (factoryConfig) => factoryConfig.cwd == '/' ? _NativeFakeHarness() : worker);
    final runtime = await DartclawRuntime.build(
      config,
      dataDir: root.path,
      port: 0,
      harnessFactory: harnessFactory,
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          indices.putIfAbsent(table, InMemoryFullTextIndex.new),
      stderrLine: (_) {},
      exitFn: (code) => throw StateError('unexpected exit $code'),
      resolvedConfigPath: configFile.path,
      messageRedactor: MessageRedactor(),
      resolvedAssets: const ResolvedAssets.embedded(),
      skillIntrospector: introspector,
      providerAuthPreflight: FakeProviderAuthPreflight(),
    );
    addTearDown(() async {
      await runtime.shutdown();
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final unauthenticated = ApiRouteTestClient(runtime.server!.handler);
    expect((await unauthenticated.request('GET', '/api/command-catalog?surface=global')).statusCode, 401);
    final client = ApiRouteTestClient(
      (request) => runtime.server!.handler(
        request.change(headers: {...request.headers, 'authorization': 'Bearer $gatewayToken'}),
      ),
    );

    final agentB = await client.expectJsonObject(
      'GET',
      '/api/conversation-search?q=s07-agent-b-marker&scope=global&lifecycle=all',
    );
    expect(agentB['total'], 1);
    expect(((agentB['results'] as List).single as Map)['session_id'], seeded.agentBSessionId);
    final project = await client.expectJsonObject(
      'GET',
      '/api/conversation-search?q=s07-exact-unloaded-marker&scope=global&lifecycle=active'
          '&project_id=fixture-project',
    );
    expect(project['total'], 3);
    expect(
      (project['results'] as List).map((result) => (result as Map)['session_id']),
      everyElement(seeded.ownerSessionId),
    );
    final beforeMove = await runtime.sessionService.getConversationState(seeded.ownerSessionId);
    await runtime.sessionService.updateConversationState(
      seeded.ownerSessionId,
      beforeMove.stageContext(
        EffectiveConversationContext(
          projectId: null,
          directory: root.path,
          referenceRoot: root.path,
          provider: 'claude',
        ),
      ),
    );
    final formerProject = await client.expectJsonObject(
      'GET',
      '/api/conversation-search?q=s07-exact-unloaded-marker&scope=global&lifecycle=active'
          '&project_id=fixture-project',
    );
    expect(formerProject['total'], 0);
    final general = await client.expectJsonObject(
      'GET',
      '/api/conversation-search?q=s07-exact-unloaded-marker&scope=global&lifecycle=active&project_id=',
    );
    expect(general['total'], 3);
    expect((general['results'] as List).map((result) => (result as Map)['project_id']), everyElement(isNull));
    await runtime.sessionService.updateConversationState(
      seeded.ownerSessionId,
      (await runtime.sessionService.getConversationState(seeded.ownerSessionId)).stageContext(beforeMove.nextContext!),
    );
    final settled = await client.expectJsonObject(
      'GET',
      '/api/conversation-search?q=s07-settled-marker&scope=global&lifecycle=settled',
    );
    expect(settled['total'], 1);
    final archived = await client.expectJsonObject(
      'GET',
      '/api/conversation-search?q=s07-archived-marker&scope=global&lifecycle=archived',
    );
    expect(archived['total'], 1);

    final target = await client.expectJsonObject(
      'GET',
      '/api/conversation-search/target?session_id=${seeded.ownerSessionId}'
          '&message_id=${seeded.exactMessageId}',
    );
    expect(target['href'], contains('message=${seeded.exactMessageId}'));
    final exactPage = await client.request('GET', (target['href'] as String).split('#').first);
    expect(exactPage.statusCode, 200);
    final exactHtml = await exactPage.readAsString();
    expect(exactHtml, contains('s07-exact-unloaded-marker'));
    expect(exactHtml, contains('message-${seeded.exactMessageId}'));

    final ownerCatalog = await _catalog(client, seeded.ownerSessionId);
    expect(
      (ownerCatalog['entries'] as List).map((entry) => (entry as Map)['id']),
      containsAll({
        'built-in:new',
        'built-in:reset',
        'built-in:stop',
        'built-in:status',
        'built-in:fork',
        'built-in:settle',
        'built-in:model',
        'built-in:effort',
        'built-in:help',
        'skill:dartclaw-review',
      }),
    );
    expect(
      await _action(client, ownerCatalog, 'built-in:status', seeded.ownerSessionId),
      containsPair('action', 'status'),
    );
    expect(await _action(client, ownerCatalog, 'built-in:model', seeded.ownerSessionId), {
      'action': 'open_context',
      'field': 'model',
    });
    expect(await _action(client, ownerCatalog, 'built-in:effort', seeded.ownerSessionId), {
      'action': 'open_context',
      'field': 'effort',
    });
    expect(await _action(client, ownerCatalog, 'built-in:help', seeded.ownerSessionId), {'action': 'show_help'});
    expect(await _action(client, ownerCatalog, 'skill:dartclaw-review', seeded.ownerSessionId), {
      'action': 'send_provider',
      'message': "Use the 'dartclaw-review' skill.",
    });

    introspector.available.clear();
    expect(
      await client.expectJsonErrorCode(
        'POST',
        '/api/command-actions',
        json: {
          'command_id': 'skill:dartclaw-review',
          'identity_token': ownerCatalog['identity_token'],
          'session_id': seeded.ownerSessionId,
        },
        status: 409,
      ),
      'STALE_COMMAND_CONTEXT',
    );
    final withoutSkill = await _catalog(client, seeded.ownerSessionId);
    expect(withoutSkill['identity_token'], isNot(ownerCatalog['identity_token']));
    expect(
      (withoutSkill['entries'] as List).where((entry) => (entry as Map)['id'] == 'skill:dartclaw-review'),
      isEmpty,
    );
    expect(introspector.calls, greaterThanOrEqualTo(3));

    final forkCatalog = await _catalog(client, seeded.forkActionSessionId);
    final forkSource = (await runtime.messageService.getMessages(seeded.forkActionSessionId)).first;
    final forked = await _action(
      client,
      forkCatalog,
      'built-in:fork',
      seeded.forkActionSessionId,
      extra: {'source_message_id': forkSource.id, 'mutation_id': 'production-fixture-fork'},
    );
    expect(forked['href'], startsWith('/sessions/'));

    final settleCatalog = await _catalog(client, seeded.settleActionSessionId);
    expect(
      await _action(client, settleCatalog, 'built-in:settle', seeded.settleActionSessionId),
      containsPair('action', 'navigate'),
    );
    expect((await runtime.sessionService.getSession(seeded.settleActionSessionId))!.settledAt, isNotNull);

    final resetCatalog = await _catalog(client, seeded.resetActionSessionId);
    expect(
      await _action(
        client,
        resetCatalog,
        'built-in:reset',
        seeded.resetActionSessionId,
        extra: const {'confirmed': true},
      ),
      containsPair('action', 'navigate'),
    );
    expect(await runtime.sessionService.getSession(seeded.resetActionSessionId), isNotNull);
    expect(await runtime.messageService.getMessages(seeded.resetActionSessionId), isEmpty);

    final sessionlessCatalog = await client.expectJsonObject('GET', '/api/command-catalog?surface=global');
    final created = await client.expectJsonObject(
      'POST',
      '/api/command-actions',
      json: {'command_id': 'built-in:new', 'identity_token': sessionlessCatalog['identity_token']},
      status: 201,
    );
    expect(created['href'], startsWith('/sessions/'));

    final stopSession = await runtime.sessionService.createSession(provider: 'claude');
    final accepted = await client.request(
      'POST',
      '/api/sessions/${stopSession.id}/send',
      body: 'message=hold+this+turn',
      headers: const {'content-type': 'application/x-www-form-urlencoded', 'accept': 'application/json'},
    );
    expect(accepted.statusCode, 202);
    await worker.turnInvoked;
    final stopState = await client.expectJsonObject('GET', '/api/sessions/${stopSession.id}/conversation-state');
    expect((stopState['activity'] as Map)['turn'], containsPair('can_cancel', false));
    final stopCatalog = await _catalog(client, stopSession.id);
    expect(
      await client.expectJsonErrorCode(
        'POST',
        '/api/command-actions',
        json: {
          'command_id': 'built-in:stop',
          'identity_token': stopCatalog['identity_token'],
          'session_id': stopSession.id,
        },
        status: 409,
      ),
      'STOP_UNAVAILABLE',
    );
    expect(worker.cancelCalled, isFalse);
    worker.completeSuccess();

    await runtime.sessionService.deleteSession(seeded.agentBSessionId);
    expect(
      (await client.request(
        'GET',
        '/api/conversation-search/target?session_id=${seeded.agentBSessionId}&message_id=missing',
      )).statusCode,
      404,
    );

    const unknown = '/unowned  exact bytes';
    final send = await client.request(
      'POST',
      '/api/sessions/${seeded.ownerSessionId}/send',
      body: 'message=%2Funowned++exact+bytes',
      headers: const {'content-type': 'application/x-www-form-urlencoded', 'accept': 'application/json'},
    );
    expect(send.statusCode, 202, reason: await send.readAsString());
    expect((await runtime.messageService.getMessages(seeded.ownerSessionId)).last.content, unknown);
    await worker.turnInvoked;
    worker.completeSuccess();
  });
}

Future<
  ({
    String ownerSessionId,
    String agentBSessionId,
    String settledSessionId,
    String archivedSessionId,
    String exactMessageId,
    String forkActionSessionId,
    String settleActionSessionId,
    String resetActionSessionId,
  })
>
_seedProductionState(DartclawConfig config, Directory root) async {
  final sessions = SessionService(baseDir: config.sessionsDir);
  final messages = MessageService(baseDir: config.sessionsDir);
  final agentA = await sessions.createSession(
    provider: 'claude',
    workspace: AgentWorkspace.pinned(agentId: 'fixture-agent', directory: p.join(root.path, 'agent-a')),
  );
  final search = await seedSearchCommandFixture(
    sessions,
    messages,
    agentA,
    root.path,
    agentBWorkspace: AgentWorkspace.pinned(agentId: 'fixture-agent-b', directory: p.join(root.path, 'agent-b')),
    searchOwnerWorkspace: AgentWorkspace.pinned(
      agentId: 'fixture-search-owner',
      directory: p.join(root.path, 'search-owner'),
    ),
  );
  final ownerState = await sessions.getConversationState(search.ownerSessionId);
  await sessions.updateConversationState(
    search.ownerSessionId,
    ownerState.stageContext(
      EffectiveConversationContext(
        projectId: 'fixture-project',
        directory: root.resolveSymbolicLinksSync(),
        referenceRoot: root.resolveSymbolicLinksSync(),
        provider: 'claude',
      ),
    ),
  );
  final settleAction = await sessions.createSession(provider: 'claude');
  final settleMessage = await messages.insertMessage(
    sessionId: settleAction.id,
    role: 'assistant',
    content: 'settle action fixture',
  );
  final settleState = (await sessions.getConversationState(settleAction.id)).put(
    ConversationSubmissionClaim(
      submissionId: 'settle-fixture',
      revisionId: 'settle-fixture-r1',
      messageId: settleMessage.id,
      attemptId: 'settle-attempt',
      payloadDigest: 'fixture',
      message: 'settle action fixture',
      commitState: SubmissionCommitState.committed,
      workState: ConversationWorkState.completed,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    ),
  );
  await sessions.updateConversationState(settleAction.id, settleState);
  await sessions.updateInboxMetadata(
    id: settleAction.id,
    expectedConversationRevision: settleState.revision,
    readMessageCursor: settleMessage.cursor,
    attentionReadEventId: 'submission:settle-fixture',
  );
  final forkAction = await sessions.createSession(provider: 'claude');
  final forkRequest = await messages.insertMessage(
    sessionId: forkAction.id,
    role: 'user',
    content: 'fork action fixture',
  );
  await messages.insertMessage(
    sessionId: forkAction.id,
    role: 'assistant',
    content: 'Ready to fork.',
    metadata: TurnCompletion.encode(forkRequest.id, 'fixture-fork-attempt', TurnStatus.completed, position: 1),
  );
  final resetAction = await sessions.createSession(provider: 'claude');
  await messages.insertMessage(sessionId: resetAction.id, role: 'assistant', content: 'reset action fixture');
  await messages.dispose();

  final skill = File(p.join(root.path, 'search-owner', '.claude', 'skills', 'dartclaw-review', 'SKILL.md'));
  skill.parent.createSync(recursive: true);
  skill.writeAsStringSync('---\ndescription: Review the current change\n---\n');
  return (
    ownerSessionId: search.ownerSessionId,
    agentBSessionId: search.agentBSessionId,
    settledSessionId: search.settledSessionId,
    archivedSessionId: search.archivedSessionId,
    exactMessageId: search.exactMessageId,
    forkActionSessionId: forkAction.id,
    settleActionSessionId: settleAction.id,
    resetActionSessionId: resetAction.id,
  );
}

Future<Map<String, dynamic>> _catalog(ApiRouteTestClient client, String sessionId) =>
    client.expectJsonObject('GET', '/api/command-catalog?surface=global&session_id=$sessionId');

Future<Map<String, dynamic>> _action(
  ApiRouteTestClient client,
  Map<String, dynamic> catalog,
  String commandId,
  String sessionId, {
  Map<String, dynamic> extra = const {},
}) async {
  final response = await client.request(
    'POST',
    '/api/command-actions',
    json: {'command_id': commandId, 'identity_token': catalog['identity_token'], 'session_id': sessionId, ...extra},
  );
  final body = await response.readAsString();
  expect(response.statusCode, 200, reason: body);
  return jsonDecode(body) as Map<String, dynamic>;
}

final class _MutableSkillIntrospector implements SkillIntrospector {
  new(Set<String> available) : available = {...available};

  final Set<String> available;
  int calls = 0;

  @override
  Future<Set<String>> listAvailable({
    required String provider,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) async {
    calls++;
    return {...available};
  }

  @override
  Future<PluginState> pluginState({
    required String provider,
    required String pluginId,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) async => const PluginState.notInstalled();
}

final class _NativeFakeHarness extends FakeAgentHarness
    implements EffectiveContextCapabilityProvider, NativeSkillCapabilityProvider {
  @override
  EffectiveContextCapabilities get effectiveContextCapabilities =>
      const EffectiveContextCapabilities(model: true, effort: true);

  @override
  bool get supportsNativeSkillInvocation => true;
}
