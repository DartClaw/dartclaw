import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCaller, McpCallerIdentity;
import 'package:dartclaw_runtime/src/runtime/improvement_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowDefinition, WorkflowGitStrategy, WorkflowStep, WorkflowTaskType, WorkflowVariable;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../helpers/knowledge_label_fixture.dart';

// Resolved via package URI in setUpAll, so the suite does not depend on
// whether it runs from the package or the repo root.
late String _staticDirPath;
late String _templatesDirPath;

Future<String> _resolvePackageDir(String packageRelativeAnchor) async {
  final uri = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/$packageRelativeAnchor'));
  if (uri == null || !uri.isScheme('file')) {
    throw StateError('Could not resolve dartclaw_runtime $packageRelativeAnchor via package URI');
  }
  return p.dirname(uri.toFilePath());
}

HarnessFactory _harnessFactoryFor(AgentHarness harness, {void Function(HarnessFactoryConfig config)? onCreate}) {
  final factory = HarnessFactory();
  factory.register('claude', (config) {
    onCreate?.call(config);
    return harness;
  });
  return factory;
}

void _runGit(String workingDirectory, List<String> args) {
  final result = Process.runSync('git', args, workingDirectory: workingDirectory);
  if (result.exitCode != 0) {
    fail('git ${args.join(' ')} failed in $workingDirectory: ${result.stderr}');
  }
}

Future<void> _waitFor(bool Function() predicate, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

ResolvedAssets _resolvedAssetsForConfig(DartclawConfig config) => ResolvedAssets.fromSourceTree(
  templatesDir: config.server.templatesDir,
  staticDir: config.server.staticDir,
  source: AssetSource.sourceTreeDefault,
);

Never _unexpectedExit(int code) {
  throw StateError('Unexpected exit($code) during service wiring test');
}

Future<void> _disposeRuntime(DartclawRuntime runtime, LogService logService) async {
  await runtime.server!.shutdown();
  await runtime.shutdownExtras();
  runtime.scheduleService?.stop();
  runtime.requireResetService.dispose();
  await runtime.kvService.dispose();
  await runtime.requireSelfImprovement.dispose();
  await runtime.taskService.dispose();
  await runtime.eventBus.dispose();
  await runtime.closeStorage();
  await logService.dispose();
}

DartclawConfig _schedulingConfig(
  Directory dataDir, {
  MemoryConfig memory = const MemoryConfig.defaults(),
  SchedulingConfig scheduling = const SchedulingConfig(),
  WorkspaceConfig workspace = const WorkspaceConfig.defaults(),
}) => DartclawConfig(
  agent: const AgentConfig(provider: 'claude'),
  credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
  providers: ProvidersConfig(entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)}),
  gateway: const GatewayConfig(authMode: 'none'),
  memory: memory,
  scheduling: scheduling,
  workspace: workspace,
  server: ServerConfig(
    dataDir: dataDir.path,
    staticDir: _staticDirPath,
    templatesDir: _templatesDirPath,
    claudeExecutable: Platform.resolvedExecutable,
  ),
);

/// The orchestration and content tools, as the classification and reachability
/// assertions enumerate them.
const _orchestrationAndContentTools = {
  'workflow_run',
  'workflow_list',
  'workflow_resume',
  'workflow_cancel',
  'workflow_request_changes',
  'workflow_status',
  'schedule_upsert',
  'schedule_list',
  'attach_media',
  'wiki_write',
};

class _StartupMcpHarness extends FakeAgentHarness {
  new(this.discover);

  final Future<void> Function() discover;

  @override
  Future<void> start() async {
    await discover();
    await super.start();
  }
}

