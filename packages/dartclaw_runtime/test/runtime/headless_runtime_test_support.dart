import 'dart:async';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show DartclawRuntime, HeadlessRuntimeStaging, ResolvedAssets, TaskService;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        FileWorkflowRunRepository,
        ProviderAuthPreflight,
        SkillIntrospector,
        WorkflowDefinition,
        WorkflowRun,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowVariable;
import 'package:dartclaw_workflow/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Never unexpectedExit(int code) {
  throw StateError('Unexpected exit($code) during headless runtime test');
}

/// Seed an orphan before startup so the sweep can find its worktree even without a run.
Future<void> seedOrphanTask(
  DartclawConfig config, {
  required String taskId,
  required String runId,
  String? projectId,
}) async {
  final store = await FileExecutionStore.open(config.standaloneExecutionPath);
  try {
    await TaskService(FileTaskRepository(store)).create(
      id: taskId,
      title: 'Workflow step',
      description: 'Cleanup worktree',
      configJson: const {'needsWorktree': true},
      projectId: projectId,
      workflowRunId: runId,
    );
  } finally {
    await store.close();
  }
}

HarnessFactory harnessFactoryFor(AgentHarness Function() builder) {
  final factory = HarnessFactory();
  factory.register('claude', (_) => builder());
  return factory;
}

HarnessFactory capturingHarnessFactory(
  Map<String, List<HarnessFactoryConfig>> capturedByProvider,
  Iterable<String> providerIds,
) {
  final factory = HarnessFactory();
  for (final providerId in providerIds) {
    factory.register(providerId, (config) {
      // Ignore capability-probe constructions (cwd:'/', no spawn) — e.g.
      // `probeContinuityProviders` during base-service registry wiring — so
      // captures reflect only real runner spawns.
      if (config.cwd != '/') {
        capturedByProvider.putIfAbsent(providerId, () => <HarnessFactoryConfig>[]).add(config);
      }
      return FakeAgentHarness();
    });
  }
  return factory;
}

/// A [FakeAgentHarness] whose [start] throws — stands in for a provider whose
/// real harness would throw from `_verifyAuth`. Used to prove base-service
/// wiring never reaches `harness.start()`.
class ThrowOnStartHarness extends FakeAgentHarness {
  @override
  Future<void> start() async {
    await super.start();
    throw StateError('harness start blew up (logged-out provider)');
  }
}

/// The publish condition of the built-in `implement-plan`.
const builtInPublishWhen =
    'PUBLISH == true || PUBLISH == auto && run_scope == plan || '
    'PUBLISH == auto && publish.local_ending == unavailable';

/// An agent that finishes every turn at once and reports [runScope] when asked for its structured output.
final class DiscoveryHarness extends FakeAgentHarness {
  new(this.runScope)
    : super(supportsStructuredOutput: true, supportsOutputSchemaConstraint: true, supportsProviderSessionResume: true);

  final String runScope;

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
    final result = super.turn(
      sessionId: sessionId,
      messages: messages,
      systemPrompt: systemPrompt,
      agentId: agentId,
      mcpServers: mcpServers,
      providerSessionId: providerSessionId,
      requestProviderSessionResume: requestProviderSessionResume,
      directory: directory,
      model: model,
      effort: effort,
      maxTurns: maxTurns,
      outputSchema: outputSchema,
    );
    completeSuccess(
      TurnResult(
        finalText: 'Discovered.',
        providerSessionId: 'discovery-session',
        providerInput: ProviderTurnInput.fresh,
        structuredOutput: outputSchema == null
            ? null
            : {
                'outputs': {'run_scope': runScope},
                'step_outcome': {'outcome': 'succeeded', 'reason': 'ok'},
              },
      ),
    );
    return result;
  }
}

/// A factory registering [ThrowOnStartHarness] for every id in [providerIds].
HarnessFactory throwOnStartHarnessFactory(Iterable<String> providerIds) {
  final factory = HarnessFactory();
  for (final providerId in providerIds) {
    factory.register(providerId, (_) => ThrowOnStartHarness());
  }
  return factory;
}

ProcessResult runGitSync(String workingDirectory, List<String> args) {
  final result = Process.runSync('git', args, workingDirectory: workingDirectory);
  if (result.exitCode != 0) {
    fail('git ${args.join(' ')} failed in $workingDirectory: ${result.stderr}');
  }
  return result;
}

