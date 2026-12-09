import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show EventBus, ProjectStatusChangedEvent;
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show ProjectGitRunner, ProjectServiceImpl, WorkflowStartPreconditionException;
import 'package:dartclaw_testing/dartclaw_testing.dart' show RecordingGitRunner;
import 'package:dartclaw_runtime/src/project/project_auth_support.dart' show ProjectAuthException;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Creates a fake [ProjectGitRunner] that returns a predetermined result.
ProjectGitRunner _fakeGitRunner({int exitCode = 0, String stderr = '', String stdout = ''}) =>
    RecordingGitRunner(defaultResult: ProcessResult(0, exitCode, stdout, stderr)).runForRecord;

Future<void> deleteTempDirWithRetries(Directory dir) async {
  for (var attempt = 0; attempt < 5; attempt++) {
    if (!dir.existsSync()) {
      return;
    }
    try {
      await dir.delete(recursive: true);
      return;
    } on FileSystemException {
      if (attempt == 4) {
        rethrow;
      }
      await Future<void>.delayed(Duration(milliseconds: 25 * (attempt + 1)));
    }
  }
}

void main() {
  late Directory tempDir;
  late Directory gitRepoDir;
  late String dataDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('proj_svc_test_');
    dataDir = tempDir.path;
    gitRepoDir = Directory(p.join(tempDir.path, 'git-repo'))..createSync(recursive: true);
    Directory(p.join(gitRepoDir.path, '.git')).createSync(recursive: true);
  });

  tearDown(() async {
    await deleteTempDirWithRetries(tempDir);
  });

  ProjectServiceImpl makeService({
    String? localDir,
    ProjectConfig? projectConfig,
    CredentialsConfig? credentials,
    EventBus? eventBus,
    ProjectGitRunner? gitRunner,
    Future<({int statusCode, String body})> Function(Uri uri, {required Map<String, String> headers})?
    gitHubProbeRunner,
  }) => ProjectServiceImpl(
    dataDir: dataDir,
    localDir: localDir ?? p.join(tempDir.path, 'local-repo'),
    projectConfig: projectConfig ?? const ProjectConfig.defaults(),
    credentials: credentials ?? const CredentialsConfig.defaults(),
    eventBus: eventBus,
    gitRunner: gitRunner ?? _fakeGitRunner(),
    gitHubProbeRunner: gitHubProbeRunner,
  );

  group('initialize', () {
    test('builds no _local project without a local repository', () async {
      final svc = ProjectServiceImpl(
        dataDir: dataDir,
        localDir: null,
        projectConfig: const ProjectConfig.defaults(),
        credentials: const CredentialsConfig.defaults(),
        gitRunner: _fakeGitRunner(),
      );
      await svc.initialize();

      expect(svc.localProject, isNull);
      expect(await svc.get('_local'), isNull);
      expect(await svc.getAll(), isEmpty);
      expect(await svc.defaultProject, isNull);
    });

    test('creates _local project', () async {
      final localDir = p.join(tempDir.path, 'runtime-repo');
      final svc = makeService(localDir: localDir);
      await svc.initialize();
      final local = svc.localProject!;
      expect(local.id, equals('_local'));
      expect(local.localPath, localDir);
      expect(local.name, 'runtime-repo');
      expect(local.status, equals(ProjectStatus.ready));
      expect(local.configDefined, isFalse);
    });

    test('loads empty projects.json gracefully', () async {
      final svc = makeService();
      await svc.initialize();
      final all = await svc.getAll();
      expect(all.length, equals(1)); // just _local
      expect(all.first.id, equals('_local'));
    });

    test('loads projects.json on restart', () async {
      // Create and persist a project.
      final svc1 = makeService(gitRunner: _fakeGitRunner(exitCode: 0));
      await svc1.initialize();
      await svc1.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');

      // Restart with a new service instance.
      final svc2 = makeService(gitRunner: _fakeGitRunner());
      await svc2.initialize();

      final all = await svc2.getAll();
      expect(all.any((p) => p.remoteUrl == 'git@example.com:u/r.git'), isTrue);
    });

    test('skips a persisted project inside the workspace and keeps its projects.json entry', () async {
      final insidePath = p.join(dataDir, 'workspace', 'checkout');
      final agentPath = p.join(dataDir, 'agents', 'researcher', 'workspace', 'checkout');
      final outsidePath = p.join(tempDir.path, 'outside-checkout');
      Project localPathProject(String id, String localPath) => Project(
        id: id,
        name: id,
        remoteUrl: '',
        localPath: localPath,
        status: ProjectStatus.ready,
        createdAt: DateTime.parse('2026-11-01T00:00:00Z'),
      );
      final projectsFile = File(p.join(dataDir, 'projects.json'))
        ..writeAsStringSync(
          jsonEncode({
            'in-workspace': localPathProject('in-workspace', insidePath).toJson(),
            'in-agent-workspace': localPathProject('in-agent-workspace', agentPath).toJson(),
            'outside': localPathProject('outside', outsidePath).toJson(),
          }),
        );
      final warnings = <String>[];
      final sub = Logger.root.onRecord
          .where((record) => record.level >= Level.WARNING)
          .listen((record) => warnings.add(record.message));
      addTearDown(sub.cancel);

      final svc = makeService(gitRunner: _fakeGitRunner(exitCode: 0));
      await svc.initialize();

      expect((await svc.getAll()).map((project) => project.id), unorderedEquals(['_local', 'outside']));
      expect(await svc.get('in-workspace'), isNull);
      for (final (id, path) in [('in-workspace', insidePath), ('in-agent-workspace', agentPath)]) {
        expect(warnings, contains(allOf(contains('"$id"'), contains(path), contains('re-register it outside'))));
      }

      // A later write keeps the skipped entry, so moving the repository loses nothing.
      await svc.create(name: 'later', remoteUrl: 'git@example.com:u/later.git');
      final persisted = jsonDecode(projectsFile.readAsStringSync()) as Map<String, dynamic>;
      expect(persisted.keys, containsAll(['in-workspace', 'in-agent-workspace', 'outside', 'later']));
      expect((persisted['in-workspace'] as Map<String, dynamic>)['localPath'], insidePath);
    });

    test('recovers stale cloning status to error', () async {
      // Write a projects.json with a project stuck in cloning.
      final projectsFile = File('$dataDir/projects.json');
      final project = Project(
        id: 'stuck-clone',
        name: 'Stuck',
        remoteUrl: 'git@example.com:u/r.git',
        localPath: '$dataDir/projects/stuck-clone',
        status: ProjectStatus.cloning,
        createdAt: DateTime.now(),
      );
      projectsFile.writeAsStringSync('{"stuck-clone": ${_jsonEncode(project.toJson())}}');

      final svc = makeService();
      await svc.initialize();

      final recovered = await svc.get('stuck-clone');
      expect(recovered, isNotNull);
      expect(recovered!.status, equals(ProjectStatus.error));
      expect(recovered.errorMessage, contains('interrupted'));
    });

    test('seeds config-defined projects', () async {
      final config = ProjectConfig(
        definitions: {'cfg-project': const ProjectDefinition(id: 'cfg-project', remote: 'git@example.com:u/cfg.git')},
      );

      // Create the clone dir to simulate an already-cloned project.
      Directory('$dataDir/projects/cfg-project').createSync(recursive: true);

      final svc = makeService(projectConfig: config);
      await svc.initialize();

      final project = await svc.get('cfg-project');
      expect(project, isNotNull);
      expect(project!.configDefined, isTrue);
      expect(project.status, equals(ProjectStatus.ready));
    });

    test('a config-defined project whose first clone is in flight stays cloning', () async {
      final cloneResult = Completer<({int exitCode, String stderr, String stdout})>();
      final config = ProjectConfig(
        definitions: {'cfg-project': const ProjectDefinition(id: 'cfg-project', remote: 'git@example.com:u/cfg.git')},
      );

      final svc = makeService(
        projectConfig: config,
        gitRunner: (args, {environment, workingDirectory}) => cloneResult.future,
      );
      await svc.initialize();

      final project = await svc.get('cfg-project');
      expect(project!.status, equals(ProjectStatus.cloning));
      expect(project.errorMessage, isNull);
      cloneResult.complete((exitCode: 0, stderr: '', stdout: ''));
    });

    test('seeds config-defined localPath projects without cloning', () async {
      final git = RecordingGitRunner();
      final config = ProjectConfig(
        definitions: {'cfg-project': ProjectDefinition(id: 'cfg-project', localPath: gitRepoDir.path)},
      );

      final svc = makeService(projectConfig: config, gitRunner: git.runForRecord);
      await svc.initialize();

      final project = await svc.get('cfg-project');
      expect(git.recordedArguments, isEmpty);
      expect(project, isNotNull);
      expect(project!.configDefined, isTrue);
      expect(project.remoteUrl, isEmpty);
      expect(project.localPath, gitRepoDir.path);
      expect(project.status, equals(ProjectStatus.ready));
    });

    test('config wins on ID collision with runtime project', () async {
      // Write a runtime project with same ID as a config project.
      final projectsFile = File('$dataDir/projects.json');
      final runtimeProject = Project(
        id: 'shared-id',
        name: 'Runtime Version',
        remoteUrl: 'https://old-remote.com/r.git',
        localPath: '$dataDir/projects/shared-id',
        status: ProjectStatus.ready,
        createdAt: DateTime.now(),
      );
      projectsFile.writeAsStringSync('{"shared-id": ${_jsonEncode(runtimeProject.toJson())}}');

      final config = ProjectConfig(
        definitions: {
          'shared-id': const ProjectDefinition(id: 'shared-id', remote: 'git@example.com:u/config-version.git'),
        },
      );

      Directory('$dataDir/projects/shared-id').createSync(recursive: true);

      final svc = makeService(projectConfig: config);
      await svc.initialize();

      final project = await svc.get('shared-id');
      expect(project, isNotNull);
      expect(project!.configDefined, isTrue);
      expect(project.remoteUrl, equals('git@example.com:u/config-version.git'));
    });
  });

  group('create', () {
    test('returns project in cloning status immediately', () async {
      final svc = makeService(gitRunner: _fakeGitRunner());
      await svc.initialize();

      final project = await svc.create(name: 'test-app', remoteUrl: 'git@example.com:u/r.git');

      expect(project.status, equals(ProjectStatus.cloning));
      expect(project.remoteUrl, equals('git@example.com:u/r.git'));
      expect(project.id, isNotEmpty);
    });

    test('persists project to projects.json on create', () async {
      final svc = makeService(gitRunner: _fakeGitRunner());
      await svc.initialize();

      await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');

      final projectsFile = File('$dataDir/projects.json');
      expect(projectsFile.existsSync(), isTrue);
    });

    test('throws ArgumentError on duplicate ID', () async {
      final svc = makeService(gitRunner: _fakeGitRunner());
      await svc.initialize();

      await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');

      expect(() => svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git'), throwsArgumentError);
    });

    test('clone success transitions project to ready', () async {
      final svc = makeService(gitRunner: _fakeGitRunner(exitCode: 0));
      await svc.initialize();

      final project = await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');
      // Wait briefly for the async clone to complete.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final updated = await svc.get(project.id);
      expect(updated!.status, equals(ProjectStatus.ready));
      expect(updated.lastFetchAt, isNotNull);
    });

    test('clone failure transitions project to error and cleans up', () async {
      // Create partial clone dir to verify cleanup.
      final cloneDir = Directory('$dataDir/projects/my-app');
      cloneDir.createSync(recursive: true);

      final svc = makeService(gitRunner: _fakeGitRunner(exitCode: 128, stderr: 'fatal: repository not found'));
      await svc.initialize();

      final project = await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/bad.git');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final updated = await svc.get(project.id);
      expect(updated!.status, equals(ProjectStatus.error));
      expect(updated.errorMessage, isNotEmpty);
    });

    test('localPath projects are created ready without cloning', () async {
      final git = RecordingGitRunner();
      final svc = makeService(gitRunner: git.runForRecord);
      await svc.initialize();

      final project = await svc.create(name: 'live-app', localPath: gitRepoDir.path);

      expect(project.status, equals(ProjectStatus.ready));
      expect(project.remoteUrl, isEmpty);
      expect(project.localPath, equals(gitRepoDir.path));
      expect(git.recordedArguments, isEmpty);
    });

    test('fires ProjectStatusChangedEvent on status transition', () async {
      final eventBus = EventBus();

      final svc = makeService(gitRunner: _fakeGitRunner(exitCode: 0), eventBus: eventBus);
      await svc.initialize();
      final readyEvent = eventBus.on<ProjectStatusChangedEvent>().firstWhere(
        (event) => event.newStatus == ProjectStatus.ready,
      );

      final project = await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');
      final event = await readyEvent;

      expect(event.projectId, equals(project.id));
    });
  });

  group('get / getAll', () {
    test('get returns null for unknown project', () async {
      final svc = makeService();
      await svc.initialize();
      expect(await svc.get('unknown'), isNull);
    });

    test('get returns _local for _local id', () async {
      final svc = makeService();
      await svc.initialize();
      final local = await svc.get('_local');
      expect(local, isNotNull);
      expect(local!.id, equals('_local'));
    });

    test('getAll includes _local as first entry', () async {
      final svc = makeService();
      await svc.initialize();
      final all = await svc.getAll();
      expect(all.first.id, equals('_local'));
    });
  });

  group('defaultProject', () {
    test('returns _local when no external projects', () async {
      final svc = makeService();
      await svc.initialize();
      final def = (await svc.defaultProject)!;
      expect(def.id, equals('_local'));
    });

    test('returns first external project when present', () async {
      final svc = makeService(gitRunner: _fakeGitRunner());
      await svc.initialize();
      await svc.create(name: 'app', remoteUrl: 'git@example.com:u/app.git');

      final def = (await svc.defaultProject)!;
      expect(def.id, isNot(equals('_local')));
    });

    test('returns config-marked default project', () async {
      Directory('$dataDir/projects/app-one').createSync(recursive: true);
      Directory('$dataDir/projects/app-two').createSync(recursive: true);

      final config = ProjectConfig(
        definitions: {
          'app-one': const ProjectDefinition(id: 'app-one', remote: 'git@h:u/a.git', isDefault: false),
          'app-two': const ProjectDefinition(id: 'app-two', remote: 'git@h:u/b.git', isDefault: true),
        },
      );

      final svc = makeService(projectConfig: config);
      await svc.initialize();

      final def = (await svc.defaultProject)!;
      expect(def.id, equals('app-two'));
    });
  });

  group('update', () {
    test('updates mutable fields for runtime project', () async {
      final svc = makeService(gitRunner: _fakeGitRunner());
      await svc.initialize();
      final project = await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');

      final updated = await svc.update(project.id, name: 'Renamed App');
      expect(updated.name, equals('Renamed App'));
      expect(updated.id, equals(project.id));
    });

    test('throws StateError for config-defined project', () async {
      Directory('$dataDir/projects/cfg-project').createSync(recursive: true);
      final config = ProjectConfig(
        definitions: {'cfg-project': const ProjectDefinition(id: 'cfg-project', remote: 'git@h:u/c.git')},
      );

      final svc = makeService(projectConfig: config);
      await svc.initialize();

      expect(() => svc.update('cfg-project', name: 'Changed'), throwsStateError);
    });

    test('throws ArgumentError for unknown project', () async {
      final svc = makeService();
      await svc.initialize();

      expect(() => svc.update('unknown', name: 'X'), throwsArgumentError);
    });

    test('changing remote coordinates triggers a fresh clone lifecycle', () async {
      final gitCalls = <List<String>>[];

      Future<({int exitCode, String stderr, String stdout})> gitRunner(
        List<String> args, {
        Map<String, String>? environment,
        String? workingDirectory,
      }) async {
        gitCalls.add(List<String>.from(args));
        if (args.isNotEmpty && args.first == 'clone') {
          Directory(args.last).createSync(recursive: true);
        }
        return (exitCode: 0, stderr: '', stdout: '');
      }

      final svc = makeService(gitRunner: gitRunner);
      await svc.initialize();
      final project = await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final originalClone = Directory(project.localPath)..createSync(recursive: true);
      final oldMarker = File(p.join(originalClone.path, 'old.txt'))..writeAsStringSync('stale clone');

      final updated = await svc.update(project.id, remoteUrl: 'git@example.com:u/new.git', defaultBranch: 'develop');

      expect(updated.status, ProjectStatus.cloning);
      expect(updated.remoteUrl, 'git@example.com:u/new.git');
      expect(updated.defaultBranch, 'develop');

      await Future<void>.delayed(const Duration(milliseconds: 50));
      final refreshed = await svc.get(project.id);
      expect(refreshed, isNotNull);
      expect(refreshed!.status, ProjectStatus.ready);
      expect(refreshed.remoteUrl, 'git@example.com:u/new.git');
      expect(refreshed.defaultBranch, 'develop');
      expect(oldMarker.existsSync(), isFalse);

      final cloneCalls = gitCalls.where((args) => args.isNotEmpty && args.first == 'clone').toList();
      expect(cloneCalls, hasLength(2));
      expect(cloneCalls.last, containsAll(['--branch', 'develop', 'git@example.com:u/new.git', project.localPath]));
    });

    test('rejects GitHub projects without a github-token credential', () async {
      final svc = makeService();
      await svc.initialize();

      await expectLater(
        () => svc.create(name: 'github-app', remoteUrl: 'git@github.com:u/repo.git'),
        throwsA(isA<ProjectAuthException>()),
      );
    });

    test('stores auth metadata for valid GitHub token projects', () async {
      final svc = makeService(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/repo')},
        ),
        gitRunner: _fakeGitRunner(exitCode: 0),
        gitHubProbeRunner: (uri, {required headers}) async => (statusCode: 200, body: '{"full_name":"u/repo"}'),
      );
      await svc.initialize();

      final project = await svc.create(
        name: 'github-app',
        remoteUrl: 'git@github.com:u/repo.git',
        credentialsRef: 'github-main',
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final updated = await svc.get(project.id);
      expect(updated?.auth, isNotNull);
      expect(updated?.auth?.compatible, isTrue);
      expect(updated?.auth?.repository, 'u/repo');
    });

    test('GitHub token clone normalizes SSH remote to HTTPS', () async {
      final gitCalls = <List<String>>[];
      final svc = makeService(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/repo')},
        ),
        gitHubProbeRunner: (uri, {required headers}) async => (statusCode: 200, body: '{"full_name":"u/repo"}'),
        gitRunner: (args, {environment, workingDirectory}) async {
          gitCalls.add(List<String>.from(args));
          return (exitCode: 0, stderr: '', stdout: '');
        },
      );
      await svc.initialize();

      await svc.create(name: 'github-app', remoteUrl: 'git@github.com:u/repo.git', credentialsRef: 'github-main');

      final cloneCall = gitCalls.firstWhere((args) => args.isNotEmpty && args.first == 'clone');
      expect(cloneCall, contains('https://github.com/u/repo.git'));
      expect(cloneCall, isNot(contains('git@github.com:u/repo.git')));
    });

    test('GitHub probe returns structured auth failure for non-JSON error bodies', () async {
      final svc = makeService(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/repo')},
        ),
        gitHubProbeRunner: (uri, {required headers}) async => (statusCode: 403, body: '<html>denied</html>'),
      );
      await svc.initialize();

      await expectLater(
        () => svc.create(name: 'github-app', remoteUrl: 'git@github.com:u/repo.git', credentialsRef: 'github-main'),
        throwsA(
          isA<ProjectAuthException>().having((error) => error.message, 'message', contains('cannot access u/repo')),
        ),
      );
    });
  });

  group('resolveWorkflowBaseRef', () {
    Project makeWorkflowProject({String defaultBranch = 'main'}) => Project(
      id: 'repo',
      name: 'Repo',
      remoteUrl: 'git@example.com:u/r.git',
      localPath: gitRepoDir.path,
      defaultBranch: defaultBranch,
      status: ProjectStatus.ready,
      createdAt: DateTime.now(),
    );

    test('returns the explicit requested branch when provided', () async {
      final svc = makeService();
      await svc.initialize();

      final resolved = await svc.resolveWorkflowBaseRef(makeWorkflowProject(), requestedBranch: 'feature/requested');

      expect(resolved, 'feature/requested');
    });

    test('rejects option-shaped requested branches', () async {
      final svc = makeService();
      await svc.initialize();

      await expectLater(
        svc.resolveWorkflowBaseRef(makeWorkflowProject(), requestedBranch: '--upload-pack=/tmp/pwn'),
        throwsFormatException,
      );
    });

    test('returns the configured default branch when it is non-empty', () async {
      final svc = makeService();
      await svc.initialize();

      final resolved = await svc.resolveWorkflowBaseRef(makeWorkflowProject(defaultBranch: 'release/0.16'));

      expect(resolved, 'release/0.16');
    });

    test('resolves local-path projects from symbolic HEAD when defaultBranch is empty', () async {
      final git = RecordingGitRunner(
        responder: (call) => call.arguments.join(' ') == 'symbolic-ref --quiet --short HEAD'
            ? ProcessResult(0, 0, 'feature/live\n', '')
            : null,
      );
      final svc = makeService(gitRunner: git.runForRecord);
      await svc.initialize();

      final resolved = await svc.resolveWorkflowBaseRef(
        makeWorkflowProject(defaultBranch: '').copyWith(remoteUrl: '', localPath: gitRepoDir.path),
      );

      expect(resolved, 'feature/live');
      expect(git.recordedArguments, hasLength(1));
      expect(git.recordedArguments.single, ['symbolic-ref', '--quiet', '--short', 'HEAD']);
    });
  });

  group('delete', () {
    test('removes runtime project', () async {
      final svc = makeService(gitRunner: _fakeGitRunner());
      await svc.initialize();
      final project = await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');

      await svc.delete(project.id);

      expect(await svc.get(project.id), isNull);
    });

    test('throws StateError for config-defined project', () async {
      Directory('$dataDir/projects/cfg-project').createSync(recursive: true);
      final config = ProjectConfig(
        definitions: {'cfg-project': const ProjectDefinition(id: 'cfg-project', remote: 'git@h:u/c.git')},
      );

      final svc = makeService(projectConfig: config);
      await svc.initialize();

      expect(() => svc.delete('cfg-project'), throwsStateError);
    });

    test('throws ArgumentError for unknown project', () async {
      final svc = makeService();
      await svc.initialize();
      expect(() => svc.delete('unknown'), throwsArgumentError);
    });

    test('_local is NOT persisted to projects.json', () async {
      final svc = makeService(gitRunner: _fakeGitRunner());
      await svc.initialize();
      await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');

      final projectsFile = File('$dataDir/projects.json');
      expect(projectsFile.existsSync(), isTrue);

      final content = projectsFile.readAsStringSync();
      expect(content, isNot(contains('_local')));
    });
  });

  group('ensureFresh', () {
    /// Helper to build a ready project with optional lastFetchAt.
    Project makeReadyProject({DateTime? lastFetchAt}) => Project(
      id: 'my-app',
      name: 'My App',
      remoteUrl: 'git@example.com:u/r.git',
      localPath: p.join(dataDir, 'projects', 'my-app'),
      defaultBranch: 'main',
      status: ProjectStatus.ready,
      createdAt: DateTime.now(),
      lastFetchAt: lastFetchAt,
    );

    test('fetches when outside cooldown (no lastFetchAt)', () async {
      final git = RecordingGitRunner();
      final svc = makeService(gitRunner: git.runForRecord);
      await svc.initialize();

      await svc.ensureFresh(makeReadyProject());

      expect(git.recordedArguments, anyElement(predicate<List<String>>((c) => c.isNotEmpty && c[0] == 'fetch')));
    });

    test('skips fetch within cooldown window (lastFetchAt recent)', () async {
      final git = RecordingGitRunner();
      final svc = makeService(projectConfig: const ProjectConfig(fetchCooldownMinutes: 5), gitRunner: git.runForRecord);
      await svc.initialize();

      // Recent lastFetchAt — within 5-minute cooldown.
      final project = makeReadyProject(lastFetchAt: DateTime.now().subtract(const Duration(minutes: 2)));
      await svc.ensureFresh(project);

      expect(git.recordedArguments, isNot(anyElement(predicate<List<String>>((c) => c.isNotEmpty && c[0] == 'fetch'))));
    });

    test('fetches when outside cooldown window (lastFetchAt old)', () async {
      final git = RecordingGitRunner();
      final svc = makeService(projectConfig: const ProjectConfig(fetchCooldownMinutes: 5), gitRunner: git.runForRecord);
      await svc.initialize();

      // Old lastFetchAt — outside 5-minute cooldown.
      final project = makeReadyProject(lastFetchAt: DateTime.now().subtract(const Duration(minutes: 10)));
      await svc.ensureFresh(project);

      expect(git.recordedArguments, anyElement(predicate<List<String>>((c) => c.isNotEmpty && c[0] == 'fetch')));
    });

    test('fetch for external project includes branch name', () async {
      final git = RecordingGitRunner();
      final svc = makeService(gitRunner: git.runForRecord);
      await svc.initialize();

      await svc.ensureFresh(makeReadyProject());

      final fetchCall = git.recordedArguments.firstWhere((c) => c.isNotEmpty && c[0] == 'fetch', orElse: () => []);
      expect(fetchCall, contains('+refs/heads/main:refs/remotes/origin/main'));
    });

    test('fetch for external project honors explicit ref override', () async {
      final git = RecordingGitRunner();
      final svc = makeService(gitRunner: git.runForRecord);
      await svc.initialize();

      await svc.ensureFresh(makeReadyProject(), ref: 'release/0.16', strict: true);

      final fetchCall = git.recordedArguments.firstWhere((c) => c.isNotEmpty && c[0] == 'fetch', orElse: () => []);
      expect(fetchCall, contains('+refs/heads/release/0.16:refs/remotes/origin/release/0.16'));
      expect(fetchCall.join(' '), isNot(contains('main')));
    });

    test('rejects option-shaped fetch refs before invoking git', () async {
      final git = RecordingGitRunner();
      final svc = makeService(gitRunner: git.runForRecord);
      await svc.initialize();

      await expectLater(
        svc.ensureFresh(makeReadyProject(), ref: '--upload-pack=/tmp/pwn', strict: true),
        throwsFormatException,
      );

      expect(git.recordedArguments.where((args) => args.isNotEmpty && args.first == 'fetch'), isEmpty);
    });

    test('a strict fetch of a GitHub project with no usable credential refuses as a start precondition', () async {
      final git = RecordingGitRunner();
      final svc = makeService(gitRunner: git.runForRecord);
      await svc.initialize();

      await expectLater(
        svc.ensureFresh(makeReadyProject().copyWith(remoteUrl: 'git@github.com:u/repo.git'), strict: true),
        throwsA(
          isA<WorkflowStartPreconditionException>().having(
            (error) => error.message,
            'message',
            'GitHub projects require a GitHub token credential reference.',
          ),
        ),
      );
      expect(git.recordedArguments.where((args) => args.isNotEmpty && args.first == 'fetch'), isEmpty);
    });

    test('does not throw on fetch failure — best-effort', () async {
      final svc = makeService(
        gitRunner: (args, {environment, workingDirectory}) async {
          if (args.isNotEmpty && args[0] == 'fetch') {
            return (exitCode: 128, stderr: 'fatal: could not reach remote', stdout: '');
          }
          return (exitCode: 0, stderr: '', stdout: '');
        },
      );
      await svc.initialize();

      // Should not throw.
      await expectLater(svc.ensureFresh(makeReadyProject()), completes);
    });

    test('named local-path projects no-op without invoking git', () async {
      final git = RecordingGitRunner();
      final svc = makeService(gitRunner: git.runForRecord);
      await svc.initialize();

      final localProject = makeReadyProject().copyWith(remoteUrl: '', localPath: gitRepoDir.path);
      await svc.ensureFresh(localProject);

      expect(git.recordedArguments, isEmpty);
    });

    test('_local project ensureFresh is a no-op', () async {
      final git = RecordingGitRunner();
      final svc = makeService(gitRunner: git.runForRecord);
      await svc.initialize();

      await svc.ensureFresh(svc.localProject!, ref: 'release/0.16', strict: true);

      expect(git.recordedArguments, isEmpty);
    });

    test('does not fetch within cooldown window (existing test)', () async {
      var fetchCallCount = 0;
      Future<({int exitCode, String stderr, String stdout})> countingRunner(
        List<String> args, {
        Map<String, String>? environment,
        String? workingDirectory,
      }) async {
        if (args.isNotEmpty && args[0] == 'fetch') fetchCallCount++;
        return (exitCode: 0, stderr: '', stdout: '');
      }

      final svc = makeService(gitRunner: countingRunner);
      await svc.initialize();

      // Create a project with a recent lastFetchAt.
      final project = await svc.create(name: 'my-app', remoteUrl: 'git@example.com:u/r.git');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // The project should now be ready with lastFetchAt set.
      final readyProject = await svc.get(project.id);
      if (readyProject?.status != ProjectStatus.ready) return; // Skip if clone failed

      // ensureFresh should skip fetch since we just cloned (lastFetchAt is recent).
      final fetchBefore = fetchCallCount;
      await svc.ensureFresh(readyProject!);
      expect(fetchCallCount, equals(fetchBefore)); // No extra fetch
    });

    test('concurrent ensureFresh calls deduplicate — only one fetch runs', () async {
      var fetchCallCount = 0;
      final svc = makeService(
        gitRunner: (args, {environment, workingDirectory}) async {
          if (args.isNotEmpty && args[0] == 'fetch') {
            fetchCallCount++;
            // Small delay to let the second call arrive while first is in-flight.
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          return (exitCode: 0, stderr: '', stdout: '');
        },
      );
      await svc.initialize();

      // Project with no lastFetchAt — outside cooldown, will trigger fetch.
      final project = makeReadyProject();

      // Fire two concurrent ensureFresh calls.
      await Future.wait([svc.ensureFresh(project), svc.ensureFresh(project)]);

      // Only one fetch should have run — the second waited on the in-flight Completer.
      expect(fetchCallCount, equals(1));
    });

    test('concurrent ensureFresh calls with different refs do not share in-flight validation', () async {
      final calls = <List<String>>[];
      final svc = makeService(
        gitRunner: (args, {environment, workingDirectory}) async {
          calls.add(args);
          if (args.isNotEmpty && args.first == 'fetch' && args.any((a) => a.contains('release/0.16'))) {
            await Future<void>.delayed(const Duration(milliseconds: 15));
            return (exitCode: 0, stderr: '', stdout: '');
          }
          if (args.isNotEmpty && args.first == 'fetch' && args.any((a) => a.contains('missing/ref'))) {
            return (exitCode: 1, stderr: 'fatal: invalid ref', stdout: '');
          }
          return (exitCode: 0, stderr: '', stdout: '');
        },
      );
      await svc.initialize();

      final project = makeReadyProject();
      final releaseCall = svc.ensureFresh(project, ref: 'release/0.16', strict: true);
      final missingCall = svc.ensureFresh(project, ref: 'missing/ref', strict: true);
      final missingHandled = missingCall.then<Object?>((_) => null).catchError((error) => error);

      await expectLater(releaseCall, completes);
      final missingError = await missingHandled;
      expect(missingError, isA<WorkflowStartPreconditionException>());

      final fetchCalls = calls.where((args) => args.isNotEmpty && args.first == 'fetch').toList();
      expect(fetchCalls, hasLength(2));
      expect(fetchCalls.any((args) => args.any((a) => a.contains('release/0.16'))), isTrue);
      expect(fetchCalls.any((args) => args.any((a) => a.contains('missing/ref'))), isTrue);
    });
  });

  group('ensureFresh against a real shallow clone', () {
    Future<void> git(String dir, List<String> args) async {
      final result = await Process.run('git', args, workingDirectory: dir);
      expect(result.exitCode, 0, reason: 'git ${args.join(' ')}: ${result.stderr}');
    }

    Future<ProcessResult> gitRaw(String dir, List<String> args) => Process.run('git', args, workingDirectory: dir);

    late String remoteUrl;
    late String featureSha;

    setUp(() async {
      final work = Directory(p.join(tempDir.path, 'work'))..createSync();
      final bare = Directory(p.join(tempDir.path, 'remote.git'))..createSync();
      await git(bare.path, ['init', '--bare', '-b', 'main']);
      await git(work.path, ['init', '-b', 'main']);
      await git(work.path, ['config', 'user.name', 'Test']);
      await git(work.path, ['config', 'user.email', 'test@test.local']);
      for (final n in ['one', 'two', 'three']) {
        File(p.join(work.path, '$n.txt')).writeAsStringSync(n);
        await git(work.path, ['add', '.']);
        await git(work.path, ['commit', '-m', n]);
      }
      await git(work.path, ['checkout', '-b', 'feat/mean']);
      File(p.join(work.path, 'mean.txt')).writeAsStringSync('mean');
      await git(work.path, ['add', '.']);
      await git(work.path, ['commit', '-m', 'mean']);
      featureSha = ((await gitRaw(work.path, ['rev-parse', 'HEAD'])).stdout as String).trim();
      await git(work.path, ['remote', 'add', 'origin', bare.path]);
      await git(work.path, ['push', 'origin', 'main', 'feat/mean']);
      remoteUrl = 'file://${bare.path}';
    });

    Future<(ProjectServiceImpl, Project)> cloneWithProductionPath() async {
      final svc = ProjectServiceImpl(
        dataDir: dataDir,
        localDir: p.join(tempDir.path, 'local-repo'),
        projectConfig: const ProjectConfig.defaults(),
        credentials: const CredentialsConfig.defaults(),
      );
      await svc.initialize();
      final created = await svc.create(name: 'fixture', remoteUrl: remoteUrl);
      expect(created.cloneStrategy, CloneStrategy.shallow);
      for (var i = 0; i < 200; i++) {
        final current = await svc.get(created.id);
        if (current?.status == ProjectStatus.ready) return (svc, current!);
        if (current?.status == ProjectStatus.error) fail('clone failed: ${current?.errorMessage}');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      fail('clone did not finish');
    }

    test('a branch other than the default is fetched as origin/<branch>', () async {
      final (svc, project) = await cloneWithProductionPath();
      expect((await gitRaw(project.localPath, ['rev-parse', '--verify', 'origin/feat/mean'])).exitCode, isNot(0));

      await svc.ensureFresh(project, ref: 'feat/mean', strict: true);

      final tracking = await gitRaw(project.localPath, ['rev-parse', '--verify', 'origin/feat/mean']);
      expect(tracking.exitCode, 0, reason: '${tracking.stderr}');
      expect((tracking.stdout as String).trim(), featureSha);
      // The clone stays shallow: only the fetched branch's missing history is added.
      expect((await gitRaw(project.localPath, ['rev-parse', '--is-shallow-repository'])).stdout, 'true\n');
    });

    test('a full commit SHA and a refs/ name are fetched as given', () async {
      final (svc, project) = await cloneWithProductionPath();

      await svc.ensureFresh(project, ref: featureSha, strict: true);
      await svc.ensureFresh(project, ref: 'refs/heads/feat/mean', strict: true);

      expect((await gitRaw(project.localPath, ['cat-file', '-t', featureSha])).stdout, 'commit\n');
    });
  });
}

/// Minimal JSON encoding for test fixtures.
String _jsonEncode(Map<String, dynamic> json) {
  final entries = json.entries.map((e) {
    final key = '"${e.key}"';
    final value = e.value is String
        ? '"${e.value}"'
        : e.value is bool
        ? e.value.toString()
        : e.value is Map
        ? _jsonEncode(e.value as Map<String, dynamic>)
        : '${e.value}';
    return '$key: $value';
  });
  return '{${entries.join(', ')}}';
}
