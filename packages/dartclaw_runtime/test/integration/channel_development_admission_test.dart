import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/api/channel_access_service.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/api/slash_command_handler.dart';
import 'package:dartclaw_runtime/src/config/channel_config_resolver.dart';
import 'package:dartclaw_runtime/src/config/config_load.dart';
import 'package:dartclaw_runtime/src/execution_policy_resolver.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_reader.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_caller_origin.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/mcp/task_tools.dart';
import 'package:dartclaw_runtime/src/mcp/workflow_tools.dart';
import 'package:dartclaw_runtime/src/runtime/channel_agent_binding.dart';
import 'package:dartclaw_runtime/src/runtime/channel_development_admission.dart';
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart';
import 'package:dartclaw_runtime/src/task/artifact_collector.dart';
import 'package:dartclaw_runtime/src/task/channel_notification_delivery.dart';
import 'package:dartclaw_runtime/src/task/channel_work_authority.dart';
import 'package:dartclaw_runtime/src/task/delegated_turn_provenance.dart';
import 'package:dartclaw_runtime/src/task/review_resolvers.dart';
import 'package:dartclaw_runtime/src/task/task_action_service.dart';
import 'package:dartclaw_runtime/src/task/task_executor.dart';
import 'package:dartclaw_runtime/src/task/task_executor_runners.dart';
import 'package:dartclaw_runtime/src/task/task_executor_services.dart';
import 'package:dartclaw_runtime/src/task/task_review_service.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_runtime/src/task/workflow_run_notification_subscriber.dart';
import 'package:dartclaw_runtime/src/workspace/workspace_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/testing.dart';
import 'package:test/test.dart';

import '../mcp/mcp_test_support.dart';
import '../runtime/channel_wiring_test_support.dart';

