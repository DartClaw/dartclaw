import 'dart:async';
import 'dart:io';

import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/runtime/harness_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/security_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/channel_development_admission.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_caller_origin.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show DartclawServer, WorkspaceService;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';
import 'package:dartclaw_runtime/src/server.dart' show ServerCoreDeps, ServerTurnDeps;
import 'package:dartclaw_runtime/src/server_composition.dart';

import 'harness_wiring_fixture.dart';

Never _unexpectedExit(int code) => throw StateError('Unexpected exit($code) during harness wiring test');

void main() {
  test('logical-agent session resumes persisted history after storage and worker reconstruction', () async {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_session_restart_');
    final workspace = AgentWorkspace.managed(
      agentId: 'search',
      dataDir: tempDir.path,
      ownerWorkspaceDir: '${tempDir.path}/workspace',
    );
    final config = DartclawConfig(
      server: ServerConfig(dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      // No usable content classifier here (claudeExecutable is not claude), and
      // the product default is now fail-closed. Keep these wiring tests on the
      // old effective posture so a classifier error does not block every handoff;
      // the content-guard test below copyWiths this and still blocks on a verdict.
      security: const SecurityConfig(contentGuardFailOpen: true),
      agent: AgentConfig(
        provider: 'claude',
        definitions: [
          AgentDefinition(
            id: 'search',
            description: 'Search',
            prompt: 'SEARCH PERSONA',
            model: 'sonnet',
            effort: 'low',
            allowedTools: {'file_read', 'memory_read'},
            workspace: workspace,
          ),
        ],
      ),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      gateway: const GatewayConfig(authMode: 'none'),
    );
    await writeWorkspacePromptFiles(config.workspaceDir);
    await WorkspaceService(dataDir: tempDir.path).prepareManagedAgents([workspace]);
    final eventBus = EventBus();
    final createdHarnesses = <TurnContextHarness>[];
    var development = true;
    const row = AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0DEV');
    final requester = TurnProvenance.channel(
      channelType: ChannelType.slack,
      sessionKey: SessionKey.groupShared(channelType: 'slack', groupId: row.rowId),
      recipientId: row.rowId,
      senderId: 'U1',
      requestId: 'original-message',
      admittingRow: row,
    );
    GroupEntry? currentRow(RunOrigin origin) =>
        origin.admittingRow == row ? GroupEntry(id: row.rowId, development: development) : null;
    final workRefusal = ChannelDevelopmentAdmission(currentRow).workRefusal;
    String? replayScope(TurnProvenance? turn) =>
        channelReplayScope(turn?.admittingRow, currentRow(mcpCallerOrigin(turn)), mode: null, profile: null);
    StorageWiring? storage;
    SecurityWiring? security;
    HarnessWiring? harnessWiring;
    Completer<TurnContextHarness>? nextWorker;

    Future<void> wireStorageAndSecurity() async {
      storage = await wireTestStorage(config: config, eventBus: eventBus, exitFn: _unexpectedExit);
      security = await wireTestSecurity(
        config: config,
        dataDir: tempDir.path,
        eventBus: eventBus,
        exitFn: _unexpectedExit,
      );
    }

    Future<void> wireRuntime() async {
      final factory = HarnessFactory()
        ..register('claude', (_) {
          final harness = TurnContextHarness(supportsNoWorkTools: true);
          createdHarnesses.add(harness);
          nextWorker?.complete(harness);
          nextWorker = null;
          return harness;
        });
      late DartclawServer server;
      harnessWiring = await wireTestHarness(
        config: config,
        dataDir: tempDir.path,
        harnessFactory: factory,
        exitFn: _unexpectedExit,
        storage: storage!,
        security: security!,
        eventBus: eventBus,
        serverRefGetter: () => server,
        workRefusal: workRefusal,
        currentChannelReplayScope: replayScope,
      );
      server = composeServer(
        core: ServerCoreDeps(
          sessions: storage!.sessions,
          messages: storage!.messages,
          worker: harnessWiring!.primaryHarness,
          staticDir: tempDir.path,
          config: config,
        ),
        turn: ServerTurnDeps(
          turns: composeServerTurns(
            sessions: storage!.sessions,
            messages: storage!.messages,
            worker: harnessWiring!.primaryHarness,
            behavior: harnessWiring!.behavior,
            executions: harnessWiring!.executions,
            sessionsForTurns: storage!.sessions,
            config: config,
          ),
          executions: harnessWiring!.executions,
        ),
      );
    }

    addTearDown(() async {
      await harnessWiring?.executions.dispose();
      await security?.dispose();
      await storage?.dispose();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    await wireStorageAndSecurity();
    await wireRuntime();
    final spawnFuture = harnessWiring!.logicalAgentSessions.handleSessionsSpawn({
      'agent': 'search',
      'message': 'Remember amber',
    }, provenance: requester);
    await _waitForHarnessCount(createdHarnesses, 2);
    final firstWorker = createdHarnesses.last;
    await firstWorker.turnInvoked;
    final delegated = firstWorker.activeTurnContext!.provenance!;
    expect(delegated.delegated, isTrue);
    expect(
      (delegated.admittingRow, delegated.sessionKey, delegated.senderId, delegated.requestId),
      (row, requester.sessionKey, requester.senderId, requester.requestId),
    );
    firstWorker.emit(ToolUseEvent(toolName: 'file_read', toolId: 'read-1', input: const {'path': 'TOOLS.md'}));
    firstWorker.emit(DeltaEvent('Amber remembered'));
    await pumpEventQueue();
    firstWorker.completeSuccess();
    final handle = (await spawnFuture)['sessionId'] as String;
    final storedSession = await storage!.sessions.getByKey(handle);
    expect(storedSession?.provider, 'claude');
    expect(storedSession?.executionMode, ExecutionMode.host, reason: 'containers are disabled in this deployment');
    expect(storedSession?.securityProfile, isNull, reason: 'host execution pins no container profile');
    expect(storedSession?.workspace, workspace);
    final personalFiles = Directory(workspace.directory).listSync(recursive: true).whereType<File>();
    expect(personalFiles.every((file) => !file.readAsStringSync().contains('Remember amber')), isTrue);

    expect(
      () => AgentWorkspace.requireCurrent(
        sessionId: storedSession!.id,
        agentId: 'search',
        pinned: storedSession.workspace,
        configured: null,
      ),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('Create a new conversation'))),
    );

    await harnessWiring!.executions.dispose();
    harnessWiring = null;
    await security!.dispose();
    security = null;
    await storage!.dispose();
    storage = null;
    createdHarnesses.clear();

    await wireStorageAndSecurity();
    await wireRuntime();
    final reconstructedSession = await storage!.sessions.getByKey(handle);
    expect(reconstructedSession?.provider, 'claude');
    expect(
      reconstructedSession?.executionMode,
      ExecutionMode.host,
      reason: 'the pinned routing survives storage and worker reconstruction',
    );
    expect(reconstructedSession?.securityProfile, isNull);
    final sendFuture = harnessWiring!.logicalAgentSessions.handleSessionsSend({
      'session_id': handle,
      'message': 'What did I ask you to remember?',
    });
    await _waitForHarnessCount(createdHarnesses, 2);
    final reconstructedWorker = createdHarnesses.last;
    await reconstructedWorker.turnInvoked;
    expect(reconstructedWorker.activeTurnContext!.provenance, delegated);
    expect(reconstructedWorker.lastAgentId, 'search');
    expect(reconstructedWorker.lastSystemPrompt, contains('SEARCH PERSONA'));
    expect(reconstructedWorker.lastModel, 'sonnet');
    expect(reconstructedWorker.lastEffort, 'low');
    final input = reconstructedWorker.lastMessages;
    final originals = await storage!.messages.getMessages(reconstructedSession!.id);
    reconstructedWorker.emit(DeltaEvent('Amber'));
    reconstructedWorker.completeSuccess();
    expect((await sendFuture)['content'], contains(containsPair('text', 'Amber')));
    expect(input, [
      {'role': 'user', 'content': '[Channel sender {"id":null}]\nRemember amber'},
      {'role': 'assistant', 'content': 'Amber remembered', admittedCompletionKey: true},
      {'role': 'user', 'content': 'What did I ask you to remember?', admittedRequestIdKey: originals.last.id},
    ]);
    final expectedScope = replayScope(requester);
    expect(expectedScope, isNotNull);
    expect(TurnCompletion.decode(originals[1].metadata)?.channelReplayScope, expectedScope);

    final failureFuture = harnessWiring!.logicalAgentSessions.handleSessionsSend({
      'session_id': handle,
      'message': 'Fail without capturing this turn',
    });
    await _waitForHarnessCount(createdHarnesses, 3);
    final failingWorker = createdHarnesses.last;
    await failingWorker.turnInvoked;
    failingWorker.completeError(StateError('READ_ONLY_AGENT_FAILURE_MARKER'));
    expect((await failureFuture)['isError'], isTrue);
    await pumpEventQueue(times: 20);
    expect(
      [config.workspaceDir, workspace.directory]
          .expand((directory) => Directory(directory).listSync(recursive: true).whereType<File>())
          .every((file) => !file.readAsStringSync().contains('READ_ONLY_AGENT_FAILURE_MARKER')),
      isTrue,
    );
    final before = await storage!.messages.getMessages(reconstructedSession.id);
    development = false;
    final denied = await harnessWiring!.logicalAgentSessions.handleSessionsSend({
      'session_id': handle,
      'message': 'Revoked request',
    });
    expect(denied['isError'], isTrue);
    expect(denied['content'].toString(), contains('development: true'));
    expect(createdHarnesses, hasLength(3));
    expect(
      (await storage!.messages.getMessages(reconstructedSession.id)).map((message) => message.id),
      before.map((message) => message.id),
    );

    development = true;
    final revokedDuringCreation = eventBus.on<SessionCreatedEvent>().listen((event) {
      if (event.sessionType == SessionType.logicalAgent.name) development = false;
    });
    addTearDown(revokedDuringCreation.cancel);
    final unexpectedWorker = nextWorker = Completer<TurnContextHarness>();
    unawaited(
      unexpectedWorker.future.then((worker) async {
        await worker.turnInvoked;
        worker.completeSuccess(const TurnResult(finalText: 'Unexpected answer'));
      }),
    );
    final racedSpawn = await harnessWiring!.logicalAgentSessions
        .handleSessionsSpawn({'agent': 'search', 'message': 'Revoked during session creation'}, provenance: requester)
        .timeout(const Duration(seconds: 5));
    expect(development, isFalse);
    expect(racedSpawn['isError'], isTrue, reason: racedSpawn.toString());
    expect(racedSpawn['content'].toString(), contains('development: true'));
    expect(createdHarnesses, hasLength(3));
  });
}

Future<void> _waitForHarnessCount(List<FakeAgentHarness> harnesses, int count) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (harnesses.length != count && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(harnesses, hasLength(count));
}
