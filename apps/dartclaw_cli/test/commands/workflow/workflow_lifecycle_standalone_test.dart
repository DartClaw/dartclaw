import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_cancel_command.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_pause_command.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_resume_command.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_retry_command.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_status_command.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show DartclawRuntime;
import 'package:dartclaw_core/dartclaw_core.dart'
    show
        FileExecutionStore,
        FileTaskRepository,
        HarnessFactory,
        KvService,
        RunOrigin,
        Task,
        TaskStatus,
        WorkflowRunStatusChangedEvent;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        FileWorkflowRunRepository,
        WorkflowDefinition,
        WorkflowExecutionSurfaceHold,
        WorkflowRun,
        WorkflowStep,
        WorkflowTaskType,
        workflowContextValue;
import 'package:dartclaw_workflow/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../helpers/fake_exit.dart';
import '../../helpers/standalone_lease_holder.dart';

const _operatorOrigin = RunOrigin(surface: 'cli', starter: 'operator');

void main() {
  // ADR-060 keeps both standalone entry points on one file checkpoint.
  test('installed standalone paths reopen the isolated checkpoint', () async {
    final root = Directory.systemTemp.createTempSync('standalone_process_');
    addTearDown(() => root.deleteSync(recursive: true));
    final config = DartclawConfig(server: ServerConfig(dataDir: root.path));
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(probe.close);
    final connections = <String>[];
    probe.listen((socket) {
      connections.add(socket.remoteAddress.address);
      socket.destroy();
    });
    final gateway = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = gateway.port;
    await gateway.close();
    final yaml = File(p.join(root.path, 'dartclaw.yaml'))
      ..writeAsStringSync('''
data_dir: ${root.path}
port: $port
guards:
  content:
    enabled: false
database:
  url: postgres://fixture:synthetic@127.0.0.1:${probe.port}/offline?sslmode=disable
''');
    final workflows = Directory(p.join(root.path, 'workflows', 'custom'))..createSync(recursive: true);
    File(p.join(workflows.path, 'checkpoint.yaml')).writeAsStringSync('''
name: checkpoint
description: Continue after operator approval
steps:
  - id: gate
    name: Gate
    type: approval
    prompt: Approve to continue?
  - id: post
    name: Post
    type: bash
    prompt: printf 'resumed'
''');
    final hosted = File(config.kvPath)..writeAsStringSync('{"shared":{"value":"hosted"}}');
    final private = KvService(filePath: p.join(config.standaloneDir, 'kv.json'));
    await private.set('shared', 'private');
    await private.dispose();
    final cli = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_cli/src/runner.dart'));
    final bin = p.join(File.fromUri(cli!).parent.parent.parent.path, 'bin');

    for (final lean in [false, true]) {
      Future<String> invoke(String verb, String target, {int exitCode = 0}) async {
        final result = await Process.run(
          Platform.resolvedExecutable,
          [
            p.join(bin, lean ? 'dartclaw_workflow.dart' : 'dartclaw.dart'),
            '--config',
            yaml.path,
            if (!lean) 'workflow',
            verb,
            target,
            if (!lean) '--standalone',
            if (verb != 'resume') '--json',
          ],
          environment: {'HOME': root.path, 'DARTCLAW_HOME': root.path},
          workingDirectory: root.path,
        );
        expect(result.exitCode, exitCode, reason: '${result.stdout}\n${result.stderr}');
        return result.stdout as String;
      }

      final output = await invoke('run', 'checkpoint', exitCode: 2);
      final digest = jsonDecode(const LineSplitter().convert(output).last) as Map<String, dynamic>;
      final id = digest['runId'] as String;
      Future<Map<String, dynamic>> status() async => jsonDecode(await invoke('status', id)) as Map<String, dynamic>;
      expect(await status(), containsPair('status', 'awaitingApproval'));
      expect(await invoke('resume', id), contains('[workflow] Completed: 2/2 steps'));
      final completed = await status();
      expect(completed['id'], id);
      expect(completed['status'], 'completed');
      expect(completed['currentStepIndex'], 2);
      final data = (completed['contextJson'] as Map<String, dynamic>)['data'];
      expect(data, containsPair('gate.approval.status', 'approved'));
      expect(data, containsPair('post.exitCode', 0));
      expect(File(config.standaloneExecutionPath).existsSync(), isTrue);
      expect(hosted.readAsStringSync(), '{"shared":{"value":"hosted"}}');
      final reopened = KvService(filePath: private.filePath);
      expect(await reopened.get('shared'), 'private');
      await reopened.dispose();
      expect(connections, isEmpty);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  group('Standalone workflow lifecycle control', () {
    late Directory tempDir;
    late DartclawConfig config;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('dartclaw_workflow_lifecycle_standalone_test_');
      config = DartclawConfig(
        agent: const AgentConfig(provider: 'claude'),
        server: ServerConfig(dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('resumes standalone with isolated KV while PostgreSQL is unavailable', () async {
      final hosted = File(config.kvPath)..writeAsStringSync('{"shared":{"value":"hosted"}}');
      final private = KvService(filePath: p.join(config.standaloneDir, 'kv.json'));
      await private.set('shared', 'private');
      await private.dispose();
      final id = await runToAwaitingApproval(config, approvalThenBash(), offline: true);
      final output = <String>[];
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(resumeCommand(config, output));
      await expectLater(
        () => runner.run(['resume', id, '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 0)),
      );
      expect(output, contains(startsWith('[workflow] Completed: 2/2 steps')));
      final restarted = await DartclawRuntime.stageHeadless(
        config,
        dataDir: config.server.dataDir,
        harnessFactory: fakeHarness(),
        stderrLine: output.add,
        exitFn: fakeExit,
      );
      addTearDown(restarted.dispose);
      final saved = (await restarted.loadWorkflowRun(id))!;
      expect(saved.id, id);
      expect(saved.definitionJson, approvalThenBash().toJson());
      expect(saved.status, WorkflowRunStatus.completed);
      expect(saved.currentStepIndex, 2);
      expect(workflowContextValue(saved, 'gate.approval.status'), 'approved');
      expect(workflowContextValue(saved, 'post.status'), 'success');
      expect(workflowContextValue(saved, 'post.exitCode'), 0);
      expect(hosted.readAsStringSync(), '{"shared":{"value":"hosted"}}');
      expect(await KvService(filePath: private.filePath).get('shared'), 'private');
    });

    test('S01 resume --standalone advances an approval-paused run to completed (exit 0)', () async {
      final runId = await runToAwaitingApproval(config, approvalThenBash());

      final output = <String>[];
      final command = resumeCommand(config, output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['resume', runId, '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 0)),
      );

      // The run advanced past the gate and executed the trailing bash step,
      // not merely flipped status.
      expect(output.any((line) => line.contains('post') && line.contains('completed')), isTrue, reason: '$output');
      expect(output.any((line) => line.contains('[workflow] Completed')), isTrue, reason: '$output');
      expect(await statusOf(config, runId), WorkflowRunStatus.completed);
    });

    for (final (verb, seeded, taskStatus) in [
      ('resume', WorkflowRunStatus.paused, TaskStatus.queued),
      ('retry', WorkflowRunStatus.failed, TaskStatus.failed),
    ]) {
      test(
        '$verb reports another active standalone owner without changing the run',
        () async {
          final seed = await seedRun(config, seeded);
          await withStore(
            config,
            (store) => FileTaskRepository(store).insert(
              Task(
                id: 'seed-task',
                title: 'Step 1',
                description: 'Step 1',
                status: taskStatus,
                createdAt: DateTime.now(),
                workflowRunId: seed.runId,
                stepIndex: 0,
              ),
            ),
          );
          final before = await storedState(config);
          final holder = await StandaloneLeaseHolder.start(config.standaloneDir, runId: 'active-run');
          final output = <String>[];
          final runner = CommandRunner<void>('dartclaw', 'test')
            ..addCommand(verb == 'resume' ? resumeCommand(config, output) : retryCommand(config, output));

          await expectLater(
            () => runner.run([verb, seed.runId, '--standalone']),
            throwsA(isA<FakeExit>().having((error) => error.code, 'code', 1)),
          );

          expect(output, hasLength(1));
          expect(output.single, contains('process ${holder.pid} owns run active-run'));
          expect(await statusOf(config, seed.runId), seeded);
          expect(await storedState(config), before);
          await holder.release();
        },
        tags: 'slow',
        timeout: const Timeout(Duration(minutes: 2)),
      );
    }

    for (final (verb, settled) in [('pause', 'paused'), ('cancel', 'cancelled')]) {
      test(
        'pause or cancel from another process shows at once and the owner active until it releases ($verb)',
        () async {
          final seed = await seedRun(config, WorkflowRunStatus.running);
          final holder = await StandaloneLeaseHolder.start(config.standaloneDir, runId: seed.runId);
          final output = <String>[];
          final runner = CommandRunner<void>('dartclaw', 'test')
            ..addCommand(verb == 'pause' ? pauseCommand(config, output) : cancelCommand(config, output))
            ..addCommand(statusCommand(config, output));
          Future<Map<String, dynamic>> status() async {
            output.clear();
            await runner.run(['status', seed.runId, '--standalone', '--json']);
            return jsonDecode(output.single) as Map<String, dynamic>;
          }

          await expectLater(
            () => runner.run([verb, seed.runId, '--standalone']),
            throwsA(isA<FakeExit>().having((error) => error.code, 'code', 0)),
          );

          final held = await status();
          expect(held['status'], settled);
          expect(held['owner'], {'active': true, 'pid': holder.pid, 'runId': seed.runId});

          await holder.release();
          final released = await status();
          expect(released['status'], settled);
          expect(released['owner'], {'active': false});
        },
        tags: 'slow',
        timeout: const Timeout(Duration(minutes: 2)),
      );
    }

    test('S02 resume --standalone re-pauses at the next approval gate (exit 2)', () async {
      final runId = await runToAwaitingApproval(config, twoGates());

      final output = <String>[];
      final command = resumeCommand(config, output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['resume', runId, '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 2)),
      );

      // Drove forward through the bash step and re-paused at the second gate.
      expect(output.any((line) => line.contains('mid') && line.contains('completed')), isTrue, reason: '$output');
      expect(await statusOf(config, runId), WorkflowRunStatus.awaitingApproval);
    });

    test('S03 cancel --standalone --feedback rejects an approval-paused run', () async {
      final runId = await runToAwaitingApproval(config, approvalThenBash());

      final output = <String>[];
      final command = cancelCommand(config, output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['cancel', runId, '--standalone', '--feedback', 'rejected: wrong approach']),
        throwsA(isA<FakeExit>()),
      );

      expect(output, contains('Workflow $runId cancelled (cancelled).'));

      final cancelled = await runOf(config, runId);
      expect(cancelled?.status, WorkflowRunStatus.cancelled);
      expect(workflowContextValue(cancelled!, 'gate.approval.status'), 'rejected');
      expect(workflowContextValue(cancelled, 'gate.approval.feedback'), 'rejected: wrong approach');
    });

    test('S04 retry --standalone on a non-failed run is rejected cleanly (exit 1)', () async {
      final seed = await seedRun(config, WorkflowRunStatus.paused);
      final output = <String>[];
      final command = retryCommand(config, output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['retry', seed.runId, '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(output, contains('Cannot retry workflow in paused state (only failed workflows can be retried)'));
      expect(output.every(_looksLikeNoStackTrace), isTrue, reason: 'no Dart stack trace');
    });

    test('resume --standalone continues a running run whose owner is gone', () async {
      final seed = await seedRun(config, WorkflowRunStatus.running);
      final output = <String>[];
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(resumeCommand(config, output));

      await expectLater(
        () => runner.run(['resume', seed.runId, '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 0)),
      );

      expect(output.any((line) => line.contains('s1') && line.contains('completed')), isTrue, reason: '$output');
      expect(await statusOf(config, seed.runId), WorkflowRunStatus.completed);
    });

    test('S06 lifecycle --standalone aborts against a reachable server unless --force', () async {
      final output = <String>[];
      final command = WorkflowResumeCommand(
        config: config,
        reachabilityProbe: (_) async => true,
        harnessFactory: fakeHarness(),
        providerAuthPreflight: FakeProviderAuthPreflight(),
        skillIntrospector: FakeSkillIntrospector(const {}),
        interrupts: noInterrupts,
        writeLine: output.add,
        stderrLine: output.add,
        exitFn: fakeExit,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['resume', 'some-run', '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(output.any((line) => line.contains('A DartClaw server is running')), isTrue);
      expect(output.any((line) => line.contains('--force')), isTrue);
    });

    test('S06 --force overrides the reachable-server safety check', () async {
      final output = <String>[];
      final command = WorkflowResumeCommand(
        config: config,
        reachabilityProbe: (_) async => true,
        harnessFactory: fakeHarness(),
        providerAuthPreflight: FakeProviderAuthPreflight(),
        skillIntrospector: FakeSkillIntrospector(const {}),
        interrupts: noInterrupts,
        writeLine: output.add,
        stderrLine: output.add,
        exitFn: fakeExit,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      // With --force the safety check is bypassed; wiring proceeds and the
      // missing run surfaces as a clean not-found rather than the abort.
      await expectLater(
        () => runner.run(['resume', 'missing-run', '--standalone', '--force']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(output.any((line) => line.contains('Workflow run not found: missing-run')), isTrue, reason: '$output');
      expect(output.every((line) => !line.contains('A DartClaw server is running')), isTrue);
    });

    test('S07 status --standalone points approval hints at the zero-server lifecycle commands', () async {
      final seed = await seedApprovalPaused(config);
      final output = <String>[];
      final command = statusCommand(config, output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await runner.run(['status', '--standalone', seed.runId]);

      expect(output.any((line) => line.contains('resume ${seed.runId} --standalone')), isTrue, reason: '$output');
      expect(output.any((line) => line.contains('cancel ${seed.runId} --standalone')), isTrue, reason: '$output');
      expect(output.every((line) => !line.contains('Start `dartclaw serve`')), isTrue, reason: '$output');
    });

    test('standalone status and refused resume explain how to recover an execution-surface hold', () async {
      final hold = WorkflowExecutionSurfaceHold(
        branch: 'dartclaw/workflow/ready',
        paths: ['.github/workflows/check.yml'],
        candidate: 'review-candidate',
        publish: true,
        destination: 'origin/dartclaw/workflow/ready',
      );
      final seed = await seedRun(
        config,
        WorkflowRunStatus.awaitingApproval,
        definition: singleAgentDefinition(),
        extraContext: {'_approval.pending.stepId': 'agent', '_workflow.git.execution_surface_hold': hold.toJson()},
      );
      final output = <String>[];
      final preflight = FakeProviderAuthPreflight(unauthenticated: {'claude'});
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..addCommand(resumeCommand(config, output, preflight: preflight))
        ..addCommand(statusCommand(config, output));

      await runner.run(['status', seed.runId, '--standalone']);
      final status = output.join('\n');
      expect(status, contains('publish branch dartclaw/workflow/ready'));
      expect(status, contains('.github/workflows/check.yml'));
      expect(status, contains('save your work before cancelling'));
      expect(status, isNot(contains('resume ${seed.runId} --standalone')));

      output.clear();
      await expectLater(
        () => runner.run(['resume', seed.runId, '--standalone', '--force']),
        throwsA(isA<FakeExit>().having((error) => error.code, 'code', 1)),
      );
      final refusal = output.join('\n');
      expect(refusal, contains('Standalone resume cannot approve execution-surface changes.'));
      expect(refusal, contains('git worktree list'));
      expect(refusal, contains('start a fresh run in connected mode'));
      expect(refusal, contains('The server cannot resume this standalone run.'));
      expect(preflight.probed, isEmpty);
      expect(await statusOf(config, seed.runId), WorkflowRunStatus.awaitingApproval);
    });

    test('--force without --standalone is a usage error', () async {
      final command = resumeCommand(config, <String>[]);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(() => runner.run(['resume', 'some-run', '--force']), throwsA(isA<UsageException>()));
    });

    test('S04 resume --standalone aborts before execution when a referenced provider is logged out', () async {
      // The seeded run's agent step resolves to the default provider claude,
      // which the injected preflight reports unauthenticated. Resume must abort
      // with the friendly remediation before execution services are wired.
      final seed = await seedRun(config, WorkflowRunStatus.paused, definition: singleAgentDefinition());
      final started = <_ThrowOnStartHarness>[];
      final factory = HarnessFactory()
        ..register('claude', (_) {
          final harness = _ThrowOnStartHarness();
          started.add(harness);
          return harness;
        });

      final output = <String>[];
      final command = WorkflowResumeCommand(
        config: config,
        reachabilityProbe: (_) async => false,
        harnessFactory: factory,
        providerAuthPreflight: FakeProviderAuthPreflight(unauthenticated: {'claude'}),
        skillIntrospector: FakeSkillIntrospector(const {}),
        interrupts: noInterrupts,
        writeLine: output.add,
        stderrLine: output.add,
        exitFn: fakeExit,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['resume', seed.runId, '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(
        output.any((line) => line.contains('claude') && line.contains('not authenticated')),
        isTrue,
        reason: '$output',
      );
      expect(started.every((harness) => !harness.startCalled), isTrue, reason: 'no harness.start() before preflight');
    });

    test('cancel --standalone skips the auth gate and execution wiring', () async {
      // Cancel never executes steps, so it must not route through the
      // referenced-provider auth preflight: a logged-out provider does not
      // block cancelling an approval-paused run.
      final runId = await runToAwaitingApproval(config, approvalThenBash());

      final preflight = FakeProviderAuthPreflight(unauthenticated: {'claude'});
      final started = <_ThrowOnStartHarness>[];
      final factory = HarnessFactory()
        ..register('claude', (_) {
          final harness = _ThrowOnStartHarness();
          started.add(harness);
          return harness;
        });
      final output = <String>[];
      final command = WorkflowCancelCommand(
        config: config,
        reachabilityProbe: (_) async => false,
        harnessFactory: factory,
        providerAuthPreflight: preflight,
        skillIntrospector: FakeSkillIntrospector(const {}),
        interrupts: noInterrupts,
        writeLine: output.add,
        stderrLine: output.add,
        exitFn: fakeExit,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(() => runner.run(['cancel', runId, '--standalone']), throwsA(isA<FakeExit>()));

      expect(preflight.probed, isEmpty, reason: 'cancel must not run the auth preflight');
      expect(
        started.every((harness) => !harness.startCalled),
        isTrue,
        reason: 'cancel executes no steps and must not start a harness',
      );
      expect(output.any((line) => line.contains('cancelled')), isTrue, reason: '$output');
      expect(await statusOf(config, runId), WorkflowRunStatus.cancelled);
    });

    test('pause --standalone pauses a running run', () async {
      final seed = await seedRun(config, WorkflowRunStatus.running);
      final output = <String>[];
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(pauseCommand(config, output));

      await expectLater(
        () => runner.run(['pause', seed.runId, '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 0)),
      );

      expect(output.any((line) => line.contains('paused')), isTrue, reason: '$output');
    });

    test('TI05 pause --standalone on a non-running run is rejected cleanly (exit 1)', () async {
      final seed = await seedRun(config, WorkflowRunStatus.paused);
      final output = <String>[];
      final command = pauseCommand(config, output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['pause', seed.runId, '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(output, contains('Cannot pause workflow in paused state (only running workflows can be paused)'));
    });
  });
}

bool _looksLikeNoStackTrace(String line) => !line.contains('#0') && !line.contains('package:');

/// A [FakeAgentHarness] whose [start] throws — stands in for a logged-out
/// provider. Records the attempt so a test can assert start() was never reached.
class _ThrowOnStartHarness extends FakeAgentHarness {
  @override
  Future<void> start() async {
    await super.start();
    throw StateError('harness start blew up (logged-out provider)');
  }
}

WorkflowResumeCommand resumeCommand(
  DartclawConfig config,
  List<String> output, {
  FakeProviderAuthPreflight? preflight,
}) {
  return WorkflowResumeCommand(
    config: config,
    reachabilityProbe: (_) async => false,
    harnessFactory: fakeHarness(),
    providerAuthPreflight: preflight ?? FakeProviderAuthPreflight(),
    skillIntrospector: FakeSkillIntrospector(const {}),
    interrupts: noInterrupts,
    writeLine: output.add,
    stderrLine: output.add,
    exitFn: fakeExit,
  );
}

WorkflowRetryCommand retryCommand(DartclawConfig config, List<String> output) => WorkflowRetryCommand(
  config: config,
  reachabilityProbe: (_) async => false,
  harnessFactory: fakeHarness(),
  providerAuthPreflight: FakeProviderAuthPreflight(),
  skillIntrospector: FakeSkillIntrospector(const {}),
  interrupts: noInterrupts,
  writeLine: output.add,
  stderrLine: output.add,
  exitFn: fakeExit,
);

WorkflowPauseCommand pauseCommand(DartclawConfig config, List<String> output) => WorkflowPauseCommand(
  config: config,
  reachabilityProbe: (_) async => false,
  harnessFactory: fakeHarness(),
  providerAuthPreflight: FakeProviderAuthPreflight(),
  skillIntrospector: FakeSkillIntrospector(const {}),
  interrupts: noInterrupts,
  writeLine: output.add,
  stderrLine: output.add,
  exitFn: fakeExit,
);

WorkflowCancelCommand cancelCommand(DartclawConfig config, List<String> output) => WorkflowCancelCommand(
  config: config,
  reachabilityProbe: (_) async => false,
  harnessFactory: fakeHarness(),
  providerAuthPreflight: FakeProviderAuthPreflight(),
  skillIntrospector: FakeSkillIntrospector(const {}),
  interrupts: noInterrupts,
  writeLine: output.add,
  stderrLine: output.add,
  exitFn: fakeExit,
);

WorkflowStatusCommand statusCommand(DartclawConfig config, List<String> output) =>
    WorkflowStatusCommand(config: config, writeLine: output.add, exitFn: fakeExit);

/// Everything stored about runs and tasks, for asserting that a refusal changed nothing.
Future<String> storedState(DartclawConfig config) => withStore(
  config,
  (store) async => jsonEncode({
    'runs': [for (final run in await FileWorkflowRunRepository(store).list()) run.toJson()],
    'tasks': [for (final task in await FileTaskRepository(store).list()) task.toJson()],
  }),
);

Future<WorkflowRunStatus?> statusOf(DartclawConfig config, String runId) async => (await runOf(config, runId))?.status;

Future<WorkflowRun?> runOf(DartclawConfig config, String runId) => withRuns(config, (runs) => runs.getById(runId));

Future<String> runToAwaitingApproval(
  DartclawConfig config,
  WorkflowDefinition definition, {
  bool offline = false,
}) async {
  final staging = await DartclawRuntime.stageHeadless(
    config,
    dataDir: config.server.dataDir,
    harnessFactory: fakeHarness(),
    stderrLine: (_) {},
    exitFn: (code) => throw StateError('Unexpected exit($code) while seeding an approval-paused run'),
    providerAuthPreflight: FakeProviderAuthPreflight(),
    skillIntrospector: FakeSkillIntrospector(const {}),
  );
  final wiring = await staging.completeForExecution({config.agent.provider});
  try {
    if (offline) expect(await wiring.kvService.get('shared'), 'private');
    // Event-driven settle (no real-time polling): subscribe before start so the
    // approval-pause transition can't be missed.
    final settled = Completer<void>();
    final sub = wiring.eventBus
        .on<WorkflowRunStatusChangedEvent>()
        .where((event) => event.newStatus == WorkflowRunStatus.awaitingApproval)
        .listen((_) {
          if (!settled.isCompleted) settled.complete();
        });
    final run = await wiring.workflowService.start(definition, const {}, origin: _operatorOrigin);
    await settled.future.timeout(const Duration(seconds: 10));
    await sub.cancel();
    return run.id;
  } finally {
    await wiring.shutdown();
  }
}

Future<({String runId})> seedRun(
  DartclawConfig config,
  WorkflowRunStatus status, {
  WorkflowDefinition? definition,
  Map<String, dynamic> extraContext = const {},
}) async {
  final now = DateTime.now();
  final effectiveDefinition = definition ?? singleBashDefinition();
  final run = WorkflowRun(
    id: 'seed-${status.name}',
    definitionName: effectiveDefinition.name,
    status: status,
    startedAt: now,
    updatedAt: now,
    definitionJson: effectiveDefinition.toJson(),
    contextJson: {'data': <String, dynamic>{}, 'variables': <String, dynamic>{}, ...extraContext},
    origin: _operatorOrigin,
  );
  await withRuns(config, (runs) => runs.insert(run));
  return (runId: run.id);
}

Future<({String runId})> seedApprovalPaused(DartclawConfig config) async {
  final now = DateTime.now();
  const stepId = 'gate';
  final run = WorkflowRun(
    id: 'seed-approval',
    definitionName: 'approval-then-bash',
    status: WorkflowRunStatus.awaitingApproval,
    startedAt: now,
    updatedAt: now,
    currentStepIndex: 1,
    definitionJson: approvalThenBash().toJson(),
    contextJson: {
      'data': <String, dynamic>{},
      'variables': <String, dynamic>{},
      '$stepId.approval.status': 'pending',
      '$stepId.approval.message': 'Approve to continue?',
      '_approval.pending.stepId': stepId,
      '_approval.pending.stepIndex': 0,
    },
  );
  await withRuns(config, (runs) => runs.insert(run));
  return (runId: run.id);
}

Future<T> withRuns<T>(DartclawConfig config, Future<T> Function(FileWorkflowRunRepository) action) =>
    withStore(config, (store) => action(FileWorkflowRunRepository(store)));

Future<T> withStore<T>(DartclawConfig config, Future<T> Function(FileExecutionStore) action) async {
  final store = await FileExecutionStore.open(config.standaloneExecutionPath);
  try {
    return await action(store);
  } finally {
    await store.close();
  }
}

Stream<void> Function() get noInterrupts =>
    () => const Stream<void>.empty();

HarnessFactory fakeHarness() {
  final factory = HarnessFactory();
  factory.register('claude', (_) => FakeAgentHarness());
  return factory;
}

WorkflowDefinition approvalThenBash() => WorkflowDefinition(
  name: 'approval-then-bash',
  description: 'Approval gate followed by a bash step',
  steps: const [
    WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Approve to continue?']),
    WorkflowStep(id: 'post', name: 'Post', taskType: WorkflowTaskType.bash, prompts: ["printf 'post-step\\n'"]),
  ],
  variables: const {},
);

WorkflowDefinition twoGates() => WorkflowDefinition(
  name: 'two-gates',
  description: 'Two approval gates around a bash step',
  steps: const [
    WorkflowStep(id: 'gate1', name: 'Gate 1', taskType: WorkflowTaskType.approval, prompts: ['Approve 1?']),
    WorkflowStep(id: 'mid', name: 'Mid', taskType: WorkflowTaskType.bash, prompts: ["printf 'mid-step\\n'"]),
    WorkflowStep(id: 'gate2', name: 'Gate 2', taskType: WorkflowTaskType.approval, prompts: ['Approve 2?']),
  ],
  variables: const {},
);

WorkflowDefinition singleBashDefinition() => WorkflowDefinition(
  name: 'seed-wf',
  description: 'Minimal single-step workflow for guard-rejection seeding',
  steps: const [
    WorkflowStep(id: 's1', name: 'Step 1', taskType: WorkflowTaskType.bash, prompts: ["printf 'ok\\n'"]),
  ],
  variables: const {},
);

WorkflowDefinition singleAgentDefinition() => WorkflowDefinition(
  name: 'seed-agent-wf',
  description: 'Minimal single-step agent workflow for provider auth tests',
  steps: const [
    WorkflowStep(id: 's1', name: 'Step 1', taskType: WorkflowTaskType.agent, prompts: ['Inspect.']),
  ],
  variables: const {},
);
