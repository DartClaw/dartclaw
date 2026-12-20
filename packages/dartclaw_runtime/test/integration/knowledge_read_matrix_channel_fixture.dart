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