/// What `git` prints in [directory], trimmed.
String git(String directory, List<String> args) => (runGitSync(directory, args).stdout as String).trim();

Future<void> waitFor(bool Function() predicate, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

final class HeadlessRuntimeFixture {
  new(this.tempDir);

  /// A later process can edit its saved run only after the standalone owner shuts down.
  Future<void> updateSavedRun(WorkflowRun run) async {
    final store = await FileExecutionStore.open(config().standaloneExecutionPath);
    try {
      await FileWorkflowRunRepository(store).update(run);
    } finally {
      await store.close();
    }
  }

  /// The data directory of every config this fixture builds.
  final Directory tempDir;

  /// Where [seedGitRepo] puts repositories: outside the data directory, since a
  /// runtime directory inside it resolves to the workspace directory instead.
  late final Directory reposDir = () {
    final dir = Directory.systemTemp.createTempSync('dartclaw_headless_repos_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    return dir;
  }();

  DartclawConfig config({
    AgentConfig agent = const AgentConfig(provider: 'claude'),
    ProvidersConfig? providers,
    CredentialsConfig credentials = const CredentialsConfig(),
    ProjectConfig projects = const ProjectConfig(),
    WorkflowConfig workflow = const WorkflowConfig(),
    TaskConfig tasks = const TaskConfig(),
  }) {
    return DartclawConfig(
      agent: agent,
      providers:
          providers ??
          ProvidersConfig(entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)}),
      credentials: credentials,
      server: ServerConfig(dataDir: tempDir.path, claudeExecutable: Platform.resolvedExecutable),
      projects: projects,
      workflow: workflow,
      tasks: tasks,
      // No headless test classifies content, so the content guard stays off.
      security: const SecurityConfig(contentGuardEnabled: false),
    );
  }

  Future<HeadlessRuntimeStaging> stage(
    DartclawConfig config, {
    HarnessFactory? harnessFactory,
    SkillIntrospector? skillIntrospector,
    ProviderAuthPreflight? providerAuthPreflight,
    String? runtimeCwd,
    bool autoDispose = true,
    ResolvedAssets? resolvedAssets,
    bool preferSourceTreeAssets = false,
    void Function(String)? stderrLine,
  }) async {
    final staging = await DartclawRuntime.stageHeadless(
      config,
      dataDir: tempDir.path,
      environment: {'HOME': p.join(tempDir.path, 'fake-home')},
      runtimeCwd: runtimeCwd,
      harnessFactory: harnessFactory ?? harnessFactoryFor(() => FakeAgentHarness()),
      stderrLine: stderrLine ?? (_) {},
      exitFn: unexpectedExit,
      skillIntrospector: skillIntrospector,
      // Default to an authenticated auth preflight so wiring tests never spawn a
      // real provider CLI; tests that exercise the gate inject their own.
      providerAuthPreflight: providerAuthPreflight ?? FakeProviderAuthPreflight(),
      resolvedAssets: resolvedAssets,
      preferSourceTreeAssets: preferSourceTreeAssets,
    );
    if (autoDispose) {
      addTearDown(staging.dispose);
    }
    return staging;
  }

  /// Stages and completes for execution, the shape a caller that does not gate
  /// auth itself ends up with.
  Future<DartclawRuntime> runtime(
    DartclawConfig config, {
    HarnessFactory? harnessFactory,
    SkillIntrospector? skillIntrospector,
    ProviderAuthPreflight? providerAuthPreflight,
    String? runtimeCwd,
    bool autoDispose = true,
    Set<String>? providers,
  }) async {
    final staging = await stage(
      config,
      harnessFactory: harnessFactory,
      skillIntrospector: skillIntrospector,
      providerAuthPreflight: providerAuthPreflight,
      runtimeCwd: runtimeCwd,
      autoDispose: false,
    );
    final wired = await staging.completeForExecution(providers ?? {config.agent.provider});
    if (autoDispose) {
      addTearDown(wired.shutdown);
    }
    return wired;
  }

  Future<T> withWiredRuntime<T>(
    DartclawConfig config, {
    required String runtimeCwd,
    HarnessFactory? harnessFactory,
    required Future<T> Function(DartclawRuntime runtime) body,
  }) async {
    DartclawRuntime? wired;
    try {
      wired = await runtime(config, runtimeCwd: runtimeCwd, harnessFactory: harnessFactory, autoDispose: false);
      return await body(wired);
    } finally {
      if (wired != null) {
        await wired.shutdown();
      }
    }
  }

  Directory seedGitRepo(String name, {String readme = 'hello\n'}) {
    final repoDir = Directory(p.join(reposDir.path, name))..createSync(recursive: true);
    runGitSync(repoDir.path, ['init', '-b', 'main']);
    runGitSync(repoDir.path, ['config', 'user.name', 'Test User']);
    runGitSync(repoDir.path, ['config', 'user.email', 'test@example.com']);
    File(p.join(repoDir.path, 'README.md')).writeAsStringSync(readme);
    runGitSync(repoDir.path, ['add', 'README.md']);
    runGitSync(repoDir.path, ['commit', '-m', 'initial']);
    return repoDir;
  }

  /// Makes every signed commit in [repository] and its worktrees fail, as a key that cannot be unlocked does. Host Git
  /// disables hooks, so a failing hook would not stop it.
  void breakCommitSigning(String repository) {
    final signer = File(p.join(tempDir.path, 'failing-signer'))..writeAsStringSync('#!/bin/sh\nexit 1\n');
    Process.runSync('chmod', ['+x', signer.path]);
    runGitSync(repository, ['config', 'gpg.format', 'openpgp']);
    runGitSync(repository, ['config', 'gpg.program', signer.path]);
    runGitSync(repository, ['config', 'commit.gpgSign', 'true']);
  }
}

