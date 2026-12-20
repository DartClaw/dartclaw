@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        AuditLogReader,
        DartclawRuntime,
        KnowledgeInboxService,
        ResolvedAssets,
        TokenService,
        WikiPageStore,
        WorkspaceService,
        authMiddleware,
        initTemplates,
        resetTemplates,
        webRoutes;
import 'package:dartclaw_runtime/src/auth/hmac_signature.dart';
import 'package:dartclaw_runtime/src/auth/source_link_token.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/execution_policy_resolver.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/citation_packet.dart';
import 'package:dartclaw_runtime/src/mcp/context_engine_profile.dart';
import 'package:dartclaw_runtime/src/mcp/kg_tools.dart';
import 'package:dartclaw_runtime/src/mcp/live_citation_source_resolver.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_caller_origin.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/runtime/channel_agent_binding.dart';
import 'package:dartclaw_runtime/src/runtime/provider_resolution.dart';
import 'package:dartclaw_runtime/src/task/delegated_turn_provenance.dart';
import 'package:dartclaw_runtime/src/memory/live_memory_source_resolver.dart';
import 'package:dartclaw_runtime/src/memory_handlers.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show FakeAgentHarness, FakeChannel, FakeTurnManager, seedCanonicalMemory;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show DatabaseWorkflowRunRepository, WorkflowMaterializer, WorkflowRun;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart' show Handler, Pipeline, Request;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import '../mcp/mcp_test_support.dart' show callTool, harnessRunning, resultPayload, resultText, toolResult;
import '../runtime/channel_wiring_test_support.dart';
import '../runtime/harness_wiring_fixture.dart' show TurnContextHarness;
import '../test_utils.dart' show resolveTemplatesDir;
import 'thread_publication_postgres_cases.dart';

part 'knowledge_read_matrix_source_links_fixture.dart';
part 'knowledge_read_matrix_evidence_fixture.dart';
part 'knowledge_read_matrix_research_evidence_fixture.dart';
part 'knowledge_read_matrix_channel_fixture.dart';

const _gatewayToken = 'fixture-deployment-token';
const _open = McpClientConfig(name: 'ide', tokenReference: r'${IDE_TOKEN}', token: 'fixture-ide-token');
const _none = McpClientConfig(
  name: 'none',
  tokenReference: r'${NONE_TOKEN}',
  token: 'fixture-none-token',
  domains: DomainLabels.empty,
);
final _eng = McpClientConfig(
  name: 'eng-ide',
  tokenReference: r'${ENG_TOKEN}',
  token: 'fixture-eng-token',
  domains: DomainLabels.parse(['eng'], field: 'domains'),
);
final _clients = [_open, _eng, _none];

