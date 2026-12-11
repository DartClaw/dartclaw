import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_cli/src/commands/workflow/api_workflow_connection.dart';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_status_command.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show FileExecutionStore, FileTaskRepository, Task, TaskStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DartclawConfig, ServerConfig, WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        FileWorkflowRunRepository,
        WorkflowDefinition,
        WorkflowExecutionSurfaceHold,
        WorkflowLoop,
        WorkflowRun,
        WorkflowStep,
        workflowExecutionSurfaceHoldKey;
import 'package:test/test.dart';

import '../../helpers/fake_api_transport.dart';
import '../../helpers/fake_exit.dart';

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
      expect(config.database.url, isNull);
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