void main() {
  test('removing a DM entry drops its loaded development grant, including when the ID is re-added', () async {
    final home = await Directory.systemTemp.createTemp('dm-development-');
    addTearDown(() => home.delete(recursive: true));
    final bus = EventBus();
    addTearDown(bus.dispose);
    final configPath = '${home.path}/dartclaw.yaml';
    await File(configPath).writeAsString('''
data_dir: ${home.path}
channels:
  debounce_window_ms: 0
  google_chat:
    enabled: true
    dm_access: open
    dm_allowlist:
      - id: users/123
        development: true
''');
    final config = loadDartclawConfig(configPath: configPath, env: {'HOME': home.path});
    final (:channels, :storage) = await wireTestChannels(
      config,
      runtimeCwd: home.path,
      eventBus: bus,
      taskRepository: InMemoryTaskRepository(),
    );
    final manager = channels.channelManager!;
    addTearDown(manager.queue.dispose);
    final channel = GoogleChatChannel(
      config: const GoogleChatConfig(enabled: true),
      restClient: FakeGoogleChatRestClient(),
      dmAccess: DmAccessController(mode: DmAccessMode.open, allowlist: {'users/123'}),
    );
    manager.registerChannel(channel);
    final access = ChannelAccessService(
      writer: ConfigWriter(configPath: configPath),
      dataDir: home.path,
      googleChatChannel: channel,
      channelManager: manager,
    );
    final admission = ChannelDevelopmentAdmission(channels.currentRowFor);
    final inbound = ChannelMessage(
      channelType: ChannelType.googlechat,
      senderJid: 'users/123',
      text: 'Start work',
      metadata: const {'spaceName': 'spaces/DM'},
    );
    final sessionKey = manager.deriveSessionKey(inbound);
    final origin = RunOrigin(
      surface: 'googlechat',
      channelType: 'googlechat',
      recipientId: 'spaces/DM',
      sessionKey: sessionKey,
      senderId: inbound.senderJid,
      admittingRow: const AllowlistRowRef(ChannelType.googlechat, AllowlistKind.dm, 'users/123'),
    );
    expect(admission.workRefusal(origin), isNull);
    expect(await access.removeAllowlist('google_chat', 'dm', inbound.senderJid), isA<ChannelAccessApplied>());
    expect(admission.workRefusal(origin), contains('development: true'));
    expect(await access.addAllowlist('google_chat', 'dm', inbound.senderJid), isA<ChannelAccessApplied>());
    expect(admission.workRefusal(origin), contains('development: true'));
    expect(manager.resolveRow(inbound)?.development, isNot(true));
    expect(await storage.sessions.getByKey(sessionKey), isNull);
  });

  test('approving a pairing with development access admits chat and work without a restart', () async {
    final home = await Directory.systemTemp.createTemp('dm-approval-');
    addTearDown(() => home.delete(recursive: true));
    final bus = EventBus();
    addTearDown(bus.dispose);
    final configPath = '${home.path}/dartclaw.yaml';
    await File(configPath).writeAsString('''
data_dir: ${home.path}
channels:
  google_chat:
    enabled: true
    dm_access: pairing
''');
    final (:channels, storage: _) = await wireTestChannels(
      loadDartclawConfig(configPath: configPath, env: {'HOME': home.path}),
      runtimeCwd: home.path,
      eventBus: bus,
      taskRepository: InMemoryTaskRepository(),
    );
    final manager = channels.channelManager!;
    addTearDown(manager.queue.dispose);
    final dmAccess = DmAccessController(mode: DmAccessMode.pairing);
    final channel = GoogleChatChannel(
      config: const GoogleChatConfig(enabled: true),
      restClient: FakeGoogleChatRestClient(),
      dmAccess: dmAccess,
    );
    manager.registerChannel(channel);
    final access = ChannelAccessService(
      writer: ConfigWriter(configPath: configPath),
      dataDir: home.path,
      googleChatChannel: channel,
      channelManager: manager,
    );
    GroupEntry? rowOf(String sender) =>
        manager.resolveRow(ChannelMessage(channelType: ChannelType.googlechat, senderJid: sender, text: 'hi'));

    await access.confirmPairing('google_chat', dmAccess.createPairing('users/plain')!.code, development: false);
    expect(ChannelDevelopmentAdmission.allowsChat(rowOf('users/plain'), null), isFalse);

    await access.confirmPairing('google_chat', dmAccess.createPairing('users/dev')!.code, development: true);
    expect(ChannelDevelopmentAdmission.allowsChat(rowOf('users/dev'), null), isTrue);

    final reloaded = loadDartclawConfig(configPath: configPath, env: {'HOME': home.path});
    expect(resolveChannelConfig<GoogleChatConfig>(reloaded, ChannelType.googlechat).dmAllowlist, const [
      GroupEntry(id: 'users/plain'),
      GroupEntry(id: 'users/dev', development: true),
    ]);
  });

  // ADR-071 ties access to the admitting row and the effective execution boundary.
  test('admits only compatible chat environments without development access', () async {
    final home = await Directory.systemTemp.createTemp('channel-development-');
    addTearDown(() => home.delete(recursive: true));
    final config = loadDartclawConfig(
      configPath: 'dartclaw.yaml',
      fileReader: (path) => path != 'dartclaw.yaml'
          ? null
          : '''
data_dir: ${home.path}
container:
  enabled: true
gateway:
  auth_mode: token
channels:
  debounce_window_ms: 0
  signal:
    enabled: true
    group_access: open
    require_mention: false
    dm_allowlist:
      - id: alice
        development: true
    group_allowlist:
      - id: host-group
        agent: host
      - id: workspace-group
        agent: mounted
      - id: knowledge-group
        agent: knowledge
        domains: [eng]
      - id: development-group
        development: true
agent:
  execution: host
  agents:
    host:
      execution: host
      prompt: Separate host directory
    mounted:
      execution: container
      security_profile: workspace
    knowledge:
      execution: container
      security_profile: restricted
      prompt: Shared knowledge assistant
''',
      env: {'HOME': home.path},
    );
    final bus = EventBus();
    addTearDown(bus.dispose);
    final turns = RecordingChannelTurnManager();
    addTearDown(turns.executions.dispose);
    final (:channels, :storage) = await wireTestChannels(
      config,
      runtimeCwd: home.path,
      eventBus: bus,
      turnManagerGetter: () => turns,
      taskRepository: InMemoryTaskRepository(),
      buildAgentBinder: () => ChannelAgentBinder(
        agents: {for (final agent in config.agent.definitions) agent.id: agent},
        policyResolver: ExecutionPolicyResolver(
          config: config,
          availableContainerProfiles: const {'workspace', 'restricted'},
        ),
        defaultProviderId: 'claude',
        behavior: BehaviorFileService(workspaceDir: home.path),
      ),
    );
    final manager = channels.channelManager!;
    addTearDown(manager.queue.dispose);
    final channel = FakeChannel(type: ChannelType.signal, ownsAllJids: true);
    final readers = KnowledgeReadAuthority(kg: storage.kg, mcpClients: const [], allowlistRows: channels.allowlistRows);
    for (final (index, group) in [
      'unlisted-group',
      'host-group',
      'workspace-group',
      'knowledge-group',
      'development-group',
    ].indexed) {
      final inbound = ChannelMessage(channelType: ChannelType.signal, senderJid: 'alice', groupJid: group, text: group);
      final key = manager.deriveSessionKey(inbound);
      manager.queue.enqueue(inbound, channel, key);
      for (var spin = 0; channel.sentMessages.length <= index && spin < 100; spin++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final response = channel.sentMessages[index].$2.text;
      final session = await storage.sessions.getByKey(key);
      if (group == 'knowledge-group') {
        expect((session!.executionMode, session.securityProfile), (ExecutionMode.container, 'restricted'));
        final turn = turns.reserved.single;
        expect(turn.promptScope, PromptScope.restricted);
        final reader = readers.readerForTurn(turn.provenance) as ChannelKnowledgeReader;
        expect((reader.row.kind, reader.row.rowId), (AllowlistKind.group, group));
        expect(reader.domains!.values, ['eng']);
        expect(response, 'reply');
      } else if (group == 'development-group') {
        expect(session, isNotNull);
        expect(turns.started.single.provenance!.admittingRow!.rowId, group);
        expect(response, 'reply');
      } else {
        expect(response, allOf(contains('development: true'), contains('restricted')));
        expect(session, isNull);
        expect(turns.started, isEmpty);
        expect(turns.reserved, isEmpty);
      }
    }
  });

  test('carries the initiating grant through direct and indirect work', () async {
    final home = await Directory.systemTemp.createTemp('work-development-');
    addTearDown(() => home.delete(recursive: true));
    final bus = EventBus();
    addTearDown(bus.dispose);
    final channels = await _workChannels(home, bus);
    final admission = ChannelDevelopmentAdmission(channels.currentRowFor);
    final repository = InMemoryWorkflowRunRepository();
    final tasks = TaskService(InMemoryTaskRepository(), workflowRuns: repository, workRefusal: admission.workRefusal);
    final workflows = WorkflowService.lifecycleOnly(
      repository: repository,
      taskService: tasks,
      messageService: MessageService(baseDir: home.path),
      eventBus: bus,
      kvService: KvService(filePath: '${home.path}/kv.json'),
      dataDir: home.path,
      options: WorkflowServiceOptions(workRefusal: admission.workRefusal),
    );
    addTearDown(workflows.dispose);
    final marker = File('${home.path}/bash-started');
    final definition = WorkflowDefinition(
      name: 'mark-start',
      description: 'Records execution',
      steps: [
        WorkflowStep(id: 'mark', name: 'Mark', taskType: WorkflowTaskType.bash, prompts: ["touch '${marker.path}'"]),
      ],
    );
    final handler = McpProtocolHandler()
      ..registerTool(TaskCreateTool(tasks: tasks))
      ..registerTool(WorkflowRunTool(definitions: InMemoryDefinitionSource([definition]), workflows: workflows));

    Future<Map<String, dynamic>> call(String name, TurnProvenance? turn, Map<String, dynamic> arguments) async {
      final response = await handler
          .forCaller(harnessRunning(() => turn))
          .handleRequest(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': 1,
              'method': 'tools/call',
              'params': {'name': name, 'arguments': arguments},
            }),
          );
      return toolResult(jsonDecode(response!) as Map<String, dynamic>);
    }

    const args = {'title': 'Task', 'description': 'Do work', 'auto_start': true};
    final denied = _workTurn('denied');
    final deniedTask = await call('task_create', denied, args);
    expect(deniedTask['isError'], isTrue);
    expect(resultText(deniedTask), contains('development: true'));
    final deniedRun = await call('workflow_run', denied, {'definition': definition.name});
    expect(deniedRun['isError'], isTrue);
    expect(resultText(deniedRun), contains('development: true'));
    expect(await tasks.list(), isEmpty);
    expect(await repository.list(), isEmpty);
    expect(await marker.exists(), isFalse);

    final slash = SlashCommandHandler(
      taskService: tasks,
      channelManager: channels.channelManager,
      workGrantFor: (group, peer) => (
        reference: group == null ? null : AllowlistRowRef(ChannelType.googlechat, AllowlistKind.group, group),
        bindingProof: null,
      ),
    );
    final deniedCommand = await slash.handle(
      const SlashCommand(name: 'new', arguments: 'Create from chat'),
      spaceName: 'spaces/denied',
      senderJid: 'alice',
      spaceType: 'SPACE',
      sourceMessageId: 'message-command-denied',
      threadId: 'spaces/denied/threads/T1',
    );
    expect(jsonEncode(deniedCommand), contains('development: true'));
    expect(await tasks.list(), isEmpty);

    final granted = _workTurn('granted');
    final first = resultPayload(await call('task_create', granted, args));
    final origin = (await tasks.get(first['task_id'] as String))!.origin;
    expect(
      (origin.admittingRow, origin.senderId, origin.requestId),
      (granted.admittingRow, 'alice', 'message-granted'),
    );
    final runResult = resultPayload(await call('workflow_run', granted, {'definition': definition.name}));
    final runId = runResult['run_id'] as String;
    for (var spin = 0; !await marker.exists() && spin < 100; spin++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await marker.exists(), isTrue);
    final runOrigin = (await repository.getById(runId))!.origin;
    expect(
      (runOrigin.admittingRow, runOrigin.senderId, runOrigin.requestId),
      (origin.admittingRow, origin.senderId, origin.requestId),
    );
    final child = await tasks.create(
      id: 'step-task',
      title: 'Workflow step',
      description: 'Carry the parent authority',
      workflowRunId: runId,
      origin: const RunOrigin(surface: 'api'),
    );
    final delegated = await delegatedTurnProvenance(child, repository);
    expect(delegated!.delegated, isTrue);
    final next = resultPayload(await call('task_create', delegated, args));
    expect((await tasks.get(next['task_id'] as String))!.origin, origin);

    final pushBack = originProvenance(origin, includeSender: false)!;
    expect(pushBack.senderId, isNull);
    final afterPushBack = resultPayload(await call('task_create', pushBack, args));
    expect((await tasks.get(afterPushBack['task_id'] as String))!.origin, origin);

    await slash.handle(
      const SlashCommand(name: 'new', arguments: 'Create from trusted chat'),
      spaceName: 'spaces/granted',
      senderJid: 'alice',
      spaceType: 'SPACE',
      sourceMessageId: 'native-command',
      threadId: 'spaces/granted/threads/T1',
    );
    final fromCommand = (await tasks.list()).singleWhere((task) => task.origin.requestId == 'native-command');
    expect(fromCommand.origin.threadId, 'spaces/granted/threads/T1');
    expect(SessionKey.parse(fromCommand.origin.sessionKey!).channelThreadId, fromCommand.origin.threadId);
    final owner = resultPayload(await call('task_create', const TurnProvenance.web(), args));
    expect((await tasks.get(owner['task_id'] as String))!.origin.surface, 'web');
  });

  test('refuses creation of a workflow step when its persisted parent cannot launch', () async {
    final home = await Directory.systemTemp.createTemp('workflow-parent-admission-');
    addTearDown(() => home.delete(recursive: true));
    final bus = EventBus();
    addTearDown(bus.dispose);
    final channels = await _workChannels(home, bus);
    final admission = ChannelDevelopmentAdmission(channels.currentRowFor);
    final repository = InMemoryWorkflowRunRepository();
    final tasks = TaskService(InMemoryTaskRepository(), workflowRuns: repository, workRefusal: admission.workRefusal);
    final now = DateTime.utc(2026, 12, 15);
    await repository.insert(
      WorkflowRun(
        id: 'legacy-run',
        definitionName: 'legacy',
        status: WorkflowRunStatus.running,
        startedAt: now,
        updatedAt: now,
        definitionJson: const {},
        origin: mcpCallerOrigin(_workTurn('denied')),
      ),
    );
    for (final (runId, message) in [('legacy-run', 'development: true'), ('absent-run', 'without workflow run')]) {
      await expectLater(
        tasks.create(
          id: 'step-$runId',
          title: 'Workflow step',
          description: 'Requires the parent authority',
          autoStart: true,
          workflowRunId: runId,
          origin: const RunOrigin(surface: 'api'),
        ),
        throwsA(isA<WorkAdmissionRefused>().having((error) => error.message, 'message', contains(message))),
      );
    }
    expect(await tasks.list(), isEmpty);
  });

  // ADR-071 requires the persisted origin's original binding after restart.
  test('reopening work refuses effective binding changes under the same channel agent ID', () async {
    final home = await Directory.systemTemp.createTemp('work-binding-restart-');
    addTearDown(() => home.delete(recursive: true));
    final bus = EventBus();
    addTearDown(bus.dispose);
    final turns = RecordingChannelTurnManager();
    addTearDown(turns.executions.dispose);
    final reserved = turns.reservation = Completer<void>();
    final initial = await _workChannels(home, bus, agent: 'helper', turns: turns);
    initial.channelManager!.handleInboundMessage(
      ChannelMessage(
        channelType: ChannelType.googlechat,
        senderJid: 'alice',
        groupJid: 'spaces/granted',
        text: 'Start a task',
        metadata: const {'spaceName': 'spaces/granted', threadIdMetadataKey: 'spaces/granted/threads/original'},
      ),
    );
    await reserved.future.timeout(const Duration(seconds: 3));
    final origin = mcpCallerOrigin(turns.reserved.single.provenance);
    final file = '${home.path}/bindings-work.json';
    final firstStore = await FileExecutionStore.open(file);
    final tasks = TaskService(FileTaskRepository(firstStore));
    const unchanged = 'matching';
    const changed = ['provider', 'workspace', 'policy', 'legacy-binding'];
    final runs = FileWorkflowRunRepository(firstStore);
    final at = DateTime.utc(2026, 12, 16);
    final interaction = WorkflowApprovalInteraction.issue('gate')
        .withPost(
          WorkflowApprovalPost(
            channelType: 'googlechat',
            recipientId: origin.recipientId!,
            threadId: origin.threadId!,
            messageId: '${origin.recipientId}/messages/original',
          ),
        )
        .consumed(WorkflowApprovalResolution(approved: true, at: at));
    for (final change in [unchanged, ...changed]) {
      final workOrigin = change == 'legacy-binding'
          ? RunOrigin.fromJson(origin.toJson()..remove('workBindingProof'))
          : origin;
      await tasks.create(id: change, title: change, description: 'Work', origin: workOrigin);
      await runs.insert(
        WorkflowRun(
          id: change,
          definitionName: 'binding check',
          status: WorkflowRunStatus.running,
          startedAt: at,
          updatedAt: at,
          origin: workOrigin,
          contextJson: {workflowApprovalInteractionContextKey: interaction.toJson()},
        ),
      );
    }
    await firstStore.close();
    final reopened = await FileExecutionStore.open(file);
    addTearDown(reopened.close);

    final reloadedRuns = FileWorkflowRunRepository(reopened);
    final observed = <String, (TaskStatus, int, int)>{};
    for (final change in [unchanged, ...changed]) {
      final rest = FakeGoogleChatRestClient();
      final reloaded = await _workChannels(
        home,
        bus,
        agent: 'helper',
        provider: change == 'provider' ? 'codex' : 'claude',
        workspace: change == 'workspace' ? '${home.path}/replacement' : null,
        container: change == 'policy',
        rest: rest,
      );
      final admission = ChannelDevelopmentAdmission(reloaded.currentWorkRowFor);
      final current = TaskService(FileTaskRepository(reopened), workRefusal: admission.workRefusal);
      addTearDown(current.dispose);
      final actions = TaskActionService(
        tasks: current,
        reviewService: TaskReviewService(tasks: current),
      );
      final started = await actions.start(change);
      if (change == 'legacy-binding') {
        expect((started as TaskActionRefused).message, contains('Start new work from an authorized surface.'));
      }
      final task = (await current.get(change))!;
      final authority = ChannelWorkAuthority(reloaded.currentWorkRowFor);
      final manager = reloaded.channelManager!;
      final delivery = ChannelNotificationDelivery(authority: authority);
      await delivery.sendTextToOrigin(manager, task.origin, 'Notice', task.id);
      final subscriber = WorkflowRunNotificationSubscriber(
        lookupRun: reloadedRuns.getById,
        channelManager: manager,
        authority: authority,
      )..subscribe(bus);
      bus.fire(WorkflowApprovalResolvedEvent(runId: change, stepId: 'gate', approved: true, timestamp: at));
      await pumpEventQueue();
      await subscriber.settled();
      await subscriber.dispose();
      observed[change] = (task.status, rest.sentMessages.length, rest.editedCards.length);
    }
    expect(observed, {
      unchanged: (TaskStatus.queued, 1, 1),
      for (final change in changed) change: (TaskStatus.draft, 0, 0),
    });
  });
  test('rechecks persisted origin on dispatch and continuation after restart', () async {
    final home = await Directory.systemTemp.createTemp('work-restart-');
    addTearDown(() => home.delete(recursive: true));
    final bus = EventBus();
    addTearDown(bus.dispose);
    final channels = await _workChannels(home, bus);
    final admission = ChannelDevelopmentAdmission(channels.currentRowFor);
    final storePath = '${home.path}/work.json';
    final firstStore = await FileExecutionStore.open(storePath);
    final firstTasks = TaskService(FileTaskRepository(firstStore), workRefusal: admission.workRefusal);
    final firstRuns = FileWorkflowRunRepository(firstStore);
    final turn = _workTurn('granted');
    final origin = RunOrigin(
      surface: turn.surface,
      channelType: turn.channelType,
      sessionKey: turn.sessionKey,
      recipientId: turn.recipientId,
      threadId: turn.threadId,
      senderId: turn.senderId,
      admittingRow: turn.admittingRow,
      requestId: turn.requestId,
    );
    final staleWork = await firstTasks.create(
      id: 'stale-queue',
      title: 'Queued',
      description: 'Work',
      autoStart: true,
      origin: origin,
    );
    final staleDraft = await firstTasks.create(id: 'stale-draft', title: 'Draft', description: 'Work', origin: origin);
    final staleReview = await firstTasks.create(
      id: 'stale-review',
      title: 'Review',
      description: 'Work',
      autoStart: true,
      origin: origin,
    );
    await firstTasks.transition(staleReview.id, TaskStatus.running);
    await firstTasks.transition(staleReview.id, TaskStatus.review);
    final legacy = await TaskService(FileTaskRepository(firstStore))
        .create(id: 'legacy', title: 'Legacy', description: 'Work without a recorded origin');
    final allowed = await firstTasks.create(
      id: 'current-draft',
      title: 'Current',
      description: 'Work',
      origin: const RunOrigin(surface: 'api'),
    );
    final marker = File('${home.path}/revoked-bash');
    final definition = WorkflowDefinition(
      name: 'continued',
      description: 'Records any unexpected start',
      steps: [
        WorkflowStep(id: 'mark', name: 'Mark', taskType: WorkflowTaskType.bash, prompts: ["touch '${marker.path}'"]),
      ],
    );
    for (final status in [WorkflowRunStatus.paused, WorkflowRunStatus.running, WorkflowRunStatus.failed]) {
      await firstRuns.insert(
        WorkflowRun(
          id: 'run-${status.name}',
          definitionName: definition.name,
          status: status,
          startedAt: DateTime.utc(2026, 12, 15),
          updatedAt: DateTime.utc(2026, 12, 15),
          definitionJson: definition.toJson(),
          origin: origin,
        ),
      );
    }
    await firstStore.close();

    final rebound = await _workChannels(home, bus, agent: 'helper');
    expect(ChannelDevelopmentAdmission(rebound.currentRowFor).workRefusal(origin), contains('binding'));
    final matching = ChannelDevelopmentAdmission(channels.currentRowFor);
    expect(matching.workRefusal(origin), isNull);
    channels.channelManager!.revokeGroup(ChannelType.googlechat, 'spaces/granted');
    expect(matching.workRefusal(origin), contains('original allowlist row'));

    final reloaded = await _workChannels(home, bus, grant: false);
    final workRefusal = ChannelDevelopmentAdmission(reloaded.currentRowFor).workRefusal;
    final store = await FileExecutionStore.open(storePath);
    addTearDown(store.close);
    final runs = FileWorkflowRunRepository(store);
    final tasks = TaskService(FileTaskRepository(store), workRefusal: workRefusal, workflowRuns: runs);
    var pushbacks = 0;
    final reviews = TaskReviewService(
      tasks: tasks,
      dataDir: home.path,
      pushBackFeedbackDelivery: ({required task, required feedback}) async => pushbacks++,
    );
    final actions = TaskActionService(tasks: tasks, reviewService: reviews);
    final refusal = await actions.start(staleDraft.id);
    expect((refusal as TaskActionRefused).message, contains('development: true'));
    expect((await tasks.get(staleDraft.id))!.status, TaskStatus.draft);
    final legacyRefusal = await actions.start(legacy.id);
    expect((legacyRefusal as TaskActionRefused).message, contains('origin is unverified'));
    final pushBack = await reviews.review(
      staleReview.id,
      'push_back',
      comment: 'Try again',
      trigger: 'web',
      resolver: webReviewResolver,
    );
    expect((pushBack as ReviewActionFailed).message, contains('development: true'));
    expect((await tasks.get(staleReview.id))!.status, TaskStatus.review);
    expect(pushbacks, 0);
    final turns = RecordingChannelTurnManager();
    addTearDown(turns.executions.dispose);
    final sessions = SessionService(baseDir: '${home.path}/execution-sessions');
    final messages = MessageService(baseDir: sessions.baseDir);
    final executor = TaskExecutor(
      services: TaskExecutorServices(
        tasks: tasks,
        sessions: sessions,
        messages: messages,
        artifactCollector: ArtifactCollector(tasks: tasks, sessionsDir: sessions.baseDir, dataDir: home.path),
        workflowRunRepository: runs,
      ),
      runners: TaskExecutorRunners(turns: turns),
      currentDirectory: home.path,
      localRepositoryDir: null,
    );
    expect(await executor.pollOnce(), isFalse);
    expect((await tasks.get(staleWork.id))!.status, TaskStatus.queued);
    expect(await sessions.listSessions(), isEmpty);
    expect(turns.executed, isEmpty);
    final workflows = WorkflowService.lifecycleOnly(
      repository: runs,
      taskService: tasks,
      messageService: messages,
      kvService: KvService(filePath: '${home.path}/kv.json'),
      eventBus: bus,
      dataDir: home.path,
      options: WorkflowServiceOptions(workRefusal: workRefusal),
    );
    addTearDown(workflows.dispose);
    await expectLater(workflows.resume('run-paused'), throwsStateError);
    await expectLater(workflows.retry('run-failed'), throwsStateError);
    await expectLater(
      workflows.requestChanges('run-paused', feedback: 'repeat'),
      throwsA(isA<WorkflowApprovalRefused>()),
    );
    await workflows.recoverIncompleteRuns();
    expect((await runs.getById('run-paused'))!.status, WorkflowRunStatus.paused);
    expect((await runs.getById('run-failed'))!.status, WorkflowRunStatus.failed);
    expect((await runs.getById('run-running'))!.errorMessage, contains('development: true'));
    expect(await marker.exists(), isFalse);
    expect(await actions.start(allowed.id), isA<TaskActionSuccess>());
    final current = await _workChannels(home, bus);
    final currentTasks = TaskService(
      FileTaskRepository(store),
      workRefusal: ChannelDevelopmentAdmission(current.currentRowFor).workRefusal,
      workflowRuns: runs,
    );
    final currentActions = TaskActionService(
      tasks: currentTasks,
      reviewService: TaskReviewService(tasks: currentTasks),
    );
    expect(await currentActions.start(staleDraft.id), isA<TaskActionSuccess>());
    expect((await tasks.get(staleDraft.id))!.origin, origin);
  });
}

