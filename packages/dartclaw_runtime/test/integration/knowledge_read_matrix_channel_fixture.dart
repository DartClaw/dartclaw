part of 'knowledge_read_matrix_postgres_live_test.dart';

const _restrictedEngineeringAgent = AgentDefinition(
  id: 'eng-helper',
  description: 'Engineering helper',
  prompt: 'Help engineering.',
  execution: ExecutionMode.container,
  securityProfile: 'restricted',
);

// ADR-071 confines domain-filtered rows to restricted chat. Record the worker reservation
// so the PostgreSQL contract also runs with a supplied database and no container runtime.
Future<TurnProvenance> _recordRestrictedSlackTurn(DartclawConfig config, String group) async {
  final dir = Directory.systemTemp.createTempSync('restricted_slack_route_');
  final bus = EventBus();
  final turns = RecordingChannelTurnManager();
  addTearDown(() => dir.deleteSync(recursive: true));
  addTearDown(bus.dispose);
  addTearDown(turns.executions.dispose);
  final ingressConfig = config.copyWith(
    server: ServerConfig(dataDir: dir.path),
    agent: AgentConfig(provider: config.agent.provider, definitions: const [_restrictedEngineeringAgent]),
    container: const ContainerConfig(enabled: true),
  );
  final (:channels, :storage) = await wireTestChannels(
    ingressConfig,
    runtimeCwd: dir.path,
    eventBus: bus,
    turnManagerGetter: () => turns,
    buildAgentBinder: () => ChannelAgentBinder(
      agents: {_restrictedEngineeringAgent.id: _restrictedEngineeringAgent},
      policyResolver: ExecutionPolicyResolver(config: ingressConfig, availableContainerProfiles: const {'restricted'}),
      defaultProviderId: ingressConfig.agent.provider,
      behavior: BehaviorFileService(workspaceDir: ingressConfig.workspaceDir),
    ),
  );
  final manager = channels.channelManager!;
  addTearDown(storage.dispose);
  addTearDown(storage.messages.dispose);
  addTearDown(manager.dispose);
  final slack = FakeChannel(type: ChannelType.slack, ownsAllJids: true);
  manager.registerChannel(slack);
  manager.handleInboundMessage(
    ChannelMessage(channelType: ChannelType.slack, senderJid: 'U0ANA', groupJid: group, text: 'Read release.'),
  );
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (slack.sentMessages.isEmpty) {
    if (DateTime.now().isAfter(deadline)) fail('No Slack reply for $group');
    await pumpEventQueue();
  }
  expect(slack.sentMessages.single.$2.text, 'reply');
  final turn = turns.reserved.single;
  expect(turn.agentName, _restrictedEngineeringAgent.id);
  expect(turn.promptScope, PromptScope.restricted);
  return turn.provenance!;
}

McpCaller _channelCaller(TurnProvenance provenance, String sessionId, {String? agentId}) => McpCaller(
  identity: () => McpCallerIdentity(
    authorityId: agentId == null ? mcpStewardPrincipal : 'agent:$agentId',
    sessionId: sessionId,
    agentId: agentId,
  ),
  turn: () => provenance,
);

Future<McpCaller> _restrictedSlackCaller(
  DartclawRuntime runtime,
  DartclawConfig config,
  String group,
  AgentWorkspace workspace,
) async {
  final turn = await _recordRestrictedSlackTurn(config, group);
  expect(turn.admittingRow?.id, 'channel:slack:group:$group');
  final session = await runtime.sessionService.getOrCreateByKey(
    turn.sessionKey!,
    type: SessionType.channel,
    provider: config.agent.provider,
    executionMode: ExecutionMode.container,
    securityProfile: 'restricted',
    workspace: workspace,
  );
  return _channelCaller(turn, session.id, agentId: _restrictedEngineeringAgent.id);
}

// ADR-071 forbids creation under a filtered row. A historical record can still supply its
// original scoped Reader during inspection, including indirectly through a step's parent.
Future<List<Task>> _storeHistoricalFilteredWork(
  DatabaseTaskRepository tasks,
  DatabaseWorkflowRunRepository runs,
  TurnProvenance turn,
) async {
  final now = DateTime.utc(2026, 1, 1);
  final origin = mcpCallerOrigin(turn);
  final task = Task(
    id: 'legacy-filtered-task',
    title: 'Release check',
    description: 'Check the release.',
    status: TaskStatus.accepted,
    createdAt: now,
    configJson: {'origin': origin.toJson()},
  );
  final run = WorkflowRun(
    id: 'legacy-filtered-run',
    definitionName: 'reader-check',
    status: WorkflowRunStatus.completed,
    startedAt: now,
    updatedAt: now,
    origin: origin,
  );
  final step = Task(
    id: 'legacy-filtered-step',
    title: 'Check',
    description: 'Check the release.',
    status: TaskStatus.accepted,
    createdAt: now,
    workflowRunId: run.id,
    stepIndex: 0,
  );
  await tasks.insert(task);
  await runs.insert(run);
  await tasks.insert(step);
  final savedTask = (await tasks.getById(task.id))!;
  final savedStep = (await tasks.getById(step.id))!;
  expect(savedStep.workflowRunId, run.id);
  return [savedTask, savedStep];
}

void _channelReaderCases() {
  test('dispatched Slack turns read the graph as each admitting row and respect restart-only changes', () async {
    await withPostgresBackend((backend, _) async {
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
}
