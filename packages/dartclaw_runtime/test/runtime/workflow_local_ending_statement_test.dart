import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show DartclawRuntime, ResolvedAssets;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowDefinition, WorkflowGitStrategy, WorkflowStep, WorkflowTaskType, WorkflowVariable;
import 'package:dartclaw_workflow/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'headless_runtime_test_support.dart';

/// A publishing workflow that parks before it does anything.
const _definition = WorkflowDefinition(
  name: 'publishing',
  description: 'Waits for approval, then publishes',
  variables: {
    'PROJECT': WorkflowVariable(required: false, description: 'Target project'),
    'BRANCH': WorkflowVariable(required: false, description: 'Base branch'),
  },
  project: '{{PROJECT}}',
  gitStrategy: WorkflowGitStrategy(integrationBranch: true, promotion: 'none', publish: true),
  steps: [
    WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Go on?']),
  ],
);

void main() {
  late HeadlessRuntimeFixture repositories;
  late String bareRepo;
  late String checkout;

  Directory temporaryDir(String prefix) {
    final dir = Directory.systemTemp.createTempSync(prefix);
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    return dir;
  }

  setUp(() {
    repositories = HeadlessRuntimeFixture(temporaryDir('dartclaw_local_ending_statement_'));
    bareRepo = p.join(repositories.reposDir.path, 'remote.git');
    runGitSync(repositories.reposDir.path, ['init', '--bare', '-b', 'main', bareRepo]);
    // The checkout has an origin too, so only the project's own remote can tell the two projects apart.
    checkout = repositories.seedGitRepo('checkout').path;
    runGitSync(checkout, ['remote', 'add', 'origin', bareRepo]);
    runGitSync(checkout, ['push', '-u', 'origin', 'main']);
  });

  DartclawConfig configIn(HeadlessRuntimeFixture fixture) => fixture.config(
    credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'placeholder-key')}),
    projects: ProjectConfig(
      definitions: {
        'cloned': ProjectDefinition(id: 'cloned', remote: bareRepo, branch: 'main'),
        'linked': ProjectDefinition(id: 'linked', localPath: checkout, branch: 'main'),
      },
    ),
  );

  Future<DartclawRuntime> connectedRuntime() async {
    final fixture = HeadlessRuntimeFixture(temporaryDir('dartclaw_local_ending_connected_'));
    final runtime = await DartclawRuntime.build(
      configIn(fixture),
      dataDir: fixture.tempDir.path,
      port: 3000,
      harnessFactory: harnessFactoryFor(() => FakeAgentHarness()),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      taskRepositoryFactory: (_) => InMemoryTaskRepository(),
      workflowRunRepositoryFactory: (_) => InMemoryWorkflowRunRepository(),
      agentExecutionRepositoryFactory: (_) => InMemoryAgentExecutionRepository(),
      workflowStepExecutionRepositoryFactory: (_) => InMemoryWorkflowStepExecutionRepository(),
      executionRepositoryTransactorFactory: (_) => const InMemoryExecutionRepositoryTransactor(),
      stderrLine: (_) {},
      exitFn: unexpectedExit,
      resolvedConfigPath: p.join(fixture.tempDir.path, 'dartclaw.yaml'),
      messageRedactor: MessageRedactor(),
      resolvedAssets: const ResolvedAssets.embedded(),
      headless: true,
      runtimeCwd: checkout,
    );
    addTearDown(runtime.shutdown);
    return runtime;
  }

  Future<DartclawRuntime> standaloneRuntime() {
    final fixture = HeadlessRuntimeFixture(temporaryDir('dartclaw_local_ending_standalone_'));
    return fixture.runtime(configIn(fixture), runtimeCwd: checkout);
  }

  /// Waits until DartClaw has cloned the remote-backed project.
  Future<void> clonedProjectReady(DartclawRuntime runtime) async {
    ProjectStatus? status;
    await waitFor(() {
      unawaited(runtime.projectService.get('cloned').then((project) => status = project?.status));
      return status == ProjectStatus.ready;
    }, timeout: const Duration(seconds: 20));
  }

  /// What the run started on [projectId], or on no project, persisted about ending locally.
  Future<Object?> statementFor(DartclawRuntime runtime, {String? projectId}) async {
    final run = await runtime.workflowService.start(_definition, {
      'PROJECT': ?projectId,
    }, origin: const RunOrigin(surface: 'cli'));
    expect(run.variablesJson['PROJECT'], projectId ?? '_local');
    final persisted = await runtime.workflowService.get(run.id);
    return (persisted!.contextJson['data'] as Map<String, dynamic>)['publish.local_ending'];
  }

  Future<void> expectInlineStartRefused(DartclawRuntime runtime) async {
    final before = (await runtime.workflowService.list()).map((run) => run.id).toSet();
    await expectLater(
      runtime.workflowService.start(
        _definition,
        const {'PROJECT': 'cloned'},
        inline: true,
        origin: const RunOrigin(surface: 'cli'),
      ),
      throwsA(
        isA<ArgumentError>().having(
          (error) => '${error.message}',
          'message',
          allOf(contains('"cloned"'), contains('can only publish')),
        ),
      ),
    );
    expect((await runtime.workflowService.list()).map((run) => run.id).toSet(), before);
  }

  test('the host states a local ending only where the project has no remote', () async {
    final connected = await connectedRuntime();
    final standalone = await standaloneRuntime();
    await clonedProjectReady(connected);
    await clonedProjectReady(standalone);

    expect(
      [
        await statementFor(connected, projectId: 'cloned'),
        await statementFor(connected, projectId: 'linked'),
        await statementFor(standalone, projectId: 'cloned'),
        await statementFor(standalone, projectId: 'linked'),
        await statementFor(standalone),
      ],
      ['unavailable', 'available', 'unavailable', 'available', 'available'],
    );

    await expectInlineStartRefused(connected);
    await expectInlineStartRefused(standalone);
  });
}
