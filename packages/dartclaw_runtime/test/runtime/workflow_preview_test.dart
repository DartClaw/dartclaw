import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show ExecutionRequest, ExecutionSurface, WorkflowPreview, loadWorkflowDefinitions, previewWorkflow;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness, FakeProjectService;
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'harness_wiring_fixture.dart';

void main() {
  late Directory tempDir;
  late DartclawConfig config;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('workflow_preview_test_');
    for (final id in ['alpha', 'beta']) {
      Directory(p.join(tempDir.path, id, 'workflows')).createSync(recursive: true);
    }
    config = DartclawConfig(
      server: ServerConfig(dataDir: p.join(tempDir.path, 'data')),
      agent: const AgentConfig(provider: 'claude', effort: 'low'),
      projects: ProjectConfig(
        definitions: {
          for (final id in ['alpha', 'beta']) id: ProjectDefinition(id: id, localPath: p.join(tempDir.path, id)),
        },
      ),
      workflow: const WorkflowConfig(
        defaults: WorkflowRoleDefaultsConfig(
          workflow: WorkflowRoleModelConfig(model: 'claude-sonnet-5'),
          reviewer: WorkflowRoleModelConfig(provider: 'claude', model: 'claude-opus-5'),
        ),
      ),
    );
  });

  tearDown(() => tempDir.deleteSync(recursive: true));

  File projectFile(String project, String name) => File(p.join(tempDir.path, project, 'workflows', '$name.yaml'));

  Future<WorkflowPreview?> preview(
    String name, {
    String? projectId,
    Map<String, String> variables = const {},
    bool resolved = false,
    String? stepId,
  }) async {
    final registry = WorkflowRegistry(parser: WorkflowDefinitionParser(), validator: WorkflowDefinitionValidator());
    await loadWorkflowDefinitions(registry, config, dataDir: config.server.dataDir, builtInSourceDir: null);
    return previewWorkflow(
      registry,
      FakeProjectService(
        projects: [
          for (final id in ['alpha', 'beta'])
            Project(
              id: id,
              name: id,
              remoteUrl: '',
              localPath: p.join(tempDir.path, id),
              defaultBranch: 'main',
              createdAt: DateTime.utc(2026),
            ),
        ],
        defaultProjectId: 'alpha',
      ),
      config,
      name,
      projectId: projectId,
      variables: variables,
      resolved: resolved,
      stepId: stepId,
    );
  }

  test("the preview of a project's own definition names its source and resolved step values", () async {
    final file = projectFile('alpha', 'implement-plan')
      ..writeAsStringSync('''
name: implement-plan
description: Alpha's own.
variables:
  PROJECT: {required: false, description: Project}
  FEATURE: {required: false, description: Feature}
stepDefaults:
  - {match: b, model: gpt-5.5}
steps:
  - {id: a, name: A, provider: codex, prompt: "Build {{FEATURE}} in {{PROJECT}}"}
  - {id: b, name: B, prompt: Do}
  - {id: c, name: C, provider: "@executor", model: "@executor", prompt: Do}
  - {id: d, name: D, prompt: Do}
  - {id: review, name: Review, provider: "@reviewer", model: "@reviewer", prompt: Do}
  - {id: fix, name: Fix, provider: "@executor", continueSession: review, prompt: Do}
''');

    final own = {'name': 'implement-plan', 'source': 'project', 'project': 'alpha', 'path': file.path};
    for (final previewed in [
      await preview('implement-plan', projectId: 'alpha'),
      await preview('implement-plan', variables: {'PROJECT': 'alpha'}),
      await preview('implement-plan'),
    ]) {
      expect(previewed!.toJson(), {'yaml': file.readAsStringSync(), 'definition': own});
    }
    expect((await preview('implement-plan', projectId: 'beta'))!.toJson()['definition'], {
      'name': 'implement-plan',
      'source': 'builtIn',
      'path': null,
    });

    final document = (await preview('implement-plan', variables: {'FEATURE': 'checkout'}, resolved: true))!.toJson();
    expect(document['definition'], own);
    expect(document['stepValues'], 'configured');
    expect(document['yaml'], allOf(contains('Build checkout in alpha'), contains('configured'), isNot(contains('@'))));
    final steps = {for (final step in document['steps']! as List<Map<String, Object?>>) step['id']: step};
    expect(steps.keys, ['a', 'b', 'c', 'd', 'review', 'fix']);
    expect(steps['a']!['provider'], {'value': 'codex', 'source': 'step'});
    expect(steps['b']!['model'], {'value': 'gpt-5.5', 'source': 'stepDefault'});
    expect(steps['c']!['model'], {'value': 'claude-sonnet-5', 'source': 'roleDefault', 'role': 'workflow'});
    expect(steps['d'], {
      'id': 'd',
      'name': 'D',
      'provider': {'value': 'claude', 'source': 'providerDefault'},
      'model': {'value': null, 'source': 'providerDefault'},
      'effort': {'value': 'low', 'source': 'providerDefault'},
    });
    expect(steps['fix']!['provider'], {
      'value': 'claude',
      'source': 'roleDefault',
      'role': 'reviewer',
      'fromStep': 'review',
    });
    final parsed = WorkflowDefinitionParser().parse(document['yaml']! as String);
    expect(
      [for (final step in parsed.steps) (step.provider, step.model, step.effort)],
      [
        ('codex', null, 'low'),
        ('claude', 'gpt-5.5', 'low'),
        ('claude', 'claude-sonnet-5', 'low'),
        ('claude', null, 'low'),
        ('claude', 'claude-opus-5', 'low'),
        ('claude', null, 'low'),
      ],
    );

    final narrowed = (await preview('implement-plan', resolved: true, stepId: 'b'))!;
    expect(narrowed.steps!.map((step) => step.id), ['b']);
    expect(narrowed.yaml, isNot(contains('id: a')));

    file.writeAsStringSync('name: : bad: {{{');
    await expectLater(
      preview('implement-plan', projectId: 'alpha', resolved: true),
      throwsA(isA<WorkflowDefinitionLoadException>().having((e) => e.path, 'path', file.path)),
    );
    expect(await preview('nope', projectId: 'alpha'), isNull);
  });

  test('a resolved preview binds PROJECT to the project the start binds', () async {
    String flow(String name, String project) =>
        '''
name: $name
description: Uses its project.
variables:
  PROJECT: $project
steps:
  - {id: work, name: Work, prompt: "Work in {{PROJECT}}"}
''';
    projectFile('alpha', 'flow').writeAsStringSync(flow('flow', '{required: false, description: Project}'));
    projectFile(
      'alpha',
      'pinned',
    ).writeAsStringSync(flow('pinned', '{required: false, description: Project, default: beta}'));

    final named = await preview('flow', projectId: 'alpha', variables: {'PROJECT': 'beta'}, resolved: true);
    expect(named!.yaml, contains('Work in alpha'));
    final blank = await preview('flow', variables: {'PROJECT': ' '}, resolved: true);
    expect(blank!.yaml, contains('Work in alpha'));
    final declared = await preview('pinned', resolved: true);
    expect(declared!.yaml, contains('Work in beta'));
  });

  test("a preview for an unknown project is refused with the start's message", () async {
    projectFile('alpha', 'pinned').writeAsStringSync('''
name: pinned
description: Names a project that does not exist.
variables:
  PROJECT: {required: false, description: Project, default: gone}
steps:
  - {id: work, name: Work, prompt: Do}
''');

    for (final (unknown, previewed) in [
      ('nope', () => preview('implement-plan', projectId: 'nope')),
      ('nope', () => preview('implement-plan', projectId: ' nope ', resolved: true)),
      ('nope', () => preview('implement-plan', variables: {'PROJECT': 'nope'})),
      ('gone', () => preview('pinned')),
    ]) {
      await expectLater(
        previewed,
        throwsA(isA<ArgumentError>().having((error) => error.message, 'message', 'Project "$unknown" not found')),
      );
    }

    expect(await preview('no-such-workflow', projectId: 'nope'), isNull);
    expect((await preview('implement-plan', projectId: '_local'))!.origin.source, WorkflowSource.builtIn);
  });

  group('implement-plan without workflow.defaults', () {
    Future<Set<(String?, String?, String?)>> stepValues(String yaml) async {
      config = DartclawConfig.load(
        configPath: '/config/dartclaw.yaml',
        fileReader: (path) => path == '/config/dartclaw.yaml' ? 'data_dir: ${tempDir.path}/data\n$yaml' : null,
        env: {'HOME': tempDir.path},
      );
      final steps = (await preview('implement-plan', resolved: true))!.steps!;
      expect(steps, isNotEmpty);
      return {for (final step in steps) (step.provider.value, step.model.value, step.effort.value)};
    }

    test('runs every agent step on the configured Codex provider', () async {
      expect(
        await stepValues('''
agent: {provider: codex, model: gpt-5.5, effort: medium}
providers: {codex: {executable: codex}}
'''),
        {('codex', 'gpt-5.5', 'medium')},
      );
    });

    test('gives the reviewer role agent.model on Claude', () async {
      expect(await stepValues('agent: {provider: claude, model: sonnet}'), {('claude', 'sonnet', null)});
    });
  });

  test('a step on a non-default provider previews the model and effort its worker launches with', () async {
    projectFile('alpha', 'mixed').writeAsStringSync('''
name: mixed
description: One step off the default provider.
steps:
  - {id: e, name: E, provider: codex, prompt: Do}
''');
    config = config.copyWith(
      server: ServerConfig(dataDir: config.server.dataDir, claudeExecutable: Platform.resolvedExecutable),
      agent: const AgentConfig(provider: 'claude', model: 'claude-sonnet-5', effort: 'low'),
      providers: ProvidersConfig(
        entries: {
          for (final id in ['claude', 'codex']) id: ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1),
        },
      ),
      credentials: const CredentialsConfig(
        entries: {
          'anthropic': CredentialEntry(apiKey: 'anthropic-key'),
          'openai': CredentialEntry(apiKey: 'openai-key'),
        },
      ),
      gateway: const GatewayConfig(authMode: 'none'),
    );
    final step = (await preview('mixed', resolved: true))!.steps!.single;
    expect(step.provider.toJson(), {'value': 'codex', 'source': 'step'});
    expect(step.model.toJson(), {'value': null, 'source': 'providerDefault'});
    expect(step.effort.toJson(), {'value': 'low', 'source': 'providerDefault'});

    Never unexpectedExit(int code) => throw StateError('Unexpected exit($code)');
    final launched = <String, HarnessLaunchOptions>{};
    final factory = HarnessFactory();
    for (final id in ['claude', 'codex']) {
      factory.register(id, (factoryConfig) {
        launched[id] = factoryConfig.harnessConfig;
        return FakeAgentHarness(promptStrategy: PromptStrategy.append);
      });
    }
    final eventBus = EventBus();
    await writeWorkspacePromptFiles(config.workspaceDir);
    final storage = await wireTestStorage(config: config, eventBus: eventBus, exitFn: unexpectedExit);
    addTearDown(storage.dispose);
    final security = await wireTestSecurity(
      config: config,
      dataDir: config.server.dataDir,
      eventBus: eventBus,
      exitFn: unexpectedExit,
    );
    addTearDown(security.dispose);
    final harness = await wireTestHarness(
      config: config,
      dataDir: config.server.dataDir,
      harnessFactory: factory,
      exitFn: unexpectedExit,
      storage: storage,
      security: security,
      eventBus: eventBus,
      serverRefGetter: () => throw UnimplementedError(),
    );
    addTearDown(harness.executions.dispose);
    expect(launched.remove('claude')!.model, 'claude-sonnet-5', reason: 'the primary lane runs on agent.provider');
    for (final (id, model) in [(step.provider.value!, step.model.value), ('claude', 'claude-sonnet-5')]) {
      final lease = await harness.executions.acquire(
        ExecutionRequest(
          surface: ExecutionSurface.workflow,
          providerId: id,
          policy: const ExecutionPolicy.host(),
          sessionId: 'workflow-step-$id',
        ),
      );
      addTearDown(() async => lease?.release());
      expect((launched[id]!.model, launched[id]!.effort), (model, step.effort.value));
    }
  });
}
