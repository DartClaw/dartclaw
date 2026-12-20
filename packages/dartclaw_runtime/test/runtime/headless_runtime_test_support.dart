import 'dart:async';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show DartclawRuntime, HeadlessRuntimeStaging;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        ProcessRunner,
        ProviderAuthPreflight,
        SkillIntrospector,
        WorkflowDefinition,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowVariable;
import 'package:dartclaw_workflow/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Never unexpectedExit(int code) {
  throw StateError('Unexpected exit($code) during headless runtime test');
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
    bool runWorkflowSkillsBootstrap = false,
    bool autoDispose = true,
    Map<String, String>? environment,
    ProcessRunner? skillProvisionerProcessRunner,
    TaskRepository? taskRepository,
  }) async {
    final resolvedEnvironment = environment ?? {'HOME': p.join(tempDir.path, 'fake-home')};
    final staging = await DartclawRuntime.stageHeadless(
      config,
      dataDir: tempDir.path,
      runWorkflowSkillsBootstrap: runWorkflowSkillsBootstrap,
      environment: resolvedEnvironment,
      skillProvisionerEnvironment: resolvedEnvironment,
      runtimeCwd: runtimeCwd,
      harnessFactory: harnessFactory ?? harnessFactoryFor(() => FakeAgentHarness()),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      taskRepositoryFactory: (_) => taskRepository ?? InMemoryTaskRepository(),
      workflowRunRepositoryFactory: (_) => InMemoryWorkflowRunRepository(),
      agentExecutionRepositoryFactory: (_) => InMemoryAgentExecutionRepository(),
      workflowStepExecutionRepositoryFactory: (_) => InMemoryWorkflowStepExecutionRepository(),
      executionRepositoryTransactorFactory: (_) => const InMemoryExecutionRepositoryTransactor(),
      stderrLine: (_) {},
      exitFn: unexpectedExit,
      skillIntrospector: skillIntrospector,
      // Default to an authenticated auth preflight so wiring tests never spawn a
      // real provider CLI; tests that exercise the gate inject their own.
      providerAuthPreflight: providerAuthPreflight ?? FakeProviderAuthPreflight(),
      skillProvisionerProcessRunner: skillProvisionerProcessRunner,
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
    bool runWorkflowSkillsBootstrap = false,
    bool autoDispose = true,
    Map<String, String>? environment,
    ProcessRunner? skillProvisionerProcessRunner,
    Set<String>? providers,
    TaskRepository? taskRepository,
  }) async {
    final staging = await stage(
      config,
      harnessFactory: harnessFactory,
      skillIntrospector: skillIntrospector,
      providerAuthPreflight: providerAuthPreflight,
      runtimeCwd: runtimeCwd,
      runWorkflowSkillsBootstrap: runWorkflowSkillsBootstrap,
      autoDispose: false,
      environment: environment,
      skillProvisionerProcessRunner: skillProvisionerProcessRunner,
      taskRepository: taskRepository,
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
    TaskRepository? taskRepository,
    required Future<T> Function(DartclawRuntime runtime) body,
  }) async {
    DartclawRuntime? wired;
    try {
      wired = await runtime(
        config,
        runtimeCwd: runtimeCwd,
        harnessFactory: harnessFactory,
        autoDispose: false,
        taskRepository: taskRepository,
      );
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
      WorkflowStep(id: 'check', name: 'Check', taskType: WorkflowTaskType.agent, prompts: ['Say OK']),
    ],
  );
}

List<String> unexpectedDataDirSkillEntries(String dataDir) {
  final allowed = {
    'dartclaw-discover-andthen-spec',
    'dartclaw-discover-andthen-plan',
    'dartclaw-validate-workflow',
    'dartclaw-merge-resolve',
    'dartclaw-propose-improvements',
  };
  final roots = [Directory(p.join(dataDir, '.agents', 'skills')), Directory(p.join(dataDir, '.claude', 'skills'))];
  return [
    for (final root in roots)
      if (root.existsSync())
        for (final entity in root.listSync(followLinks: false))
          if (entity is Directory && !allowed.contains(p.basename(entity.path))) entity.path,
  ];
}

Directory seedDcNativeSkillsSource(String sourceDir) {
  final dir = Directory(sourceDir)..createSync(recursive: true);
  const skillNames = [
    'dartclaw-discover-andthen-spec',
    'dartclaw-discover-andthen-plan',
    'dartclaw-validate-workflow',
    'dartclaw-merge-resolve',
    'dartclaw-propose-improvements',
  ];
  for (final name in skillNames) {
    File(p.join(dir.path, name, 'SKILL.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('---\nname: $name\n---\n\n# $name\n');
  }
  File(p.join(dir.path, 'dartclaw-native-skills.txt')).writeAsStringSync('${skillNames.join('\n')}\n');
  return dir;
}

/// Records every subprocess the skill provisioner starts; provisioning is a
/// filesystem copy, so a suite expects no calls.
class FakeProvisionerProcessRunner {
  final List<({String executable, List<String> arguments, String? workingDirectory})> calls = [];

  Future<ProcessResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    calls.add((executable: executable, arguments: arguments, workingDirectory: workingDirectory));
    return ProcessResult(0, 0, '', '');
  }
}

const shippedDartclawSkillRefs = <String>[
  'andthen:plan',
  'andthen:exec-plan',
  'andthen:review',
  'andthen:implement-fix',
];

void seedProviderAndThenSkills(String home) {
  final claudeRoot = p.join(home, '.claude', 'skills');
  for (final name in shippedDartclawSkillRefs) {
    final dir = Directory(p.join(claudeRoot, name))..createSync(recursive: true);
    File(p.join(dir.path, 'SKILL.md')).writeAsStringSync('---\nname: $name\ndescription: fake $name\n---\n# $name\n');
  }
}
