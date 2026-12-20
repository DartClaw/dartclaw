import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/auth/source_link_token.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/execution_policy_resolver.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/knowledge/source_link_sharing.dart';
import 'package:dartclaw_runtime/src/mcp/context_research_tool.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_caller_origin.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/runtime/channel_agent_binding.dart';
import 'package:dartclaw_runtime/src/task/channel_work_authority.dart';
import 'package:dartclaw_runtime/src/task/workflow_run_notification_subscriber.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_slack/testing.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun;
import 'package:test/test.dart';

import '../runtime/channel_wiring_test_support.dart';

const _baseUrl = 'https://dartclaw.example';
const _key = 'fixture-link-gateway';
const _group = 'C0ENG';
const _row = AllowlistRowRef(ChannelType.slack, AllowlistKind.group, _group);
const _external = 'https://evidence.example/changes/32';

Future<void> _until(bool Function() condition) async {
  final limit = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(limit)) fail('Timed out waiting for the recorded channel boundary');
    await pumpEventQueue();
  }
}

void main() {
  test('disabling group access revokes the loaded source-link Reader', () async {
    final root = await Directory.systemTemp.createTemp('research-reader-disabled-');
    final events = EventBus();
    addTearDown(() async {
      await events.dispose();
      await root.delete(recursive: true);
    });
    final wiring = await wireTestChannels(
      DartclawConfig(
        server: ServerConfig(dataDir: root.path),
        channels: const ChannelConfig(
          channelConfigs: {
            'slack': {
              'enabled': true,
              'mode': 'events',
              'group_access': 'disabled',
              'group_allowlist': [
                {
                  'id': _group,
                  'domains': ['eng'],
                },
              ],
            },
          },
        ),
      ),
      runtimeCwd: root.path,
      eventBus: events,
    );
    final manager = wiring.channels.channelManager!;
    addTearDown(() async {
      await manager.dispose();
      await wiring.storage.messages.dispose();
      await wiring.storage.dispose();
    });
    manager.registerChannel(FakeChannel(type: ChannelType.slack, ownsAllJids: true));
    final wikiDir = Directory('${root.path}/wiki')..createSync();
    File('${wikiDir.path}/release.md').writeAsStringSync('---\ndomains: [eng]\n---\n# Release\nRelease evidence');
    final authority = KnowledgeReadAuthority(
      kg: InMemoryTemporalKnowledgeGraphService(),
      mcpClients: const [],
      wiki: WikiSearchSource(workspaceDir: root.path),
      allowlistRows: wiring.channels.allowlistRows,
      readerRowAllowed: wiring.channels.readerRowAllowed,
    );
    expect(wiring.channels.allowlistRows?.rowFor(_row), isNotNull);
    expect(await authority.openSourceLink((layer: 'wiki', locator: 'wiki/release.md', reader: _row.id)), isNull);
  });

  test('malformed URL text cannot interrupt source-link filtering', () {
    final sharing = SourceLinkSharing(baseUrl: _baseUrl, signed: true, key: _key);
    const external = 'https://evidence.example/notes/%FF';
    const unavailable = '$_baseUrl$sourceLinkPath?q=%FF';
    expect(sharing.filter('Read $external and $unavailable.', _row), 'Read $external and [source-unavailable].');
  });

  test('applies source link and route checks before delivery', () async {
    final root = await Directory.systemTemp.createTemp('research-delivery-');
    addTearDown(() => root.delete(recursive: true));
    final events = EventBus();
    addTearDown(events.dispose);
    final sourceLinks = SourceLinkSharing(baseUrl: _baseUrl, signed: true, key: _key);
    late final TurnManager turns;
    const agent = AgentDefinition(
      id: 'release-reader',
      description: 'Release Reader',
      prompt: 'Answer about releases.',
      provider: 'codex',
      execution: ExecutionMode.container,
      securityProfile: 'restricted',
    );
    final config = DartclawConfig(
      server: ServerConfig(dataDir: root.path),
      agent: const AgentConfig(definitions: [agent]),
      container: const ContainerConfig(enabled: true),
      channels: const ChannelConfig(
        debounceWindow: Duration.zero,
        channelConfigs: {
          'slack': {
            'enabled': true,
            'mode': 'events',
            'group_access': 'allowlist',
            'group_allowlist': [
              {
                'id': _group,
                'agent': 'release-reader',
                'domains': ['eng'],
              },
            ],
          },
        },
      ),
    );
    final policyResolver = ExecutionPolicyResolver(config: config, availableContainerProfiles: const {'restricted'});
    final wiring = await wireTestChannels(
      config,
      runtimeCwd: root.path,
      eventBus: events,
      turnManagerGetter: () => turns,
      sourceLinks: sourceLinks,
      buildAgentBinder: () => ChannelAgentBinder(
        agents: {agent.id: agent},
        policyResolver: policyResolver,
        defaultProviderId: 'claude',
        behavior: BehaviorFileService(workspaceDir: root.path),
      ),
    );
    final manager = wiring.channels.channelManager!;
    addTearDown(() async {
      await manager.dispose();
      await wiring.storage.messages.dispose();
      await wiring.storage.dispose();
    });
    final api = FakeSlackWebApi();
    final slack = SlackChannel(
      config: const SlackConfig(enabled: true),
      api: api,
      dmAccess: DmAccessController(mode: DmAccessMode.open),
      mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
      channelManager: manager,
    );
    final redirect = FakeChannel(type: ChannelType.whatsapp, ownsAllJids: true);
    manager
      ..registerChannel(slack)
      ..registerChannel(redirect);
    final provider = FakeAgentHarness();
    final secondProvider = FakeAgentHarness();
    final coordinator = channelTurnCoordinator(
      storage: wiring.storage,
      channels: wiring.channels,
      workspaceDir: root.path,
      primary: FakeAgentHarness(),
      agent: provider,
      additionalAgents: [secondProvider],
      agentProvider: 'codex',
      agentPolicy: const ExecutionPolicy.container('restricted'),
    );
    turns = TurnManager.fromCoordinator(
      coordinator: coordinator,
      sessions: wiring.storage.sessions,
      turnLimits: const TurnLimitsConfig.defaults(),
      policyResolver: policyResolver,
    );
    addTearDown(coordinator.dispose);
    addTearDown(() {
      provider.completeSuccess();
      secondProvider.completeSuccess();
    });

    final wikiDir = Directory('${root.path}/wiki')..createSync();
    final eng = DomainLabels.parse(['eng'], field: 'domains');
    final source = File('${wikiDir.path}/release.md')
      ..writeAsStringSync('---\ndomains: [eng]\n---\n# Release\nRelease evidence');
    File('${wikiDir.path}/sales.md').writeAsStringSync('---\ndomains: [sales]\n---\n# Release\nSales plan');
    final graph = InMemoryTemporalKnowledgeGraphService();
    final id = await graph.addFact(
      entity: 'release',
      predicate: 'day',
      value: 'Monday',
      validFrom: '2026-01-01',
      source: 'fixture',
      domains: eng,
    );
    final salesId = await graph.addFact(
      entity: 'release',
      predicate: 'sales',
      value: 'Monday',
      validFrom: '2026-01-01',
      source: 'fixture',
      domains: DomainLabels.parse(['sales'], field: 'domains'),
    );
    final authority = KnowledgeReadAuthority(
      kg: graph,
      mcpClients: const [],
      wiki: WikiSearchSource(workspaceDir: root.path),
      allowlistRows: wiring.channels.allowlistRows,
      readerRowAllowed: wiring.channels.readerRowAllowed,
    );
    final research = ContextResearchTool(
      authority: authority,
      synthesisToolless: true,
      scopeResolver: (_) async => const ContextResearchScope.sharedOnly(),
      sourceLinker: sourceLinkerFor(baseUrl: _baseUrl, signed: true, key: _key),
      synthesizer: ContextResearchSynthesizer.fromText(
        (input) async => jsonEncode({
          'statements': [
            for (final candidate in input.candidates)
              {
                'text': candidate.text,
                'sourceRefs': [
                  {
                    'layer': candidate.sourceRef.layer.wireName,
                    'role': candidate.sourceRef.role,
                    'locator': candidate.sourceRef.locator,
                  },
                ],
              },
          ],
        }),
      ),
    );
    ChannelMessage inbound(String thread) => ChannelMessage(
      id: '$_group:$thread',
      channelType: ChannelType.slack,
      senderJid: 'U0ANA',
      groupJid: _group,
      text: 'Show the release evidence',
      metadata: {'spaceName': _group, threadIdMetadataKey: thread},
    );
    TurnProvenance provenance(ChannelMessage message) => TurnProvenance.channel(
      channelType: message.channelType,
      recipientId: _group,
      senderId: message.senderJid,
      threadId: '$_group:${message.threadId}',
      admittingRow: _row,
      sessionKey: manager.deriveSessionKey(message),
    );
    Future<Map<String, String>> links(McpCallerContext caller) async {
      final result = await research.callWithContext({'query': 'release'}, caller) as ToolResultText;
      final wire = ((jsonDecode(result.content) as Map)['packet'] as Map)['sourceList'] as List;
      return {
        for (final reference in wire.cast<Map<String, dynamic>>())
          reference['locator'] as String: reference['url'] as String,
      };
    }

    final first = inbound('100.1');
    final origin = mcpCallerOrigin(provenance(first));
    final owner = await links(const McpCallerContext(authorityId: 'owner', sourceEvent: 'test', deployment: true));
    final recipient = await links(
      McpCallerContext(authorityId: 'agent:main', sourceEvent: 'test', turn: provenance(first)),
    );
    final ownerWiki = owner['wiki/sales.md']!;
    final ownerFact = owner['$salesId']!;
    expect(recipient.keys, unorderedEquals(['$id', 'wiki/release.md']));
    final permitted = recipient['$id']!;
    final permittedTarget = validateSourceLinkToken(Uri.parse(permitted).queryParameters['t']!, key: _key)!;
    expect(
      await authority.openSourceLink(permittedTarget),
      isA<FactSourceLinkRecord>().having((record) => record.fact.id, 'id', id),
    );

    // The packet has already returned. Removing the wiki cannot cancel authorized delivery.
    await source.delete();
    final stale = recipient['wiki/release.md']!;
    final removed = validateSourceLinkToken(Uri.parse(stale).queryParameters['t']!, key: _key)!;
    expect(await authority.openSourceLink(removed), isNull);
    manager.handleInboundMessage(first);
    await _until(() => provider.turnCallCount == 1);
    final reply = 'Sources $ownerWiki $permitted. $stale $_external';
    final midpoint = ownerWiki.length ~/ 2;
    provider.emit(DeltaEvent('Sources ${ownerWiki.substring(0, midpoint)}'));
    await _until(() => api.startedStreams.isNotEmpty);
    expect(api.startedStreams.single.markdownText, 'Sources ');
    provider.emit(DeltaEvent('${ownerWiki.substring(midpoint)} $permitted. $stale $_external '));
    provider.completeSuccess(TurnResult(finalText: reply));
    await _until(() => api.stops.isNotEmpty);
    expect((api.startedStreams.single.channel, api.startedStreams.single.threadTs), (_group, first.threadId));
    final stream = [
      api.startedStreams.single.markdownText,
      ...api.appends.map((append) => append.markdownText),
      ...api.stops.map((stop) => stop.markdownText),
    ].join();
    expect(stream, allOf(contains('$permitted.'), contains(stale), contains(_external), isNot(contains(ownerWiki))));

    final auth = ChannelWorkAuthority(wiring.channels.currentRowFor);
    expect(auth.isCurrent(origin), isTrue);
    final now = DateTime.utc(2026, 12, 15);
    final run = WorkflowRun(
      id: 'notice',
      definitionName: 'Release proof',
      status: WorkflowRunStatus.failed,
      startedAt: now,
      updatedAt: now,
      origin: origin,
    );
    Completer<WorkflowRun?>? paused;
    final waiting = Completer<void>();
    final subscriber = WorkflowRunNotificationSubscriber(
      lookupRun: (_) async {
        if (paused == null) return run;
        waiting.complete();
        return paused.future;
      },
      channelManager: manager,
      authority: auth,
      sourceLinks: sourceLinks,
      configured: const WorkflowChatNotificationsConfig(channel: ChannelType.whatsapp, recipient: '+46700000001'),
    )..subscribe(events);
    addTearDown(subscriber.dispose);

    void post(String detail) => events.fire(
      WorkflowRunStatusChangedEvent(
        runId: run.id,
        definitionName: run.definitionName,
        oldStatus: WorkflowRunStatus.running,
        newStatus: run.status,
        errorMessage: detail,
        timestamp: now,
      ),
    );
    post('Sources $ownerFact $permitted $_external');
    await pumpEventQueue();
    await subscriber.settled();
    final actualPost = api.posts.single;
    expect((actualPost.channel, actualPost.threadTs), (_group, first.threadId));
    expect(actualPost.text, allOf(contains(permitted), contains(_external), isNot(contains(ownerFact))));
    expect(jsonEncode(actualPost.blocks), allOf(contains(permitted), contains(_external), isNot(contains(ownerFact))));

    final second = inbound('100.2');
    manager.handleInboundMessage(second);
    await _until(() => secondProvider.turnCallCount == 1);
    paused = Completer<WorkflowRun?>();
    post('Do not deliver this queued notice');
    await waiting.future;
    manager.revokeGroup(ChannelType.slack, _group);
    expect(auth.isCurrent(origin), isFalse);
    paused.complete(run);
    secondProvider.emit(DeltaEvent('Do not start this stream '));
    secondProvider.completeSuccess(const TurnResult(finalText: 'Do not start this stream'));
    await subscriber.settled();
    await _until(() => api.statuses.where((call) => call.status == SlackSessionStatus.active).length == 2);
    expect(api.startedStreams.map((call) => call.threadTs), [first.threadId]);
    expect(api.posts.map((call) => (call.channel, call.threadTs)), [(_group, first.threadId)]);
    expect(redirect.sentMessages, isEmpty);
    expect(await authority.openSourceLink(permittedTarget), isNull);
  });
}
