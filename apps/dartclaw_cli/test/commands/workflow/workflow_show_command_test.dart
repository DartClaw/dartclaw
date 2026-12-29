import 'package:dartclaw_cli/src/commands/workflow/api_workflow_connection.dart';

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_list_command.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_show_command.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show EventBus, HarnessFactory, KvService, MessageService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        DartclawRuntime,
        ProjectServiceImpl,
        StandaloneExecutionLease,
        TaskService,
        apiReviewResolver,
        resolveLaunchDefinition,
        workflowRoutes;
import 'package:dartclaw_runtime/src/task/workflow_run_control.dart' show WorkflowRunControl;
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowDefinition,
        WorkflowDefinitionLoadException,
        WorkflowDefinitionParser,
        WorkflowService,
        WorkflowTaskType,
        embeddedWorkflowAssets;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';

import '../../helpers/fake_api_transport.dart';
import '../../helpers/fake_exit.dart';

final _roleAlias = RegExp(r'@(workflow|planner|executor|reviewer)\b');

/// Hands each request to a server's [handler], so a connected command is
/// answered by the real route.
class _HandlerTransport(final shelf.Handler handler) implements ApiTransport {
  @override
  Future<ApiResponse> send(ApiRequest request) async {
    final response = await handler(shelf.Request(request.method, request.uri, headers: request.headers));
    return ApiResponse(statusCode: response.statusCode, headers: response.headers, body: response.read());
  }

  @override
  Future<ApiResponse> openStream(ApiRequest request) => send(request);
}

/// A connection to a server that loaded [config] and reads its built-ins from
/// the binary.
Future<ApiWorkflowConnection> _serve(DartclawConfig config) async {
  final dataDir = config.server.dataDir;
  final eventBus = EventBus();
  final tasks = TaskService(InMemoryTaskRepository(), eventBus: eventBus);
  final workflows = WorkflowService.lifecycleOnly(
    repository: InMemoryWorkflowRunRepository(),
    taskService: tasks,
    messageService: MessageService(baseDir: p.join(dataDir, 'sessions')),
    eventBus: eventBus,
    kvService: KvService(filePath: p.join(dataDir, 'kv.json')),
    dataDir: dataDir,
  );
  final projects = ProjectServiceImpl(
    dataDir: dataDir,
    localDir: null,
    projectConfig: config.projects,
    credentials: config.credentials,
  );
  await projects.initialize(readOnly: true);
  addTearDown(() async {
    await projects.dispose();
    await workflows.dispose();
    await tasks.dispose();
    await eventBus.dispose();
  });
  final routes = workflowRoutes(
    workflows,
    tasks,
    await buildWorkflowRegistry(config, stderrLine: (_) {}, candidateRootsForTesting: const []),
    runControl: WorkflowRunControl(
      workflows: workflows,
      isAdmin: (_) => true,
      channelResolver: (_, _, _) => apiReviewResolver('api'),
      auditLogger: GuardAuditLogger(),
    ),
    projects: projects,
    config: config,
  );
  return ApiWorkflowConnection(
    apiClient: DartclawApiClient(
      baseUri: Uri.parse('http://localhost:3333'),
      transport: _HandlerTransport(routes.call),
    ),
  );
}

typedef _ShowResult = ({String text, List<String> lines, List<String> errors, int? exitCode});

/// Runs `show` against [connection], or standalone without one.
Future<_ShowResult> _show(DartclawConfig config, List<String> args, {ApiWorkflowConnection? connection}) async {
  final text = StringBuffer();
  final lines = <String>[];
  final errors = <String>[];
  int? exitCode;
  final runner = CommandRunner<void>('dartclaw', 'test')
    ..addCommand(
      WorkflowShowCommand(
        config: config,
        connection: connection,
        write: text.write,
        writeLine: lines.add,
        stderrLine: errors.add,
        exitFn: fakeExit,
        candidateRootsForTesting: const [],
      ),
    );
  try {
    await runner.run(['show', ...args, if (connection == null) '--standalone']);
  } on FakeExit catch (exit) {
    exitCode = exit.code;
  }
  return (text: text.toString(), lines: lines, errors: errors, exitCode: exitCode);
}

Map<String, dynamic> _document(_ShowResult result) {
  expect(result.exitCode, isNull, reason: result.errors.join('\n'));
  expect(result.text, isEmpty);
  return jsonDecode(result.lines.single) as Map<String, dynamic>;
}