void main() {
  publicationPostgresCases();
  test('dispatched Slack turns read the graph as each admitting row and respect restart-only changes', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final kg = TemporalKnowledgeGraphService(backend);
      for (final label in ['eng', 'sales', 'public', 'unlabelled']) {
        await _add(kg, 'release', label, label == 'unlabelled' ? [] : [label]);
      }
      final dir = Directory.systemTemp.createTempSync('channel_graph_reads_');
      addTearDown(() => dir.deleteSync(recursive: true));

      DartclawConfig load(String groupDomain) => DartclawConfig(
        server: ServerConfig(dataDir: dir.path),
        gateway: const GatewayConfig(authMode: 'token', token: _gatewayToken),
        agent: const AgentConfig(definitions: [_restrictedEngineeringAgent]),
        container: const ContainerConfig(enabled: true),
        channels: ChannelConfig(
          channelConfigs: {
            'slack': {
              'enabled': true,
              'group_access': 'open',
              'group_allowlist': [
                {
                  'id': 'C0ENG',
                  'agent': 'eng-helper',
                  'domains': [groupDomain],
                },
              ],
              'dm_allowlist': [
                {'id': 'U0ANA', 'development': true},
                {
                  'id': 'U0BOB',
                  'agent': 'eng-helper',
                  'domains': ['sales'],
                },
              ],
            },
          },
          debounceWindow: Duration.zero,
        ),
      );

      final config = load('eng');
      final notifier = ConfigNotifier(config);
      final edited = load('sales');
      final eventBus = EventBus();
      final turns = RecordingChannelTurnManager();
      final wired = await wireTestChannels(
        config,
        runtimeCwd: dir.path,
        eventBus: eventBus,
        turnManagerGetter: () => turns,
        configNotifier: notifier,
        buildAgentBinder: () => ChannelAgentBinder(
          agents: {for (final agent in config.agent.definitions) agent.id: agent},
          policyResolver: ExecutionPolicyResolver(
            config: config,
            availableContainerProfiles: const {'restricted', ExecutionPolicyResolver.neutralContainerProfile},
          ),
          defaultProviderId: 'claude',
          behavior: BehaviorFileService(workspaceDir: config.workspaceDir),
        ),
      );
      final manager = wired.channels.channelManager!;
      final channel = FakeChannel(type: ChannelType.slack, ownsAllJids: true);
      manager.registerChannel(channel);
      try {
        final mcp = _handler(kg, rows: wired.channels.allowlistRows);

        Future<String> reply(String sender, {String? group}) async {
          final replies = channel.sentMessages.length;
          manager.handleInboundMessage(
            ChannelMessage(channelType: ChannelType.slack, senderJid: sender, groupJid: group, text: 'Read release'),
          );
          final deadline = DateTime.now().add(const Duration(seconds: 3));
          while (channel.sentMessages.length == replies) {
            if (DateTime.now().isAfter(deadline)) fail('No reply for $sender in $group');
            await pumpEventQueue();
          }
          return channel.sentMessages.last.$2.text;
        }

        Future<TurnProvenance> dispatch(String sender, {String? group, bool bound = false}) async {
          expect(await reply(sender, group: group), 'reply');
          if (bound) expect(turns.reserved.last.agentName, 'eng-helper');
          return (bound ? turns.reserved.last.provenance : turns.started.last.provenance)!;
        }

        Future<String> read(McpProtocolHandler handler, TurnProvenance turn, String tool) async {
          final caller = McpCaller(
            identity: () => const McpCallerIdentity(authorityId: 'channel-worker'),
            turn: () => turn,
          );
          return _toolText((await handler.forCaller(caller).handleRequest(_request(tool, 'release')))!);
        }

        final eng = await dispatch('U0ANA', group: 'C0ENG', bound: true);
        final ana = await dispatch('U0ANA');
        final bob = await dispatch('U0BOB', bound: true);
        expect(await reply('U0ANA', group: 'C0OPEN'), contains('requires development: true'));
        expect(turns.started, hasLength(1));
        expect(turns.reserved, hasLength(2));
        expect(eng.admittingRow?.id, 'channel:slack:group:C0ENG');
        expect(ana.admittingRow?.id, 'channel:slack:dm:U0ANA');
        expect(bob.admittingRow?.id, 'channel:slack:dm:U0BOB');
        for (final tool in ['kg_query', 'kg_timeline']) {
          final owner = _toolText(
            (await mcp.forCaller(McpCaller.deployment).handleRequest(_request(tool, 'release')))!,
          );
          expect(await read(mcp, ana, tool), owner);
          expect(_values(await read(mcp, eng, tool), tool), tool == 'kg_query' ? ['public', 'eng'] : ['eng', 'public']);
          expect(
            _values(await read(mcp, bob, tool), tool),
            tool == 'kg_query' ? ['public', 'sales'] : ['sales', 'public'],
          );
        }

        notifier.reload(edited);
        expect(notifier.restartRequiredSections, contains('channels'));
        final afterReload = await dispatch('U0ANA', group: 'C0ENG', bound: true);
        expect(_values(await read(mcp, afterReload, 'kg_query'), 'kg_query'), ['public', 'eng']);

        final restarted = await wireTestChannels(edited, runtimeCwd: dir.path, eventBus: eventBus);
        try {
          final mcpAfterRestart = _handler(kg, rows: restarted.channels.allowlistRows);
          expect(_values(await read(mcpAfterRestart, afterReload, 'kg_query'), 'kg_query'), ['public', 'sales']);
        } finally {
          await restarted.channels.channelManager?.dispose();
          await restarted.storage.messages.dispose();
          await restarted.storage.dispose();
        }
      } finally {
        await manager.dispose();
        await turns.executions.dispose();
        await wired.storage.messages.dispose();
        await wired.storage.dispose();
        await eventBus.dispose();
      }
    });
  });

  test('channel matrix resolves each admitted row by channel and kind before reading', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final kg = TemporalKnowledgeGraphService(backend);
      for (final (value, labels) in [
        ('eng', ['eng']),
        ('sales', ['sales']),
        ('eng-sales', ['eng', 'sales']),
        ('public', ['public']),
        ('unlabelled', <String>[]),
      ]) {
        await _add(kg, 'release', value, labels);
      }
      final mcp = _handler(
        kg,
        rows: GroupConfigResolver.fromChannelEntries(
          {
            ChannelType.slack: [
              GroupEntry(id: 'C0ENG', domains: _labels(['eng'])),
            ],
            ChannelType.signal: const [GroupEntry(id: 'group')],
          },
          dms: {
            ChannelType.whatsapp: const [GroupEntry(id: '+46700000001', domains: DomainLabels.empty)],
            ChannelType.googlechat: [
              GroupEntry(id: 'users/7', domains: _labels(['sales'])),
            ],
          },
        ),
      );
      for (final (ref, descending, ascending) in [
        (
          const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0ENG'),
          ['public', 'eng-sales', 'eng'],
          ['eng', 'eng-sales', 'public'],
        ),
        (const AllowlistRowRef(ChannelType.whatsapp, AllowlistKind.dm, '+46700000001'), ['public'], ['public']),
        (
          const AllowlistRowRef(ChannelType.signal, AllowlistKind.group, 'group'),
          ['unlabelled', 'public', 'eng-sales', 'sales', 'eng'],
          ['eng', 'sales', 'eng-sales', 'public', 'unlabelled'],
        ),
        (
          const AllowlistRowRef(ChannelType.googlechat, AllowlistKind.dm, 'users/7'),
          ['public', 'eng-sales', 'sales'],
          ['sales', 'eng-sales', 'public'],
        ),
      ]) {
        final turn = TurnProvenance.channel(channelType: ref.channelType, sessionKey: 'fixture', admittingRow: ref);
        final caller = McpCaller(
          identity: () => const McpCallerIdentity(authorityId: 'worker'),
          turn: () => turn,
        );
        final view = mcp.forCaller(caller);
        for (final (tool, expected) in [('kg_query', descending), ('kg_timeline', ascending)]) {
          final text = _toolText((await view.handleRequest(_request(tool, 'release')))!);
          expect(_values(text, tool), expected, reason: '${ref.id} / $tool');
        }
      }
    });
  });

  Future<void> delegatedChannelGraphReaderMatrix() async {
    await withPostgresBackend((backend, _) async {
      final dir = Directory.systemTemp.createTempSync('delegated_reader_matrix_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final config = DartclawConfig(
        agent: const AgentConfig(
          provider: 'claude',
          definitions: [
            AgentDefinition(id: 'eng-helper', description: 'Engineering helper', prompt: 'Help engineering.'),
          ],
        ),
        credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture')}),
        providers: ProvidersConfig(
          entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
        ),
        gateway: const GatewayConfig(token: _gatewayToken),
        server: ServerConfig(dataDir: dir.path),
        channels: const ChannelConfig(
          debounceWindow: Duration.zero,
          channelConfigs: {
            'slack': {
              'enabled': true,
              'group_access': 'allowlist',
              'group_allowlist': [
                {
                  'id': 'C0ENG',
                  'agent': 'eng-helper',
                  'domains': ['eng'],
                },
              ],
              'dm_allowlist': [
                {'id': 'U0ANA', 'development': true},
              ],
            },
          },
        ),
      );
      final definitions = Directory(WorkflowMaterializer.customDir(dir.path))..createSync(recursive: true);
      File('${definitions.path}/reader-check.yaml').writeAsStringSync('''
name: reader-check
description: Check a delegated reader.
steps:
  - id: check
    name: Check
    provider: claude
    prompt: Check the release.
''');
      final configFile = File('${dir.path}/dartclaw.yaml')..writeAsStringSync('# test config\n');
      final turns = <TurnProvenance>[];
      final runtime = await DartclawRuntime.build(
        config,
        dataDir: dir.path,
        runtimeCwd: dir.path,
        port: 0,
        harnessFactory: HarnessFactory()
          ..register('claude', (_) {
            final harness = TurnContextHarness();
            unawaited(
              harness.turnInvoked.then((_) {
                if (harness.activeTurnContext?.provenance case final turn?) turns.add(turn);
                harness.completeSuccess(const TurnResult(finalText: 'Channel reply.'));
              }),
            );
            return harness;
          }),
        taskBackendFactory: (_) async => backend,
        stderrLine: (_) {},
        exitFn: (code) => throw StateError('Unexpected runtime exit $code'),
        resolvedConfigPath: configFile.path,
        messageRedactor: MessageRedactor(),
        resolvedAssets: const ResolvedAssets.embedded(),
        runWorkflowSkillsBootstrap: false,
        providerAuthPreflight: FakeProviderAuthPreflight(),
      );
      try {
        final kg = TemporalKnowledgeGraphService(backend);
        for (final label in ['eng', 'sales', 'public', 'unlabelled']) {
          await _add(kg, 'release', label, label == 'unlabelled' ? [] : [label]);
        }
        final tasks = DatabaseTaskRepository(backend);
        final runs = DatabaseWorkflowRunRepository(backend);
        final mcp = runtime.server!.mcpHandler;
        final manager = runtime.channelManager!;
        final slack = FakeChannel(type: ChannelType.slack, ownsAllJids: true);
        manager.registerChannel(slack);

        for (final (group, reader, queries, timelines) in [
          ('C0ENG', 'channel:slack:group:C0ENG', ['public', 'eng'], ['eng', 'public']),
          (
            null,
            'channel:slack:dm:U0ANA',
            ['unlabelled', 'public', 'sales', 'eng'],
            ['eng', 'sales', 'public', 'unlabelled'],
          ),
        ]) {
          Future<void> checkGraphCalls(McpProtocolHandler view, String origin) async {
            for (final (tool, expected) in [
              ('kg_query', queries),
              ('kg_timeline', timelines),
              ('kg_contradictions', queries),
            ]) {
              final request = _request(tool, 'release');
              final text = _toolText((await view.handleRequest(request))!);
              expect(_values(text, tool), expected, reason: '$reader / $tool / $origin');
              if (group == null) {
                expect(text, _toolText((await mcp.forCaller(McpCaller.deployment).handleRequest(request))!));
              }
            }
          }

          final TurnProvenance requestingTurn;
          if (group == null) {
            final dispatched = slack.sentMessages.length;
            manager.handleInboundMessage(
              ChannelMessage(channelType: ChannelType.slack, senderJid: 'U0ANA', text: 'Check release.'),
            );
            final deadline = DateTime.now().add(const Duration(seconds: 5));
            while (slack.sentMessages.length == dispatched) {
              if (DateTime.now().isAfter(deadline)) fail('No dispatched reply for $reader');
              await pumpEventQueue();
            }
            expect(slack.sentMessages.last.$2.text, 'Channel reply.');
            requestingTurn = turns.single;
          } else {
            requestingTurn = await _recordRestrictedSlackTurn(config, group);
          }
          expect(requestingTurn.admittingRow?.id, reader);
          final caller = mcp.forCaller(harnessRunning(() => requestingTurn));
          await checkGraphCalls(caller, 'channel turn');
          final taskResponse = toolResult(
            await callTool(
              caller,
              'task_create',
              arguments: {'title': 'Release check', 'description': 'Check the release.'},
            ),
          );
          final runResponse = toolResult(
            await callTool(caller, 'workflow_run', arguments: {'definition': 'reader-check'}),
          );
          if (group != null) {
            for (final refused in [taskResponse, runResponse]) {
              expect(refused['isError'], isTrue);
              expect(resultText(refused), contains('development: true'));
            }
            expect(await tasks.list(), isEmpty);
            expect(await runs.list(), isEmpty);
            for (final persisted in await _storeHistoricalFilteredWork(tasks, runs, requestingTurn)) {
              final turn = (await delegatedTurnProvenance(persisted, runs))!;
              expect(turn.admittingRow?.id, reader);
              expect(turn.delegated, isTrue);
              await checkGraphCalls(
                mcp.forCaller(harnessRunning(() => turn)),
                persisted.workflowRunId == null ? 'historical task' : 'historical workflow step',
              );
            }
            continue;
          }
          final taskResult = resultPayload(taskResponse);
          final runResult = resultPayload(runResponse);
          final task = (await tasks.getById(taskResult['task_id'] as String))!;
          final runId = runResult['run_id'] as String;
          final run = (await runs.getById(runId))!;
          expect(task.origin.admittingRow?.id, reader);
          expect(run.origin.admittingRow?.id, reader);

          final stepDeadline = DateTime.now().add(const Duration(seconds: 5));
          var steps = (await tasks.list()).where((candidate) => candidate.workflowRunId == runId).toList();
          while (steps.isEmpty) {
            if (DateTime.now().isAfter(stepDeadline)) {
              fail('No step task stored for $reader: ${(await runs.getById(runId))?.errorMessage}');
            }
            await pumpEventQueue();
            steps = (await tasks.list()).where((candidate) => candidate.workflowRunId == runId).toList();
          }
          for (final persisted in [task, steps.single]) {
            final turn = (await delegatedTurnProvenance(persisted, runs))!;
            expect(turn.admittingRow?.id, reader);
            expect(turn.delegated, isTrue);
            final delegated = mcp.forCaller(harnessRunning(() => turn));
            await checkGraphCalls(delegated, persisted.workflowRunId == null ? 'task' : 'workflow step');
          }
          await runtime.workflowService.cancel(runId);
        }
      } finally {
        await runtime.shutdown();
      }
    });
  }

  Future<void> memoryReaderMatrix() async {
    await withPostgresBackend((backend, _) async {
      final dir = Directory.systemTemp.createTempSync('memory_reader_matrix_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final workspace = AgentWorkspace.managed(
        agentId: 'eng-helper',
        dataDir: dir.path,
        ownerWorkspaceDir: p.join(dir.path, 'workspace'),
      );
      final config = DartclawConfig(
        server: ServerConfig(dataDir: dir.path),
        agent: AgentConfig(
          provider: 'claude',
          definitions: [
            AgentDefinition(
              id: 'eng-helper',
              description: 'Engineering helper',
              prompt: 'Help engineering.',
              allowedTools: const {'memory_search', 'memory_read'},
              workspace: workspace,
            ),
          ],
        ),
        credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture')}),
        providers: ProvidersConfig(
          entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
        ),
        gateway: GatewayConfig(authMode: 'token', token: _gatewayToken, mcpClients: _clients),
        security: const SecurityConfig(contentGuardEnabled: false),
        channels: const ChannelConfig(
          debounceWindow: Duration.zero,
          channelConfigs: {
            'slack': {
              'enabled': true,
              'group_access': 'allowlist',
              'group_allowlist': [
                {
                  'id': 'C0ENG',
                  'agent': 'eng-helper',
                  'domains': ['eng'],
                },
                {'id': 'C0NONE', 'agent': 'eng-helper', 'domains': <String>[]},
              ],
              'dm_allowlist': [
                {'id': 'U0ANA', 'development': true},
              ],
            },
          },
        ),
      );
      await WorkspaceService(dataDir: dir.path).prepareManagedAgents([workspace]);
      await seedCanonicalMemory(
        config.workspaceDir,
        topics: const {
          'general': ['release owner memory'],
        },
      );
      await seedCanonicalMemory(
        workspace.directory,
        topics: const {
          'general': ['release engineering memory'],
        },
      );
      final wiki = Directory(p.join(config.workspaceDir, 'wiki'))..createSync();
      for (final (name, labels) in [('eng', '[eng]'), ('sales', '[sales]'), ('public', '[public]'), ('open', null)]) {
        File(
          p.join(wiki.path, '$name.md'),
        ).writeAsStringSync(labels == null ? 'release $name wiki' : '---\ndomains: $labels\n---\nrelease $name wiki');
      }
      final processed = Directory(p.join(config.workspaceDir, 'processed'))..createSync();
      File(p.join(processed.path, 'notes.md')).writeAsStringSync('release inbox notes');
      final configFile = File(p.join(dir.path, 'dartclaw.yaml'))..writeAsStringSync('# test config\n');
      final turns = <HarnessTurnContext>[];
      final harnesses = <TurnContextHarness, int>{};
      final runtime = await DartclawRuntime.build(
        config,
        dataDir: dir.path,
        runtimeCwd: dir.path,
        port: 0,
        harnessFactory: HarnessFactory()
          ..register('claude', (_) {
            final harness = TurnContextHarness();
            harnesses[harness] = 0;
            return harness;
          }),
        taskBackendFactory: (_) async => backend,
        stderrLine: (_) {},
        exitFn: (code) => throw StateError('Unexpected runtime exit $code'),
        resolvedConfigPath: configFile.path,
        messageRedactor: MessageRedactor(),
        resolvedAssets: const ResolvedAssets.embedded(),
        runWorkflowSkillsBootstrap: false,
        providerAuthPreflight: FakeProviderAuthPreflight(),
      );
      try {
        final kg = TemporalKnowledgeGraphService(backend);
        final factIds = {
          for (final name in ['eng', 'sales', 'public', 'open'])
            name: await _add(kg, 'release', name, name == 'open' ? [] : [name]),
        };
        final mcp = runtime.server!.mcpHandler;
        final manager = runtime.channelManager!;
        final slack = FakeChannel(type: ChannelType.slack, ownsAllJids: true);
        manager.registerChannel(slack);

        Future<McpProtocolHandler> dispatch({required String row, String? group}) async {
          if (group != null) return mcp.forCaller(await _restrictedSlackCaller(runtime, config, group, workspace));
          final sent = slack.sentMessages.length;
          manager.handleInboundMessage(
            ChannelMessage(channelType: ChannelType.slack, senderJid: 'U0ANA', text: 'Read release.'),
          );
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (slack.sentMessages.length == sent) {
            if (DateTime.now().isAfter(deadline)) fail('No dispatched reply for $row');
            for (final harness in harnesses.keys) {
              if (harness.turnCallCount == harnesses[harness]) continue;
              harnesses[harness] = harness.turnCallCount;
              turns.add(harness.activeTurnContext!);
              harness.completeSuccess(const TurnResult(finalText: 'Channel reply.'));
            }
            await pumpEventQueue();
          }
          expect(slack.sentMessages.last.$2.text, 'Channel reply.');
          final context = turns.single;
          expect(context.provenance?.admittingRow?.id, row);
          return mcp.forCaller(_channelCaller(context.provenance!, context.sessionId));
        }

        Future<String> memory(McpProtocolHandler caller, String tool, Map<String, dynamic> arguments) async {
          final result = toolResult(await callTool(caller, tool, arguments: arguments));
          expect(result['isError'], isNot(true), reason: resultText(result));
          return resultText(result);
        }

        final owner = mcp.forCaller(McpCaller.deployment);
        final plain = await dispatch(row: 'channel:slack:dm:U0ANA');
        final eng = await dispatch(row: 'channel:slack:group:C0ENG', group: 'C0ENG');
        final publicOnly = await dispatch(row: 'channel:slack:group:C0NONE', group: 'C0NONE');
        const query = {'query': 'release'};
        final ownerSearch = await memory(owner, 'memory_search', query);
        final ownerResults = (jsonDecode(ownerSearch) as Map<String, dynamic>)['results'] as List;
        final ownerWiki = ownerResults
            .cast<Map<String, dynamic>>()
            .where((result) => result['role'] == 'wiki')
            .map((result) => result['locator']);
        expect(ownerWiki, unorderedEquals(['wiki/eng.md', 'wiki/sales.md', 'wiki/public.md', 'wiki/open.md']));
        for (final channel in [plain, eng, publicOnly]) {
          final result = toolResult(await callTool(channel, 'memory_search', arguments: query));
          expect(result['isError'], isTrue);
          expect(resultText(result), contains('Private memory is refused'));
          expect(resultText(result), isNot(contains('release engineering memory')));
        }

        for (final (locator, content) in [
          ('wiki/eng.md', 'release eng wiki'),
          ('wiki/sales.md', 'release sales wiki'),
          ('wiki/public.md', 'release public wiki'),
          ('wiki/open.md', 'release open wiki'),
          ('${factIds['eng']}', 'release status eng'),
          ('${factIds['sales']}', 'release status sales'),
          ('${factIds['public']}', 'release status public'),
          ('${factIds['open']}', 'release status open'),
          ('processed/notes.md', 'release inbox notes'),
        ]) {
          final args = {'locator': locator};
          final raw = await memory(owner, 'memory_read', args);
          final read = jsonDecode(raw) as Map<String, dynamic>;
          expect(((read['results'] as List).single as Map)['content'], content);
          for (final channel in [plain, eng, publicOnly]) {
            final denied = toolResult(await callTool(channel, 'memory_read', arguments: args));
            expect(denied['isError'], isTrue);
            expect(resultText(denied), contains('Private memory is refused'));
            expect(resultText(denied), isNot(contains(content)));
          }
        }

        await _proveEvidenceMemory(runtime, config, backend, channels: [plain, eng, publicOnly]);

        const gone = 'channel:slack:group:C0GONE';
        final tasks = DatabaseTaskRepository(backend);
        final task = Task(
          id: 'unloaded-reader',
          title: 'Check release',
          description: 'Check the release.',
          status: TaskStatus.queued,
          createdAt: DateTime.utc(2026, 1, 1),
          configJson: {
            'origin': RunOrigin(
              surface: 'slack',
              channelType: 'slack',
              sessionKey: 'agent:main:slack:group:C0GONE',
              recipientId: 'C0GONE',
              admittingRow: AllowlistRowRef.parse(gone),
            ).toJson(),
          },
        );
        await tasks.insert(task);
        final session = await runtime.sessionService.createSession(type: SessionType.task);
        final saved = (await tasks.getById(task.id))!;
        final delegatedTurn = (await delegatedTurnProvenance(saved, DatabaseWorkflowRunRepository(backend)))!;
        expect(delegatedTurn.admittingRow?.id, gone);
        final delegated = mcp.forCaller(harnessRunning(() => delegatedTurn, sessionId: session.id));
        final auditReader = AuditLogReader(dataDir: dir.path);
        var auditCount = (await auditReader.read(guardFilter: 'KnowledgeReadAuthority')).totalEntries;
        for (final (tool, args) in [
          ('memory_search', query),
          ('memory_read', {'locator': 'wiki/public.md'}),
          ('memory_read', {'locator': 'evidence:git%3Adartclaw:public'}),
        ]) {
          final denied = toolResult(await callTool(delegated, tool, arguments: args));
          expect(denied['isError'], isTrue);
          expect(resultText(denied), contains(gone));
          expect(resultText(denied), isNot(contains('release ')));
          final response = await runtime.server!.handler(
            Request(
              'POST',
              Uri.parse('http://localhost/mcp'),
              headers: {
                'host': 'localhost',
                'authorization': 'Bearer ${_eng.token}',
                'content-type': 'application/json',
              },
              body: jsonEncode({
                'jsonrpc': '2.0',
                'id': 1,
                'method': 'tools/call',
                'params': {'name': tool, 'arguments': args},
              }),
            ),
          );
          expect(response.statusCode, 200);
          final refused = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
          expect(refused['error'], {'code': -32601, 'message': 'Tool not available: $tool'});
          expect(refused['result'], isNull);
          final audit = await auditReader.read(guardFilter: 'KnowledgeReadAuthority');
          expect(audit.totalEntries, ++auditCount, reason: '$tool $args');
          final entry = audit.entries.first;
          expect(
            (entry.reader, entry.principal, entry.decision, entry.tool),
            (gone, mcpStewardPrincipal, 'deny', tool),
          );
        }
      } finally {
        await runtime.shutdown();
      }
    });
  }

  Future<void> researchReaderMatrix({required bool sourceLinks, String? evidenceProvider}) async {
    final provider = evidenceProvider ?? 'claude';
    final evidenceToolless = evidenceProvider == 'claude';
    if (sourceLinks) {
      initTemplates(await resolveTemplatesDir());
      addTearDown(resetTemplates);
    }
    await withPostgresBackend((backend, namespace) async {
      final dir = Directory.systemTemp.createTempSync('research_reader_matrix_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final workspace = AgentWorkspace.managed(
        agentId: 'eng-helper',
        dataDir: dir.path,
        ownerWorkspaceDir: p.join(dir.path, 'workspace'),
      );
      final config = DartclawConfig(
        server: ServerConfig(dataDir: dir.path, baseUrl: sourceLinks ? 'http://localhost' : null),
        agent: AgentConfig(
          provider: provider,
          definitions: [
            AgentDefinition(
              id: 'eng-helper',
              description: 'Engineering helper',
              prompt: 'Help engineering.',
              allowedTools: const {'context_research'},
              workspace: workspace,
            ),
          ],
        ),
        credentials: CredentialsConfig(
          entries: {provider == 'claude' ? 'anthropic' : 'openai': const CredentialEntry(apiKey: 'fixture')},
        ),
        providers: ProvidersConfig(
          entries: {
            provider: ProviderEntry(
              executable: Platform.resolvedExecutable,
              poolSize: 0,
              options: provider == 'codex' ? const {'approval': 'on-request'} : const {},
            ),
          },
        ),
        gateway: GatewayConfig(token: _gatewayToken, mcpClients: _clients),
        security: const SecurityConfig(contentGuardEnabled: false),
        channels: const ChannelConfig(
          debounceWindow: Duration.zero,
          channelConfigs: {
            'slack': {
              'enabled': true,
              'group_access': 'allowlist',
              'group_allowlist': [
                {
                  'id': 'C0ENG',
                  'agent': 'eng-helper',
                  'domains': ['eng'],
                },
                {'id': 'C0NONE', 'agent': 'eng-helper', 'domains': <String>[]},
              ],
              'dm_allowlist': [
                {'id': 'U0ANA', 'development': true},
              ],
            },
          },
        ),
      );
      await WorkspaceService(dataDir: dir.path).prepareManagedAgents([workspace]);
      await seedCanonicalMemory(
        config.workspaceDir,
        topics: const {
          'general': ['release OWNER-ONLY'],
        },
      );
      await seedCanonicalMemory(
        workspace.directory,
        topics: const {
          'general': ['release ENG-HELPER-ONLY'],
        },
      );
      final wiki = Directory(p.join(config.workspaceDir, 'wiki'))..createSync();
      for (final (name, labels) in [
        ('eng', '[eng]'),
        ('sales', '[sales]'),
        if (!sourceLinks) ...[('public', '[public]'), ('open', null)],
      ]) {
        File(
          p.join(wiki.path, '$name.md'),
        ).writeAsStringSync(labels == null ? 'release $name wiki' : '---\ndomains: $labels\n---\nrelease $name wiki');
      }

      final configFile = File(p.join(dir.path, 'dartclaw.yaml'))..writeAsStringSync('# test config\n');
      final harnesses = <TurnContextHarness, int>{};
      final syntheses = <List<Map<String, dynamic>>>[];
      final turns = <HarnessTurnContext>[];
      final factory = HarnessFactory()
        ..register(provider, (_) {
          final harness = TurnContextHarness(supportsNoWorkTools: evidenceToolless);
          harnesses[harness] = 0;
          return harness;
        });
      if (evidenceProvider != null) {
        expect(contextResearchSynthesisToolless(config, factory), evidenceToolless);
      }
      Future<DartclawRuntime> build(DartclawConfig loaded, DatabaseBackend database) => DartclawRuntime.build(
        loaded,
        dataDir: dir.path,
        runtimeCwd: dir.path,
        port: 0,
        harnessFactory: factory,
        taskBackendFactory: (_) async => database,
        stderrLine: (_) {},
        exitFn: (code) => throw StateError('Unexpected runtime exit $code'),
        resolvedConfigPath: configFile.path,
        messageRedactor: MessageRedactor(),
        resolvedAssets: const ResolvedAssets.embedded(),
        runWorkflowSkillsBootstrap: false,
        providerAuthPreflight: FakeProviderAuthPreflight(),
      );
      final runtime = await build(config, backend);
      var running = true;
      try {
        final kg = TemporalKnowledgeGraphService(backend);
        final ids = {
          for (final name in [
            'eng',
            'sales',
            if (!sourceLinks) ...['public', 'open'],
          ])
            name: await _add(kg, 'release', name, name == 'open' ? [] : [name]),
        };
        final mcp = runtime.server!.mcpHandler;
        final manager = runtime.channelManager!;
        final slack = FakeChannel(type: ChannelType.slack, ownsAllJids: true);
        manager.registerChannel(slack);

        Future<void> driveHarnessesUntil(bool Function() done) async {
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (!done()) {
            if (DateTime.now().isAfter(deadline)) fail('No completion from the harness fixture.');
            for (final harness in harnesses.keys.toList()) {
              if (harness.turnCallCount == harnesses[harness]) continue;
              harnesses[harness] = harness.turnCallCount;
              final prompt = harness.lastMessages!.last['content'] as String;
              final payload = prompt.indexOf('{"query":"');
              if (payload == -1) {
                turns.add(harness.activeTurnContext!);
                harness.completeSuccess(const TurnResult(finalText: 'Channel reply.'));
                continue;
              }
              final request = jsonDecode(prompt.substring(payload)) as Map<String, dynamic>;
              final candidates = (request['candidates'] as List).cast<Map<String, dynamic>>();
              syntheses.add(candidates);
              harness.completeSuccess(
                TurnResult(
                  finalText: jsonEncode({
                    'statements': [
                      for (final candidate in candidates)
                        {
                          'text': candidate['text'],
                          'sourceRefs': [
                            {
                              for (final field in ['layer', 'locator', 'role'])
                                field: (candidate['sourceRef'] as Map)[field],
                            },
                          ],
                        },
                    ],
                  }),
                ),
              );
            }
            await pumpEventQueue();
          }
        }

        Future<McpCaller> dispatch(String row, {String? group}) async {
          if (group != null) return _restrictedSlackCaller(runtime, config, group, workspace);
          final sent = slack.sentMessages.length;
          manager.handleInboundMessage(
            ChannelMessage(channelType: ChannelType.slack, senderJid: 'U0ANA', text: 'Research release.'),
          );
          await driveHarnessesUntil(() => slack.sentMessages.length > sent);
          expect(slack.sentMessages.last.$2.text, 'Channel reply.');
          final turn = turns.single;
          expect(turn.provenance?.admittingRow?.id, row);
          return _channelCaller(turn.provenance!, turn.sessionId);
        }

        Future<McpCaller> delegated(String row, String name) async {
          final tasks = DatabaseTaskRepository(backend);
          final ref = AllowlistRowRef.parse(row);
          final task = Task(
            id: 'research-$name',
            title: 'Research release',
            description: 'Research release.',
            status: TaskStatus.queued,
            createdAt: DateTime.utc(2026, 1, 1),
            configJson: {
              'origin': RunOrigin(
                surface: 'slack',
                channelType: 'slack',
                sessionKey: 'agent:main:slack:${ref.kind.name}:${ref.rowId}',
                recipientId: ref.rowId,
                admittingRow: ref,
              ).toJson(),
            },
          );
          await tasks.insert(task);
          final session = await runtime.sessionService.createSession(type: SessionType.task);
          final turn = (await delegatedTurnProvenance(
            (await tasks.getById(task.id))!,
            DatabaseWorkflowRunRepository(backend),
          ))!;
          expect(turn.admittingRow?.id, row);
          return harnessRunning(() => turn, sessionId: session.id);
        }

        Future<String> read(String name, McpCaller caller, {String? bearer, String query = 'release'}) async {
          var done = false;
          final response = () async {
            if (bearer == null) {
              final result = toolResult(
                await callTool(mcp.forCaller(caller), 'context_research', arguments: {'query': query}),
              );
              expect(result['isError'], isNot(true), reason: '$name: ${resultText(result)}');
              return resultText(result);
            }
            final reply = await runtime.server!.handler(
              Request(
                'POST',
                Uri.parse('http://localhost/mcp'),
                headers: {'host': 'localhost', 'authorization': 'Bearer $bearer', 'content-type': 'application/json'},
                body: jsonEncode({
                  'jsonrpc': '2.0',
                  'id': 1,
                  'method': 'tools/call',
                  'params': {
                    'name': 'context_research',
                    'arguments': {'query': query},
                  },
                }),
              ),
            );
            expect(reply.statusCode, 200);
            return _toolText(await reply.readAsString());
          }().whenComplete(() => done = true);
          final results = await Future.wait([response, driveHarnessesUntil(() => done)]);
          return results.first as String;
        }

        const engRow = 'channel:slack:group:C0ENG';
        const plainRow = 'channel:slack:dm:U0ANA';
        const goneRow = 'channel:slack:group:C0GONE';
        final plain = await dispatch(plainRow);
        final eng = await dispatch(engRow, group: 'C0ENG');
        if (sourceLinks) {
          final issued = await _proveSourceLinks(
            runtime: runtime,
            config: config,
            graph: kg,
            ids: ids,
            owner: await read('owner', McpCaller.deployment, bearer: _gatewayToken),
            client: await read('engineering client', _caller(_eng), bearer: _eng.token),
            channel: await read('engineering channel', eng),
          );
          await runtime.shutdown();
          running = false;
          await _proveSourceLinkReaderRemoval(build, config, namespace, issued);
          return;
        }
        final publicOnly = await dispatch('channel:slack:group:C0NONE', group: 'C0NONE');
        final engTask = await delegated(engRow, 'eng');
        final plainTask = await delegated(plainRow, 'plain');
        final goneTask = await delegated(goneRow, 'gone');
        final missingSession = await runtime.sessionService.createSession(type: SessionType.task);
        final missing = harnessRunning(
          () => TurnProvenance.channel(
            channelType: ChannelType.slack,
            sessionKey: 'fixture-missing-row',
            admittingRow: AllowlistRowRef.parse(goneRow),
            delegated: false,
          ),
          sessionId: missingSession.id,
        );
        final ghost = McpCaller(
          identity: () =>
              const McpCallerIdentity(authorityId: 'mcp-client:ghost', knowledgeScope: McpKnowledgeScope.sharedOnly),
        );
        final rows = GroupConfigResolver.fromChannelEntries(
          {
            ChannelType.slack: [
              GroupEntry(id: 'C0ENG', domains: _labels(['eng'])),
              const GroupEntry(id: 'C0NONE', domains: DomainLabels.empty),
            ],
          },
          dms: {
            ChannelType.slack: const [GroupEntry(id: 'U0ANA')],
          },
        );
        final reads = KnowledgeReadAuthority(
          kg: kg,
          mcpClients: _clients,
          allowlistRows: rows,
          wiki: WikiSearchSource(workspaceDir: config.workspaceDir),
          evidence: EvidenceStore(backend),
        );
        if (evidenceProvider != null) {
          await _proveEvidenceResearch(
            runtime: runtime,
            config: config,
            backend: backend,
            authority: reads,
            toolless: evidenceToolless,
            read: read,
            syntheses: syntheses,
            readers: {
              'owner': McpCaller.deployment,
              'plain': plain,
              'engineering': eng,
              'public-only': publicOnly,
              'unresolved live': missing,
              'engineering client': _caller(_eng),
              'open client': _caller(_open),
              'public client': _caller(_none),
              'ghost client': ghost,
              'engineering task': engTask,
              'plain task': plainTask,
              'unresolved task': goneTask,
            },
          );
          return;
        }
        const all = ['eng', 'sales', 'public', 'open'];
        for (final (name, caller, bearer, labels, personal) in [
          ('owner', McpCaller.deployment, _gatewayToken, all, 'release OWNER-ONLY'),
          ('plain', plain, null, all, null),
          ('engineering', eng, null, ['eng', 'public'], null),
          ('public-only', publicOnly, null, ['public'], null),
          ('unresolved live', missing, null, <String>[], null),
          ('engineering client', _caller(_eng), _eng.token, ['eng', 'public'], null),
          ('open client', _caller(_open), _open.token, all, null),
          ('public client', _caller(_none), _none.token, ['public'], null),
          ('ghost client', ghost, null, <String>[], null),
          ('engineering task', engTask, null, ['eng', 'public'], null),
          ('plain task', plainTask, null, all, null),
          ('unresolved task', goneTask, null, <String>[], null),
        ]) {
          final before = syntheses.length;
          final raw = await read(name, caller, bearer: bearer);
          final payload = jsonDecode(raw) as Map<String, dynamic>;
          final packet = CitationPacket.fromJson(payload['packet'] as Map<String, dynamic>);
          final expected = [
            for (final label in labels) 'wiki/wiki/$label.md',
            for (final label in labels) 'kg/${ids[label]}',
          ];
          if (labels.isEmpty) {
            expect(payload['status'], 'no_sources_found', reason: name);
            expect(syntheses, hasLength(before), reason: name);
          } else {
            expect(payload['status'], 'ok', reason: name);
            expect(syntheses, hasLength(before + 1), reason: name);
            final captured = syntheses.last;
            final nonMemory = captured
                .map((candidate) => candidate['sourceRef'] as Map)
                .where((ref) => ref['layer'] != 'memory');
            expect(
              nonMemory.map((ref) => '${ref['layer']}/${ref['locator']}'),
              unorderedEquals(expected),
              reason: name,
            );
            final memoryText = captured
                .where((candidate) => (candidate['sourceRef'] as Map)['layer'] == 'memory')
                .map((candidate) => candidate['text']);
            expect(memoryText, personal == null ? isEmpty : [personal], reason: name);
          }
          expect(
            packet.sourceList
                .where((ref) => ref.layer != CitationLayer.memory)
                .map((ref) => '${ref.layer.wireName}/${ref.locator}'),
            unorderedEquals(expected),
            reason: name,
          );
          expect(
            packet.sourceList.where((ref) => ref.layer == CitationLayer.memory),
            hasLength(personal == null ? 0 : 1),
          );

          final identity = caller.identity()!;
          final resolver = LiveCitationSourceResolver(
            authority: reads,
            caller: McpCallerContext(
              authorityId: identity.authorityId,
              sourceEvent: 'test:research-citation',
              knowledgeScope: identity.knowledgeScope,
              turn: caller.turn(),
            ),
            path: 'context_research',
          );
          for (final label in all) {
            for (final ref in [
              SourceRef(layer: CitationLayer.wiki, locator: 'wiki/$label.md', label: label, role: 'wiki'),
              SourceRef(layer: CitationLayer.kg, locator: '${ids[label]}', label: label, role: 'kg'),
            ]) {
              expect(
                await resolver.resolve(ref) != null,
                labels.contains(label),
                reason: '$name / $label / ${ref.layer}',
              );
            }
          }
        }

        final audit = await AuditLogReader(dataDir: dir.path).read(pageSize: 100);
        expect(
          audit.entries
              .where((entry) => entry.guard == 'KnowledgeReadAuthority')
              .map((entry) => (entry.reader, entry.principal, entry.tool, entry.decision)),
          unorderedEquals([
            (goneRow, mcpStewardPrincipal, 'context_research', 'deny'),
            ('mcp-client:ghost', 'mcp-client:ghost', 'context_research', 'deny'),
            (goneRow, mcpStewardPrincipal, 'context_research', 'deny'),
          ]),
        );
      } finally {
        if (running) await runtime.shutdown();
      }
    });
  }

  test('named clients receive only admitted graph facts over POST /mcp', () async {
    await withPostgresBackend((backend, _) async {
      final dir = Directory.systemTemp.createTempSync('knowledge_read_mcp_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final configFile = File('${dir.path}/dartclaw.yaml')..writeAsStringSync('# test config\n');
      final runtime = await DartclawRuntime.build(
        DartclawConfig(
          agent: const AgentConfig(provider: 'claude'),
          credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture')}),
          providers: ProvidersConfig(
            entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
          ),
          gateway: GatewayConfig(token: _gatewayToken, mcpClients: _clients),
          server: ServerConfig(dataDir: dir.path, claudeExecutable: Platform.resolvedExecutable),
        ),
        dataDir: dir.path,
        port: 0,
        harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
        taskBackendFactory: (_) async => backend,
        stderrLine: (_) {},
        exitFn: (code) => throw StateError('Unexpected runtime exit $code'),
        resolvedConfigPath: configFile.path,
        messageRedactor: MessageRedactor(),
        resolvedAssets: const ResolvedAssets.embedded(),
        runWorkflowSkillsBootstrap: false,
      );
      try {
        final kg = TemporalKnowledgeGraphService(backend);
        final facts = <String, Map<String, Object?>>{};
        for (final (day, label) in [(1, 'eng'), (2, 'sales'), (3, 'public'), (4, 'unlabelled')]) {
          final date = '2026-01-0${day}T00:00:00.000Z';
          final id = await kg.addFact(
            entity: 'release',
            predicate: 'status',
            value: label,
            validFrom: date,
            source: 'fixture',
            domains: _labels(label == 'unlabelled' ? [] : [label]),
          );
          facts[label] = {
            'id': id,
            'entity': 'release',
            'predicate': 'status',
            'value': label,
            'valid_from': date,
            'source': 'published',
          };
        }
        for (final (client, query, timeline) in [
          (_eng, ['public', 'eng'], ['eng', 'public']),
          (_open, ['unlabelled', 'public', 'sales', 'eng'], ['eng', 'sales', 'public', 'unlabelled']),
        ]) {
          for (final (tool, expected) in [('kg_query', query), ('kg_timeline', timeline)]) {
            final response = await runtime.server!.handler(
              Request(
                'POST',
                Uri.parse('http://localhost/mcp'),
                headers: {
                  'host': 'localhost',
                  'authorization': 'Bearer ${client.token}',
                  'content-type': 'application/json',
                },
                body: _request(tool, 'release'),
              ),
            );
            expect(response.statusCode, 200);
            expect(jsonDecode(_toolText(await response.readAsString())), {
              'status': 'ok',
              'facts': [for (final label in expected) facts[label]],
            }, reason: '${client.name} / $tool');
          }
        }
      } finally {
        await runtime.shutdown();
      }
    });
  });

  Future<void> graphReaderMatrix() async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final kg = TemporalKnowledgeGraphService(backend);
      for (final (value, labels) in [
        ('eng', ['eng']),
        ('sales', ['sales']),
        ('eng-sales', ['eng', 'sales']),
        ('public', ['public']),
        ('unlabelled', <String>[]),
      ]) {
        await _add(kg, 'release', value, labels);
      }
      await _add(kg, 'only-sales', 'hidden', ['sales']);
      final handler = _handler(kg);
      for (final (caller, descending, ascending) in [
        (
          McpCaller.deployment,
          ['unlabelled', 'public', 'eng-sales', 'sales', 'eng'],
          ['eng', 'sales', 'eng-sales', 'public', 'unlabelled'],
        ),
        (
          _caller(_open),
          ['unlabelled', 'public', 'eng-sales', 'sales', 'eng'],
          ['eng', 'sales', 'eng-sales', 'public', 'unlabelled'],
        ),
        (_caller(_eng), ['public', 'eng-sales', 'eng'], ['eng', 'eng-sales', 'public']),
        (_caller(_none), ['public'], ['public']),
      ]) {
        final view = handler.forCaller(caller);
        for (final (tool, expected) in [
          ('kg_query', descending),
          ('kg_timeline', ascending),
          ('kg_contradictions', descending),
        ]) {
          final text = _toolText((await view.handleRequest(_request(tool, 'release')))!);
          expect(_values(text, tool), expected, reason: '${caller.identity()!.authorityId} / $tool');
        }
      }

      for (final client in [_eng, _none]) {
        final view = handler.forCaller(_caller(client));
        for (final tool in ['kg_query', 'kg_timeline', 'kg_contradictions']) {
          final hidden = _toolText((await view.handleRequest(_request(tool, 'only-sales')))!);
          final missing = _toolText((await view.handleRequest(_request(tool, 'missing')))!);
          expect(hidden, missing, reason: '${client.name} / $tool');
          expect(
            hidden,
            tool == 'kg_contradictions' ? '{"status":"ok","contradictions":[]}' : '{"status":"no_result","facts":[]}',
          );
        }
      }
    });
  }

  final matrix = <({String name, Set<String> paths, Set<String> evidencePaths, Future<void> Function() verify})>[
    (
      name: 'all graph read paths apply the reader by label matrix',
      // The composed case covers contradictions because the named client profile cannot call it.
      paths: {'kg_query', 'kg_timeline'},
      evidencePaths: {},
      verify: graphReaderMatrix,
    ),
    (
      name: 'tasks and workflow steps inherit the row of a dispatched channel turn through PostgreSQL',
      paths: {'kg_query', 'kg_timeline', 'kg_contradictions'},
      evidencePaths: {},
      verify: delegatedChannelGraphReaderMatrix,
    ),
    (
      name: 'memory tools follow the deployment and channel reader matrix through PostgreSQL',
      paths: {'memory_search', 'memory_read'},
      evidencePaths: {'memory_search', 'memory_read'},
      verify: memoryReaderMatrix,
    ),
    (
      name: 'research input and citations follow the deployment, client, channel and delegated reader matrix',
      paths: {'context_research', 'LiveCitationSourceResolver'},
      evidencePaths: {},
      verify: () => researchReaderMatrix(sourceLinks: false),
    ),
    (
      name: 'reader-bound research links open through the live route and follow the PostgreSQL label matrix',
      paths: {'source-link route'},
      evidencePaths: {},
      verify: () => researchReaderMatrix(sourceLinks: true),
    ),
    for (final provider in ['claude', 'codex'])
      (
        name: 'research evidence admission, citations and withholding with $provider',
        paths: {'context_research', 'LiveCitationSourceResolver'},
        evidencePaths: {'context_research', 'LiveCitationSourceResolver'},
        verify: () => researchReaderMatrix(sourceLinks: false, evidenceProvider: provider),
      ),
  ];
  for (final row in matrix) {
    test(row.name, row.verify);
  }
  test('the PostgreSQL reader matrix covers each knowledge read and evidence path', () {
    expect(
      {for (final row in matrix) ...row.paths},
      unorderedEquals({
        'kg_query',
        'kg_timeline',
        'kg_contradictions',
        'memory_search',
        'memory_read',
        'context_research',
        'LiveCitationSourceResolver',
        'source-link route',
      }),
    );
    expect({
      for (final row in matrix) ...row.evidencePaths,
    }, unorderedEquals({'memory_search', 'memory_read', 'context_research', 'LiveCitationSourceResolver'}));
  });

  test('transition preserves unlabelled facts for the owner and open clients', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      // Released 0.30 already has domain labels and evidence tables.
      await backend.execute('ALTER TABLE prompt_job_runs DROP COLUMN details');
      await backend.execute('ALTER TABLE kg_facts DROP COLUMN publication_witness');
      await backend.execute("""
        INSERT INTO kg_facts (id, entity, predicate, value, valid_from, source)
        VALUES (11, 'release', 'status', 'first', '2026-01-01T00:00:00.000Z', 'fixture'),
               (12, 'release', 'status', 'second', '2026-01-01T00:00:00.000Z', 'fixture')
      """);
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: backend.databaseIdentity);

      final kg = TemporalKnowledgeGraphService(backend);
      final handler = _handler(kg);
      final facts = await kg.timeline(entity: 'release');
      expect(facts.map((fact) => fact.id), [11, 12]);
      expect(facts.map((fact) => fact.domains.values), [[], []]);
      for (final (caller, expected) in [
        (McpCaller.deployment, ['first', 'second']),
        (_caller(_open), ['first', 'second']),
        (_caller(_eng), <String>[]),
        (_caller(_none), <String>[]),
      ]) {
        const tool = 'kg_timeline';
        final text = _toolText((await handler.forCaller(caller).handleRequest(_request(tool, 'release')))!);
        expect(_values(text, tool), expected, reason: caller.identity()!.authorityId);
      }
    });
  });
}

