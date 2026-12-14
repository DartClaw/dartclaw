import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/standalone_lifecycle_support.dart' show requiredWorkflowProviders;
import 'package:dartclaw_cli/src/commands/workflow/workflow_run_command.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show DartclawRuntime, DartclawRuntimeExecutionStack, ExitFn;
import 'package:dartclaw_runtime/src/runtime/standalone_execution_lease.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show MergeResolveConfig, WorkflowDefinition, WorkflowGitStrategy, WorkflowStep, WorkflowTaskType;
import 'package:dartclaw_workflow/testing.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../helpers/fake_exit.dart';

HarnessFactory _harnessFactoryFor(AgentHarness Function() builder) {
  final factory = HarnessFactory();
  factory.register('claude', (_) => builder());
  return factory;
}

/// A [FakeAgentHarness] whose [start] throws — stands in for a logged-out
/// provider whose real harness would throw a `StateError` from `_verifyAuth`.
/// [start] records the attempt before throwing, so a test can assert it was
/// never reached (the auth preflight aborts first).
class _ThrowOnStartHarness extends FakeAgentHarness {
  @override
  Future<void> start() async {
    await super.start();
    throw StateError('harness start blew up (logged-out provider)');
  }
}

class _AutoCompletingHarness extends FakeAgentHarness {
  @override
  bool get supportsSessionContinuity => true;

  @override
  Future<TurnResult> turn({
    required String sessionId,
    required List<Map<String, dynamic>> messages,
    required String systemPrompt,
    Map<String, dynamic>? mcpServers,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? directory,
    String? model,
    String? effort,
    int? maxTurns,
    String? agentId,
    Map<String, dynamic>? outputSchema,
  }) {
    final result = super.turn(
      sessionId: sessionId,
      messages: messages,
      systemPrompt: systemPrompt,
      mcpServers: mcpServers,
      providerSessionId: providerSessionId,
      requestProviderSessionResume: requestProviderSessionResume,
      directory: directory,
      model: model,
      effort: effort,
      maxTurns: maxTurns,
      agentId: agentId,
      outputSchema: outputSchema,
    );
    Future<void>.microtask(() {
      emit(DeltaEvent('<step-outcome>{"outcome":"succeeded","reason":"test completed"}</step-outcome>'));
      completeSuccess(const TurnResult(stopReason: 'completed'));
    });
    return result;
  }
}

HarnessFactory _harnessFactoryForProviders(Iterable<String> providers, AgentHarness Function() builder) {
  final factory = HarnessFactory();
  for (final provider in providers) {
    factory.register(provider, (_) => builder());
  }
  return factory;
}

WorkflowRunCommand _standaloneCommand({
  required DartclawConfig config,
  List<String>? stdoutOutput,
  List<String>? stderrOutput,
  HarnessFactory? harnessFactory,
  Future<bool> Function(Uri)? reachabilityProbe,
  Map<String, String>? environment,
  FakeProviderAuthPreflight? providerAuthPreflight,
  FakeSkillIntrospector? skillIntrospector,
  InMemoryWorkflowRunRepository? runs,
  ExitFn exitFn = fakeExit,
  bool runWorkflowSkillsBootstrap = false,
}) {
  final tasks = InMemoryTaskRepository();
  runs ??= InMemoryWorkflowRunRepository();
  final agentExecutions = InMemoryAgentExecutionRepository();
  final stepExecutions = InMemoryWorkflowStepExecutionRepository();
  return WorkflowRunCommand(
    config: config,
    reachabilityProbe: reachabilityProbe ?? (_) async => false,
    environment: environment,
    harnessFactory: harnessFactory ?? _harnessFactoryFor(() => FakeAgentHarness()),
    taskBackendFactory: (_) async => openPreparedTaskBackend(),
    taskBackendIsPrepared: true,
    taskRepositoryFactory: (_) => tasks,
    workflowRunRepositoryFactory: (_) => runs!,
    agentExecutionRepositoryFactory: (_) => agentExecutions,
    workflowStepExecutionRepositoryFactory: (_) => stepExecutions,
    executionRepositoryTransactorFactory: (_) => const InMemoryExecutionRepositoryTransactor(),
    stdoutLine: stdoutOutput?.add ?? (_) {},
    stderrLine: stderrOutput?.add ?? (_) {},
    exitFn: exitFn,
    runWorkflowSkillsBootstrap: runWorkflowSkillsBootstrap,
    providerAuthPreflight: providerAuthPreflight ?? FakeProviderAuthPreflight(),
    skillIntrospector: skillIntrospector ?? FakeSkillIntrospector({}),
  );
}

