import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnRunner;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show FakeProjectService, InMemoryTaskRepository, RecordingGitRunner, openPreparedTaskBackend;
import 'package:dartclaw_workflow/testing.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart' show Request, Response;
import 'package:test/test.dart';
import 'package:dartclaw_runtime/src/server.dart'
    show ServerCoreDeps, ServerObservabilityDeps, ServerTaskDeps, ServerTurnDeps, ServerWebDeps;
import 'package:dartclaw_runtime/src/server_composition.dart';

import 'api/workflow_test_support.dart';
import 'runs/waiting_records_test_support.dart';
import 'test_utils.dart';
import 'execution_coordinator_test_support.dart';

// ---------------------------------------------------------------------------
// FakeWorkerService
// ---------------------------------------------------------------------------

class FakeWorkerService implements AgentHarness {
  @override
  String skillActivationLine(String skill) => "Use the '$skill' skill.";

  final _eventsCtrl = StreamController<BridgeEvent>.broadcast();
  Completer<TurnResult>? _turnCompleter;
  final Completer<void> _turnStarted = Completer<void>();
  bool cancelCalled = false;
  bool stopCalled = false;
  bool disposeCalled = false;

  @override
  bool get supportsCostReporting => true;

  @override
  bool get supportsToolApproval => true;

  @override
  bool get supportsStreaming => true;

  @override
  bool get supportsCachedTokens => false;

  @override
  bool get supportsSessionContinuity => false;

  @override
  bool get supportsPreCompactHook => false;

  @override
  PromptStrategy get promptStrategy => PromptStrategy.replace;

  @override
  WorkerState get state => WorkerState.idle;

  @override
  bool get isRootProcessTerminationConfirmed => true;

  @override
  bool get supportsStructuredOutput => false;

  @override
  bool get supportsOutputSchemaConstraint => false;

  @override
  bool get supportsNoWorkTools => false;

  @override
  bool get supportsProviderSessionResume => false;

  @override
  Stream<BridgeEvent> get events => _eventsCtrl.stream;

  @override
  Future<void> start() async {}

  @override
  Future<TurnResult> turn({
    required String sessionId,
    required List<Map<String, dynamic>> messages,
    required String systemPrompt,
    String? agentId,
    Map<String, dynamic>? mcpServers,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? directory,
    String? model,
    String? effort,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
  }) {
    _turnCompleter = Completer<TurnResult>();
    if (!_turnStarted.isCompleted) {
      _turnStarted.complete();
    }
    return _turnCompleter!.future;
  }

  @override
  Future<void> resetSessionContinuity(String sessionId) async {}

  @override
  Future<void> cancel() async {
    cancelCalled = true;
    _turnCompleter?.completeError(StateError('Cancelled'));
  }

  @override
  Future<void> stop() async {
    stopCalled = true;
  }

  @override
  Future<void> dispose() async {
    disposeCalled = true;
    if (!_eventsCtrl.isClosed) await _eventsCtrl.close();
  }

  void completeSuccess() => _turnCompleter?.complete(const TurnResult());
  Future<void> get turnStarted => _turnStarted.future;
  bool get hasTurnStarted => _turnStarted.isCompleted;
  Future<void> closeEvents() => _eventsCtrl.close();
}

class _TestDashboardPage extends DashboardPage {
  new({this.routePath = '/custom-dashboard'});

  final String routePath;

  @override
  String get route => routePath;

  @override
  String get title => 'Custom';

  @override
  String get navGroup => 'extension';

  @override
  Future<Response> handler(Request request, PageContext context) async {
    return Response.ok('custom dashboard');
  }
}