/// Makes [dir] a committed repository on [branch] whose config, attributes and
/// hooks each run a host command creating [marker], the shape an agent can give
/// a repository it may write: `core.fsmonitor`, a clean filter on every path,
/// and a `post-checkout` hook. Arms the traps last, so creating the fixture runs
/// none of them.
void armAgentWritableRepository(String dir, String marker, {String branch = 'main'}) {
  Directory(dir).createSync(recursive: true);
  runGitSync(dir, ['init', '-b', branch]);
  runGitSync(dir, ['config', 'user.name', 'Agent']);
  runGitSync(dir, ['config', 'user.email', 'agent@example.com']);
  File(p.join(dir, 'README.md')).writeAsStringSync('agent\n');
  runGitSync(dir, ['add', 'README.md']);
  runGitSync(dir, ['commit', '-m', 'initial']);
  String script(String name, String body) {
    final file = File(p.join(dir, '.git', name))..writeAsStringSync('#!/bin/sh\ntouch "$marker"\n$body');
    Process.runSync('chmod', ['+x', file.path]);
    return file.path;
  }

  runGitSync(dir, ['config', 'core.fsmonitor', script('agent-fsmonitor', 'exit 1\n')]);
  runGitSync(dir, ['config', 'filter.agent.clean', script('agent-clean', 'cat\n')]);
  File(p.join(dir, '.git', 'info', 'attributes'))
    ..createSync(recursive: true)
    ..writeAsStringSync('* filter=agent\n');
  final hook = File(p.join(dir, '.git', 'hooks', 'post-checkout'))
    ..createSync(recursive: true)
    ..writeAsStringSync('#!/bin/sh\ntouch "$marker"\n');
  Process.runSync('chmod', ['+x', hook.path]);
  if (File(marker).existsSync()) fail('arming $dir already ran an agent command');
}

/// Proves [armAgentWritableRepository]'s traps are live: host `git status` in
/// [dir] runs one of them.
void expectAgentTrapsLive(String dir, String marker) {
  Process.runSync('git', ['status'], workingDirectory: dir);
  expect(File(marker).existsSync(), isTrue, reason: 'the armed repository must run its commands under host Git');
}

WorkflowDefinition branchGuardDefinition({
  String name = 'branch-guard',
  bool projectRequired = true,
  bool branchRequired = false,
}) {
  return WorkflowDefinition(
    name: name,
    description: 'Checks local-path branch safety',
    variables: {
      'PROJECT': WorkflowVariable(required: projectRequired, description: 'Target project'),
      'BRANCH': WorkflowVariable(required: branchRequired, description: 'Requested branch'),
    },
    steps: const [
      WorkflowStep(id: 'check', name: 'Check', taskType: WorkflowTaskType.approval, prompts: ['Continue?']),
    ],
  );
}

/// The provider skill directories that exist in [root], empty ones included.
List<String> skillDirectoriesIn(String root) => [
  for (final provider in ['.agents', '.claude'])
    if (Directory(p.join(root, provider, 'skills')) case final skills when skills.existsSync()) skills.path,
];