void main() {
  late Directory tempDir;
  late File configFile;
  late FakeAgentHarness worker;
  late MessageRedactor messageRedactor;
  late LogService logService;

  Future<DartclawRuntime> buildRuntime(
    DartclawConfig config, {
    void Function(HarnessFactoryConfig)? onHarnessCreate,
    DartclawServer Function(DartclawServer)? serverFactory,
    HarnessFactory? harnessFactory,
    DatabaseBackendFactory? taskBackendFactory,
    TaskRepository? taskRepository,
  }) {
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    return DartclawRuntime.build(
      config,
      dataDir: tempDir.path,
      port: 3000,
      harnessFactory: harnessFactory ?? _harnessFactoryFor(worker, onCreate: onHarnessCreate),
      taskBackendFactory: taskBackendFactory ?? (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          indices.putIfAbsent(table, InMemoryFullTextIndex.new),
      taskRepositoryFactory: (_) => taskRepository ?? InMemoryTaskRepository(),
      workflowRunRepositoryFactory: (_) => InMemoryWorkflowRunRepository(),
      agentExecutionRepositoryFactory: (_) => InMemoryAgentExecutionRepository(),
      workflowStepExecutionRepositoryFactory: (_) => InMemoryWorkflowStepExecutionRepository(),
      executionRepositoryTransactorFactory: (_) => const InMemoryExecutionRepositoryTransactor(),
      stderrLine: (_) {},
      exitFn: _unexpectedExit,
      resolvedConfigPath: configFile.path,
      messageRedactor: messageRedactor,
      resolvedAssets: _resolvedAssetsForConfig(config),
      runWorkflowSkillsBootstrap: false,
      serverFactory: serverFactory,
      runtimeCwd: tempDir.path,
    );
  }

  setUpAll(() async {
    _staticDirPath = await _resolvePackageDir('src/static/app.js');
    _templatesDirPath = await _resolvePackageDir('src/templates/audit_table.dart');
    initTemplates(_templatesDirPath);
  });

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_service_wiring_local_path_');
    configFile = File(p.join(tempDir.path, 'dartclaw.yaml'))..writeAsStringSync('# test config\n');
    worker = FakeAgentHarness();
    messageRedactor = MessageRedactor();
    logService = LogService.fromConfig(
      format: 'human',
      level: 'INFO',
      redactor: LogRedactor(redactor: messageRedactor),
    );
  });

  tearDown(() async {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('queued workers wait for startup and discover the complete MCP registry', () async {
    final repository = InMemoryTaskRepository();
    await repository.insert(
      Task(
        id: 'recovered-task',
        title: 'Recovered work',
        description: 'Reply ok.',
        status: TaskStatus.queued,
        createdAt: DateTime.utc(2026, 1, 1),
        configJson: {'origin': const RunOrigin(surface: 'web').toJson()},
      ),
    );
    final primaryStarting = Completer<void>();
    final releasePrimary = Completer<void>();
    final workerStarting = Completer<void>();
    var workerStarts = 0;
    late FakeAgentHarness queuedWorker;
    DartclawServer? server;
    var creations = 0;
    final factory = HarnessFactory();
    factory.register('claude', (config) {
      if (config.cwd == '/') return FakeAgentHarness();
      if (creations++ == 0) {
        return _StartupMcpHarness(() async {
          primaryStarting.complete();
          await releasePrimary.future;
        });
      }
      return queuedWorker = _StartupMcpHarness(() async {
        workerStarts++;
        expect(server, isNotNull);
        final response = await server!.mcpHandler.handleRequest(
          jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'}),
        );
        final body = jsonDecode(response!) as Map<String, dynamic>;
        final tools = (body['result'] as Map<String, dynamic>)['tools'] as List<dynamic>;
        expect(tools.map((tool) => (tool as Map<String, dynamic>)['name']), contains('task_list'));
        workerStarting.complete();
      });
    });
    final config = _schedulingConfig(tempDir).copyWith(
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
    );
    final building = buildRuntime(
      config,
      harnessFactory: factory,
      taskRepository: repository,
      serverFactory: (composed) => server = composed,
    );
    await Future.any([primaryStarting.future, building.then<void>((_) {})]).timeout(const Duration(seconds: 10));
    final startsBeforeReady = workerStarts;
    releasePrimary.complete();
    final runtime = await building;
    addTearDown(() => _disposeRuntime(runtime, logService));
    expect(startsBeforeReady, 0, reason: 'Recovered work must wait for runtime startup');
    await workerStarting.future.timeout(const Duration(seconds: 5));
    expect(workerStarts, 1);
    await queuedWorker.turnInvoked;
    queuedWorker.completeSuccess();
    await runtime.taskExecutor!.pollOnce();
    await runtime.taskExecutor!.drain();
  });

  test('S09: failed primary startup shuts down the assembled harness', () async {
    worker = _StartupMcpHarness(() async => throw StateError('primary startup failed'));
    await expectLater(
      buildRuntime(_schedulingConfig(tempDir)),
      throwsA(isA<StateError>().having((error) => error.message, 'message', 'primary startup failed')),
    );
    expect(worker.stopCalled, isTrue);
    await logService.dispose();
  });

  test('S09: primary startup discovers the registered DartClaw MCP tools', () async {
    DartclawServer? server;
    worker = _StartupMcpHarness(() async {
      expect(server, isNotNull, reason: 'MCP must exist before primary harness discovery');
      final response = await server!.mcpHandler.handleRequest(
        jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'}),
      );
      final body = jsonDecode(response!) as Map<String, dynamic>;
      final tools = (body['result'] as Map<String, dynamic>)['tools'] as List<dynamic>;
      expect(tools.map((tool) => (tool as Map<String, dynamic>)['name']), contains('task_list'));
    });
    final runtime = await buildRuntime(_schedulingConfig(tempDir), serverFactory: (composed) => server = composed);
    addTearDown(() => _disposeRuntime(runtime, logService));
    expect(worker.startCalled, isTrue);
  });

  test('local publish holds committed execution files on an unpublished current branch', () async {
    // The repository sits beside the data directory: a runtime directory inside it resolves to the workspace.
    final repoDir = Directory(p.join(tempDir.parent.path, '${p.basename(tempDir.path)}-repo'))..createSync();
    addTearDown(() => repoDir.deleteSync(recursive: true));
    _runGit(repoDir.path, ['init', '-b', 'main']);
    _runGit(repoDir.path, ['config', 'user.name', 'Workflow Test']);
    _runGit(repoDir.path, ['config', 'user.email', 'workflow@test.local']);
    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('base');
    _runGit(repoDir.path, ['add', 'README.md']);
    _runGit(repoDir.path, ['commit', '-m', 'base']);
    final remote = Directory(p.join(tempDir.parent.path, '${p.basename(tempDir.path)}-remote.git'));
    _runGit(repoDir.path, ['init', '--bare', remote.path]);
    addTearDown(() => remote.deleteSync(recursive: true));
    _runGit(repoDir.path, ['remote', 'add', 'origin', remote.path]);
    _runGit(repoDir.path, ['push', 'origin', 'main']);
    _runGit(repoDir.path, ['checkout', '-b', 'feature/unpublished']);
    File(p.join(repoDir.path, '.envrc')).writeAsStringSync('export FIXTURE=1');
    _runGit(repoDir.path, ['add', '.envrc']);
    _runGit(repoDir.path, ['commit', '-m', 'execution file']);
    final config = _schedulingConfig(tempDir);
    final staged = await DartclawRuntime.stageHeadless(
      config,
      dataDir: tempDir.path,
      runtimeCwd: repoDir.path,
      harnessFactory: _harnessFactoryFor(worker),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      taskRepositoryFactory: (_) => InMemoryTaskRepository(),
      workflowRunRepositoryFactory: (_) => InMemoryWorkflowRunRepository(),
      agentExecutionRepositoryFactory: (_) => InMemoryAgentExecutionRepository(),
      workflowStepExecutionRepositoryFactory: (_) => InMemoryWorkflowStepExecutionRepository(),
      executionRepositoryTransactorFactory: (_) => const InMemoryExecutionRepositoryTransactor(),
      stderrLine: (_) {},
      exitFn: _unexpectedExit,
      resolvedAssets: _resolvedAssetsForConfig(config),
      runWorkflowSkillsBootstrap: false,
    );
    addTearDown(staged.dispose);
    final runtime = await staged.completeForExecution({});
    addTearDown(() async {
      await runtime.workflowService.dispose();
      await runtime.shutdownExtras();
      await runtime.taskService.dispose();
      await runtime.kvService.dispose();
      await runtime.eventBus.dispose();
      await runtime.closeStorage();
      await logService.dispose();
    });
    final definition = WorkflowDefinition(
      name: 'local-publish',
      description: 'Local publish gate',
      variables: const {'PROJECT': WorkflowVariable(required: false), 'BRANCH': WorkflowVariable(required: false)},
      gitStrategy: const WorkflowGitStrategy(publish: true),
      steps: const [
        WorkflowStep(id: 'prepare', name: 'Prepare', taskType: WorkflowTaskType.bash, prompts: ['true']),
      ],
    );
    final run = await runtime.workflowService.start(definition, {
      'PROJECT': '_local',
      'BRANCH': 'feature/unpublished',
    }, origin: const RunOrigin(surface: 'cli'));
    for (var i = 0; i < 200; i++) {
      final current = await runtime.workflowService.get(run.id);
      if (current?.status != WorkflowRunStatus.running) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final held = (await runtime.workflowService.get(run.id))!;
    expect(held.status, WorkflowRunStatus.awaitingApproval, reason: held.errorMessage);
    expect(held.errorMessage, contains('.envrc'));
    final published = Process.runSync('git', [
      'ls-remote',
      'origin',
      'refs/heads/feature/unpublished',
    ], workingDirectory: repoDir.path);
    expect(published.stdout, isEmpty);
  });

  test('workflow API bootstraps local-path projects from the current HEAD without origin/', () async {
    final projectDir = Directory(p.join(tempDir.path, 'live-project'))..createSync(recursive: true);
    final workflowsDir = Directory(p.join(projectDir.path, 'workflows'))..createSync(recursive: true);
    File(p.join(workflowsDir.path, 'bootstrap-localpath.yaml')).writeAsStringSync('''
name: bootstrap-localpath
description: Pause immediately after bootstrap.
variables:
  PROJECT:
    required: true
    description: Target project
  BRANCH:
    required: false
    description: Base ref used for bootstrap
    default: ""
project: "{{PROJECT}}"
gitStrategy:
  bootstrap: true
  worktree: shared
steps:
  - id: gate
    name: Gate
    type: approval
    prompt: Approve bootstrap.
''');

    _runGit(projectDir.path, ['init', '-b', 'main']);
    _runGit(projectDir.path, ['config', 'user.name', 'Workflow Test']);
    _runGit(projectDir.path, ['config', 'user.email', 'workflow@test.local']);
    File(p.join(projectDir.path, 'README.md')).writeAsStringSync('base\n');
    _runGit(projectDir.path, ['add', 'README.md', 'workflows/bootstrap-localpath.yaml']);
    _runGit(projectDir.path, ['commit', '-m', 'initial']);
    _runGit(projectDir.path, ['checkout', '-b', 'feature/local']);
    File(p.join(projectDir.path, 'local.txt')).writeAsStringSync('unpushed local commit\n');
    _runGit(projectDir.path, ['add', 'local.txt']);
    _runGit(projectDir.path, ['commit', '-m', 'local change']);

    final headCommit =
        (Process.runSync('git', ['rev-parse', 'HEAD'], workingDirectory: projectDir.path).stdout as String).trim();

    final config = DartclawConfig(
      agent: const AgentConfig(provider: 'claude'),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      gateway: const GatewayConfig(authMode: 'none'),
      knowledge: const KnowledgeConfig(
        inbox: KnowledgeInboxConfig(
          enabled: true,
          intervalMinutes: 5,
          maxBytes: 1024 * 1024,
          retryAttempts: 2,
          processedRetentionDays: 30,
          deliveryMode: 'announce',
          effort: 'medium',
        ),
        wikiLint: KnowledgeWikiLintConfig(enabled: true, intervalMinutes: 60, deliveryMode: 'announce'),
      ),
      server: ServerConfig(
        dataDir: tempDir.path,
        staticDir: _staticDirPath,
        templatesDir: _templatesDirPath,
        claudeExecutable: Platform.resolvedExecutable,
      ),
      projects: ProjectConfig(
        definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path, branch: '')},
      ),
    );

    final result = await buildRuntime(config);
    addTearDown(() => _disposeRuntime(result, logService));

    final response = await result.server!.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/workflows/run'),
        headers: {'host': 'localhost', 'content-type': 'application/json'},
        body: jsonEncode({
          'definition': 'bootstrap-localpath',
          'variables': {'PROJECT': 'alpha'},
        }),
      ),
    );

    final responseBody = await response.readAsString();
    expect(response.statusCode, 201, reason: responseBody);

    final runJson = jsonDecode(responseBody) as Map<String, dynamic>;
    expect(runJson['id'], isA<String>());

    await _waitFor(() {
      final result = Process.runSync('git', [
        'branch',
        '--format=%(refname:short)',
        '--list',
        'dartclaw/workflow/*',
      ], workingDirectory: projectDir.path);
      final stdout = result.stdout as String;
      return result.exitCode == 0 && stdout.trim().isNotEmpty;
    });

    final branchList = Process.runSync('git', [
      'branch',
      '--format=%(refname:short) %(objectname)',
      '--list',
      'dartclaw/workflow/*',
    ], workingDirectory: projectDir.path);
    expect(branchList.exitCode, 0, reason: branchList.stderr.toString());
    final refs = (branchList.stdout as String)
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    expect(refs, hasLength(1), reason: 'unexpected workflow refs: ${branchList.stdout}');

    final parts = refs.single.split(' ');
    expect(parts.first, startsWith('dartclaw/workflow/'));
    expect(parts.last, headCommit);
  }, tags: ['slow']);

  test('service wiring registers knowledge inbox and wiki lint scheduled jobs', () async {
    final config = DartclawConfig(
      agent: const AgentConfig(provider: 'claude'),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      gateway: const GatewayConfig(authMode: 'none'),
      knowledge: const KnowledgeConfig(
        inbox: KnowledgeInboxConfig(
          enabled: true,
          intervalMinutes: 5,
          maxBytes: 1024 * 1024,
          retryAttempts: 2,
          processedRetentionDays: 30,
          deliveryMode: 'announce',
          effort: 'medium',
        ),
        wikiLint: KnowledgeWikiLintConfig(enabled: true, intervalMinutes: 60, deliveryMode: 'announce'),
      ),
      server: ServerConfig(
        dataDir: tempDir.path,
        staticDir: _staticDirPath,
        templatesDir: _templatesDirPath,
        claudeExecutable: Platform.resolvedExecutable,
      ),
    );
    final workspace = Directory(config.workspaceDir)..createSync(recursive: true);
    Directory(p.join(workspace.path, 'inbox')).createSync(recursive: true);
    File(p.join(workspace.path, 'inbox', 'release-notes.md')).writeAsStringSync('DartClaw release notes.');

    final result = await buildRuntime(config);
    addTearDown(() => _disposeRuntime(result, logService));

    final jobs = result.scheduleService!.jobsForTesting;
    expect(jobs.map((job) => job.id), containsAll(['knowledge-inbox', 'knowledge-wiki-lint']));
    final run = result.scheduleService!.executeJobForTesting(jobs.singleWhere((job) => job.id == 'knowledge-inbox'));
    await worker.turnInvoked;
    worker.emit(
      DeltaEvent('''
<workflow-context>{
  "memory_findings": [{"text": "DartClaw release notes synthesized into durable knowledge."}],
  "wiki_page": {
    "slug": "release-notes",
    "title": "Release Notes",
    "body": "Release notes summarize DartClaw changes.",
    "confidence": "medium"
  },
  "facts": []
}</workflow-context>
'''),
    );
    worker.completeSuccess(const TurnResult(stopReason: 'end_turn', inputTokens: 1, outputTokens: 1));
    await run;

    final observationFiles = Directory(p.join(config.workspaceDir, 'memory'))
        .listSync(followLinks: false)
        .whereType<File>()
        .where((file) => RegExp(r'\d{4}-\d{2}-\d{2}\.md$').hasMatch(file.path));
    expect(
      observationFiles.map((file) => file.readAsStringSync()).join('\n'),
      contains('DartClaw release notes synthesized into durable knowledge'),
    );
    expect(File(p.join(config.workspaceDir, 'wiki', 'release-notes.md')).existsSync(), isTrue);
    expect(File(p.join(config.workspaceDir, 'processed', 'release-notes.md')).existsSync(), isTrue);
  }, tags: ['slow']);

  group('scheduled wiki lint labels', () {
    final eng = DomainLabels.parse(['eng'], field: 'domains');
    for (final (name, labels, filtered) in [
      ('eng-ide', eng, true),
      ('none', DomainLabels.empty, true),
      ('ide', null, false),
      (null, null, false),
    ]) {
      test('reports only with a filtered reader (${name ?? 'no client'})', () async {
        final config = _schedulingConfig(tempDir).copyWith(
          gateway: GatewayConfig(
            token: 'test-token',
            mcpClients: [
              if (name != null)
                McpClientConfig(
                  name: name,
                  tokenReference: r'${FIXTURE_TOKEN}',
                  token: 'fixture-token',
                  domains: labels,
                ),
            ],
          ),
          knowledge: const KnowledgeConfig(
            wikiLint: KnowledgeWikiLintConfig(enabled: true, intervalMinutes: 60, deliveryMode: 'none'),
          ),
          security: const SecurityConfig(contentGuardEnabled: false),
        );
        seedWikiLintLabels(Directory(config.workspaceDir));
        final runtime = await buildRuntime(config);
        addTearDown(() => _disposeRuntime(runtime, logService));

        final wiki = WikiPageStore(workspaceDir: config.workspaceDir);
        final ordinary = (await lintWikiPages(wiki)).summary();
        final job = runtime.scheduleService!.jobsForTesting.singleWhere((job) => job.id == 'knowledge-wiki-lint');
        final report = await job.onExecute!();
        expect(report, filtered ? '$ordinary unlabelled=4 [broken.md; draft.md; empty.md; notes.md]' : ordinary);
      }, tags: ['slow']);
    }
  });

  test('service wiring registers the runnable memory journal system job', () async {
    final config = DartclawConfig(
      agent: const AgentConfig(provider: 'claude'),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      gateway: const GatewayConfig(authMode: 'none'),
      memory: MemoryConfig(journalEnabled: true, journalSchedule: '0 6 * * *'),
      server: ServerConfig(
        dataDir: tempDir.path,
        staticDir: _staticDirPath,
        templatesDir: _templatesDirPath,
        claudeExecutable: Platform.resolvedExecutable,
      ),
    );
    final result = await buildRuntime(config);
    addTearDown(() => _disposeRuntime(result, logService));

    final journal = result.scheduleService!.jobsForTesting.singleWhere((job) => job.id == 'memory-journal');
    expect(journal.scheduleType, ScheduleType.cron);
    expect(journal.cronExpression!.minutes, {0});
    expect(journal.cronExpression!.hours, {6});
    expect(journal.composePrompt, isNotNull);
    expect(journal.deliveryMode, DeliveryMode.none);
    expect(journal.allowedTools, ['memory_observe']);

    final response = await result.server!.handler(Request('GET', Uri.parse('http://localhost/scheduling')));
    final html = await response.readAsString();
    expect(response.statusCode, 200);
    expect(html, contains('memory-journal'));
    expect(html, contains('hx-post="/scheduling/jobs/memory-journal/run"'));
    expect(html, contains('SYSTEM'));
  }, tags: ['slow']);

  // The heartbeat and git-sync toggles are `live`-tier only because both jobs are
  // registered whatever the boot value says; a conditional registration would put
  // back the 404 NOT_AVAILABLE hole with a fully green suite.
  for (final enabled in [true, false]) {
    test('service wiring registers the heartbeat and git-sync jobs with enabled=$enabled, paused when off', () async {
      final result = await buildRuntime(
        _schedulingConfig(
          tempDir,
          scheduling: SchedulingConfig(heartbeatEnabled: enabled),
          workspace: WorkspaceConfig(gitSyncEnabled: enabled),
        ),
      );
      addTearDown(() => _disposeRuntime(result, logService));

      final schedule = result.scheduleService!;
      expect(schedule.jobsForTesting.map((job) => job.id), contains(heartbeatJobId));
      expect(schedule.isJobPaused(heartbeatJobId), !enabled);

      // Git sync additionally needs git on PATH; skip the assertion where it is absent.
      if (schedule.jobsForTesting.any((job) => job.id == workspaceGitSyncJobId)) {
        expect(schedule.isJobPaused(workspaceGitSyncJobId), !enabled);
      }
    }, tags: ['slow']);
  }

  test('service wiring registers memory curation as an ordinary scheduled prompt job', () async {
    final result = await buildRuntime(
      _schedulingConfig(tempDir, memory: MemoryConfig(curationEnabled: true, curationSchedule: '0 4 * * *')),
    );
    addTearDown(() => _disposeRuntime(result, logService));

    final curation = result.scheduleService!.jobsForTesting.singleWhere((job) => job.id == memoryCurationJobId);
    expect(curation.scheduleType, ScheduleType.cron);
    expect(curation.cronExpression!.hours, {4});
    expect(curation.allowedTools, ['memory_apply']);
    expect(curation.deliveryMode, DeliveryMode.none);
    // Run-now admits a job precisely when it dispatches a turn rather than a callback.
    expect(curation.onExecute, isNull);
    expect(curation.composePrompt, isNotNull);
    // Pause is one of the capabilities the immutable action never had.
    result.scheduleService!.pauseJob(memoryCurationJobId);
    expect(result.scheduleService!.isJobPaused(memoryCurationJobId), isTrue);

    final list = await result.server!.handler(Request('GET', Uri.parse('http://localhost/api/scheduling/jobs')));
    final entries = jsonDecode(await list.readAsString()) as List<dynamic>;
    expect(list.statusCode, 200);
    expect(entries.whereType<Map<String, dynamic>>().map((entry) => entry['type']), isNot(contains('system_action')));

    final page = await result.server!.handler(Request('GET', Uri.parse('http://localhost/scheduling')));
    final html = await page.readAsString();
    expect(page.statusCode, 200);
    expect(html, contains('hx-post="/scheduling/jobs/$memoryCurationJobId/run"'));
  }, tags: ['slow']);

  test('curation stays unregistered while its config key is off', () async {
    final result = await buildRuntime(_schedulingConfig(tempDir));
    addTearDown(() => _disposeRuntime(result, logService));

    expect(result.scheduleService!.jobsForTesting.map((job) => job.id), isNot(contains(memoryCurationJobId)));

    final page = await result.server!.handler(Request('GET', Uri.parse('http://localhost/scheduling')));
    expect(page.statusCode, 200);
    expect(await page.readAsString(), isNot(contains(memoryCurationJobId)));
  }, tags: ['slow']);

  for (final searchEnabled in [true, false]) {
    test('service wiring aligns semantic MCP mapping and registration with search enabled=$searchEnabled', () async {
      final config = _schedulingConfig(tempDir).copyWith(
        gateway: const GatewayConfig(authMode: 'token', token: 'test-token'),
        search: SearchConfig(
          providers: {'brave': SearchProviderEntry(enabled: searchEnabled, apiKey: 'brave-key')},
        ),
      );
      final factoryConfigs = <HarnessFactoryConfig>[];
      final result = await buildRuntime(config, onHarnessCreate: factoryConfigs.add);
      addTearDown(() => _disposeRuntime(result, logService));

      final expected = {
        'sessions_spawn',
        'sessions_send',
        'task_create',
        'task_review',
        'task_list',
        'review_list',
        'task_bind',
        'task_unbind',
        'feedback_list',
        'improvement_signals',
        ..._orchestrationAndContentTools,
        'context_research',
        'conversation_lookup',
        'web_fetch',
        'memory_apply',
        'memory_observe',
        'memory_search',
        'memory_read',
        if (searchEnabled) 'brave_search',
      };
      final runtimeConfigs = factoryConfigs.where((config) => config.guardChain != null);
      expect(runtimeConfigs, isNotEmpty);
      expect(runtimeConfigs.map((config) => config.ownMcpToolCanonicals.keys.toSet()), everyElement(expected));
      expect(result.server!.mcpHandler.toolNames.toSet().intersection(expected), expected);
      expect(result.server!.mcpHandler.toolNames.contains('brave_search'), searchEnabled);

      // Every registered tool answers the read/write question, so a consumer
      // partitioning the tool surface reads one authority with no unclassified hole.
      final access = result.server!.mcpHandler.toolAccess;
      expect(access.keys.toSet(), result.server!.mcpHandler.toolNames.toSet());
      expect(
        {
          for (final entry in access.entries)
            if (entry.value == McpToolAccess.read) entry.key,
        },
        {
          'memory_search',
          'memory_read',
          'task_list',
          'review_list',
          'feedback_list',
          'improvement_signals',
          'kg_query',
          'kg_timeline',
          'kg_contradictions',
          'context_research',
          'conversation_lookup',
          'workflow_list',
          'workflow_status',
          'schedule_list',
          if (searchEnabled) 'brave_search',
        },
      );
      // Enumerated, not spot-checked: a tool registered later without a
      // classification decision fails here rather than defaulting silently.
      expect(
        {
          for (final entry in access.entries)
            if (entry.value == McpToolAccess.write) entry.key,
        },
        {
          'sessions_spawn',
          'sessions_send',
          'task_create',
          'task_review',
          'task_bind',
          'task_unbind',
          'web_fetch',
          'memory_apply',
          'memory_observe',
          'kg_add',
          'kg_invalidate',
          'workflow_run',
          'workflow_resume',
          'workflow_cancel',
          'workflow_request_changes',
          'schedule_upsert',
          'attach_media',
          'wiki_write',
        },
      );

      // Every one carries a CanonicalTool mapping, so the container lane can reach
      // whichever of them its own tool policy names — the host lane's rule,
      // not a second one. Deny-by-default still holds per authority.
      expect(
        runtimeConfigs.expand((config) => config.ownMcpToolCanonicals.keys).toSet(),
        containsAll(_orchestrationAndContentTools),
      );
    }, tags: ['slow']);
  }

  test('the PostgreSQL composition wires the improvement intake and a file-store composition has none', () async {
    final hosted = StorageWiring(
      config: DartclawConfig(server: ServerConfig(dataDir: p.join(tempDir.path, 'hosted'))),
      eventBus: EventBus(),
      personalMemoryEnabled: false,
      serving: true,
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      exitFn: _unexpectedExit,
    );
    final standalone = StorageWiring(
      config: DartclawConfig(server: ServerConfig(dataDir: p.join(tempDir.path, 'standalone'))),
      eventBus: EventBus(),
      personalMemoryEnabled: false,
      exitFn: _unexpectedExit,
    );
    try {
      await hosted.wire();
      await standalone.wire();
      final wired = ImprovementWiring.of(hosted);
      expect([wired.intake, wired.signals, wired.proposals], everyElement(isNotNull));
      // Every composition step reaching for the pieces gets the one instance.
      expect(ImprovementWiring.of(hosted), same(wired));
      final none = ImprovementWiring.of(standalone);
      expect([none.intake, none.signals, none.proposals], everyElement(isNull));
    } finally {
      await hosted.dispose();
      await standalone.dispose();
    }

    // The composed tool reaches the store: a caller with no workflow step is refused for that, not for the store.
    final result = await buildRuntime(_schedulingConfig(tempDir));
    addTearDown(() => _disposeRuntime(result, logService));
    final refusal = await result.server!.mcpHandler
        .forCaller(
          McpCaller(
            identity: () => const McpCallerIdentity(authorityId: 'system', sessionId: 'chat'),
          ),
        )
        .handleRequest(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': {'name': 'improvement_signals', 'arguments': <String, Object?>{}},
          }),
        );
    expect(refusal, contains('not_a_workflow_step'));
  }, tags: ['slow']);

  test('a chat turn and a cron turn reach one MCP endpoint that serves workflow_run with no caller', () async {
    final harnessConfigs = <HarnessFactoryConfig>[];
    final result = await buildRuntime(
      _schedulingConfig(tempDir).copyWith(
        gateway: const GatewayConfig(authMode: 'token', token: 'test-token'),
      ),
      onHarnessCreate: harnessConfigs.add,
    );
    addTearDown(() => _disposeRuntime(result, logService));

    // Every harness this runtime composes — the primary lane a chat turn runs
    // on and the worker lane a cron turn leases — is configured against the
    // same internal endpoint, so there is one tool set, not one per turn source.
    final endpoints = harnessConfigs.map((config) => config.harnessConfig.mcpServerUrl).whereType<String>().toSet();
    expect(endpoints, hasLength(1), reason: 'every turn source must resolve to the same internal MCP endpoint');
    expect(result.server!.mcpHandler.toolNames, containsAll(_orchestrationAndContentTools));

    // Dispatched with no caller identity — the host path both turn sources use.
    // The tool answers on its own terms (an unregistered definition) rather than
    // refusing for want of a session, channel or caller context.
    final raw = await result.server!.mcpHandler.handleRequest(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': 'workflow_run',
          'arguments': {'definition': 'nightly-review'},
        },
      }),
    );
    final response = jsonDecode(raw!) as Map<String, dynamic>;
    expect(response['error'], isNull);
    final callResult = response['result'] as Map<String, dynamic>;
    expect(callResult['isError'], isTrue);
    final payload = jsonDecode(
      ((callResult['content'] as List).single as Map<String, dynamic>)['text'] as String,
    ) as Map<String, dynamic>;
    expect(payload['reason'], 'unknown_definition');
  }, tags: ['slow']);

  test('the wired MCP dispatch seam audits every tools/call with the steward principal', () async {
    final result = await buildRuntime(_schedulingConfig(tempDir));
    addTearDown(() => _disposeRuntime(result, logService));

    final response = await result.server!.mcpHandler.handleRequest(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': 'memory_search',
          'arguments': {'query': 'dispatch seam probe'},
        },
      }),
    );
    expect(response, isNotNull);

    final auditFile = tempDir.listSync().whereType<File>().firstWhere(
      (file) => p.basename(file.path).startsWith('audit-'),
    );
    final dispatchEntries = auditFile
        .readAsLinesSync()
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .where((entry) => entry['hook'] == 'mcp_tool_call')
        .toList();

    expect(dispatchEntries, hasLength(1));
    expect(dispatchEntries.single['tool'], 'memory_search');
    expect(dispatchEntries.single['decision'], 'allow');
    expect(dispatchEntries.single['principal'], mcpStewardPrincipal);
    expect(dispatchEntries.single['reason'], 'access=read');
    expect(dispatchEntries.single['server'], dartclawMcpServerName);
  }, tags: ['slow']);

  test('authenticated run-now executes the production memory journal with its exact tool policy', () async {
    final config = _schedulingConfig(tempDir, memory: MemoryConfig(journalEnabled: true, journalSchedule: '0 6 * * *'))
        .copyWith(
          gateway: const GatewayConfig(authMode: 'token', token: 'test-token'),
        );
    final factoryConfigs = <HarnessFactoryConfig>[];
    final result = await buildRuntime(config, onHarnessCreate: factoryConfigs.add);
    addTearDown(() => _disposeRuntime(result, logService));

    final response = await result.server!.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/scheduling/jobs/memory-journal/run'),
        headers: {'authorization': 'Bearer test-token'},
      ),
    );
    final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    expect(response.statusCode, 202, reason: body.toString());
    expect(body, {'name': 'memory-journal', 'status': 'started'});

    await worker.turnInvoked;
    expect(worker.lastAgentId, 'cron:memory-journal');
    expect(worker.lastMessages, [
      {'role': 'user', 'content': contains('--- BEGIN UNTRUSTED ACTIVITY BASE64URL ---\nW10=')},
    ]);
    expect(result.server!.mcpHandler.toolNames, contains('memory_apply'));
    expect(result.server!.mcpHandler.toolNames, contains('memory_observe'));

    final sessionId = worker.lastSessionId!;
    final guardChains = factoryConfigs.map((config) => config.guardChain).nonNulls.toList();
    final shellVerdicts = await Future.wait(
      guardChains.map((guardChain) => guardChain.evaluateBeforeToolCall('shell', {}, sessionId: sessionId)),
    );
    expect(shellVerdicts.where((verdict) => verdict.isBlock), hasLength(1));
    final guardChain = guardChains[shellVerdicts.indexWhere((verdict) => verdict.isBlock)];
    expect((await guardChain.evaluateBeforeToolCall('file_read', {}, sessionId: sessionId)).isBlock, isTrue);
    expect((await guardChain.evaluateBeforeToolCall('memory_observe', {}, sessionId: sessionId)).isBlock, isFalse);
    expect((await guardChain.evaluateBeforeToolCall('memory_apply', {}, sessionId: sessionId)).isBlock, isTrue);

    worker.emit(DeltaEvent('Journal complete'));
    worker.completeSuccess(const TurnResult(stopReason: 'end_turn'));
    await _waitFor(() => !worker.hasPendingTurn);
  }, tags: ['slow']);

  test('service wiring leaves the memory journal absent by default', () async {
    final config = _schedulingConfig(tempDir);
    final result = await buildRuntime(config);
    addTearDown(() => _disposeRuntime(result, logService));

    expect(result.scheduleService!.jobsForTesting.map((job) => job.id), isNot(contains('memory-journal')));
    final response = await result.server!.handler(Request('GET', Uri.parse('http://localhost/scheduling')));
    expect(await response.readAsString(), isNot(contains('hx-post="/scheduling/jobs/memory-journal/run"')));
    final runResponse = await result.server!.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/scheduling/jobs/memory-journal/run'),
        headers: {'host': 'localhost'},
      ),
    );
    expect(runResponse.statusCode, 404);
  }, tags: ['slow']);

  for (final identityKey in ['id', 'name']) {
    test('service wiring rejects a memory journal $identityKey collision', () async {
      final config = _schedulingConfig(
        tempDir,
        memory: MemoryConfig(journalEnabled: true),
        scheduling: SchedulingConfig(
          jobs: [
            {
              identityKey: 'memory-journal',
              'prompt': 'Custom journal',
              'schedule': {'type': 'cron', 'expression': '0 8 * * *'},
            },
          ],
        ),
      );
      addTearDown(logService.dispose);

      await expectLater(
        buildRuntime(config),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            allOf(contains('memory-journal'), contains('memory.journal'), contains('scheduling.jobs')),
          ),
        ),
      );
    }, tags: ['slow']);
  }
}