WorkflowConfig _roleModels({required String executorModel}) => WorkflowConfig(
  defaults: WorkflowRoleDefaultsConfig(
    workflow: const WorkflowRoleModelConfig(provider: 'claude', model: 'claude-sonnet-5'),
    executor: WorkflowRoleModelConfig(provider: 'codex', model: executorModel, effort: 'high'),
    reviewer: const WorkflowRoleModelConfig(model: 'claude-opus-5'),
  ),
);

void main() {
  group('WorkflowShowCommand', () {
    late Directory tempDir;
    late DartclawConfig config;
    late StringBuffer stdoutBuffer;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('workflow_show_test_');
      config = DartclawConfig(
        server: ServerConfig(dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      );
      stdoutBuffer = StringBuffer();
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('connected raw mode prints authored YAML', () async {
      const authored = 'name: implement-plan\ndescription: Demo\n';
      final transport = FakeApiTransport(
        sendResponses: [
          jsonResponse(200, {
            'yaml': authored,
            'definition': {'name': 'implement-plan', 'source': 'builtIn', 'path': null},
          }),
        ],
      );
      final apiClient = DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport);

      final result = await _show(config, ['implement-plan'], connection: ApiWorkflowConnection(apiClient: apiClient));

      expect(result.text, authored);
      final uri = transport.requests.single.uri;
      expect(uri.path, '/api/workflows/definitions/implement-plan');
      expect(uri.queryParametersAll, {
        'format': ['json'],
      });
    });

    test('connected show sends the project, every variable and the step', () async {
      final transport = FakeApiTransport(
        sendResponses: [
          jsonResponse(200, {'yaml': 'name: demo\n'}),
        ],
      );
      final apiClient = DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport);

      await _show(config, [
        'demo',
        '--project=alpha',
        '--var=FEATURE=a=b, c&d',
        '--var=BRANCH=main',
        '--resolved',
        '--step=work',
      ], connection: ApiWorkflowConnection(apiClient: apiClient));

      expect(transport.requests.single.uri.queryParametersAll, {
        'project': ['alpha'],
        'var': ['FEATURE=a=b, c&d', 'BRANCH=main'],
        'resolve': ['true'],
        'step': ['work'],
        'format': ['json'],
      });
    });

    test('a variable without a value separator is refused as run refuses it', () async {
      await expectLater(
        _show(config, ['implement-plan', '--var', 'PROJECT']),
        throwsA(
          isA<UsageException>().having(
            (error) => error.message,
            'message',
            'Invalid variable format: "PROJECT" (expected KEY=VALUE)',
          ),
        ),
      );
    });

    test('standalone raw mode prints authored YAML from the local workspace registry', () async {
      final workflowsDir = Directory('${config.server.dataDir}/workflows/custom')..createSync(recursive: true);
      File('${workflowsDir.path}/show-demo.yaml').writeAsStringSync('''
name: show-demo
description: Demo workflow
steps:
  - id: demo
    name: Demo
    prompt: hi
''');

      final runner = CommandRunner<void>('dartclaw', 'test')
        ..addCommand(
          WorkflowShowCommand(config: config, write: stdoutBuffer.write, writeLine: (_) {}, exitFn: fakeExit),
        );

      await runner.run(['show', 'show-demo', '--standalone']);

      final output = stdoutBuffer.toString();
      expect(output, startsWith('name: show-demo'));
      expect(output, contains('description: Demo workflow'));
      expect(output, contains('steps:'));
    });

    test('standalone raw mode prints the built-in authored YAML from the binary', () async {
      final shipped = embeddedWorkflowAssets['workflows/implement-plan.yaml']!;
      final lines = <String>[];
      final errors = <String>[];
      CommandRunner<void> runner() => CommandRunner<void>('dartclaw', 'test')
        ..addCommand(
          WorkflowShowCommand(
            config: config,
            write: stdoutBuffer.write,
            writeLine: lines.add,
            stderrLine: errors.add,
            exitFn: fakeExit,
            candidateRootsForTesting: const [],
          ),
        );

      await runner().run(['show', 'implement-plan', '--standalone']);

      expect(stdoutBuffer.toString(), shipped);
      expect(lines, isEmpty);

      stdoutBuffer.clear();
      await runner().run(['show', 'implement-plan', '--standalone', '--json']);

      expect(jsonDecode(lines.single), {
        'yaml': shipped,
        'definition': {'name': 'implement-plan', 'source': 'builtIn', 'path': null},
      });
      expect(stdoutBuffer.toString(), isEmpty);
      expect(errors, isEmpty);
      expect(tempDir.listSync(recursive: true), isEmpty);
    });

    test('standalone show reports a retired built-in directory on stderr once', () async {
      final retiredDir = Directory(p.join(tempDir.path, 'workflows', 'built-in'))..createSync(recursive: true);
      File(p.join(retiredDir.path, 'implement-plan.yaml')).writeAsStringSync('name: implement-plan\n');
      final errors = <String>[];
      CommandRunner<void> runner() => CommandRunner<void>('dartclaw', 'test')
        ..addCommand(
          WorkflowShowCommand(
            config: config,
            write: stdoutBuffer.write,
            writeLine: (_) {},
            stderrLine: errors.add,
            exitFn: fakeExit,
            candidateRootsForTesting: const [],
          ),
        );

      await runner().run(['show', 'implement-plan', '--standalone']);

      expect(stdoutBuffer.toString(), embeddedWorkflowAssets['workflows/implement-plan.yaml']);
      expect(errors.single, contains(retiredDir.path));

      errors.clear();
      await runner().run(['show', 'implement-plan', '--standalone']);

      expect(errors, isEmpty);
    });

    test('standalone show of a built-in excluded at load reports not found', () async {
      final checkout = Directory(p.join(tempDir.path, 'checkout'));
      final definitionsDir = Directory(
        p.join(checkout.path, 'packages', 'dartclaw_workflow', 'lib', 'src', 'workflow', 'definitions'),
      )..createSync(recursive: true);
      final definitionPath = p.join(definitionsDir.path, 'implement-plan.yaml');
      File(definitionPath).writeAsStringSync('''
name: implement-plan
description: Fails validation
steps:
  - id: work
    name: Work
    prompt: Do {{UNDECLARED}}.
''');
      final lines = <String>[];
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..addCommand(
          WorkflowShowCommand(
            config: config,
            write: stdoutBuffer.write,
            writeLine: lines.add,
            exitFn: fakeExit,
            candidateRootsForTesting: [checkout.path],
          ),
        )
        ..addCommand(
          WorkflowListCommand(config: config, writeLine: lines.add, candidateRootsForTesting: [checkout.path]),
        );

      await expectLater(
        runner.run(['show', 'implement-plan', '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );
      expect(lines, ['Workflow not found: implement-plan']);
      expect(stdoutBuffer.toString(), isEmpty);

      lines.clear();
      await runner.run(['list', '--standalone']);

      expect(lines, contains('Excluded at load time (1):'));
      expect(lines.last, allOf(startsWith('  implement-plan ($definitionPath): '), contains('UNDECLARED')));
    });

    test('standalone raw mode prefers cwd-local workflow config', () async {
      final workspace = Directory(p.join(tempDir.path, 'workspace'))..createSync();
      final configDir = Directory(p.join(workspace.path, '.dartclaw'))..createSync();
      final dataDir = Directory(p.join(tempDir.path, 'local-data'))..createSync();
      File(p.join(configDir.path, 'dartclaw.yaml')).writeAsStringSync('''
data_dir: ${dataDir.path}
agent:
  provider: claude
''');
      final workflowsDir = Directory(p.join(dataDir.path, 'workflows', 'custom'))..createSync(recursive: true);
      File(p.join(workflowsDir.path, 'local-show.yaml')).writeAsStringSync('''
name: local-show
description: Cwd local workflow
steps:
  - id: demo
    name: Demo
    prompt: hi
''');

      final runner = CommandRunner<void>('dartclaw', 'test')
        ..argParser.addOption('config')
        ..addCommand(
          WorkflowShowCommand(
            environment: {'HOME': p.join(tempDir.path, 'home')},
            projectFallbackCwd: workspace.path,
            write: stdoutBuffer.write,
            writeLine: (_) {},
            exitFn: fakeExit,
          ),
        );

      await runner.run(['show', 'local-show', '--standalone']);

      final output = stdoutBuffer.toString();
      expect(output, startsWith('name: local-show'));
      expect(output, contains('description: Cwd local workflow'));
    });

    test(
      "standalone resolved show of implement-plan names every agent step's configured provider, model and effort",
      () async {
        DartclawConfig configured(String executorModel) => DartclawConfig(
          server: ServerConfig(dataDir: tempDir.path),
          workflow: _roleModels(executorModel: executorModel),
        );
        final gpt55 = configured('gpt-5.5');
        final shipped = WorkflowDefinitionParser().parse(embeddedWorkflowAssets['workflows/implement-plan.yaml']!);
        final agentStepIds = [
          for (final step in shipped.steps)
            if (step.taskType == WorkflowTaskType.agent) step.id,
        ];

        final document = _document(await _show(gpt55, ['implement-plan', '--resolved', '--json']));
        final steps = {for (final step in (document['steps'] as List).cast<Map<String, dynamic>>()) step['id']: step};
        Object? valueOf(String step, String field) => ((steps[step] as Map)[field] as Map)['value'];

        expect(steps.keys, agentStepIds);
        for (final id in agentStepIds) {
          expect(valueOf(id, 'provider'), isA<String>(), reason: id);
          expect(valueOf(id, 'model'), isA<String>(), reason: id);
        }
        expect(
          [
            for (final field in ['provider', 'model', 'effort']) valueOf('implement', field),
          ],
          ['codex', 'gpt-5.5', 'high'],
        );
        for (final id in ['re-review', 're-architecture-review', 'plan-review', 'architecture-review']) {
          expect((valueOf(id, 'provider'), valueOf(id, 'model')), ('claude', 'claude-opus-5'), reason: id);
        }
        expect(document['stepValues'], 'configured');
        expect(jsonEncode(document), isNot(contains(_roleAlias)));

        final text = await _show(gpt55, ['implement-plan', '--resolved']);

        expect(text.lines, isEmpty);
        expect(text.text, document['yaml']);
        expect(
          text.text.split('\n').first,
          allOf(startsWith('#'), contains('provider, model and effort'), contains('configured')),
        );
        for (final step in WorkflowDefinitionParser().parse(text.text).steps) {
          if (step.taskType != WorkflowTaskType.agent) continue;
          expect(
            (step.provider, step.model, step.effort),
            (valueOf(step.id, 'provider'), valueOf(step.id, 'model'), valueOf(step.id, 'effort')),
            reason: step.id,
          );
        }

        final changed = _document(await _show(configured('gpt-5.6'), ['implement-plan', '--resolved', '--json']));

        final implement = (changed['steps'] as List).cast<Map<String, dynamic>>().singleWhere(
          (step) => step['id'] == 'implement',
        );
        expect(implement['model'], containsPair('value', 'gpt-5.6'));
      },
    );

    group('with projects', () {
      late String alphaPlan;

      DartclawConfig projectConfig({required String defaultProject}) => DartclawConfig(
        server: ServerConfig(dataDir: p.join(tempDir.path, 'data')),
        projects: ProjectConfig(
          definitions: {
            for (final id in ['alpha', 'beta'])
              id: ProjectDefinition(id: id, localPath: p.join(tempDir.path, id), isDefault: id == defaultProject),
          },
        ),
      );

      setUp(() {
        for (final dir in ['data', 'alpha/workflows', 'beta']) {
          Directory(p.join(tempDir.path, dir)).createSync(recursive: true);
        }
        alphaPlan = p.join(tempDir.path, 'alpha', 'workflows', 'implement-plan.yaml');
      });

      test('show resolves the definition run would for the same project and variables', () async {
        // The comment and quoting would not survive a re-emitted definition.
        const alphaYaml = '''
# alpha's plan
name: implement-plan
description: "Alpha's plan run"
variables:
  PROJECT:
    required: false
    description: Project
steps:
  - id: work
    name: Work
    prompt: Work in {{PROJECT}}
''';
        const instanceYaml = '''
name: house-flow
description: The instance's own
steps:
  - id: work
    name: Work
    prompt: Work
''';
        File(alphaPlan).writeAsStringSync(alphaYaml);
        final houseFlow = p.join(tempDir.path, 'data', 'workflows', 'custom', 'house-flow.yaml');
        File(houseFlow)
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(instanceYaml);
        final alphaOwn = {'name': 'implement-plan', 'source': 'project', 'project': 'alpha', 'path': alphaPlan};
        final builtIn = {'name': 'implement-plan', 'source': 'builtIn', 'path': null};
        final instance = {'name': 'house-flow', 'source': 'instance', 'path': houseFlow};
        final builtInYaml = embeddedWorkflowAssets['workflows/implement-plan.yaml']!;

        const both = [true, false];
        const standaloneOnly = [true];
        const connectedOnly = [false];
        for (final (:defaultProject, :lanes, :name, :projectId, :variables, :origin, :yaml) in [
          (
            defaultProject: 'beta',
            lanes: both,
            name: 'implement-plan',
            projectId: null,
            variables: {'PROJECT': 'alpha'},
            origin: alphaOwn,
            yaml: alphaYaml,
          ),
          (
            defaultProject: 'beta',
            lanes: both,
            name: 'implement-plan',
            projectId: 'alpha',
            variables: <String, String>{},
            origin: alphaOwn,
            yaml: alphaYaml,
          ),
          (
            defaultProject: 'alpha',
            lanes: connectedOnly,
            name: 'implement-plan',
            projectId: null,
            variables: <String, String>{},
            origin: alphaOwn,
            yaml: alphaYaml,
          ),
          (
            defaultProject: 'alpha',
            lanes: standaloneOnly,
            name: 'implement-plan',
            projectId: null,
            variables: <String, String>{},
            origin: builtIn,
            yaml: builtInYaml,
          ),
          (
            defaultProject: 'alpha',
            lanes: both,
            name: 'implement-plan',
            projectId: 'beta',
            variables: <String, String>{},
            origin: builtIn,
            yaml: builtInYaml,
          ),
          (
            defaultProject: 'alpha',
            lanes: both,
            name: 'house-flow',
            projectId: null,
            variables: <String, String>{},
            origin: instance,
            yaml: instanceYaml,
          ),
        ]) {
          final config = projectConfig(defaultProject: defaultProject);
          final staging = await DartclawRuntime.stageHeadless(
            config,
            dataDir: config.server.dataDir,
            harnessFactory: HarnessFactory(),
            stderrLine: (_) {},
            exitFn: fakeExit,
            runtimeCwd: tempDir.path,
            environment: {'HOME': tempDir.path},
          );
          final args = [
            name,
            if (projectId != null) ...['--project', projectId],
            for (final MapEntry(:key, :value) in variables.entries) ...['--var', '$key=$value'],
          ];
          for (final standalone in lanes) {
            final connection = standalone ? null : await _serve(config);
            final reason = '$args, default $defaultProject, ${standalone ? 'standalone' : 'connected'}';
            final started = await resolveLaunchDefinition(
              staging.workflowRegistry,
              staging.projects,
              name,
              projectId: projectId,
              variables: variables,
              inCurrentCheckout: standalone && staging.startsInCurrentCheckout,
            );

            final document = _document(await _show(config, [...args, '--json'], connection: connection));

            expect(document, {'yaml': yaml, 'definition': origin}, reason: reason);
            expect(
              WorkflowDefinitionParser().parse(document['yaml'] as String).toJson(),
              started!.toJson(),
              reason: reason,
            );

            final resolved = _document(await _show(config, [...args, '--resolved', '--json'], connection: connection));

            expect(resolved['definition'], origin, reason: reason);
            if (variables['PROJECT'] case final project?) {
              expect(resolved['yaml'], contains('Work in $project'), reason: reason);
            }
            expect((await _show(config, args, connection: connection)).text, yaml, reason: reason);
          }
          await staging.dispose();
        }
      });

      test('show and list judge a definition by the providers a start judges it by', () async {
        // Only the configured provider tells that both steps continue one session on two of them.
        const mixed = '''
name: implement-plan
description: Continues a Claude session on Codex.
steps:
  - {id: review, name: Review, provider: "@reviewer", prompt: Do}
  - {id: fix, name: Fix, provider: codex, continueSession: review, prompt: Do}
''';
        final config = projectConfig(defaultProject: 'beta');
        final instancePlan = p.join(tempDir.path, 'data', 'workflows', 'custom', 'implement-plan.yaml');
        File(alphaPlan).writeAsStringSync(mixed);
        File(instancePlan)
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(mixed);
        final staging = await DartclawRuntime.stageHeadless(
          config,
          dataDir: config.server.dataDir,
          harnessFactory: HarnessFactory(),
          stderrLine: (_) {},
          exitFn: fakeExit,
          runtimeCwd: tempDir.path,
          environment: {'HOME': tempDir.path},
        );
        addTearDown(staging.dispose);
        Future<WorkflowDefinition?> started(String projectId) =>
            resolveLaunchDefinition(staging.workflowRegistry, staging.projects, 'implement-plan', projectId: projectId);

        await expectLater(started('alpha'), throwsA(isA<WorkflowDefinitionLoadException>()));
        final refused = await _show(config, ['implement-plan', '--project', 'alpha']);
        expect(refused.exitCode, 1);
        expect(refused.errors.single, allOf(contains(alphaPlan), contains('requires the same provider')));
        expect(refused.text, isEmpty);

        final builtIn = await started('beta');
        final document = _document(await _show(config, ['implement-plan', '--project', 'beta', '--json']));
        expect(document['definition'], {'name': 'implement-plan', 'source': 'builtIn', 'path': null});
        expect(WorkflowDefinitionParser().parse(document['yaml'] as String).toJson(), builtIn!.toJson());

        final listed = <String>[];
        await (CommandRunner<void>('dartclaw', 'test')..addCommand(
              WorkflowListCommand(config: config, writeLine: listed.add, candidateRootsForTesting: const []),
            ))
            .run(['list', '--standalone']);
        expect(listed, contains('Excluded at load time (2):'));
        expect(listed, contains(contains(alphaPlan)));
        expect(listed, contains(contains(instancePlan)));
      });

      test("show of an unknown project is refused with the start's message", () async {
        final config = projectConfig(defaultProject: 'beta');

        for (final (connection, exitCode) in [(null, 1), (await _serve(config), 5)]) {
          for (final args in [
            ['--project', 'nope'],
            ['--var', 'PROJECT=nope', '--resolved', '--json'],
          ]) {
            final result = await _show(config, ['implement-plan', ...args], connection: connection);

            expect(result.exitCode, exitCode, reason: '$args');
            expect(result.errors, ['Project "nope" not found'], reason: '$args');
            expect(result.text, isEmpty);
            expect(result.lines, isEmpty);
          }
        }
      });

      test('show fails on a project definition that fails to load', () async {
        final config = projectConfig(defaultProject: 'beta');

        for (final (yaml, error) in [
          ('name: implement-plan\nsteps: [\n', 'invalid YAML'),
          (
            'name: implement-plan\ndescription: Broken\nsteps:\n  - id: work\n    name: Work\n    prompt: Do {{UNDECLARED}}.\n',
            'UNDECLARED',
          ),
        ]) {
          File(alphaPlan).writeAsStringSync(yaml);
          for (final (connection, exitCode) in [(null, 1), (await _serve(config), 5)]) {
            for (final flags in [
              <String>[],
              ['--resolved', '--json'],
            ]) {
              final result = await _show(config, [
                'implement-plan',
                '--project',
                'alpha',
                ...flags,
              ], connection: connection);

              expect(result.exitCode, exitCode);
              expect(result.errors.single, allOf(contains(alphaPlan), contains(error)));
              expect(result.text, isEmpty);
              expect(result.lines, isEmpty);
            }
          }
        }
      });
    });

    test('standalone show of a step the workflow does not have reports it and exits 1', () async {
      final result = await _show(config, ['implement-plan', '--resolved', '--step', 'nope']);

      expect(result.exitCode, 1);
      expect(result.lines, ['Step "nope" not found in workflow "implement-plan"']);
      expect(result.text, isEmpty);
    });

    test('show spawns no provider and takes no lease', () async {
      final spawned = File(p.join(tempDir.path, 'spawned'));
      final provider = File(p.join(tempDir.path, 'provider.sh'))
        ..writeAsStringSync('#!/bin/sh\necho "\$@" >> "${spawned.path}"\nexit 1\n');
      expect(Process.runSync('chmod', ['+x', provider.path]).exitCode, 0);
      final dataDir = p.join(tempDir.path, 'data');
      final guarded = DartclawConfig(
        server: ServerConfig(dataDir: dataDir, claudeExecutable: provider.path),
        providers: ProvidersConfig(
          entries: {
            for (final id in ['claude', 'codex']) id: ProviderEntry(executable: provider.path),
          },
        ),
        workflow: _roleModels(executorModel: 'gpt-5.5'),
      );
      final lease = await StandaloneExecutionLease.acquire(guarded.standaloneDir);
      addTearDown(lease.release);
      await lease.recordRun('active-run');
      Set<String> files() => {for (final entry in Directory(dataDir).listSync(recursive: true)) entry.path};
      final before = files();

      expect((await _show(guarded, ['implement-plan'])).text, startsWith('name: implement-plan'));
      expect(_document(await _show(guarded, ['implement-plan', '--resolved', '--json']))['steps'], isNotEmpty);

      expect(spawned.existsSync(), isFalse);
      expect((await StandaloneExecutionLease.probe(guarded.standaloneDir))?.runId, 'active-run');
      expect(File(guarded.standaloneExecutionPath).existsSync(), isFalse);
      expect(files(), before);
    });
  });
}