McpProtocolHandler _handler(TemporalKnowledgeGraphService kg, {GroupConfigResolver? rows}) {
  final authority = KnowledgeReadAuthority(kg: kg, mcpClients: _clients, allowlistRows: rows);
  return McpProtocolHandler()
    ..registerTool(KgQueryTool(authority: authority))
    ..registerTool(KgTimelineTool(authority: authority))
    ..registerTool(KgContradictionsTool(authority: authority));
}

McpCaller _caller(McpClientConfig client) => McpCaller(
  identity: () =>
      McpCallerIdentity(authorityId: mcpClientPrincipal(client.name), knowledgeScope: McpKnowledgeScope.sharedOnly),
);

String _request(String tool, String entity) => jsonEncode({
  'jsonrpc': '2.0',
  'id': 1,
  'method': 'tools/call',
  'params': {
    'name': tool,
    'arguments': {
      'entity': entity,
      if (tool == 'kg_contradictions') ...{'predicate': 'status', 'value': 'incoming'},
    },
  },
});

String _toolText(String json) {
  final payload = jsonDecode(json) as Map<String, dynamic>;
  expect(payload, isNot(contains('error')));
  final result = payload['result'] as Map<String, dynamic>;
  expect(result['isError'], isNot(true), reason: json);
  return ((result['content'] as List).single as Map<String, dynamic>)['text'] as String;
}

Iterable<String> _values(String text, String tool) {
  final payload = jsonDecode(text) as Map<String, dynamic>;
  final contradictions = tool == 'kg_contradictions';
  return (payload[contradictions ? 'contradictions' : 'facts'] as List).cast<Map<String, dynamic>>().map((entry) {
    final fact = contradictions ? entry['existing'] as Map<String, dynamic> : entry;
    return fact['value'] as String;
  });
}

DomainLabels _labels(List<String> labels) => DomainLabels.parse(labels, field: 'domains');

Future<int> _add(TemporalKnowledgeGraphService kg, String entity, String value, List<String> labels) => kg.addFact(
  entity: entity,
  predicate: 'status',
  value: value,
  validFrom: '2026-01-01',
  source: 'fixture',
  domains: _labels(labels),
);