RunnerObserver _buildRunnerObserver(FakeWorkerService worker, MessageService messages) {
  final runner = TurnRunner(
    turnLimits: const TurnLimitsConfig.defaults(),
    harness: worker,
    messages: messages,
    behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
  );
  return RunnerObserver(executions: coordinatorForRunners([runner]));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

late String _staticDirPath;

void main() {
  setUpAll(() async {
    initTemplates(await resolveTemplatesDir());
    _staticDirPath = await resolveStaticDir();
  });
  tearDownAll(() => resetTemplates());

  late Directory tempDir;
  late SessionService sessions;
  late MessageService messages;
  late FakeWorkerService worker;
  late DartclawServer server;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_runtime_test_');
    sessions = SessionService(baseDir: tempDir.path);
    messages = MessageService(baseDir: tempDir.path);
    worker = FakeWorkerService();
    server = composeServer(
      core: ServerCoreDeps(sessions: sessions, messages: messages, worker: worker, staticDir: _staticDirPath),
      turn: ServerTurnDeps(
        turns: composeServerTurns(
          sessions: sessions,
          messages: messages,
          worker: worker,
          behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        ),
      ),
    );
  });

  tearDown(() async {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('unknown routes retain a styled 404 response', () async {
    final response = await server.handler(Request('GET', Uri.parse('http://localhost/nonexistent-page')));
    final body = await response.readAsString();

    expect(response.statusCode, 404);
    expect(response.headers['content-type'], startsWith('text/html'));
    expect(body, contains('Page Not Found'));
    expect(body, contains('class="error-code t-display text-overlay"'));
    expect(body, isNot(contains('class="error-code t-display text-gradient"')));
    expect(body, contains('href="/"'));
  });

  test('the 404 rail carries no chat list, so it neither claims no chats nor starts the inbox refresh', () async {
    await sessions.createSession();

    final response = await server.handler(Request('GET', Uri.parse('http://localhost/nonexistent-page')));
    final body = await response.readAsString();

    expect(response.statusCode, 404);
    expect(body, contains('id="sidebar"'));
    // The shell controller runs the inbox refresh for any rail with a chat list;
    // one rendered without rows would refetch this 404 and fail.
    expect(body, isNot(matches(RegExp(r'<[^>!]*\sdata-inbox-list[\s=>]'))));
    expect(body, isNot(contains('No chats yet')));
  });

  test('session reset reaches the reset service the server was composed with', () async {
    final resetServer = composeServer(
      core: ServerCoreDeps(
        sessions: sessions,
        messages: messages,
        worker: worker,
        staticDir: _staticDirPath,
        resetService: SessionResetService(sessions: sessions, messages: messages, resetHour: -1),
      ),
      turn: ServerTurnDeps(
        turns: composeServerTurns(
          sessions: sessions,
          messages: messages,
          worker: worker,
          behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        ),
      ),
    );
    addTearDown(resetServer.shutdown);
    final session = await sessions.createSession();
    await messages.insertMessage(sessionId: session.id, role: 'user', content: 'before reset');

    final response = await resetServer.handler(
      Request('POST', Uri.parse('http://localhost/api/sessions/${session.id}/reset')),
    );

    expect(response.statusCode, 200, reason: await response.readAsString());
    expect(await messages.getMessages(session.id), isEmpty);
  });

  test('workflow-enabled server sends slash-prefixed text through the normal turn path', () async {
    final sessionDataDir = p.join(tempDir.path, 'slash-data');
    final localSessions = SessionService(baseDir: sessionDataDir);
    final localMessages = MessageService(baseDir: sessionDataDir);
    final localWorker = FakeWorkerService();
    final eventBus = EventBus();
    final tasks = TaskService(InMemoryTaskRepository(), eventBus: eventBus);
    final workflows = FakeWorkflowService(taskService: tasks, eventBus: eventBus, dataDir: tempDir.path);
    final localServer = composeServer(
      core: ServerCoreDeps(
        sessions: localSessions,
        messages: localMessages,
        worker: localWorker,
        staticDir: _staticDirPath,
      ),
      turn: ServerTurnDeps(
        turns: composeServerTurns(
          sessions: localSessions,
          messages: localMessages,
          worker: localWorker,
          behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        ),
      ),
      web: ServerWebDeps(workflowService: workflows, workflowDefinitionSource: InMemoryDefinitionSource(const [])),
    );
    addTearDown(() async {
      await localServer.shutdown();
      await workflows.dispose();
      await tasks.dispose();
      await eventBus.dispose();
    });
    final session = await localSessions.createSession();

    final response = await localServer.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/sessions/${session.id}/send'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({'message': '/workflow list'}),
      ),
    );

    final responseBody = await response.readAsString();
    expect(response.statusCode, 200, reason: responseBody);
    await localWorker.turnStarted.timeout(const Duration(seconds: 2));
    expect((await localMessages.getMessages(session.id)).single.content, '/workflow list');
    expect(workflows.startCalls, 0);
    localWorker.completeSuccess();
    await localServer.turns.waitForCompletion(session.id);
  });

  test('the session routes render the rail with the Work group count over the composed services', () async {
    final records = WaitingRecords();
    await records.seed();
    final chatDir = p.join(tempDir.path, 'work-count');
    final localSessions = SessionService(baseDir: chatDir);
    final localMessages = MessageService(baseDir: chatDir);
    final localWorker = FakeWorkerService();
    final localServer = composeServer(
      core: ServerCoreDeps(
        sessions: localSessions,
        messages: localMessages,
        worker: localWorker,
        staticDir: _staticDirPath,
      ),
      turn: ServerTurnDeps(
        turns: composeServerTurns(
          sessions: localSessions,
          messages: localMessages,
          worker: localWorker,
          behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        ),
      ),
      tasks: ServerTaskDeps(
        taskService: records.tasks,
        worktreeManager: WorktreeManager(
          dataDir: chatDir,
          projectDir: chatDir,
          processRunner: RecordingGitRunner().run,
        ),
        taskFileGuard: TaskFileGuard(),
        runnerObserver: _buildRunnerObserver(localWorker, localMessages),
        mergeExecutor: MergeExecutor(projectDir: chatDir, gitPort: FakeGitGateway()..initWorktree(chatDir)),
        eventBus: records.eventBus,
      ),
      observability: ServerObservabilityDeps(eventBus: records.eventBus),
      web: ServerWebDeps(
        workflowService: records.workflows,
        workflowDefinitionSource: InMemoryDefinitionSource(const []),
      ),
    );
    addTearDown(() async {
      await localServer.shutdown();
      await records.dispose();
      await records.eventBus.dispose();
    });
    final session = await localSessions.createSession();

    // The session routes re-render the rail with their own builder, here on archive.
    final response = await localServer.handler(
      Request('POST', Uri.parse('http://localhost/api/sessions/${session.id}/archive')),
    );
    final html = await response.readAsString();

    expect(response.statusCode, 200, reason: html);
    final workNav = html.substring(html.indexOf('<nav id="sidebar-work-nav"'));
    expect(RegExp(r'<span class="nav-badge" data-waiting-count[^>]*>3</span>').hasMatch(workNav), isTrue);
  });

  group('MCP route exposure', () {
    DartclawServer buildServer({required String host, required bool authEnabled, String? gatewayToken}) =>
        composeServer(
          core: ServerCoreDeps(
            sessions: sessions,
            messages: messages,
            worker: worker,
            staticDir: _staticDirPath,
            authEnabled: authEnabled,
            gatewayToken: gatewayToken,
            config: DartclawConfig(
              server: ServerConfig(host: host, dataDir: tempDir.path),
            ),
          ),
          turn: ServerTurnDeps(
            turns: composeServerTurns(
              sessions: sessions,
              messages: messages,
              worker: worker,
              behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
              config: DartclawConfig(
                server: ServerConfig(host: host, dataDir: tempDir.path),
              ),
            ),
          ),
        );

    Request initializeRequest({String? token}) => Request(
      'POST',
      Uri.parse('http://localhost/mcp'),
      body: jsonEncode({'jsonrpc': '2.0', 'method': 'initialize', 'id': 1}),
      headers: {
        'host': 'localhost',
        'content-type': 'application/json',
        if (token != null) 'authorization': 'Bearer $token',
      },
    );

    test('authentication-disabled loopback server mounts the standard MCP endpoint', () async {
      server = buildServer(host: 'localhost', authEnabled: false);

      final response = await server.handler(initializeRequest());

      expect(response.statusCode, 200);
    });

    test('authentication-enabled MCP route still requires its bearer', () async {
      server = buildServer(host: '0.0.0.0', authEnabled: true, gatewayToken: 'test-token');

      final response = await server.handler(initializeRequest());

      expect(response.statusCode, 401);
    });

    test('authentication-disabled non-loopback server rejects unsafe MCP requests', () async {
      server = buildServer(host: '0.0.0.0', authEnabled: false);

      final response = await server.handler(initializeRequest());

      expect(response.statusCode, 403);
    });
  });

  test('the request log redacts bearer secrets carried in the query string', () async {
    final config = DartclawConfig(
      server: ServerConfig(host: 'localhost', dataDir: tempDir.path),
    );
    server = composeServer(
      core: ServerCoreDeps(
        sessions: sessions,
        messages: messages,
        worker: worker,
        staticDir: _staticDirPath,
        authEnabled: false,
        config: config,
      ),
      turn: ServerTurnDeps(
        turns: composeServerTurns(
          sessions: sessions,
          messages: messages,
          worker: worker,
          behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
          config: config,
        ),
      ),
    );
    final logged = <String>[];
    final sub = Logger('HTTP').onRecord.listen((record) => logged.add(record.message));
    addTearDown(sub.cancel);

    for (final query in ['token=gw-secret&view=1', 't=link-secret', 'secret=hook-secret']) {
      await server.handler(Request('GET', Uri.parse('http://localhost/health?$query'), headers: {'host': 'localhost'}));
    }

    final log = logged.join('\n');
    expect(log, isNot(anyOf(contains('gw-secret'), contains('link-secret'), contains('hook-secret'))));
    expect(log, allOf(contains('token=REDACTED&view=1'), contains('t=REDACTED'), contains('secret=REDACTED')));
  });

  test('authentication-disabled run-now rejects cross-origin browser requests', () async {
    final turns = composeServerTurns(
      sessions: sessions,
      messages: messages,
      worker: worker,
      behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
    );
    final schedule = ScheduleService(
      turns: turns,
      sessions: sessions,
      jobs: [
        ScheduledJob(
          id: 'memory-journal',
          prompt: 'Journal memory',
          scheduleType: ScheduleType.cron,
          cronExpression: CronExpression.parse('0 22 * * *'),
        ),
      ],
    )..start();
    addTearDown(schedule.stop);
    server = composeServer(
      core: ServerCoreDeps(
        sessions: sessions,
        messages: messages,
        worker: worker,
        staticDir: _staticDirPath,
        runtimeConfig: RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false),
        authEnabled: false,
      ),
      turn: ServerTurnDeps(turns: turns),
      observability: ServerObservabilityDeps(scheduleService: schedule),
    );

    final response = await server.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/scheduling/jobs/memory-journal/run'),
        headers: {'host': 'localhost', 'origin': 'https://attacker.example'},
      ),
    );

    expect(response.statusCode, 403);
    expect(worker.hasTurnStarted, isFalse);
  });

  group('core dataDir wiring', () {
    test('config API writes restart state under core dataDir, not config.server.dataDir', () async {
      final coreDataDir = Directory(p.join(tempDir.path, 'core-data'))..createSync();
      final configDataDir = Directory(p.join(tempDir.path, 'config-data'))..createSync();
      final configPath = p.join(tempDir.path, 'dartclaw.yaml');
      File(configPath).writeAsStringSync('port: 3000\nhost: localhost\n');
      final config = DartclawConfig(server: ServerConfig(dataDir: configDataDir.path));
      final localSessions = SessionService(baseDir: p.join(tempDir.path, 'config-api-sessions'));
      final localMessages = MessageService(baseDir: p.join(tempDir.path, 'config-api-messages'));
      final localWorker = FakeWorkerService();
      final turns = composeServerTurns(
        sessions: localSessions,
        messages: localMessages,
        worker: localWorker,
        behavior: BehaviorFileService(workspaceDir: p.join(tempDir.path, 'config-api-workspace')),
        config: config,
      );
      final writer = ConfigWriter(configPath: configPath);
      final sse = SseBroadcast();
      final localServer = composeServer(
        core: ServerCoreDeps(
          sessions: localSessions,
          messages: localMessages,
          worker: localWorker,
          dataDir: coreDataDir.path,
          staticDir: _staticDirPath,
          authEnabled: false,
          config: config,
          configWriter: writer,
          runtimeConfig: RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true),
          restartService: RestartService(turns: turns, exit: (_) {}),
        ),
        turn: ServerTurnDeps(turns: turns),
        observability: ServerObservabilityDeps(sseBroadcast: sse),
      );
      addTearDown(localServer.shutdown);

      final response = await localServer.handler(
        Request(
          'PATCH',
          Uri.parse('http://localhost/api/config'),
          headers: {'content-type': 'application/json', 'host': 'localhost'},
          body: jsonEncode({'port': 3001}),
        ),
      );

      expect(response.statusCode, equals(200));
      expect(File(p.join(coreDataDir.path, 'restart.pending')).existsSync(), isTrue);
      expect(File(p.join(configDataDir.path, 'restart.pending')).existsSync(), isFalse);
    });

    test('GitHub delivery store opens under core dataDir, not config.server.dataDir', () async {
      final coreDataDir = Directory(p.join(tempDir.path, 'core-data'))..createSync();
      final configDataDir = Directory(p.join(tempDir.path, 'config-data'))..createSync();
      final config = DartclawConfig(
        server: ServerConfig(dataDir: configDataDir.path),
        extensions: const {'github': GitHubWebhookConfig(enabled: true, webhookSecret: 'secret')},
      );
      final localSessions = SessionService(baseDir: p.join(tempDir.path, 'github-sessions'));
      final localMessages = MessageService(baseDir: p.join(tempDir.path, 'github-messages'));
      final localWorker = FakeWorkerService();
      final turns = composeServerTurns(
        sessions: localSessions,
        messages: localMessages,
        worker: localWorker,
        behavior: BehaviorFileService(workspaceDir: p.join(tempDir.path, 'github-workspace')),
        config: config,
      );
      final workflowEvents = EventBus();
      final workflowTasks = TaskService(InMemoryTaskRepository(), eventBus: workflowEvents);
      final workflows = FakeWorkflowService(
        taskService: workflowTasks,
        eventBus: workflowEvents,
        dataDir: coreDataDir.path,
      );
      final localServer = composeServer(
        core: ServerCoreDeps(
          sessions: localSessions,
          messages: localMessages,
          worker: localWorker,
          dataDir: coreDataDir.path,
          staticDir: _staticDirPath,
          authEnabled: false,
          config: config,
        ),
        turn: ServerTurnDeps(turns: turns),
        web: ServerWebDeps(workflowService: workflows, workflowDefinitionSource: InMemoryDefinitionSource(const [])),
      );
      addTearDown(() async {
        await localServer.shutdown();
        await workflows.dispose();
        await workflowTasks.dispose();
        await workflowEvents.dispose();
      });

      final response = await localServer.handler(
        Request(
          'POST',
          Uri.parse('http://localhost/webhook/github'),
          headers: {
            'content-type': 'application/json',
            'x-github-event': 'pull_request',
            'x-github-delivery': 'delivery-1',
            'x-hub-signature-256': 'sha256=wrong',
            'host': 'localhost',
          },
          body: '{}',
        ),
      );

      expect(response.statusCode, equals(403));
      expect(Directory(p.join(coreDataDir.path, 'webhook_deliveries')).existsSync(), isTrue);
      expect(Directory(p.join(configDataDir.path, 'webhook_deliveries')).existsSync(), isFalse);
    });
  });

  group('shutdown', () {
    test('cancels active turn then stops worker', () async {
      final session = await sessions.createSession();
      final sessionId = session.id;

      final handler = server.handler;

      // Start a turn and keep it active while shutdown runs.
      unawaited(
        Future(() async {
          await handler(
            Request(
              'POST',
              Uri.parse('http://localhost/api/sessions/$sessionId/send'),
              body: '{"message": "hello"}',
              headers: {'content-type': 'application/json'},
            ),
          );
        }),
      );

      await worker.turnStarted;

      await server.shutdown();

      expect(worker.cancelCalled, isTrue, reason: 'shutdown should cancel active turns');
      expect(worker.disposeCalled, isTrue, reason: 'shutdown should dispose the worker');
    });

    test('stops worker when no turns are active', () async {
      await server.shutdown();

      expect(worker.cancelCalled, isFalse, reason: 'no active turns to cancel');
      expect(worker.disposeCalled, isTrue, reason: 'worker.dispose() always called');
    });

    test('does not cancel after turn already completed', () async {
      final session = await sessions.createSession();
      final sessionId = session.id;

      final handler = server.handler;

      final sendFuture = handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/sessions/$sessionId/send'),
          body: '{"message": "hi"}',
          headers: {'content-type': 'application/json'},
        ),
      );
      await worker.turnStarted;
      worker.completeSuccess();
      await server.turns.waitForCompletion(sessionId);
      await sendFuture;
      // Drain trailing teardown microtasks so the active-turn set is fully
      // released before shutdown inspects it; otherwise shutdown can observe a
      // not-yet-released turn and cancel it (a timing flake seen on CI).
      await pumpEventQueue();

      await server.shutdown();

      expect(worker.cancelCalled, isFalse, reason: 'no active turn to cancel after completion');
      expect(worker.disposeCalled, isTrue, reason: 'worker.dispose() always called');
    });
  });

  group('registerDashboardPage', () {
    test('serves registered page routes and adds them to sidebar nav', () async {
      server.registerDashboardPage(_TestDashboardPage());
      final session = await sessions.createSession();
      final handler = server.handler;

      final pageRes = await handler(Request('GET', Uri.parse('http://localhost/custom-dashboard')));
      final pageBody = await pageRes.readAsString();
      expect(pageRes.statusCode, equals(200));
      expect(pageBody, contains('custom dashboard'));

      final sessionRes = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final sessionBody = await sessionRes.readAsString();
      expect(sessionRes.statusCode, equals(200));
      expect(sessionBody, contains('/custom-dashboard'));
      expect(sessionBody, contains('Custom'));
      expect(sessionBody, contains('Extensions'));
    });

    test('still allows registration after the handler is built but before first request', () async {
      final _ = server.handler;
      server.registerDashboardPage(_TestDashboardPage(routePath: '/late-dashboard'));

      final response = await server.handler(Request('GET', Uri.parse('http://localhost/late-dashboard')));

      expect(response.statusCode, equals(200));
      expect(await response.readAsString(), contains('custom dashboard'));
    });

    test('throws after the server starts serving requests', () async {
      final handler = server.handler;
      await handler(Request('GET', Uri.parse('http://localhost/')));

      expect(
        () => server.registerDashboardPage(_TestDashboardPage(routePath: '/late-dashboard')),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('task route wiring', () {
    late TaskService taskService;
    late EventBus eventBus;
    late WorktreeManager worktreeManager;
    late TaskFileGuard taskFileGuard;
    late MergeExecutor mergeExecutor;
    late RunnerObserver runnerObserver;
    late String configDataDir;

    setUp(() async {
      configDataDir = p.join(tempDir.path, 'config-data');
      taskService = TaskService(InMemoryTaskRepository());
      eventBus = EventBus();
      worktreeManager = WorktreeManager(
        dataDir: tempDir.path,
        projectDir: tempDir.path,
        processRunner: RecordingGitRunner().run,
      );
      taskFileGuard = TaskFileGuard();
      final gitGateway = FakeGitGateway()..initWorktree(tempDir.path);
      mergeExecutor = MergeExecutor(projectDir: tempDir.path, gitPort: gitGateway);
      runnerObserver = _buildRunnerObserver(worker, messages);
      server = composeServer(
        core: ServerCoreDeps(
          sessions: sessions,
          messages: messages,
          worker: worker,
          dataDir: tempDir.path,
          staticDir: _staticDirPath,
          gatewayToken: 'test-token',
          tokenService: TokenService(token: 'test-token'),
          config: DartclawConfig(server: ServerConfig(dataDir: configDataDir)),
        ),
        turn: ServerTurnDeps(
          turns: composeServerTurns(
            sessions: sessions,
            messages: messages,
            worker: worker,
            behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
            eventBus: eventBus,
          ),
        ),
        tasks: ServerTaskDeps(
          taskService: taskService,
          worktreeManager: worktreeManager,
          taskFileGuard: taskFileGuard,
          runnerObserver: runnerObserver,
          mergeExecutor: mergeExecutor,
          eventBus: eventBus,
        ),
        observability: ServerObservabilityDeps(eventBus: eventBus),
      );
    });

    tearDown(() async {
      await eventBus.dispose();
      await taskService.dispose();
    });

    test('search inspection shares authentication and reports missing wiring after authentication', () async {
      final uri = Uri.parse('http://localhost/api/search/inspect');
      final body = jsonEncode({'corpus': 'memory', 'query': 'needle'});
      expect((await server.handler(Request('POST', uri, body: body))).statusCode, 401);
      final response = await server.handler(
        Request('POST', uri, body: body, headers: {'authorization': 'Bearer test-token'}),
      );
      expect(response.statusCode, 503);
      expect((jsonDecode(await response.readAsString()) as Map)['error']['code'], 'SEARCH_INSPECTION_UNAVAILABLE');
    });

    test('task routes are mounted behind auth middleware', () async {
      final response = await server.handler(Request('GET', Uri.parse('http://localhost/api/tasks')));

      expect(response.statusCode, equals(401));
      final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
      expect(body['error'], 'Unauthorized');
    });

    test('authorized requests can reach mounted task routes', () async {
      final response = await server.handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/tasks'),
          body: jsonEncode({
            'title': 'Task from server',
            'description': 'Describe the work',
            'configJson': {'needsWorktree': false},
          }),
          headers: {'content-type': 'application/json', 'authorization': 'Bearer test-token'},
        ),
      );

      expect(response.statusCode, equals(201));
      final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
      expect(body['status'], 'draft');
    });

    test('a JSON 404 of an API route reaches the client as JSON', () async {
      final workflows = FakeWorkflowService(taskService: taskService, eventBus: eventBus, dataDir: tempDir.path);
      addTearDown(workflows.dispose);
      final withWorkflows = composeServer(
        core: ServerCoreDeps(
          sessions: sessions,
          messages: messages,
          worker: worker,
          dataDir: tempDir.path,
          staticDir: _staticDirPath,
        ),
        turn: ServerTurnDeps(
          turns: composeServerTurns(
            sessions: sessions,
            messages: messages,
            worker: worker,
            behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
          ),
        ),
        tasks: ServerTaskDeps(
          taskService: taskService,
          worktreeManager: worktreeManager,
          taskFileGuard: taskFileGuard,
          runnerObserver: runnerObserver,
          mergeExecutor: mergeExecutor,
          eventBus: eventBus,
        ),
        observability: ServerObservabilityDeps(eventBus: eventBus),
        web: ServerWebDeps(
          workflowService: workflows,
          workflowDefinitionSource: InMemoryDefinitionSource(const []),
          workflowRunControl: testRunControl(workflows),
        ),
      );

      for (final (path, code, message) in [
        ('/api/workflows/definitions/nope', 'DEFINITION_NOT_FOUND', 'Workflow definition not found: nope'),
        ('/api/workflows/runs/nope/events', 'WORKFLOW_RUN_NOT_FOUND', 'Workflow run not found: nope'),
        ('/api/tasks/nope', 'TASK_NOT_FOUND', 'Task not found'),
        ('/api/runners/99', 'RUNNER_NOT_FOUND', 'Runner not found: 99'),
      ]) {
        final response = await withWorkflows.handler(Request('GET', Uri.parse('http://localhost$path')));

        expect(response.statusCode, 404, reason: path);
        expect(response.headers['content-type'], startsWith('application/json'), reason: path);
        expect(jsonDecode(await response.readAsString()), {
          'error': {'code': code, 'message': message},
        });
      }
    });

    test('container-mode local-path registration is judged against the _local directory', () async {
      final runtimeRoot = Directory(p.join(tempDir.path, 'runtime-repo'))..createSync();
      final outside = Directory(p.join(tempDir.path, 'elsewhere'))..createSync();
      final dataDir = Directory(p.join(runtimeRoot.path, '.dartclaw-example'))..createSync();
      final containerServer = composeServer(
        core: ServerCoreDeps(
          sessions: sessions,
          messages: messages,
          worker: worker,
          dataDir: dataDir.path,
          staticDir: _staticDirPath,
          gatewayToken: 'test-token',
          tokenService: TokenService(token: 'test-token'),
          config: DartclawConfig(
            server: ServerConfig(dataDir: configDataDir),
            container: const ContainerConfig(enabled: true, image: 'dartclaw-agent:test'),
            projects: const ProjectConfig(allowApiLocalPath: true),
          ),
        ),
        turn: ServerTurnDeps(
          turns: composeServerTurns(
            sessions: sessions,
            messages: messages,
            worker: worker,
            behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
            eventBus: eventBus,
          ),
        ),
        tasks: ServerTaskDeps(
          taskService: taskService,
          worktreeManager: worktreeManager,
          taskFileGuard: taskFileGuard,
          runnerObserver: runnerObserver,
          mergeExecutor: mergeExecutor,
          projectService: FakeProjectService(
            localProject: Project(
              id: '_local',
              name: 'runtime-repo',
              remoteUrl: '',
              localPath: runtimeRoot.path,
              defaultBranch: 'main',
              status: ProjectStatus.ready,
              createdAt: DateTime.utc(2026, 10, 14),
            ),
          ),
          eventBus: eventBus,
        ),
        observability: ServerObservabilityDeps(eventBus: eventBus),
      );
      Future<Response> register(String localPath, {String name = 'Local App'}) async => containerServer.handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/projects'),
          body: jsonEncode({'name': name, 'localPath': localPath}),
          headers: {'content-type': 'application/json', 'authorization': 'Bearer test-token'},
        ),
      );

      final inside = await register(p.join(runtimeRoot.path, 'checkout'));
      expect(inside.statusCode, 201);

      final inDataDir = await register(p.join(dataDir.path, 'checkout'), name: 'Data Dir App');
      expect(inDataDir.statusCode, 400);
      final dataDirError =
          (jsonDecode(await inDataDir.readAsString()) as Map<String, dynamic>)['error'] as Map<String, dynamic>;
      expect(dataDirError['code'], 'LOCAL_PATH_NOT_MOUNTABLE');

      final refused = await register(p.join(outside.path, 'checkout'));
      expect(refused.statusCode, 400);
      final error = (jsonDecode(await refused.readAsString()) as Map<String, dynamic>)['error'] as Map<String, dynamic>;
      expect(error['code'], 'LOCAL_PATH_NOT_MOUNTABLE');
      final mountRoots = ((error['details'] as Map<String, dynamic>)['mountRoots'] as List<dynamic>).cast<String>();
      expect(mountRoots, contains(runtimeRoot.resolveSymbolicLinksSync()));
      expect(mountRoots, isNot(contains(Directory.current.resolveSymbolicLinksSync())));
    });

    test('container-mode local-path registration refuses the workspace in either data-directory layout', () async {
      for (final nested in [false, true]) {
        final layout = nested ? 'nested' : 'standalone';
        final runtimeRoot = Directory(p.join(tempDir.path, 'workspace-rule-$layout', 'runtime-repo'))
          ..createSync(recursive: true);
        final dataDir = Directory(
          nested
              ? p.join(runtimeRoot.path, '.dartclaw-example')
              : p.join(tempDir.path, 'workspace-rule-$layout', 'state'),
        )..createSync(recursive: true);
        final containerServer = composeServer(
          core: ServerCoreDeps(
            sessions: sessions,
            messages: messages,
            worker: worker,
            dataDir: dataDir.path,
            staticDir: _staticDirPath,
            gatewayToken: 'test-token',
            tokenService: TokenService(token: 'test-token'),
            config: DartclawConfig(
              server: ServerConfig(dataDir: dataDir.path),
              container: const ContainerConfig(enabled: true, image: 'dartclaw-agent:test'),
              projects: const ProjectConfig(allowApiLocalPath: true),
            ),
          ),
          turn: ServerTurnDeps(
            turns: composeServerTurns(
              sessions: sessions,
              messages: messages,
              worker: worker,
              behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
              eventBus: eventBus,
            ),
          ),
          tasks: ServerTaskDeps(
            taskService: taskService,
            worktreeManager: worktreeManager,
            taskFileGuard: taskFileGuard,
            runnerObserver: runnerObserver,
            mergeExecutor: mergeExecutor,
            projectService: FakeProjectService(
              localProject: Project(
                id: '_local',
                name: 'runtime-repo',
                remoteUrl: '',
                localPath: runtimeRoot.path,
                defaultBranch: 'main',
                status: ProjectStatus.ready,
                createdAt: DateTime.utc(2026, 11, 20),
              ),
            ),
            eventBus: eventBus,
          ),
          observability: ServerObservabilityDeps(eventBus: eventBus),
        );
        Future<Response> register(String localPath, String name) async => containerServer.handler(
          Request(
            'POST',
            Uri.parse('http://localhost/api/projects'),
            body: jsonEncode({'name': name, 'localPath': localPath}),
            headers: {'content-type': 'application/json', 'authorization': 'Bearer test-token'},
          ),
        );

        final inWorkspace = await register(p.join(dataDir.path, 'workspace', 'checkout'), 'Workspace $layout');
        expect(inWorkspace.statusCode, 400, reason: layout);
        final error =
            (jsonDecode(await inWorkspace.readAsString()) as Map<String, dynamic>)['error'] as Map<String, dynamic>;
        expect(error['code'], 'LOCAL_PATH_NOT_MOUNTABLE', reason: layout);

        final inClones = await register(p.join(dataDir.path, 'projects', 'checkout'), 'Clones $layout');
        expect(inClones.statusCode, 201, reason: layout);
      }
    });

    test('task artifact usage reads the core dataDir instead of config.server.dataDir', () async {
      final create = await server.handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/tasks'),
          body: jsonEncode({'title': 'Artifact task', 'description': 'Prove the task route dependency'}),
          headers: {'content-type': 'application/json', 'authorization': 'Bearer test-token'},
        ),
      );
      final created = jsonDecode(await create.readAsString()) as Map<String, dynamic>;
      final taskId = created['id'] as String;
      final coreArtifacts = Directory(p.join(tempDir.path, 'tasks', taskId, 'artifacts'))..createSync(recursive: true);
      File(p.join(coreArtifacts.path, 'core.txt')).writeAsStringSync('123456');
      final configArtifacts = Directory(p.join(configDataDir, 'tasks', taskId, 'artifacts'))
        ..createSync(recursive: true);
      File(p.join(configArtifacts.path, 'config.txt')).writeAsStringSync('wrong-size');

      final response = await server.handler(
        Request(
          'GET',
          Uri.parse('http://localhost/api/tasks/$taskId'),
          headers: {'authorization': 'Bearer test-token'},
        ),
      );
      final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

      expect(response.statusCode, equals(200));
      expect(body['artifactDiskBytes'], equals(6));
    });

    test('authorized requests can reach mounted task SSE route', () async {
      final response = await server.handler(
        Request('GET', Uri.parse('http://localhost/api/tasks/events'), headers: {'authorization': 'Bearer test-token'}),
      );

      expect(response.statusCode, equals(200));
      expect(response.headers['content-type'], equals('text/event-stream'));
    });
  });

  group('runtime service validation', () {
    test('throws when taskService is enabled without required task runtime services', () async {
      final taskService = TaskService(InMemoryTaskRepository());
      final eventBus = EventBus();
      addTearDown(eventBus.dispose);
      addTearDown(taskService.dispose);

      final s = composeServer(
        core: ServerCoreDeps(sessions: sessions, messages: messages, worker: worker, staticDir: _staticDirPath),
        turn: ServerTurnDeps(
          turns: composeServerTurns(
            sessions: sessions,
            messages: messages,
            worker: worker,
            behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
            eventBus: eventBus,
          ),
        ),
        tasks: ServerTaskDeps(taskService: taskService, eventBus: eventBus),
        observability: ServerObservabilityDeps(eventBus: eventBus),
      );

      expect(
        () => s.handler(Request('GET', Uri.parse('http://localhost/'))),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('worktreeManager'))),
      );
    });

    test('throws when configWriter is enabled without restart dependencies', () async {
      final configWriter = ConfigWriter(configPath: p.join(tempDir.path, 'dartclaw.yaml'));
      addTearDown(configWriter.dispose);

      final s = composeServer(
        core: ServerCoreDeps(
          sessions: sessions,
          messages: messages,
          worker: worker,
          staticDir: _staticDirPath,
          configWriter: configWriter,
        ),
        turn: ServerTurnDeps(
          turns: composeServerTurns(
            sessions: sessions,
            messages: messages,
            worker: worker,
            behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
          ),
        ),
      );

      expect(
        () => s.handler(Request('GET', Uri.parse('http://localhost/'))),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('restartService'))),
      );
    });

    test('throws when configWriter has restartService but not sseBroadcast', () async {
      final configWriter = ConfigWriter(configPath: p.join(tempDir.path, 'dartclaw.yaml'));
      addTearDown(configWriter.dispose);

      final turns = composeServerTurns(
        sessions: sessions,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
      );
      final s = composeServer(
        core: ServerCoreDeps(
          sessions: sessions,
          messages: messages,
          worker: worker,
          staticDir: _staticDirPath,
          configWriter: configWriter,
          restartService: RestartService(turns: turns, exit: (_) {}),
        ),
        turn: ServerTurnDeps(turns: turns),
      );

      expect(
        () => s.handler(Request('GET', Uri.parse('http://localhost/'))),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('sseBroadcast'))),
      );
    });

    test('builds successfully when configWriter has all required dependencies', () async {
      final configWriter = ConfigWriter(configPath: p.join(tempDir.path, 'dartclaw.yaml'));
      addTearDown(configWriter.dispose);
      final sseBroadcast = SseBroadcast();
      addTearDown(sseBroadcast.dispose);

      final turns = composeServerTurns(
        sessions: sessions,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
      );
      final s = composeServer(
        core: ServerCoreDeps(
          sessions: sessions,
          messages: messages,
          worker: worker,
          staticDir: _staticDirPath,
          configWriter: configWriter,
          restartService: RestartService(turns: turns, exit: (_) {}),
        ),
        turn: ServerTurnDeps(turns: turns),
        observability: ServerObservabilityDeps(sseBroadcast: sseBroadcast),
      );

      // Handler builds without StateError — validates all config dependencies are met.
      final response = await s.handler(Request('GET', Uri.parse('http://localhost/')));
      expect(response.statusCode, isNot(equals(500)));
    });
  });

  group('goal route wiring', () {
    late DatabaseBackend taskBackend;
    late GoalService goalService;
    late DatabaseTaskRepository taskRepository;

    setUp(() async {
      taskBackend = await openPreparedTaskBackend();
      taskRepository = DatabaseTaskRepository(taskBackend);
      goalService = GoalService(DatabaseGoalRepository(taskBackend));
      server = composeServer(
        core: ServerCoreDeps(
          sessions: sessions,
          messages: messages,
          worker: worker,
          staticDir: _staticDirPath,
          gatewayToken: 'test-token',
          tokenService: TokenService(token: 'test-token'),
        ),
        turn: ServerTurnDeps(
          turns: composeServerTurns(
            sessions: sessions,
            messages: messages,
            worker: worker,
            behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
          ),
        ),
        tasks: ServerTaskDeps(goalService: goalService),
      );
    });

    tearDown(() async {
      await goalService.dispose();
      await taskRepository.dispose();
      await taskBackend.close();
    });

    test('goal routes are mounted behind auth middleware', () async {
      final response = await server.handler(Request('GET', Uri.parse('http://localhost/api/goals')));

      expect(response.statusCode, equals(401));
      final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
      expect(body['error'], 'Unauthorized');
    });

    test('authorized requests can reach mounted goal routes', () async {
      final response = await server.handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/goals'),
          body: jsonEncode({'title': 'Goal from server', 'mission': 'Deliver the release safely.'}),
          headers: {'content-type': 'application/json', 'authorization': 'Bearer test-token'},
        ),
      );

      expect(response.statusCode, equals(201));
      final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
      expect(body['title'], 'Goal from server');
    });
  });
}
