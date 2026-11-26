import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

late String _staticDir;
late String _templatesDir;

/// Resolves a `dartclaw_runtime` asset directory to an absolute path.
///
/// Relative paths and cwd-relative `existsSync` probes are unsafe here: the
/// suite runs from either the package or the repo root.
Future<String> _resolveServerAssetDir(String child) async {
  final uri = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
  if (uri == null) {
    throw StateError('Could not resolve package:dartclaw_runtime.');
  }
  return p.join(File.fromUri(uri).parent.path, 'src', child);
}

HarnessFactory _harnessFactoryFor(AgentHarness harness) {
  final factory = HarnessFactory();
  factory.register('claude', (_) => harness);
  return factory;
}

void main() {
  setUpAll(() async {
    _templatesDir = await _resolveServerAssetDir('templates');
    _staticDir = await _resolveServerAssetDir('static');
    initTemplates(_templatesDir);
  });

  test('DartclawRuntime materializes embedded workflow skills', () async {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_positive_skills_');
    final dataDir = tempDir.resolveSymbolicLinksSync();
    final fakeHome = Directory(p.join(tempDir.path, 'home'))..createSync(recursive: true);
    final projectA = Directory(p.join(tempDir.path, 'project-a'))..createSync(recursive: true);
    final projectB = Directory(p.join(tempDir.path, 'project-b'))..createSync(recursive: true);
    final agentWorkspace = AgentWorkspace.managed(
      agentId: 'configured',
      dataDir: dataDir,
      ownerWorkspaceDir: p.join(dataDir, 'workspace'),
    );
    await WorkspaceService(dataDir: dataDir).prepareManagedAgents([agentWorkspace]);
    final configFile = File(p.join(tempDir.path, 'dartclaw.yaml'))..writeAsStringSync('');
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    _seedProviderAndThenSkills(fakeHome.path);
    final logService = LogService.fromConfig(format: 'human', level: 'WARNING', redactor: LogRedactor());
    logService.install();
    addTearDown(logService.dispose);

    final config = _baseConfig(
      dataDir,
      projectA: projectA.path,
      projectB: projectB.path,
      agentWorkspace: agentWorkspace,
    );
    final result = await DartclawRuntime.build(
      config,
      dataDir: dataDir,
      port: 3001,
      harnessFactory: _harnessFactoryFor(FakeAgentHarness()),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      stderrLine: (_) {},
      exitFn: _unexpectedExit,
      resolvedConfigPath: configFile.path,
      messageRedactor: MessageRedactor(),
      resolvedAssets: const ResolvedAssets.embedded(),
      skillProvisionerEnvironment: {'HOME': fakeHome.path},
      platformCapabilities: PlatformCapabilities(operatingSystem: 'windows'),
    );
    addTearDown(result.shutdownExtras);

    expect(
      () => result.configNotifier.reload(config.copyWith(container: const ContainerConfig(enabled: true))),
      throwsA(isA<UnsupportedCapabilityError>()),
    );

    expect(_unexpectedDataDirSkillEntries(dataDir), isEmpty);
    for (final name in const [
      'dartclaw-discover-andthen-spec',
      'dartclaw-discover-andthen-plan',
      'dartclaw-validate-workflow',
      'dartclaw-merge-resolve',
      'dartclaw-propose-improvements',
    ]) {
      expect(File(p.join(dataDir, '.agents', 'skills', name, 'SKILL.md')).existsSync(), isTrue, reason: name);
      expect(File(p.join(dataDir, '.claude', 'skills', name, 'SKILL.md')).existsSync(), isTrue, reason: name);
      expect(
        Link(p.join(projectA.path, '.agents', 'skills', name)).targetSync(),
        p.join(dataDir, '.agents', 'skills', name),
      );
      expect(
        Link(p.join(projectB.path, '.claude', 'skills', name)).targetSync(),
        p.join(dataDir, '.claude', 'skills', name),
      );
      expect(
        Link(p.join(agentWorkspace.directory, '.agents', 'skills', name)).targetSync(),
        p.join(dataDir, '.agents', 'skills', name),
      );
      expect(
        Link(p.join(agentWorkspace.directory, '.claude', 'skills', name)).targetSync(),
        p.join(dataDir, '.claude', 'skills', name),
      );
    }
    expect(File(p.join(dataDir, '.dartclaw-native-skills')).existsSync(), isTrue);
    expect(_findDartclawEntries(fakeHome.path), isEmpty);

    // Workflow-registry proof: every shipped built-in workflow must register
    // without filesystem skill-reference validation at load time.
    final workflowRegistry = result.workflowRegistry;
    final registeredNames = workflowRegistry.listAll().map((w) => w.name).toSet();
    for (final builtIn in const ['implement-prd', 'implement-story', 'code-review', 'propose-improvements']) {
      expect(
        registeredNames,
        contains(builtIn),
        reason:
            'Built-in workflow "$builtIn" must be registered after wire(); '
            'exclusion implies an unresolved skill ref or validator regression. '
            'Registered: $registeredNames',
      );
    }
  });
}

/// AndThen-owned skills referenced by the shipped workflow definitions.
const _shippedDartclawSkillRefs = <String>[
  'andthen:plan',
  'andthen:exec-plan',
  'andthen:review',
  'andthen:implement-fix',
];

Never _unexpectedExit(int code) {
  throw StateError('Unexpected exit($code)');
}

List<String> _findDartclawEntries(String root) {
  final dir = Directory(root);
  if (!dir.existsSync()) return const [];
  return [
    for (final entity in dir.listSync(recursive: true, followLinks: false))
      if (p.basename(entity.path).startsWith('dartclaw-')) entity.path,
  ];
}

List<String> _unexpectedDataDirSkillEntries(String dataDir) {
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

DartclawConfig _baseConfig(String dataDir, {String? projectA, String? projectB, AgentWorkspace? agentWorkspace}) {
  return DartclawConfig(
    agent: AgentConfig(
      provider: 'claude',
      definitions: [
        if (agentWorkspace != null)
          AgentDefinition(id: 'configured', description: 'Configured', prompt: '', workspace: agentWorkspace),
        const AgentDefinition(id: 'absent', description: 'Absent', prompt: ''),
      ],
    ),
    credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'k')}),
    providers: ProvidersConfig(
      entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
    ),
    gateway: const GatewayConfig(authMode: 'none'),
    projects: ProjectConfig(
      definitions: {
        if (projectA != null) 'project-a': ProjectDefinition(id: 'project-a', localPath: projectA, branch: 'main'),
        if (projectB != null) 'project-b': ProjectDefinition(id: 'project-b', localPath: projectB, branch: 'main'),
      },
    ),
    server: ServerConfig(
      dataDir: dataDir,
      staticDir: _staticDir,
      templatesDir: _templatesDir,
      claudeExecutable: Platform.resolvedExecutable,
    ),
  );
}

void _seedProviderAndThenSkills(String home) {
  final claudeRoot = p.join(home, '.claude', 'skills');
  for (final name in _shippedDartclawSkillRefs) {
    final dir = Directory(p.join(claudeRoot, name))..createSync(recursive: true);
    File(p.join(dir.path, 'SKILL.md')).writeAsStringSync('---\nname: $name\ndescription: $name\n---\n# $name\n');
  }
}