Never _unexpectedRuntimeExit(int code) {
  throw StateError('Unexpected exit($code) during standalone runtime composition');
}

void main() {
  group('WorkflowRunCommand standalone mode', () {
    late Directory tempDir;
    late DartclawConfig config;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('dartclaw_workflow_run_standalone_test_');
      config = DartclawConfig(
        agent: const AgentConfig(provider: 'claude'),
        server: ServerConfig(port: 0, dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      );

      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'))..createSync(recursive: true);
      File(p.join(workflowsDir.path, 'ci-demo.yaml')).writeAsStringSync('''
name: ci-demo
description: Demo standalone workflow
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    prompt: |
      printf 'standalone-ok\\n'
''');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('standalone json mode emits structured events and closes its log before exiting 0', () async {
      final output = <String>[];
      final errors = <String>[];
      final logFile = File(p.join(config.logsDir, 'workflow.log'));
      String? logAtExit;
      final command = _standaloneCommand(
        config: config,
        stdoutOutput: output,
        stderrOutput: errors,
        exitFn: (code) {
          logAtExit = logFile.readAsStringSync();
          Logger('WorkflowRunCommandTest').info('exit callback');
          fakeExit(code);
        },
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'ci-demo', '--standalone', '--json']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 0)),
      );

      expect(output.first, contains('"type":"run_started"'));
      expect(output.any((line) => line.contains('"type":"workflow_step_completed"')), isTrue);
      expect(
        output.any(
          (line) => line.contains('"type":"workflow_status_changed"') && line.contains('"newStatus":"completed"'),
        ),
        isTrue,
      );
      // The settle-time digest is emitted as a single structured object (S04).
      expect(output.last, contains('"type":"workflow_run_digest"'));
      expect(logAtExit, contains('completed successfully'));
      expect(logFile.readAsStringSync(), isNot(contains('exit callback')));
      expect(output.last, contains('"nextActions"'));
      expect(errors, isEmpty);
    });

    test('a second standalone run reports the active owner and exits 1', () async {
      final lease = await StandaloneExecutionLease.acquire(config.standaloneDir);
      try {
        final output = <String>[];
        final errors = <String>[];
        final command = _standaloneCommand(config: config, stdoutOutput: output, stderrOutput: errors);
        final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

        await expectLater(
          () => runner.run(['run', 'ci-demo', '--standalone', '--json']),
          throwsA(isA<FakeExit>().having((error) => error.code, 'code', 1)),
        );

        expect(output, isEmpty);
        expect(errors, hasLength(1));
        expect(errors.single, contains('A standalone workflow execution is already active'));
      } finally {
        await lease.release();
      }
    });

    // TI01 parity pin: the standalone lane's --json stream, enumerated in order
    // with each frame's full key set. `contains`-per-type assertions cannot
    // detect a dropped frame, a reordering or a lost key; this can.
    test('TI01 standalone --json emits the full ordered frame sequence', () async {
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'mixed.yaml')).writeAsStringSync('''
name: mixed
description: One passing then one failing bash step
steps:
  - id: ok-step
    name: Ok Step
    type: bash
    prompt: |
      printf 'ok\\n'
  - id: bad-step
    name: Bad Step
    type: bash
    prompt: |
      echo "boom" >&2
      exit 3
''');

      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(config: config, stdoutOutput: output, stderrOutput: errors);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'mixed', '--standalone', '--json']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      final frames = output.map((line) => jsonDecode(line) as Map<String, dynamic>).toList();
      expect(frames.map((frame) => '${frame['type']} ${frame.keys.join(',')}').toList(), [
        'run_started type,run',
        'workflow_status_changed type,runId,definitionName,oldStatus,newStatus,errorMessage',
        'workflow_step_completed type,runId,stepId,stepIndex,totalSteps,taskId,success,tokenCount,durationMs',
        'workflow_step_completed type,runId,stepId,stepIndex,totalSteps,taskId,success,reason,tokenCount,durationMs',
        'workflow_status_changed type,runId,definitionName,oldStatus,newStatus,errorMessage',
        'workflow_run_digest type,runId,status,totalTokens,tokenUsageComplete,steps,nextActions',
      ], reason: 'renderer-authored payloads are lane-owned and must not converge on the connected lane\'s echo');
      // The renderer-authored keys the connected lane never carries.
      expect(frames[1]['definitionName'], 'mixed');
      expect(frames[2]['durationMs'], isA<int>());
      expect(frames[2]['stepId'], 'ok-step');
      expect(frames[2]['success'], isTrue);
      expect(frames[3]['stepId'], 'bad-step');
      expect(frames[3]['success'], isFalse);
      expect(frames[3]['reason'], 'exited with code 3');
      expect(frames[4]['newStatus'], 'failed');
      // The settle digest is the final line.
      expect(frames.last['type'], 'workflow_run_digest');
      expect(errors, isEmpty);
    });

    // TI01 parity pin: the standalone lane's text output, enumerated in order.
    test('TI01 standalone text mode emits the full ordered stdout', () async {
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'mixed.yaml')).writeAsStringSync('''
name: mixed
description: One passing then one failing bash step
steps:
  - id: ok-step
    name: Ok Step
    type: bash
    prompt: |
      printf 'ok\\n'
  - id: bad-step
    name: Bad Step
    type: bash
    prompt: |
      echo "boom" >&2
      exit 3
''');

      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(config: config, stdoutOutput: output, stderrOutput: errors);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'mixed', '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      final runIdPattern = RegExp(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}');
      expect(output.map((line) => line.replaceAll(runIdPattern, '<run-id>')).toList(), [
        '[workflow] Starting: mixed (2 steps)',
        '[step 1/2] ok-step: completed (0 tokens)',
        '[step 2/2] bad-step: failed – exited with code 3',
        "[workflow] Failed at step 2/2: Step 'bad-step' (Bad Step) failed: exited with code 3",
        '[digest] Run <run-id> – failed',
        '  1. ok-step: completed (0 tokens)',
        '  2. bad-step: failed – exited with code 3 (0 tokens)',
        '[digest] Next:',
        '  dartclaw retry <run-id> --standalone',
      ]);
      expect(errors, isEmpty);
    });

    test('bash-only workflow neither probes nor starts the logged-out default provider', () async {
      final harnesses = <_ThrowOnStartHarness>[];
      final factory = HarnessFactory()
        ..register('claude', (_) {
          final harness = _ThrowOnStartHarness();
          harnesses.add(harness);
          return harness;
        });
      final preflight = FakeProviderAuthPreflight(unauthenticated: {'claude'});
      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(
        config: config,
        stdoutOutput: output,
        stderrOutput: errors,
        harnessFactory: factory,
        providerAuthPreflight: preflight,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'ci-demo', '--standalone']),
        throwsA(isA<FakeExit>().having((error) => error.code, 'code', 0)),
      );

      expect(preflight.probed, isEmpty, reason: 'a deterministic workflow has no provider auth dependency');
      expect(harnesses.every((harness) => !harness.startCalled), isTrue);
      expect(output.any((line) => line.contains('[workflow] Completed')), isTrue);
      expect(errors, isEmpty);
    });

    test('standalone json failed step payload forwards reason and stays additive (S01/TI04)', () async {
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'failing.yaml')).writeAsStringSync('''
name: failing
description: A bash step that fails
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    prompt: |
      echo "boom" >&2
      exit 3
''');

      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(config: config, stdoutOutput: output, stderrOutput: errors);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(() => runner.run(['run', 'failing', '--standalone', '--json']), throwsA(isA<FakeExit>()));

      final stepCompleted = output
          .where((line) => line.contains('"type":"workflow_step_completed"'))
          .map((line) => jsonDecode(line) as Map<String, dynamic>)
          .toList();
      expect(stepCompleted, isNotEmpty);
      final failed = stepCompleted.firstWhere((p) => p['success'] == false);
      // The failed step's reason is plumbed onto the --json payload (S01) so an
      // operator never has to open context.json to learn why a step stopped.
      expect(failed['reason'], isNotNull);
      // Existing keys remain present (additive contract — no rename/removal).
      expect(failed.keys, containsAll(['type', 'runId', 'stepId', 'stepIndex', 'success', 'tokenCount']));
      // A structured digest settles the run.
      expect(output.last, contains('"type":"workflow_run_digest"'));
      expect(errors, isEmpty);
    });

    test('standalone --inline overrides an integration-branch git strategy to inline (S01)', () async {
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'ci-demo.yaml')).writeAsStringSync('''
name: ci-demo
description: Demo workflow authored with an integration-branch git strategy
gitStrategy:
  integrationBranch: true
  worktree: shared
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    prompt: |
      printf 'standalone-ok\\n'
''');

      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(config: config, stdoutOutput: output, stderrOutput: errors);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'ci-demo', '--standalone', '--inline', '--json']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 0)),
      );

      final gitStrategy = _runStartedGitStrategy(output);
      expect(gitStrategy['integrationBranch'], isFalse);
      expect(gitStrategy['worktree'], equals('inline'));
      expect(errors, isEmpty);
    });

    test('standalone run without --inline keeps the authored git strategy (S04 regression)', () async {
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'ci-demo.yaml')).writeAsStringSync('''
name: ci-demo
description: Demo workflow authored with an integration-branch git strategy
gitStrategy:
  integrationBranch: true
  worktree: shared
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    prompt: |
      printf 'standalone-ok\\n'
''');

      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(config: config, stdoutOutput: output, stderrOutput: errors);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'ci-demo', '--standalone', '--json']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 0)),
      );

      final gitStrategy = _runStartedGitStrategy(output);
      expect(gitStrategy['integrationBranch'], isTrue);
      expect(gitStrategy['worktree'], equals('shared'));
      expect(errors, isEmpty);
    });

    test('run origin: a standalone run stores surface cli with no channel fields', () async {
      final runs = InMemoryWorkflowRunRepository();
      final command = _standaloneCommand(config: config, runs: runs);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'ci-demo', '--standalone', '--json']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 0)),
      );

      final stored = await runs.list();
      expect(stored.single.origin.toJson(), {
        'surface': 'cli',
        'channelType': null,
        'recipientId': null,
        'threadId': null,
        'sessionKey': null,
        'senderId': null,
        'starter': 'operator',
      });
    });

    test('standalone run with no config exits with init workflow guidance', () async {
      final output = <String>[];
      final command = WorkflowRunCommand(environment: {'HOME': tempDir.path}, stderrLine: output.add, exitFn: fakeExit);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);
      final savedCwd = Directory.current;

      try {
        Directory.current = tempDir;
        await expectLater(
          () => runner.run(['run', 'code-review', '--standalone']),
          throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
        );
      } finally {
        Directory.current = savedCwd;
      }

      expect(output.single, contains('No config found at ${p.join(tempDir.path, '.dartclaw', 'dartclaw.yaml')}'));
      expect(output.single, contains('dartclaw init --workflow'));
    });

    test('standalone run aborts early when a referenced credential resolves empty', () async {
      config = DartclawConfig(
        agent: const AgentConfig(provider: 'claude'),
        server: ServerConfig(port: 0, dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
        credentials: const CredentialsConfig(entries: {'github-main': CredentialEntry.githubToken(token: '')}),
        projects: const ProjectConfig(
          definitions: {
            'workflow-testing': ProjectDefinition(
              id: 'workflow-testing',
              remote: 'git@github.com:tolo/dartclaw-workflow-testing.git',
              credentials: 'github-main',
            ),
          },
        ),
      );
      final output = <String>[];
      final command = _standaloneCommand(
        config: config,
        stderrOutput: output,
        reachabilityProbe: (_) async => false,
        environment: const {},
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'ci-demo', '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(output, [
        'Credential preflight failed: project "workflow-testing" references credential "github-main" '
            'but env var GITHUB_TOKEN is unset or empty',
      ]);
    });

    test('no-skill-bootstrap rejects source-only skill metadata', () async {
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'source-only-skill.yaml')).writeAsStringSync('''
name: source-only-skill
description: Workflow that references a built-in skill without native install
steps:
  - id: discover
    name: Discover
    skill: dartclaw-discover-andthen-spec
''');

      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(
        config: config,
        stdoutOutput: output,
        stderrOutput: errors,
        environment: {'HOME': p.join(tempDir.path, 'empty-home')},
        runWorkflowSkillsBootstrap: true,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'source-only-skill', '--standalone', '--no-skill-bootstrap']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(
        output,
        containsAllInOrder([
          '[workflow] Starting: source-only-skill (1 step)',
          '[workflow] Failed at step 1/1: Missing skills for provider "claude": '
              'dartclaw-discover-andthen-spec. Available: 0 skills.',
        ]),
      );
      expect(errors, isEmpty);
    });

    test('no-skill-bootstrap rejects skill missing from the effective provider root', () async {
      config = DartclawConfig(
        agent: const AgentConfig(provider: 'codex'),
        providers: const ProvidersConfig(entries: {'codex': ProviderEntry(executable: 'codex', poolSize: 0)}),
        server: ServerConfig(port: 0, dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
        // A Codex default provider with no guards.content.model refuses startup; this test classifies nothing.
        security: const SecurityConfig(contentGuardEnabled: false),
      );
      final fakeHome = p.join(tempDir.path, 'claude-only-home');
      _writeSkill(p.join(fakeHome, '.claude', 'skills'), 'dartclaw-discover-andthen-spec');
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'))..createSync(recursive: true);
      File(p.join(workflowsDir.path, 'provider-mismatch.yaml')).writeAsStringSync('''
name: provider-mismatch
description: Workflow whose default provider cannot load the referenced skill
steps:
  - id: discover
    name: Discover
    skill: dartclaw-discover-andthen-spec
''');

      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(
        config: config,
        stdoutOutput: output,
        stderrOutput: errors,
        environment: {'HOME': fakeHome},
        harnessFactory: _harnessFactoryForProviders(['codex', 'claude'], () => FakeAgentHarness()),
        skillIntrospector: FakeSkillIntrospector({
          'claude': {'dartclaw-discover-andthen-spec'},
          'codex': {},
        }),
        runWorkflowSkillsBootstrap: true,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'provider-mismatch', '--standalone', '--no-skill-bootstrap']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(
        output,
        containsAllInOrder([
          '[workflow] Starting: provider-mismatch (1 step)',
          '[workflow] Failed at step 1/1: Missing skills for provider "codex": '
              'dartclaw-discover-andthen-spec. Available: 0 skills.',
        ]),
      );
      expect(errors, isEmpty);
    });

    test('suppresses --no-skill-bootstrap hint when a different reason was already surfaced', () async {
      // ci-demo fails validation (parallel approval) – not a skill issue.
      // The --no-skill-bootstrap hint would mislead by telling the operator
      // to fix skill provisioning, so it must not print when an exclusion
      // reason has already been shown.
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'ci-demo.yaml')).writeAsStringSync('''
name: ci-demo
description: Excluded by validation, not by skills.
steps:
  - id: gate
    name: Gate
    type: approval
    parallel: true
''');

      final output = <String>[];
      final command = _standaloneCommand(
        config: config,
        stderrOutput: output,
        environment: {'HOME': p.join(tempDir.path, 'empty-home')},
        runWorkflowSkillsBootstrap: true,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'ci-demo', '--standalone', '--no-skill-bootstrap']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(output.any((line) => line.contains('was excluded at load time')), isTrue);
      expect(
        output.every((line) => !line.contains('--no-skill-bootstrap was set')),
        isTrue,
        reason: 'Skill-bootstrap hint must not appear when an exclusion reason is already surfaced',
      );
    });

    test('matches a parse-failure exclusion to the requested name by filename basename', () async {
      // YAML fails to parse → exclusion has workflowName == null. The
      // operator types `mybroken` (matching the filename basename); the CLI
      // should surface the parse error rather than printing "Unknown workflow:".
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'mybroken.yaml')).writeAsStringSync('name: : broken syntax {{{');

      final output = <String>[];
      final command = _standaloneCommand(config: config, stderrOutput: output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'mybroken', '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(output.any((line) => line.contains('"mybroken" was excluded at load time')), isTrue);
      expect(output.any((line) => line.contains('mybroken.yaml')), isTrue);
      expect(output.every((line) => !line.startsWith('Unknown workflow:')), isTrue);
    });

    test('surfaces other-name exclusions even when some workflows did load', () async {
      // ci-demo loads cleanly. A sibling YAML fails to parse – when the
      // operator types a different unknown name, the CLI should still mention
      // the failed sibling so the operator can see partial registry damage.
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'broken-sibling.yaml')).writeAsStringSync('name: : broken syntax {{{');

      final output = <String>[];
      final command = _standaloneCommand(config: config, stderrOutput: output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'definitely-unknown', '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      final renderedOutput = output.join('\n');
      expect(output.any((line) => line.startsWith('Unknown workflow:')), isTrue, reason: renderedOutput);
      expect(
        output.any((line) => line.startsWith('Available:') && line.contains('ci-demo')),
        isTrue,
        reason: renderedOutput,
      );
      expect(output.any((line) => line.contains('Other workflows excluded')), isTrue, reason: renderedOutput);
      expect(output.any((line) => line.contains('broken-sibling')), isTrue, reason: renderedOutput);
    });

    test('surfaces validation errors when a requested workflow was excluded at load time', () async {
      // Replace the default ci-demo with one that fails validation (approval
      // step marked parallel – caught by validation, not parsing).
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'ci-demo.yaml')).writeAsStringSync('''
name: ci-demo
description: Excluded by validation.
steps:
  - id: gate
    name: Gate
    type: approval
    parallel: true
''');

      final output = <String>[];
      final command = _standaloneCommand(config: config, stderrOutput: output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'ci-demo', '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(output.any((line) => line.contains('was excluded at load time')), isTrue);
      expect(output.any((line) => line.contains('ci-demo.yaml')), isTrue);
      expect(output.every((line) => !line.startsWith('Unknown workflow:')), isTrue);
    });

    test('standalone run configures referenced provider capacity without starting a harness', () async {
      config = DartclawConfig(
        agent: const AgentConfig(provider: 'codex'),
        providers: const ProvidersConfig(
          entries: {
            'codex': ProviderEntry(executable: 'codex', poolSize: 0),
            'claude': ProviderEntry(executable: 'claude', poolSize: 1),
          },
        ),
        server: ServerConfig(port: 0, dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
        // A Codex default provider with no guards.content.model refuses startup; this test classifies nothing.
        security: const SecurityConfig(contentGuardEnabled: false),
      );
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'))..createSync(recursive: true);
      File(p.join(workflowsDir.path, 'agent-demo.yaml')).writeAsStringSync('''
name: agent-demo
description: Demo standalone agent workflow
steps:
  - id: review
    name: Review
    type: analysis
    provider: claude
    prompt: |
      Inspect the repo and say ok.
''');

      final createdHarnesses = <String, List<FakeAgentHarness>>{};
      final factory = HarnessFactory()
        ..register('claude', (_) {
          final harness = FakeAgentHarness();
          createdHarnesses.putIfAbsent('claude', () => <FakeAgentHarness>[]).add(harness);
          return harness;
        })
        ..register('codex', (_) {
          final harness = FakeAgentHarness();
          createdHarnesses.putIfAbsent('codex', () => <FakeAgentHarness>[]).add(harness);
          return harness;
        });
      final staging = await DartclawRuntime.stageHeadless(
        config,
        dataDir: config.server.dataDir,
        runWorkflowSkillsBootstrap: false,
        harnessFactory: factory,
        taskBackendFactory: (_) async => openPreparedTaskBackend(),
        stderrLine: (_) {},
        exitFn: _unexpectedRuntimeExit,
      );
      final wiring = await staging.completeForExecution({'claude'});
      addTearDown(wiring.shutdown);

      expect(createdHarnesses.values.expand((harnesses) => harnesses).every((harness) => !harness.startCalled), isTrue);
      expect(wiring.requireExecutions.primary, isNull);
      expect(wiring.requireExecutions.snapshot.providers.keys, {'claude'});
      expect(wiring.requireExecutions.snapshot.providers['claude']!.configured, 1);
    });

    test('standalone capacity wiring canonicalizes referenced provider IDs once', () async {
      const configuredProviderId = 'OpenAI-Work';
      const providerId = 'openai-work';
      config = DartclawConfig(
        agent: const AgentConfig(provider: 'codex'),
        providers: const ProvidersConfig(
          entries: {configuredProviderId: ProviderEntry(executable: 'codex', poolSize: 1)},
        ),
        server: ServerConfig(port: 0, dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
        // A Codex default provider with no guards.content.model refuses startup; this test classifies nothing.
        security: const SecurityConfig(contentGuardEnabled: false),
      );
      final createdHarnesses = <FakeAgentHarness>[];
      final factory = HarnessFactory()
        ..register(providerId, (_) {
          final harness = FakeAgentHarness();
          createdHarnesses.add(harness);
          return harness;
        });
      final staging = await DartclawRuntime.stageHeadless(
        config,
        dataDir: config.server.dataDir,
        runWorkflowSkillsBootstrap: false,
        harnessFactory: factory,
        taskBackendFactory: (_) async => openPreparedTaskBackend(),
        stderrLine: (_) {},
        exitFn: _unexpectedRuntimeExit,
      );

      final wiring = await staging.completeForExecution({configuredProviderId});
      addTearDown(wiring.shutdown);

      expect(createdHarnesses.every((harness) => !harness.startCalled), isTrue);
      expect(wiring.requireExecutions.primary, isNull);
      expect(wiring.requireExecutions.snapshot.providers.keys, {providerId});
      expect(wiring.requireExecutions.snapshot.providers[providerId]!.configured, 1);
    });

    test('S01 logged-out referenced provider aborts before workflow execution', () async {
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'));
      File(p.join(workflowsDir.path, 'agent-auth.yaml')).writeAsStringSync('''
name: agent-auth
description: Agent workflow requiring the default provider
steps:
  - id: inspect
    name: Inspect
    type: agent
    prompt: Inspect the repository.
''');
      final created = <_ThrowOnStartHarness>[];
      final factory = HarnessFactory()
        ..register('claude', (_) {
          final harness = _ThrowOnStartHarness();
          created.add(harness);
          return harness;
        });

      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(
        config: config,
        stdoutOutput: output,
        stderrOutput: errors,
        harnessFactory: factory,
        providerAuthPreflight: FakeProviderAuthPreflight(unauthenticated: {'claude'}),
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'agent-auth', '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 1)),
      );

      expect(
        errors.any((line) => line.contains('claude') && line.contains('not authenticated')),
        isTrue,
        reason: 'provider-named remediation expected: $errors',
      );
      expect(created.every((harness) => !harness.startCalled), isTrue, reason: 'no harness.start() reached');
      expect(output.every((line) => !line.contains('[workflow] Starting')), isTrue, reason: 'no workflow step ran');
    });

    test('S02 unreferenced logged-out default provider does not block a single-provider run', () async {
      // Default provider claude is unauthenticated and its start() throws, but
      // only the agent-backed step resolves to codex. The unpinned bash
      // scaffold must not cause claude to be probed or started.
      config = DartclawConfig(
        agent: const AgentConfig(provider: 'claude'),
        providers: const ProvidersConfig(entries: {'codex': ProviderEntry(executable: 'codex', poolSize: 1)}),
        server: ServerConfig(port: 0, dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      );
      final workflowsDir = Directory(p.join(config.server.dataDir, 'workflows', 'custom'))..createSync(recursive: true);
      File(p.join(workflowsDir.path, 'codex-only.yaml')).writeAsStringSync('''
name: codex-only
description: Bash scaffold plus a codex agent step
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    provider: codex
    prompt: |
      printf 'standalone-ok\\n'
  - id: agent-check
    name: Agent Check
    provider: codex
    prompt: Say OK
''');

      final claudeHarnesses = <_ThrowOnStartHarness>[];
      final factory = HarnessFactory()
        ..register('claude', (_) {
          final harness = _ThrowOnStartHarness();
          claudeHarnesses.add(harness);
          return harness;
        })
        ..register('codex', (_) => _AutoCompletingHarness());
      final preflight = FakeProviderAuthPreflight(unauthenticated: {'claude'});

      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(
        config: config,
        stdoutOutput: output,
        stderrOutput: errors,
        harnessFactory: factory,
        providerAuthPreflight: preflight,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(() => runner.run(['run', 'codex-only', '--standalone']), throwsA(isA<FakeExit>()));

      expect(preflight.probed, contains('codex'));
      expect(preflight.probed, isNot(contains('claude')), reason: 'unreferenced default must not be probed');
      expect(claudeHarnesses.every((harness) => !harness.startCalled), isTrue, reason: 'claude.start() never called');
      expect(
        output.any((line) => line.contains('agent-check') && line.contains('running (codex)')),
        isTrue,
        reason: 'codex agent path reached; output=$output probed=${preflight.probed}',
      );
      expect(errors, isEmpty);
    });

    test('S02 provider derivation reuses continueSession root provider instead of default provider', () {
      config = DartclawConfig(
        agent: const AgentConfig(provider: 'claude'),
        providers: const ProvidersConfig(entries: {'codex': ProviderEntry(executable: 'codex', poolSize: 1)}),
        server: ServerConfig(port: 0, dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      );
      final definition = WorkflowDefinition(
        name: 'codex-continue',
        description: 'Continued codex session with an unpinned continuation step',
        steps: const [
          WorkflowStep(id: 'root', name: 'Root', provider: 'codex', prompts: ['Start']),
          WorkflowStep(id: 'follow-up', name: 'Follow Up', continueSession: '@previous', prompts: ['Continue']),
        ],
      );

      expect(requiredWorkflowProviders(definition, config), {'codex'});
    });

    test('provider derivation returns no providers for a deterministic workflow', () {
      final definition = WorkflowDefinition(
        name: 'bash-only',
        description: 'No agent execution',
        steps: const [
          WorkflowStep(id: 'shell-check', name: 'Shell Check', taskType: WorkflowTaskType.bash, prompts: ['printf ok']),
        ],
      );

      expect(requiredWorkflowProviders(definition, config), isEmpty);
    });

    test('provider derivation rejects an explicitly blank provider', () {
      final definition = WorkflowDefinition(
        name: 'blank-provider',
        description: 'Invalid direct definition',
        steps: const [
          WorkflowStep(id: 'agent', name: 'Agent', provider: ' ', prompts: ['Run']),
        ],
      );

      expect(() => requiredWorkflowProviders(definition, config), throwsA(isA<StateError>()));
    });

    // Any foreach with mergeResolve enabled materializes the synthetic
    // merge-resolve preflight step on the workflow default provider, so
    // derivation includes it alongside the declared step providers.
    test('C-01 provider derivation includes synthetic merge-resolve default provider', () {
      config = _providerDerivationConfig(tempDir.path);
      expect(requiredWorkflowProviders(_mergeResolveDefinition(maxParallel: 2), config), {'claude', 'codex'});
    });

    test('S03 provider derivation includes synthetic merge-resolve provider for serial foreach', () {
      config = _providerDerivationConfig(tempDir.path);
      expect(requiredWorkflowProviders(_mergeResolveDefinition(), config), {'claude', 'codex'});
    });

    test('S03 authenticated standalone run is behavior-unchanged (no added auth output)', () async {
      // Mirrors the happy-path json-mode test but asserts the auth preflight
      // adds no stdout/stderr noise and the exit code is unchanged.
      final output = <String>[];
      final errors = <String>[];
      final command = _standaloneCommand(config: config, stdoutOutput: output, stderrOutput: errors);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await expectLater(
        () => runner.run(['run', 'ci-demo', '--standalone']),
        throwsA(isA<FakeExit>().having((e) => e.code, 'code', 0)),
      );

      expect(output.any((line) => line.contains('[workflow] Completed')), isTrue, reason: '$output');
      expect(output.every((line) => !line.contains('not authenticated')), isTrue, reason: '$output');
      expect(errors, isEmpty, reason: 'no diagnostics on happy path');
    });
  });
}

/// Extracts the effective workflow `gitStrategy` from the standalone JSON
/// `run_started` event. The event carries the run's `definitionJson`, which
/// reflects any inline override applied inside `WorkflowService.start`.
Map<String, dynamic> _runStartedGitStrategy(List<String> output) {
  final started = output
      .map((line) => jsonDecode(line) as Map<String, dynamic>)
      .firstWhere((event) => event['type'] == 'run_started');
  final run = started['run'] as Map<String, dynamic>;
  final definitionJson = run['definitionJson'] as Map<String, dynamic>;
  return definitionJson['gitStrategy'] as Map<String, dynamic>;
}

void _writeSkill(String root, String name) {
  final dir = Directory(p.join(root, name))..createSync(recursive: true);
  File(p.join(dir.path, 'SKILL.md')).writeAsStringSync('---\nname: $name\n---\n\n# $name\n');
}

DartclawConfig _providerDerivationConfig(String dataDir) => DartclawConfig(
  agent: const AgentConfig(provider: 'codex'),
  providers: const ProvidersConfig(entries: {'claude': ProviderEntry(executable: 'claude', poolSize: 1)}),
  server: ServerConfig(dataDir: dataDir, claudeExecutable: Platform.resolvedExecutable),
);

/// Foreach workflow whose merge-resolve materializes a synthetic step on the
/// default provider when [maxParallel] > 1 (parallel) and not when it is null
/// (serial) — the distinction `requiredWorkflowProviders` must honor (C-01).
WorkflowDefinition _mergeResolveDefinition({Object? maxParallel}) => WorkflowDefinition(
  name: 'merge-resolve-provider-derivation',
  description: 'Synthetic merge resolve provider derivation',
  project: 'demo',
  gitStrategy: const WorkflowGitStrategy(mergeResolve: MergeResolveConfig(enabled: true)),
  steps: [
    WorkflowStep(
      id: 'stories',
      name: 'Stories',
      taskType: WorkflowTaskType.foreach,
      mapOver: 'stories',
      foreachSteps: const ['implement'],
      maxParallel: maxParallel,
    ),
    const WorkflowStep(id: 'implement', name: 'Implement', provider: 'claude', prompts: ['Build']),
  ],
);
