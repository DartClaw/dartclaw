import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_cli/src/commands/workflow/api_workflow_connection.dart';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_run_command.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_status_command.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show FileExecutionStore, FileTaskRepository, HarnessFactory, Task, TaskStatus, TurnResult;
import 'package:dartclaw_kernel/dartclaw_kernel.dart'
    show
        DartclawConfig,
        ProviderEntry,
        ProvidersConfig,
        SecurityConfig,
        ServerConfig,
        WorkflowConfig,
        WorkflowRoleDefaultsConfig,
        WorkflowRoleModelConfig,
        WorkflowRunStatus;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        FileWorkflowRunRepository,
        WorkflowDefinition,
        WorkflowExecutionSurfaceHold,
        WorkflowLoop,
        WorkflowRun,
        WorkflowStep,
        workflowExecutionSurfaceHoldKey;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight, FakeSkillIntrospector;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../helpers/fake_api_transport.dart';
import '../../helpers/fake_exit.dart';
import '../../helpers/standalone_lease_holder.dart';

void main() {
  group('WorkflowStatusCommand', () {
    test('has --json flag', () {
      expect(WorkflowStatusCommand().argParser.options.containsKey('json'), isTrue);
    });

    test('missing run ID throws UsageException', () {
      final output = <String>[];
      final command = WorkflowStatusCommand(writeLine: output.add, exitFn: fakeExit);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      expect(() => runner.run(['status']), throwsA(isA<UsageException>()));
    });

    test('standalone status reads a persisted run with no database connection configured', () async {
      final directory = Directory.systemTemp.createTempSync('workflow_status_file_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final config = DartclawConfig(server: ServerConfig(dataDir: directory.path));
      final definition = WorkflowDefinition(
        name: 'local-review',
        description: 'Review a local change',
        steps: const [
          WorkflowStep(id: 'review', name: 'Review', prompts: ['Review the change']),
        ],
      );
      final now = DateTime.utc(2026, 6, 1);
      final store = await FileExecutionStore.open(config.standaloneExecutionPath);
      await FileWorkflowRunRepository(store).insert(
        WorkflowRun(
          id: 'local-1',
          definitionName: definition.name,
          status: WorkflowRunStatus.completed,
          startedAt: now,
          updatedAt: now,
          currentStepIndex: 1,
          definitionJson: definition.toJson(),
        ),
      );
      await store.close();
      Set<String> standaloneFiles() => {for (final entry in Directory(config.standaloneDir).listSync()) entry.path};
      final before = standaloneFiles();

      final output = <String>[];
      final command = WorkflowStatusCommand(config: config, writeLine: output.add, exitFn: fakeExit);
      await (CommandRunner<void>(
        'dartclaw',
        'test',
      )..addCommand(command)).run(['status', '--standalone', '--json', 'local-1']);

      final result = jsonDecode(output.single) as Map<String, dynamic>;
      expect(result['id'], 'local-1');
      expect(result['status'], 'completed');
      expect(result['steps'], isEmpty);
      expect(result['owner'], {'active': false});
      expect(config.database.url, isNull);
      expect(standaloneFiles(), before, reason: 'status must not create a lease file');
    });

    test('status names the branch that holds the work and why it stayed local, standalone and connected', () async {
      final directory = Directory.systemTemp.createTempSync('workflow_status_local_ending_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final config = DartclawConfig(server: ServerConfig(dataDir: directory.path));
      final now = DateTime.utc(2026, 6, 1);

      for (final (id, data, expected) in [
        (
          'inline',
          {'publish.branch': 'main', 'publish.local_reason': 'an inline run has no branch to publish from'},
          ['  Branch:      main', '  Kept local:  an inline run has no branch to publish from'],
        ),
        ('published', {'publish.branch': 'dartclaw/work'}, ['  Branch:      dartclaw/work']),
        ('unpublished', const <String, dynamic>{}, const <String>[]),
      ]) {
        final run = WorkflowRun(
          id: id,
          definitionName: 'implement-plan',
          status: WorkflowRunStatus.completed,
          startedAt: now,
          updatedAt: now,
          contextJson: {'data': data},
        );
        final store = await FileExecutionStore.open(config.standaloneExecutionPath);
        await FileWorkflowRunRepository(store).insert(run);
        await store.close();
        final transport = FakeApiTransport(
          sendResponses: [
            jsonResponse(200, {...run.toJson(), 'steps': <Object>[]}),
          ],
        );
        final connection = ApiWorkflowConnection(
          apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
        );

        for (final flags in [
          ['--standalone'],
          <String>[],
        ]) {
          final output = <String>[];
          final command = WorkflowStatusCommand(
            config: config,
            connection: connection,
            writeLine: output.add,
            exitFn: fakeExit,
          );
          await (CommandRunner<void>('dartclaw', 'test')..addCommand(command)).run(['status', ...flags, id]);

          expect(
            output.where((line) => line.contains('Branch:') || line.contains('Kept local:')),
            expected,
            reason: '$id $flags',
          );
        }
      }
    });

    test('standalone status --json carries the review evidence keys', () async {
      const evidence = {
        'review.reviewed_revision': '0123456789abcdef0123456789abcdef01234567',
        'git.final_revision': 'fedcba9876543210fedcba9876543210fedcba98',
        'plan-review.review_report_path': '/artifacts/plan-review/review_report.md',
        'architecture-review.review_report_path': '/artifacts/architecture-review/review_report.md',
        'plan-review.findings_count': 4,
        'plan-review.gating_findings_count': 2,
        'architecture-review.findings_count': 7,
        'architecture-review.gating_findings_count': 1,
      };
      final directory = Directory.systemTemp.createTempSync('workflow_status_review_evidence_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final config = DartclawConfig(server: ServerConfig(dataDir: directory.path));
      final now = DateTime.utc(2026, 6, 1);
      final store = await FileExecutionStore.open(config.standaloneExecutionPath);
      try {
        await FileWorkflowRunRepository(store).insert(
          WorkflowRun(
            id: 'local-1',
            definitionName: 'implement-plan',
            status: WorkflowRunStatus.failed,
            startedAt: now,
            updatedAt: now,
            contextJson: const {'data': evidence},
          ),
        );
      } finally {
        await store.close();
      }

      final output = <String>[];
      final command = WorkflowStatusCommand(config: config, writeLine: output.add, exitFn: fakeExit);
      await (CommandRunner<void>(
        'dartclaw',
        'test',
      )..addCommand(command)).run(['status', '--standalone', '--json', 'local-1']);

      final result = jsonDecode(output.single) as Map<String, dynamic>;
      expect((result['contextJson'] as Map<String, dynamic>)['data'], evidence);
    });

    test(
      'standalone status reports the owning process and run from another process',
      () async {
        final directory = Directory.systemTemp.createTempSync('workflow_status_owner_');
        addTearDown(() => directory.deleteSync(recursive: true));
        final config = DartclawConfig(server: ServerConfig(dataDir: directory.path));
        const runId = 'local-1';
        final now = DateTime.utc(2026, 6, 1);
        final store = await FileExecutionStore.open(config.standaloneExecutionPath);
        await FileWorkflowRunRepository(store).insert(
          WorkflowRun(
            id: runId,
            definitionName: 'local-review',
            status: WorkflowRunStatus.running,
            startedAt: now,
            updatedAt: now,
          ),
        );
        await FileTaskRepository(store).insert(
          Task(
            id: 'review',
            title: 'Review',
            description: 'Review the change',
            status: TaskStatus.running,
            createdAt: now,
            workflowRunId: runId,
            stepIndex: 0,
          ),
        );
        await store.close();
        final holder = await StandaloneLeaseHolder.start(config.standaloneDir, runId: runId);

        final output = <String>[];
        final command = WorkflowStatusCommand(config: config, writeLine: output.add, exitFn: fakeExit);
        await (CommandRunner<void>(
          'dartclaw',
          'test',
        )..addCommand(command)).run(['status', runId, '--standalone', '--json']);

        final result = jsonDecode(output.single) as Map<String, dynamic>;
        expect(result['owner'], {'active': true, 'pid': holder.pid, 'runId': runId});
        expect(result['id'], runId);
        expect(result['status'], 'running');
        expect((result['steps'] as List).single, containsPair('id', 'review'));
        await holder.release();
      },
      tags: 'slow',
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test('standalone status keeps the model a step recorded after a role default changed', () async {
      final directory = Directory.systemTemp.createTempSync('workflow_status_model_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final dataDir = p.join(directory.path, 'data');
      DartclawConfig configured(String executorModel) => DartclawConfig(
        providers: const ProvidersConfig(entries: {'codex': ProviderEntry(executable: 'codex', poolSize: 1)}),
        security: const SecurityConfig(contentGuardEnabled: false),
        server: ServerConfig(port: 0, dataDir: dataDir),
        workflow: WorkflowConfig(
          defaults: WorkflowRoleDefaultsConfig(
            executor: WorkflowRoleModelConfig(provider: 'codex', model: executorModel, effort: 'high'),
          ),
        ),
      );
      File(p.join(dataDir, 'workflows', 'custom', 'build.yaml'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('''
name: build
description: One executor step
steps:
  - id: implement
    name: Implement
    type: agent
    provider: "@executor"
    model: "@executor"
    prompt: Build it.
''');
      final environment = {'HOME': p.join(directory.path, 'home')};
      final output = <String>[];
      final errors = <String>[];
      final run = WorkflowRunCommand(
        config: configured('gpt-5.5'),
        reachabilityProbe: (_) async => false,
        environment: environment,
        harnessFactory: HarnessFactory()
          ..register('codex', (_) {
            final worker = FakeAgentHarness();
            worker.turnInvoked.then((_) => worker.completeSuccess(const TurnResult(finalText: 'Done.')));
            return worker;
          }),
        stdoutLine: output.add,
        stderrLine: errors.add,
        exitFn: fakeExit,
        providerAuthPreflight: FakeProviderAuthPreflight(),
        skillIntrospector: FakeSkillIntrospector({}),
      );
      await expectLater(
        (CommandRunner<void>('dartclaw', 'test')..addCommand(run)).run(['run', 'build', '--standalone', '--json']),
        throwsA(isA<FakeExit>().having((exit) => exit.code, 'code', 0)),
        reason: 'the step must have run',
      );
      expect(errors, isEmpty);
      final started = jsonDecode(output.first) as Map<String, dynamic>;
      final runId = (started['run'] as Map<String, dynamic>)['id'] as String;

      output.clear();
      final status = WorkflowStatusCommand(
        config: configured('gpt-5.6'),
        environment: environment,
        writeLine: output.add,
        exitFn: fakeExit,
      );
      await (CommandRunner<void>(
        'dartclaw',
        'test',
      )..addCommand(status)).run(['status', '--standalone', '--json', runId]);

      final result = jsonDecode(output.single) as Map<String, dynamic>;
      final step = (result['steps'] as List).single as Map<String, dynamic>;
      expect(step['workflowStepExecution'], containsPair('stepId', 'implement'));
      expect(step['agentExecution'], allOf(containsPair('provider', 'codex'), containsPair('model', 'gpt-5.5')));
      expect(step['configJson'], containsPair('effort', 'high'));
    });

    test('standalone status reports absent local state without opening PostgreSQL', () async {
      final directory = Directory.systemTemp.createTempSync('workflow_status_absent_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final config = DartclawConfig(server: ServerConfig(dataDir: directory.path));
      final output = <String>[];
      final command = WorkflowStatusCommand(config: config, writeLine: output.add, exitFn: fakeExit);

      await expectLater(
        (CommandRunner<void>('dartclaw', 'test')..addCommand(command)).run(['status', '--standalone', 'old-1']),
        throwsA(isA<FakeExit>().having((error) => error.code, 'code', 1)),
      );

      expect(output.single, contains('Existing PostgreSQL runs are not imported'));
      expect(File(config.standaloneExecutionPath).existsSync(), isFalse);
    });

    test('standalone status keeps tokens and durations aligned for interrupted and completed tasks', () async {
      final directory = Directory.systemTemp.createTempSync('workflow_status_columns_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final config = DartclawConfig(server: ServerConfig(dataDir: directory.path));
      final definition = WorkflowDefinition(
        name: 'local-review',
        description: 'Review a local change',
        steps: const [
          WorkflowStep(id: 'prepare', name: 'Prepare', prompts: ['Prepare the change']),
          WorkflowStep(id: 'review', name: 'Review', prompts: ['Review the change']),
        ],
      );
      final now = DateTime.utc(2026, 6, 1);
      final store = await FileExecutionStore.open(config.standaloneExecutionPath);
      try {
        await FileWorkflowRunRepository(store).insert(
          WorkflowRun(
            id: 'local-1',
            definitionName: definition.name,
            status: WorkflowRunStatus.paused,
            startedAt: now,
            updatedAt: now,
            currentStepIndex: 1,
            definitionJson: definition.toJson(),
            contextJson: const {
              'data': {'prepare.tokenCount': 12345},
            },
          ),
        );
        final tasks = FileTaskRepository(store);
        for (final (index, status) in [TaskStatus.accepted, TaskStatus.interrupted].indexed) {
          final step = definition.steps[index];
          await tasks.insert(
            Task(
              id: step.id,
              title: step.name,
              description: step.name,
              status: status,
              createdAt: now,
              workflowRunId: 'local-1',
              stepIndex: index,
              startedAt: now,
              completedAt: now.add(Duration(seconds: index + 1)),
            ),
          );
        }
      } finally {
        await store.close();
      }

      final output = <String>[];
      final runner = CommandRunner<void>('dartclaw-workflow', 'test')
        ..addCommand(WorkflowStatusCommand(standaloneOnly: true, config: config, writeLine: output.add));
      await runner.run(['status', 'local-1']);

      final header = output.singleWhere((line) => line.contains('DURATION'));
      final accepted = output.singleWhere((line) => line.contains('accepted'));
      final interrupted = output.singleWhere((line) => line.contains('interrupted'));
      expect(accepted.indexOf('12,345'), header.indexOf('TOKENS'));
      expect(interrupted.indexOf('unavailable'), header.indexOf('TOKENS'));
      expect(accepted.indexOf('1s'), header.indexOf('DURATION'));
      expect(interrupted.indexOf('2s'), header.indexOf('DURATION'));
    });

    test('standalone status names both worktrees of a persisted promotion hold', () async {
      final directory = Directory.systemTemp.createTempSync('workflow_status_held_promotion_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final config = DartclawConfig(server: ServerConfig(dataDir: directory.path));
      final hold = WorkflowExecutionSurfaceHold(
        branch: 'work/story',
        paths: ['.github/workflows/check.yml'],
        candidate: 'promotion-candidate',
        destination: 'work/integration',
        worktreePath: '/repository/story',
        destinationWorktreePath: '/repository/integration',
      );
      final now = DateTime.utc(2026, 6, 1);
      final store = await FileExecutionStore.open(config.standaloneExecutionPath);
      try {
        await FileWorkflowRunRepository(store).insert(
          WorkflowRun(
            id: 'local-1',
            definitionName: 'local-review',
            status: WorkflowRunStatus.awaitingApproval,
            startedAt: now,
            updatedAt: now,
            contextJson: {'_approval.pending.stepId': 'promote', workflowExecutionSurfaceHoldKey: hold.toJson()},
          ),
        );
      } finally {
        await store.close();
      }

      final output = <String>[];
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..addCommand(WorkflowStatusCommand(config: config, writeLine: output.add, exitFn: fakeExit));
      await runner.run(['status', 'local-1', '--standalone']);

      final text = output.join('\n');
      expect(text, contains('Source worktree /repository/story'));
      expect(text, contains('Destination worktree /repository/integration'));
      expect(text, contains('.github/workflows/check.yml'));
      expect(text, isNot(contains('resume local-1 --standalone')));
    });

    group('connected-mode table output', () {
      final definitionJson = WorkflowDefinition(
        name: 'demo-wf',
        description: 'Demo workflow',
        steps: const [WorkflowStep(id: 'work', name: 'Work')],
      ).toJson();

      test('accounting stop recommends retry while an execution pause recommends resume', () async {
        for (final status in ['failed', 'paused']) {
          final cause = status == 'failed'
              ? "Workflow accounting unavailable for step 'work'; token usage is incomplete."
              : 'shell exited 7';
          final transport = FakeApiTransport(
            sendResponses: [
              jsonResponse(200, {
                'id': 'run-correction',
                'definitionName': 'demo-wf',
                'definitionJson': definitionJson,
                'status': status,
                'startedAt': '2026-06-01T10:00:00Z',
                'updatedAt': '2026-06-01T10:00:00Z',
                'totalTokens': 30,
                'tokenUsageComplete': false,
                'errorMessage': cause,
                'steps': [
                  {
                    'id': 'work',
                    'name': 'Work',
                    'status': status == 'failed' ? 'completed' : 'failed',
                    'tokenCount': null,
                  },
                  {'id': 'zero', 'name': 'Zero', 'status': 'completed', 'tokenCount': 0},
                ],
              }),
            ],
          );
          final output = <String>[];
          final command = WorkflowStatusCommand(
            connection: ApiWorkflowConnection(
              apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
            ),
            writeLine: output.add,
            exitFn: fakeExit,
          );
          await (CommandRunner<void>('dartclaw', 'test')..addCommand(command)).run(['status', 'run-correction']);
          final text = output.join('\n');
          expect(text, contains(cause));
          expect(text, contains('30 (incomplete lower bound)'));
          expect(output.any((line) => line.contains('Work') && line.contains('unavailable')), isTrue);
          expect(output.singleWhere((line) => line.contains('Zero')), contains('  0'));
          expect(text, isNot(contains('Approval:')));
          expect(text, contains(status == 'failed' ? 'retry run-correction' : 'resume run-correction'));
        }
      });

      test('error policy status shows cause, failed step, and matching recovery command', () async {
        for (final status in ['failed', 'paused', 'completed']) {
          final transport = FakeApiTransport(
            sendResponses: [
              jsonResponse(200, {
                'id': 'run-error',
                'definitionName': 'demo-wf',
                'definitionJson': definitionJson,
                'status': status,
                'startedAt': '2026-06-01T10:00:00Z',
                'updatedAt': '2026-06-01T10:00:00Z',
                'totalTokens': 0,
                'errorMessage': status == 'completed' ? null : 'shell exited 7',
                'steps': [
                  {'id': 'shell', 'name': 'Shell', 'status': 'failed', 'reason': 'shell exited 7'},
                ],
              }),
            ],
          );
          final output = <String>[];
          final command = WorkflowStatusCommand(
            connection: ApiWorkflowConnection(
              apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
            ),
            writeLine: output.add,
            exitFn: fakeExit,
          );
          await (CommandRunner<void>('dartclaw', 'test')..addCommand(command)).run(['status', 'run-error']);
          final text = output.join('\n');
          expect(text, contains('failed'));
          expect(text, contains('shell exited 7'));
          expect(text, isNot(contains('Approval:')));
          if (status == 'failed') expect(text, contains('retry run-error'));
          if (status == 'paused') expect(text, contains('resume run-error'));
        }
      });

      test('an older exhausted loop status directs the operator to start a new run', () async {
        final now = DateTime.utc(2026, 6, 1);
        final definition = WorkflowDefinition(
          name: 'demo-workflow',
          description: 'Check workflow',
          steps: const [
            WorkflowStep(id: 'check', name: 'Check'),
            WorkflowStep(id: 'ship', name: 'Ship'),
          ],
          loops: const [
            WorkflowLoop(id: 'verify', steps: ['check'], maxIterations: 1, exitGate: 'check.status == success'),
          ],
        );
        final run = WorkflowRun(
          id: 'run-exhausted',
          definitionName: definition.name,
          status: WorkflowRunStatus.failed,
          startedAt: now,
          updatedAt: now,
          definitionJson: definition.toJson(),
          currentStepIndex: 1,
          errorMessage: "Loop 'verify' reached max iterations (1). Exit condition not met: check.status == success",
        );
        final output = <String>[];
        final command = WorkflowStatusCommand(
          connection: ApiWorkflowConnection(
            apiClient: DartclawApiClient(
              baseUri: Uri.parse('http://localhost:3333'),
              transport: FakeApiTransport(sendResponses: [jsonResponse(200, run.toJson())]),
            ),
          ),
          writeLine: output.add,
          exitFn: fakeExit,
        );
        await (CommandRunner<void>('dartclaw', 'test')..addCommand(command)).run(['status', run.id]);

        expect(output.join('\n'), contains('start a new run'));
        expect(output.join('\n'), isNot(contains('retry ${run.id}')));
      });

      test('API table scrubs errorMessage of ANSI and control characters', () async {
        final transport = FakeApiTransport(
          sendResponses: [
            jsonResponse(200, {
              'id': 'run-1',
              'definitionName': 'demo-wf',
              'status': 'failed',
              'startedAt': '2026-06-01T10:00:00Z',
              'updatedAt': '2026-06-01T10:00:00Z',
              'totalTokens': 0,
              'errorMessage': '\x1b[2J\r\nX',
              'steps': <Object>[],
            }),
          ],
        );
        final output = <String>[];
        final command = WorkflowStatusCommand(
          connection: ApiWorkflowConnection(
            apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
          ),
          writeLine: output.add,
          exitFn: fakeExit,
        );
        final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);
        await runner.run(['status', 'run-1']);

        final errorLine = output.firstWhere((l) => l.contains('Error:'));
        expect(errorLine, endsWith('X'));
        expect(errorLine, isNot(contains('\x1b')));
        expect(errorLine, isNot(contains('\r')));
      });

      test('--json prints a completed improvement run\'s report under contextJson._improvement', () async {
        const report = {
          'repeated': false,
          'raised': [
            {'proposal_id': 'p1', 'published': 'pull_request', 'url': 'https://github.com/acme/acme/pull/7'},
          ],
          'held_back': [
            {'pattern': 'flaky retries', 'count': 2},
          ],
          'duplicates': <Object?>[],
          'refused': <Object?>[],
        };
        final transport = FakeApiTransport(
          sendResponses: [
            jsonResponse(200, {
              'id': 'run-imp',
              'definitionName': 'propose-improvements',
              'status': 'completed',
              'startedAt': '2026-06-01T10:00:00Z',
              'contextJson': {'_improvement': report},
            }),
          ],
        );
        final output = <String>[];
        final command = WorkflowStatusCommand(
          connection: ApiWorkflowConnection(
            apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
          ),
          writeLine: output.add,
          exitFn: fakeExit,
        );
        await (CommandRunner<void>('dartclaw', 'test')..addCommand(command)).run(['status', '--json', 'run-imp']);

        final printed = jsonDecode(output.join('\n')) as Map<String, dynamic>;
        expect((printed['contextJson'] as Map)['_improvement'], report);
        expect(printed, isNot(contains('owner')));
      });

      test('awaitingApproval run explains the pause with pending step and resume guidance', () async {
        final transport = FakeApiTransport(
          sendResponses: [
            jsonResponse(200, {
              'id': 'run-ap',
              'definitionName': 'demo-wf',
              'status': 'awaitingApproval',
              'startedAt': '2026-06-01T10:00:00Z',
              'totalTokens': 0,
              'isApprovalPaused': true,
              'pendingApprovalStepId': 'plan-approval',
              'contextJson': {'plan-approval.approval.message': 'Review the plan before build.'},
              'steps': [
                {'id': 'plan-approval', 'name': 'Plan Approval', 'status': 'awaiting_approval'},
              ],
            }),
          ],
        );
        final output = <String>[];
        final command = WorkflowStatusCommand(
          connection: ApiWorkflowConnection(
            apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
          ),
          writeLine: output.add,
          exitFn: fakeExit,
        );
        final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);
        await runner.run(['status', 'run-ap']);

        final joined = output.join('\n');
        expect(joined, contains('plan-approval'));
        expect(joined, contains('Review the plan before build.'));
        expect(joined, contains('dartclaw resume run-ap'));
        expect(joined, contains('dartclaw cancel run-ap'));
      });

      test('connected execution-surface hold shows the exact candidate to approve', () async {
        final hold = WorkflowExecutionSurfaceHold(
          branch: 'work/story',
          paths: ['.github/workflows/check.yml'],
          candidate: 'current-candidate-id',
          destination: 'work/integration',
        );
        final transport = FakeApiTransport(
          sendResponses: [
            jsonResponse(200, {
              'id': 'run-ap',
              'definitionName': 'demo-wf',
              'status': 'awaitingApproval',
              'startedAt': '2026-06-01T10:00:00Z',
              'isApprovalPaused': true,
              'pendingApprovalStepId': 'promote',
              'contextJson': {workflowExecutionSurfaceHoldKey: hold.toJson()},
            }),
          ],
        );
        final output = <String>[];
        final runner = CommandRunner<void>('dartclaw', 'test')
          ..addCommand(
            WorkflowStatusCommand(
              connection: ApiWorkflowConnection(
                apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
              ),
              writeLine: output.add,
            ),
          );

        await runner.run(['status', 'run-ap']);

        final text = output.join('\n');
        expect(text, contains('promote branch work/story'));
        expect(text, contains('Destination work/integration'));
        expect(output, contains('                 .github/workflows/check.yml'));
        expect(output, contains('  Candidate:   ${hold.candidate}'));
        expect(
          output,
          contains(
            '  Actions:     After review, run `dartclaw resume run-ap --candidate ${hold.candidate}` to approve',
          ),
        );
        expect(text, isNot(contains('`dartclaw resume run-ap`')));
      });

      test('a held publish lists the pull request attachments it would upload', () async {
        final hold = WorkflowExecutionSurfaceHold(
          branch: 'work/story',
          paths: ['.github/workflows/check.yml'],
          candidate: 'publish-candidate',
          publish: true,
          attachments: ['shots/login.png', 'login-flow.mp4'],
        );
        final transport = FakeApiTransport(
          sendResponses: [
            jsonResponse(200, {
              'id': 'run-ap',
              'definitionName': 'demo-wf',
              'status': 'awaitingApproval',
              'startedAt': '2026-06-01T10:00:00Z',
              'isApprovalPaused': true,
              'pendingApprovalStepId': 'ship',
              'contextJson': {workflowExecutionSurfaceHoldKey: hold.toJson()},
            }),
          ],
        );
        final output = <String>[];
        final runner = CommandRunner<void>('dartclaw', 'test')
          ..addCommand(
            WorkflowStatusCommand(
              connection: ApiWorkflowConnection(
                apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
              ),
              writeLine: output.add,
            ),
          );

        await runner.run(['status', 'run-ap']);

        final text = output.join('\n');
        expect(text, contains('The pull request will carry these attachments from the ship handoff.'));
        expect(text, contains('shots/login.png'));
        expect(text, contains('login-flow.mp4'));
      });

      test('connected execution-surface hold lists every path before the approve command', () async {
        final hold = WorkflowExecutionSurfaceHold(
          branch: 'work/story',
          paths: [for (var i = 0; i < 50; i++) '.claude/skills/${'long-skill-name-' * 4}$i/SKILL.md'],
          candidate: 'current-candidate-id',
        );
        final transport = FakeApiTransport(
          sendResponses: [
            jsonResponse(200, {
              'id': 'run-ap',
              'definitionName': 'demo-wf',
              'status': 'awaitingApproval',
              'startedAt': '2026-06-01T10:00:00Z',
              'isApprovalPaused': true,
              'pendingApprovalStepId': 'promote',
              'contextJson': {workflowExecutionSurfaceHoldKey: hold.toJson()},
            }),
          ],
        );
        final output = <String>[];
        final runner = CommandRunner<void>('dartclaw', 'test')
          ..addCommand(
            WorkflowStatusCommand(
              connection: ApiWorkflowConnection(
                apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
              ),
              writeLine: output.add,
            ),
          );

        await runner.run(['status', 'run-ap']);

        final actions = output.indexWhere((line) => line.startsWith('  Actions:'));
        expect(actions, isNonNegative);
        for (final path in hold.paths) {
          final index = output.indexOf('                 $path');
          expect(index, allOf(isNonNegative, lessThan(actions)), reason: path);
        }
      });

      test('needsInput hold on a non-approval step still surfaces its reason (context-key parity)', () async {
        // A needsInput agent step goes awaitingApproval and writes the reason to
        // the flat context key, but is not approval-typed — connected output must
        // still print it, matching the standalone synthesis.
        final transport = FakeApiTransport(
          sendResponses: [
            jsonResponse(200, {
              'id': 'run-ni',
              'definitionName': 'demo-wf',
              'status': 'awaitingApproval',
              'startedAt': '2026-06-01T10:00:00Z',
              'totalTokens': 0,
              'isApprovalPaused': true,
              'pendingApprovalStepId': 'build',
              'contextJson': {'build.approval.message': 'Need the target branch to proceed.'},
              'steps': [
                {'id': 'build', 'name': 'Build', 'status': 'awaiting_approval'},
              ],
            }),
          ],
        );
        final output = <String>[];
        final command = WorkflowStatusCommand(
          connection: ApiWorkflowConnection(
            apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
          ),
          writeLine: output.add,
          exitFn: fakeExit,
        );
        final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);
        await runner.run(['status', 'run-ni']);

        final joined = output.join('\n');
        expect(joined, contains('build'));
        expect(joined, contains('Need the target branch to proceed.'));
      });
    });
  });
}