Future<ChannelWiring> _workChannels(
  Directory home,
  EventBus bus, {
  bool grant = true,
  String? agent,
  String provider = 'claude',
  String? workspace,
  bool container = false,
  RecordingChannelTurnManager? turns,
  FakeGoogleChatRestClient? rest,
}) async {
  final config = loadDartclawConfig(
    configPath: 'dartclaw.yaml',
    fileReader: (path) => path != 'dartclaw.yaml'
        ? null
        : '''
data_dir: ${home.path}
container:
  enabled: $container
channels:
  debounce_window_ms: 0
  google_chat:
    enabled: true
    group_access: allowlist
    group_allowlist:
      - id: spaces/granted
        development: $grant
        ${agent == null ? '' : 'agent: $agent'}
      - spaces/denied
${agent == null ? '' : 'agent:\n  agents:\n    $agent:\n      prompt: Help with channel tasks'}
''',
    env: {'HOME': home.path},
  );
  await WorkspaceService(dataDir: home.path)
      .prepareManagedAgents([for (final definition in config.agent.definitions) definition.workspace!]);
  final agentWorkspace = workspace == null || agent == null
      ? null
      : AgentWorkspace(agentId: agent, directory: workspace);
  if (agentWorkspace != null) await Directory(agentWorkspace.directory).create(recursive: true);
  final wired = await wireTestChannels(
    config,
    runtimeCwd: home.path,
    eventBus: bus,
    turnManagerGetter: turns == null ? null : () => turns,
    buildAgentBinder: () => ChannelAgentBinder(
      agents: {
        ?agent: AgentDefinition(
          id: agent,
          description: 'fixture',
          prompt: 'fixture',
          provider: provider,
          workspace: agentWorkspace,
          execution: container ? ExecutionMode.container : ExecutionMode.host,
        ),
      },
      policyResolver: ExecutionPolicyResolver(config: config, availableContainerProfiles: const {'workspace'}),
      defaultProviderId: 'claude',
      behavior: BehaviorFileService(workspaceDir: home.path),
    ),
    taskRepository: InMemoryTaskRepository(),
  );
  wired.channels.channelManager!.registerChannel(
    GoogleChatChannel(config: const GoogleChatConfig(enabled: true), restClient: rest ?? FakeGoogleChatRestClient()),
  );
  addTearDown(wired.channels.channelManager!.queue.dispose);
  return wired.channels;
}

TurnProvenance _workTurn(String group) => TurnProvenance.channel(
  channelType: ChannelType.googlechat,
  sessionKey: SessionKey.groupShared(channelType: 'googlechat', groupId: 'spaces/$group'),
  recipientId: 'spaces/$group',
  senderId: 'alice',
  admittingRow: AllowlistRowRef(ChannelType.googlechat, AllowlistKind.group, 'spaces/$group'),
  requestId: 'message-$group',
);
