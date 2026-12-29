import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show EventBus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart'
    show
        DartclawConfig,
        Project,
        ProjectStatus,
        WorkflowConfig,
        WorkflowRoleDefaultsConfig,
        WorkflowRoleModelConfig,
        WorkflowRunStatus;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProjectService, InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowDefinition, WorkflowDefinitionLoadException, WorkflowRun, WorkflowStep;
import 'package:dartclaw_workflow/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'api_test_helpers.dart';
import 'workflow_test_support.dart';

WorkflowDefinition _definition(String name, String description) => WorkflowDefinition(
  name: name,
  description: description,
  steps: const [
    WorkflowStep(
      id: 'work',
      name: 'Work',
      prompts: ['Do the work in {{PROJECT}}'],
      provider: '@executor',
      model: '@executor',
    ),
  ],
);

Project _project(String id) => Project(
  id: id,
  name: 'Project $id',
  remoteUrl: '',
  localPath: '/repos/$id',
  defaultBranch: 'main',
  status: ProjectStatus.ready,
  createdAt: DateTime.utc(2026),
);

void main() {
  late Directory tempDir;
  late TaskService tasks;
  late FakeWorkflowService workflows;
  late Handler handler;
  late ApiRouteTestClient api;

  final shared = _definition('implement-plan', 'Shared plan run');
  final alphaOwn = _definition('implement-plan', "Alpha's plan run");
  final alphaDeploy = _definition('deploy', "Alpha's deploy");

  const alphaPath = '/repos/alpha/workflows/implement-plan.yaml';
  const alphaLoadFailure = WorkflowDefinitionLoadException(
    name: 'implement-plan',
    projectId: 'alpha',
    path: alphaPath,
    errors: ['Unknown step type "agnet"'],
  );

  Handler routes({
    String? defaultProjectId,
    List<WorkflowDefinitionLoadException> loadFailures = const [],
    DartclawConfig config = const DartclawConfig.defaults(),
  }) => workflowRoutes(
    workflows,
    tasks,
    InMemoryDefinitionSource(
      [shared],
      projectDefinitions: {
        'alpha': [alphaOwn, alphaDeploy],
      },
      loadFailures: loadFailures,
    ),
    config: config,
    runControl: testRunControl(workflows),
    projects: FakeProjectService(
      projects: [_project('alpha'), _project('beta')],
      defaultProjectId: defaultProjectId ?? 'beta',
    ),
  ).call;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('wf_project_definitions_test_');
    final eventBus = EventBus();
    tasks = TaskService(InMemoryTaskRepository(), eventBus: eventBus);
    workflows = FakeWorkflowService(taskService: tasks, eventBus: eventBus, dataDir: tempDir.path)
      ..startResult = WorkflowRun(
        id: 'run-001',
        definitionName: 'implement-plan',
        status: WorkflowRunStatus.running,
        startedAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        definitionJson: const {},
      );
    handler = routes();
    api = ApiRouteTestClient(handler);
  });

  tearDown(() async {
    await workflows.dispose();
    await tasks.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('POST /api/workflows/run', () {
    Future<void> start(Map<String, Object?> body) => api.expectJsonObject(
      'POST',
      '/api/workflows/run',
      json: {'definition': 'implement-plan', ...body},
      status: 201,
    );

    test("runs the named project's own definition", () async {
      await start({'project': 'alpha'});

      expect(workflows.lastDefinition, same(alphaOwn));
    });

    test('takes the project from the PROJECT variable when no project is named', () async {
      await start({
        'variables': {'PROJECT': 'alpha'},
      });

      expect(workflows.lastDefinition, same(alphaOwn));
    });

    test('runs the shared definition for a project with none of its own', () async {
      await start({'project': 'beta'});

      expect(workflows.lastDefinition, same(shared));
    });

    test("runs the default project's own definition when no project is named", () async {
      api = ApiRouteTestClient(routes(defaultProjectId: 'alpha'));

      await start({});

      expect(workflows.lastDefinition, same(alphaOwn));
    });

    test("another project cannot run a project's own workflow", () async {
      final code = await api.expectJsonErrorCode(
        'POST',
        '/api/workflows/run',
        json: {'definition': 'deploy', 'project': 'beta'},
        status: 404,
      );

      expect(code, 'DEFINITION_NOT_FOUND');
      expect(workflows.startCalls, 0);
    });
  });

  test("POST /api/workflows/run-form runs the posted project's own definition", () async {
    final response = await handler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/workflows/run-form'),
        headers: {'content-type': 'application/x-www-form-urlencoded', 'HX-Request': 'true'},
        body: 'definition=deploy&project=alpha',
      ),
    );

    expect(response.statusCode, 201);
    expect(workflows.lastDefinition, same(alphaDeploy));
  });

  test('a start for a project whose definition fails to load names the file and creates no run', () async {
    handler = routes(loadFailures: [alphaLoadFailure]);
    api = ApiRouteTestClient(handler);

    final json = await api.expectJsonObject(
      'POST',
      '/api/workflows/run',
      json: {'definition': 'implement-plan', 'project': 'alpha'},
      status: 422,
    );
    final form = await api.expectText(
      'POST',
      '/api/workflows/run-form',
      body: 'definition=implement-plan&project=alpha',
      headers: {'content-type': 'application/x-www-form-urlencoded'},
    );

    expect(json['error'], {
      'code': 'DEFINITION_LOAD_FAILED',
      'message': alphaLoadFailure.message,
      'details': {
        'path': alphaPath,
        'errors': ['Unknown step type "agnet"'],
      },
    });
    expect(
      form,
      allOf(contains('form-error-text'), contains('implement-plan.yaml'), contains('Unknown step type &quot;agnet')),
    );
    expect(workflows.startCalls, 0);

    await api.expectJsonObject(
      'POST',
      '/api/workflows/run',
      json: {'definition': 'implement-plan', 'project': 'beta'},
      status: 201,
    );
    expect(workflows.lastDefinition, same(shared));
  });

  test("GET /api/workflows/definitions names the project of a project's own definition", () async {
    final list = await api.expectJsonList('GET', '/api/workflows/definitions');

    expect(
      [for (final entry in list.cast<Map<String, dynamic>>()) (entry['name'], entry['project'])],
      [('implement-plan', null), ('implement-plan', 'alpha'), ('deploy', 'alpha')],
    );
    expect((list.first as Map).containsKey('project'), isFalse);
  });

  test('GET /api/workflows/definitions/<name>?project= returns the definition that project runs', () async {
    final own = await api.expectText('GET', '/api/workflows/definitions/implement-plan?project=alpha');
    final other = await api.expectText('GET', '/api/workflows/definitions/implement-plan?project=beta');
    final unscoped = await api.expectText('GET', '/api/workflows/definitions/implement-plan');

    expect(own, contains("Alpha's plan run"));
    expect(other, contains('Shared plan run'));
    expect(unscoped, contains('Shared plan run'));
  });

  test('GET definitions resolves the definition a start with the same project and variables runs', () async {
    const url = '/api/workflows/definitions/implement-plan';
    const alphaDefinition = {'name': 'implement-plan', 'source': 'project', 'project': 'alpha', 'path': null};
    const config = DartclawConfig(
      workflow: WorkflowConfig(
        defaults: WorkflowRoleDefaultsConfig(
          executor: WorkflowRoleModelConfig(provider: 'codex', model: 'gpt-5.5', effort: 'high'),
        ),
      ),
    );
    final betaDefault = ApiRouteTestClient(routes(config: config));
    final alphaDefault = ApiRouteTestClient(routes(config: config, defaultProjectId: 'alpha'));

    final byVariable = await betaDefault.expectJsonObject('GET', '$url?var=PROJECT%3Dalpha&format=json');
    final byProject = await betaDefault.expectJsonObject('GET', '$url?project=alpha&format=json');
    final byDefault = await alphaDefault.expectJsonObject('GET', '$url?format=json');
    final other = await betaDefault.expectJsonObject('GET', '$url?format=json');

    for (final preview in [byVariable, byProject, byDefault]) {
      expect(preview['definition'], alphaDefinition);
      expect(preview['yaml'], contains("Alpha's plan run"));
      expect(preview, isNot(contains('steps')));
    }
    expect(other['definition'], {'name': 'implement-plan', 'source': 'builtIn', 'path': null});

    final resolved = await betaDefault.expectJsonObject(
      'GET',
      '$url?var=PROJECT%3Dalpha&var=NOTE%3Da%3Db&resolve=true&step=work&format=json',
    );
    expect(resolved['definition'], alphaDefinition);
    expect(resolved['yaml'], allOf(contains('Do the work in alpha'), contains('gpt-5.5'), isNot(contains('@'))));
    expect(resolved['stepValues'], 'configured');
    expect((resolved['steps'] as List).single, containsPair('model', containsPair('value', 'gpt-5.5')));

    expect(await betaDefault.expectText('GET', '$url?var=PROJECT%3Dalpha&resolve=true'), resolved['yaml']);
    expect(await betaDefault.expectJsonErrorCode('GET', '$url?resolve=true&step=nope', status: 404), 'STEP_NOT_FOUND');
    expect(await betaDefault.expectJsonErrorCode('GET', '$url?var=PROJECT', status: 400), 'INVALID_INPUT');

    final broken = ApiRouteTestClient(routes(loadFailures: [alphaLoadFailure]));
    final refused = await broken.expectJsonObject('GET', '$url?var=PROJECT%3Dalpha', status: 422);
    expect(refused['error'], containsPair('code', 'DEFINITION_LOAD_FAILED'));
    expect(refused['error'], containsPair('message', alphaLoadFailure.message));
    expect(
      await broken.expectJsonErrorCode('GET', '/api/workflows/definitions/nope?project=alpha', status: 404),
      'DEFINITION_NOT_FOUND',
    );
  });
}
