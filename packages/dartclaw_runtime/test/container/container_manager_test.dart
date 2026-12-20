import 'dart:async';
import 'dart:io';

import 'package:dartclaw_bridge/dartclaw_bridge.dart' show BridgeSurface;
import 'package:dartclaw_core/dartclaw_core.dart' show containerGeneratedStatePath;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/container/bridge_binary.dart' show BridgeBinaryProvisioner;
import 'package:dartclaw_runtime/src/container/container_manager.dart';
import 'package:dartclaw_runtime/src/container/gateway/gateway_models.dart';
import 'package:dartclaw_runtime/src/container/gateway/host_gateway.dart';
import 'package:dartclaw_runtime/src/container/security_profile.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProcess;
import 'package:fake_async/fake_async.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  const workspaceContainerName = 'dartclaw-test1234-workspace';
  const restrictedContainerName = 'dartclaw-test1234-restricted';

  group('orphan sweep:', () {
    late Directory dataDir;
    late List<LogRecord> logs;
    late StreamSubscription<LogRecord> subscription;

    setUp(() {
      dataDir = Directory.systemTemp.createTempSync('orphan-sweep-');
      logs = [];
      subscription = Logger('ContainerManager').onRecord.listen(logs.add);
    });
    tearDown(() async {
      await subscription.cancel();
      await dataDir.delete(recursive: true);
    });

    test('S02: removes only listed owners and their generated state', () async {
      final names = [
        'workspace-k1abc1',
        'restricted-k1abc2',
      ].map((profile) => ContainerManager.generateName(dataDir.path, profile)).toList();
      final states = [
        for (final name in [...names, 'foreign'])
          Directory(p.join(dataDir.path, 'containers', name))..createSync(recursive: true),
      ];
      final calls = <List<String>>[];
      final count = await ContainerManager.reclaimOwnedContainers(
        dataDir.path,
        runtimeBinary: 'docker',
        runCommand: (binary, args) async {
          calls.add([binary, ...args]);
          return ProcessResult(0, 0, args.first == 'ps' ? '${names.join('\n')}\n' : '', '');
        },
      );
      expect(count, 2);
      expect(calls, [
        [
          'docker',
          'ps',
          '-a',
          '--filter',
          'label=${ContainerManager.ownerLabel(dataDir.path)}',
          '--format',
          '{{.Names}}',
        ],
        for (final name in names) ['docker', 'rm', '-f', '-v', name],
      ]);
      expect(states.map((dir) => dir.existsSync()), [false, false, true]);
      expect(logs.where((log) => log.level == Level.WARNING).map((log) => log.message), [
        for (final name in names)
          'Reclaimed orphaned container $name left by an earlier dartclaw serve for this data dir',
      ]);
      expect(
        logs.last.message,
        'Container sweep: 2 orphaned container(s) reclaimed for label ${ContainerManager.ownerLabel(dataDir.path)}',
      );
    });

    test('S03: empty list logs zero without removal or warning', () async {
      final calls = <List<String>>[];
      expect(
        await ContainerManager.reclaimOwnedContainers(
          dataDir.path,
          runtimeBinary: 'docker',
          runCommand: (binary, args) async {
            calls.add(args);
            return ProcessResult(0, 0, '', '');
          },
        ),
        0,
      );
      expect(calls.single.first, 'ps');
      expect(logs.where((log) => log.level == Level.WARNING), isEmpty);
      expect(
        logs.single.message,
        'Container sweep: 0 orphaned container(s) reclaimed for label ${ContainerManager.ownerLabel(dataDir.path)}',
      );
    });

    for (final failure in ['exit', 'throw', 'timeout']) {
      for (final operation in ['ps', 'rm']) {
        test('S04: $operation $failure warns once and preserves unconfirmed state', () {
          final name = ContainerManager.generateName(dataDir.path, 'workspace-failed');
          final state = Directory(p.join(dataDir.path, 'containers', name))..createSync(recursive: true);
          fakeAsync((clock) {
            int? count;
            ContainerManager.reclaimOwnedContainers(
              dataDir.path,
              runtimeBinary: 'podman',
              runCommand: (binary, args) {
                if (args.first != operation) return Future.value(ProcessResult(0, 0, '$name\n', ''));
                return switch (failure) {
                  'exit' => Future.value(ProcessResult(0, 1, '', 'Cannot connect to the Docker daemon')),
                  'throw' => throw ProcessException(binary, args, 'process failed'),
                  _ => Completer<ProcessResult>().future,
                };
              },
            ).then((value) => count = value);
            clock.flushMicrotasks();
            if (failure == 'timeout') {
              expect(count, isNull);
              clock.elapse(ContainerManager.runtimeProbeTimeout);
            }
            expect(count, 0);
            final warning = logs.where((log) => log.level == Level.WARNING).single.message;
            expect(warning, contains(operation == 'ps' ? 'podman' : name));
            expect(logs.last.level, Level.INFO);
          });
          expect(state.existsSync(), isTrue);
        });
      }
    }

    test('S04: confirmed absence counts as reclaimed and clears generated state', () async {
      final name = ContainerManager.generateName(dataDir.path, 'workspace-absent');
      final state = Directory(p.join(dataDir.path, 'containers', name))..createSync(recursive: true);
      expect(
        await ContainerManager.reclaimOwnedContainers(
          dataDir.path,
          runtimeBinary: 'docker',
          runCommand: (_, args) async => args.first == 'ps'
              ? ProcessResult(0, 0, '$name\n', '')
              : ProcessResult(0, 1, '', 'No such container: $name'),
        ),
        1,
      );
      expect(state.existsSync(), isFalse);
      expect(
        logs.where((log) => log.level == Level.WARNING).single.message,
        startsWith('Reclaimed orphaned container'),
      );
    });

    test('S05: query uses podman and returns running and exited names', () async {
      final calls = <List<String>>[];
      final result = await ContainerManager.ownedContainers(
        dataDir.path,
        runtimeBinary: 'podman',
        runCommand: (binary, args) async {
          calls.add([binary, ...args]);
          return ProcessResult(0, 0, ' running \n\nexited\n', '');
        },
      );
      expect(result, ['running', 'exited']);
      expect(calls.single, [
        'podman',
        'ps',
        '-a',
        '--filter',
        'label=${ContainerManager.ownerLabel(dataDir.path)}',
        '--format',
        '{{.Names}}',
      ]);
      await expectLater(
        ContainerManager.ownedContainers(
          dataDir.path,
          runtimeBinary: 'podman',
          runCommand: (_, _) async => ProcessResult(0, 1, '', 'unavailable'),
        ),
        throwsA(isA<StateError>().having((error) => error.message, 'runtime', contains('podman'))),
      );
    });
  });

  group('ContainerManager', () {
    test('registry variables precede the variables DartClaw sets', () async {
      final creations = <List<String>>[];
      final state = _tempStateDir();
      for (final environment in [
        <String, String>{},
        {'PUB_HOSTED_URL': 'http://127.0.0.1:8082/pub', 'npm_config_audit': 'false'},
      ]) {
        await _manager(
          generatedStateDir: state,
          registryClientEnvironment: environment,
          run: (_, arguments) async {
            if (arguments.first == 'create') creations.add(arguments);
            return ProcessResult(1, arguments.first == 'inspect' ? 1 : 0, '', '');
          },
        ).start();
      }
      final granted = creations.last.toList();
      final dartclaw = granted.indexOf('ANTHROPIC_BASE_URL=http://127.0.0.1:8080');
      for (final value in ['PUB_HOSTED_URL=http://127.0.0.1:8082/pub', 'npm_config_audit=false']) {
        final index = granted.indexOf(value);
        expect(index, allOf(greaterThan(0), lessThan(dartclaw)), reason: value);
        expect(granted[index - 1], '-e');
      }
      granted.removeRange(granted.indexOf('PUB_HOSTED_URL=http://127.0.0.1:8082/pub') - 1, dartclaw - 1);
      expect(granted, creations.first);
    });

    test('built-in registry records give a workspace container their client variables', () async {
      final gateway = HostGateway(providerAdapters: const {}, registries: const ContainerConfig().registries);
      addTearDown(gateway.dispose);
      final creations = <String, List<String>>{};
      final state = _tempStateDir();
      for (final profile in ['restricted', 'workspace']) {
        final principal = GatewayPrincipal(
          sessionId: 'registry-test',
          providerId: 'claude',
          policy: ExecutionPolicy.container(profile),
        );
        await _manager(
          profileId: profile,
          generatedStateDir: state,
          workspaceMounts: profile == 'workspace'
              ? [
                  ...SecurityProfile.workspace(workspaceDir: '/tmp/workspace').workspaceMounts,
                  '/tmp/project:/project:ro',
                ]
              : const ['/tmp/workspace:/workspace:rw', '/tmp/project:/project:ro'],
          registryClientEnvironment: gateway.registryClientEnvironment(principal),
          run: (_, arguments) async {
            if (arguments.first == 'create') creations[profile] = arguments;
            return ProcessResult(1, arguments.first == 'inspect' ? 1 : 0, '', '');
          },
        ).start();
      }

      final (restricted, workspace) = (creations['restricted']!, creations['workspace']!.toList());
      List<String> environment(List<String> args) => [
        for (var i = 0; i < args.length - 1; i++)
          if (args[i] == '-e') args[i + 1],
      ];
      expect(environment(workspace), [
        'PUB_HOSTED_URL=http://127.0.0.1:8082/pub',
        'npm_config_registry=http://127.0.0.1:8082/npm/',
        'npm_config_audit=false',
        'PIP_INDEX_URL=http://127.0.0.1:8082/pypi/simple/',
        'UV_DEFAULT_INDEX=http://127.0.0.1:8082/pypi/simple',
        'ANTHROPIC_BASE_URL=http://127.0.0.1:8080',
      ]);
      expect(environment(restricted), ['ANTHROPIC_BASE_URL=http://127.0.0.1:8080']);
      // Apart from the registry variables and the package-cache volume, the two boundaries are identical.
      final volume = workspace.indexOf(SecurityProfile.packageCachePath);
      expect(workspace[volume - 1], '-v');
      workspace.removeRange(volume - 1, volume + 1);
      workspace.removeRange(
        workspace.indexOf('PUB_HOSTED_URL=http://127.0.0.1:8082/pub') - 1,
        workspace.indexOf('ANTHROPIC_BASE_URL=http://127.0.0.1:8080') - 1,
      );
      expect(workspace, restricted);
      expect(restricted[restricted.indexOf('--network') + 1], 'none');
    });

    test('workspace containers get an anonymous package cache that every removal deletes', () async {
      expect(SecurityProfile.workspace(workspaceDir: '/w').workspaceMounts, contains(SecurityProfile.packageCachePath));
      expect(SecurityProfile.restricted.workspaceMounts, isNot(contains(SecurityProfile.packageCachePath)));
      final workspaceMounts = [
        ...SecurityProfile.workspace(workspaceDir: '/tmp/w').workspaceMounts,
        '/tmp/p:/project:ro',
      ];
      final calls = <List<String>>[];
      final starts = <List<String>>[];
      for (final (profile, mounts) in [
        ('workspace', workspaceMounts),
        ('restricted', SecurityProfile.restricted.workspaceMounts),
      ]) {
        Future<ProcessResult> run(String _, List<String> arguments) async {
          calls.add([profile, ...arguments]);
          return ProcessResult(1, arguments.first == 'inspect' ? 1 : 0, '', 'No such container');
        }

        final manager = _manager(profileId: profile, workspaceMounts: mounts, run: run);
        await manager.start();
        await manager.stop();
        final volatile = ContainerManager(
          ownerLabel: 'dartclaw.data-dir=/home/user/.dartclaw',
          config: const ContainerConfig(enabled: true),
          containerName: 'dartclaw-test1234-$profile-volatile',
          profileId: profile,
          workspaceMounts: mounts,
          generatedStateDir: _tempStateDir(),
          volatileGeneratedState: true,
          bridgeBinaryPath: '/tmp/dartclaw-bridge',
          buildContextDir: '/tmp/project',
          runCommand: run,
          startCommand:
              (executable, arguments, {workingDirectory, environment, includeParentEnvironment = true}) async {
                starts.add([profile, ...arguments]);
                throw StateError('started');
              },
        );
        await expectLater(volatile.start(), throwsStateError);
      }
      bool mountsCache(List<String> args) {
        final index = args.indexOf(SecurityProfile.packageCachePath);
        return index > 0 && args[index - 1] == '-v';
      }

      for (final (profile, expected) in [('workspace', true), ('restricted', false)]) {
        final create = calls.singleWhere((call) => call[0] == profile && call[1] == 'create');
        expect(mountsCache(create), expected, reason: '$profile create');
        final run = starts.singleWhere((call) => call[0] == profile);
        expect(run.take(3), [profile, 'run', '--rm'], reason: '$profile run --rm');
        expect(mountsCache(run), expected, reason: '$profile run --rm');
      }
      final removals = calls.where((call) => call[1] == 'rm').toList();
      // The stale-name removal before each create, and each stop.
      expect(removals, hasLength(6));
      for (final removal in removals) {
        expect(removal.sublist(1, 4), ['rm', '-f', '-v'], reason: removal.join(' '));
      }

      final dataDir = Directory.systemTemp.createTempSync('reclaim-volumes-');
      addTearDown(() => dataDir.delete(recursive: true));
      final reclaims = <List<String>>[];
      await ContainerManager.reclaimOwnedContainers(
        dataDir.path,
        runtimeBinary: 'docker',
        runCommand: (_, arguments) async {
          reclaims.add(arguments);
          return ProcessResult(1, 0, arguments.first == 'ps' ? 'orphan\n' : '', '');
        },
      );
      expect(reclaims.last, ['rm', '-f', '-v', 'orphan']);
    });

    test('isRuntimeAvailable returns true on zero exit code', () async {
      final manager = _manager(run: (executable, arguments) async => ProcessResult(1, 0, '', ''));

      expect(await manager.isRuntimeAvailable(), isTrue);
    });

    test('isRuntimeAvailable returns false on non-zero exit code', () async {
      final manager = _manager(run: (executable, arguments) async => ProcessResult(1, 1, '', 'no docker'));

      expect(await manager.isRuntimeAvailable(), isFalse);
    });

    test('isRuntimeAvailable returns false on exception', () async {
      final manager = _manager(
        run: (executable, arguments) async => throw const ProcessException('docker', ['version']),
      );

      expect(await manager.isRuntimeAvailable(), isFalse);
    });

    test('ensureImage skips build when image exists', () async {
      final calls = <List<String>>[];
      final manager = _manager(
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.ensureImage();

      expect(calls, [
        ['docker', 'image', 'inspect', 'dartclaw-agent:latest'],
      ]);
    });

    test('ensureImage builds when image missing', () async {
      final calls = <List<String>>[];
      final manager = _manager(
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.take(2).join(' ') == 'image inspect') {
            return ProcessResult(1, 1, '', 'missing');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.ensureImage();

      expect(calls, [
        ['docker', 'image', 'inspect', 'dartclaw-agent:latest'],
        ['docker', 'build', '-t', 'dartclaw-agent:latest', '/tmp/project/docker'],
      ]);
    });

    test('ensureImage fails for a missing custom image', () async {
      for (final binary in ['docker', 'podman']) {
        final calls = <List<String>>[];
        final manager = _manager(
          config: ContainerConfig(image: 'my-dart-agent:1', runtimeBinary: binary),
          run: (executable, arguments) async {
            calls.add([executable, ...arguments]);
            return ProcessResult(1, arguments.first == 'image' ? 1 : 0, '', 'missing');
          },
        );

        await expectLater(
          manager.ensureImage(),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'remediation',
              allOf(
                contains('$binary build -t my-dart-agent:1 <context>'),
                contains('docs/guide/security.md'),
                contains('Language Toolchains in the Agent Image'),
              ),
            ),
          ),
        );
        expect(calls, [
          [binary, 'image', 'inspect', 'my-dart-agent:1'],
        ]);
      }
    });

    test('ensureImage throws when build fails', () async {
      final manager = _manager(
        run: (executable, arguments) async {
          if (arguments.take(2).join(' ') == 'image inspect') {
            return ProcessResult(1, 1, '', 'missing');
          }
          return ProcessResult(1, 1, '', 'build failed');
        },
      );

      await expectLater(manager.ensureImage(), throwsA(isA<StateError>()));
    });

    test('start creates a network:none container whose only host object is the read-only bridge', () async {
      final calls = <List<String>>[];
      final manager = _manager(
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.first == 'inspect') {
            return ProcessResult(1, 1, '', 'missing');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();

      final create = calls.firstWhere((call) => call[1] == 'create');
      expect(
        create,
        containsAll([
          '--network',
          'none',
          '--cap-drop',
          'ALL',
          '-e',
          'ANTHROPIC_BASE_URL=http://127.0.0.1:8080',
          '-v',
          '/tmp/workspace:/workspace:rw',
          '-v',
          '/tmp/project:/project:ro',
          '-v',
          '/tmp/dartclaw-bridge:/opt/dartclaw/dartclaw-bridge:ro',
          '-v',
          '${manager.generatedStateDir}:$containerGeneratedStatePath:rw',
        ]),
      );
      expect(create, containsAll(['sleep', 'infinity']));

      // The container gets no socket, no published port, no added network, and
      // no egress-capable relay — only the read-only bridge binary.
      final createCommand = create.join(' ');
      expect(createCommand, isNot(contains('/var/run/docker.sock')));
      expect(createCommand, isNot(contains('.sock')));
      expect(createCommand, isNot(contains('-p ')));
      expect(createCommand, isNot(contains('--publish')));
      expect(createCommand, isNot(contains('--network host')));
      expect(calls.any((call) => call.contains('socat')), isFalse);
      expect(calls.any((call) => call.contains('-d')), isFalse, reason: 'no detached in-container helper');
      // No host provider home is mounted: login state stays outside the boundary.
      expect(createCommand, isNot(contains('.claude.json')));
      expect(createCommand, isNot(contains('.codex')));
    });

    test('start builds the exact docker create argv — the full container security boundary', () async {
      // CT-01 / G-HIGH-7. Order-exact golden over the entire `docker create`
      // argv. The semantic test above asserts with containsAll + a substring
      // denylist, so appending a privilege- or mount-granting flag passes it
      // green; this pins the whole vector so any addition, removal, or reorder
      // reddens. The expected list is built from the same name/mount/port
      // constants the production code uses.
      //
      // Mutation this rejects: appending `--privileged` (or `--cap-add`,
      // `SYS_ADMIN`, or an extra `-v` mount) to the args in ContainerManager
      // .start() — the golden no longer matches, reddening the test.
      final calls = <List<String>>[];
      final manager = _manager(
        artifactsDir: '/tmp/data/artifacts',
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.first == 'inspect') {
            return ProcessResult(1, 1, '', 'missing');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();

      final create = calls.firstWhere((call) => call[1] == 'create');
      expect(
        create,
        equals([
          'docker',
          'create',
          '--name',
          workspaceContainerName,
          '--label',
          'dartclaw.data-dir=/home/user/.dartclaw',
          '--network',
          'none',
          '--cap-drop',
          'ALL',
          '--read-only',
          '--tmpfs',
          '/tmp:rw,noexec,nosuid,size=100m',
          '--security-opt',
          'no-new-privileges',
          '-v',
          '/tmp/workspace:/workspace:rw',
          '-v',
          '/tmp/project:/project:ro',
          '-v',
          '/tmp/dartclaw-bridge:${BridgeBinaryProvisioner.containerPath}:ro',
          '-v',
          '${manager.generatedStateDir}:$containerGeneratedStatePath:rw',
          '-v',
          '/tmp/data/artifacts:$containerArtifactsPath:rw',
          '-e',
          'ANTHROPIC_BASE_URL=${manager.providerBridgeUrl}',
          'dartclaw-agent:latest',
          'sleep',
          'infinity',
        ]),
      );
    });

    test('start chowns both per-authority host mount dirs to the image uid (G-HIGH-5)', () async {
      // Native Linux passes bind-mount ownership through verbatim, so the
      // generated-state and artifacts mounts must be owned by the image's
      // uid-1000 `dartclaw` user or the container cannot read/write its own
      // state. Verified on a native-Linux VM: without this the writes fail with
      // permission denied; with the host dirs chowned to 1000 they succeed.
      final stateDir = Directory(_tempStateDir('cm-chown-'));

      final calls = <List<String>>[];
      final manager = _manager(
        generatedStateDir: stateDir.path,
        artifactsDir: '/tmp/data/artifacts',
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          return arguments.first == 'inspect' ? ProcessResult(1, 1, '', 'missing') : ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();

      expect(calls, contains(equals(['chown', '1000:1000', stateDir.path])));
      expect(calls, contains(equals(['chown', '1000:1000', '/tmp/data/artifacts'])));
    });

    test('start creates the generated-state directory empty and owner-only', () async {
      final stateDir = Directory(_tempStateDir());
      // Residue a previous authority could have left behind.
      stateDir.createSync(recursive: true);
      File(p.join(stateDir.path, 'stale.toml')).writeAsStringSync('leftover');

      final manager = _manager(
        generatedStateDir: stateDir.path,
        run: (executable, arguments) async =>
            arguments.first == 'inspect' ? ProcessResult(1, 1, '', 'missing') : ProcessResult(1, 0, '', ''),
      );

      await manager.start();

      expect(stateDir.existsSync(), isTrue);
      expect(stateDir.listSync(), isEmpty);
      if (!Platform.isWindows) {
        expect(stateDir.statSync().modeString(), 'rwx------');
      }
    });

    test('stop destroys the generated state along with the container', () async {
      final stateDir = Directory(_tempStateDir());

      final manager = _manager(
        generatedStateDir: stateDir.path,
        run: (executable, arguments) async =>
            arguments.first == 'inspect' ? ProcessResult(1, 1, '', 'missing') : ProcessResult(1, 0, '', ''),
      );
      await manager.start();
      File(p.join(stateDir.path, 'config.toml')).writeAsStringSync('generated');

      await manager.stop();

      expect(stateDir.existsSync(), isFalse);
    });

    test('exposes container-loopback bridge URLs, and none for MCP without a grant', () {
      Future<ProcessResult> noDocker(String executable, List<String> arguments) async => ProcessResult(1, 0, '', '');

      expect(_manager(run: noDocker).providerBridgeUrl, 'http://127.0.0.1:8080');
      expect(_manager(run: noDocker).mcpBridgeUrl, isNull);
      expect(_manager(run: noDocker, hasMcpBridge: true).mcpBridgeUrl, 'http://127.0.0.1:8081/mcp');
    });

    test('translates a generated-state host path into its container path', () {
      final manager = _manager(
        generatedStateDir: '/host/state',
        run: (executable, arguments) async => ProcessResult(1, 0, '', ''),
      );

      expect(manager.containerPathForHostPath('/host/state'), containerGeneratedStatePath);
      expect(
        manager.containerPathForHostPath('/host/state/codex-home/config.toml'),
        '$containerGeneratedStatePath/codex-home/config.toml',
      );
    });

    test('prefers writable generated state nested under a read-only project mount', () {
      final manager = _manager(
        generatedStateDir: '/tmp/project/.agent_temp/runtime/containers/authority',
        run: (executable, arguments) async => ProcessResult(1, 0, '', ''),
      );

      expect(
        manager.containerPathForHostPath('/tmp/project/.agent_temp/runtime/containers/authority/codex-home'),
        '$containerGeneratedStatePath/codex-home',
      );
      expect(manager.containerPathForHostPath('/tmp/project/README.md'), '/project/README.md');
    });

    test('start creates restricted container with no workspace mounts', () async {
      final calls = <List<String>>[];
      final manager = _manager(
        containerName: restrictedContainerName,
        profileId: SecurityProfile.restricted.id,
        workspaceMounts: SecurityProfile.restricted.workspaceMounts,
        workingDir: '/tmp',
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.first == 'inspect') {
            return ProcessResult(1, 1, '', 'missing');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();

      final create = calls.firstWhere((call) => call[1] == 'create');
      final createCommand = create.join(' ');
      expect(createCommand, isNot(contains('/workspace:rw')));
      expect(createCommand, isNot(contains('/project:ro')));
      expect(createCommand, isNot(contains('/projects:')));
      expect(create.any((argument) => argument.startsWith('--pid')), isFalse);
      expect(
        create,
        containsAll([
          '--network',
          'none',
          '--cap-drop',
          'ALL',
          '--read-only',
          '--tmpfs',
          '/tmp:rw,noexec,nosuid,size=100m',
          '--security-opt',
          'no-new-privileges',
          '-v',
          '/tmp/dartclaw-bridge:/opt/dartclaw/dartclaw-bridge:ro',
        ]),
      );
    });

    test('no host mount or Docker argument can be supplied from config', () async {
      // The keys that once claimed to carry them are gone: the parser reports
      // them like any other key it does not read, and the argument vector is
      // the fixed profile template with nothing config-sourced in it.
      final warns = <String>[];
      final config = ContainerConfig.fromYaml({
        'enabled': true,
        'mounts': ['/:/host:rw'],
        'extra_args': ['--privileged'],
      }, warns);
      expect(
        warns,
        containsAll(<String>['Unknown config key: container.mounts', 'Unknown config key: container.extra_args']),
      );

      final calls = <List<String>>[];
      final manager = _manager(
        config: config,
        containerName: restrictedContainerName,
        profileId: 'restricted',
        workspaceMounts: const [],
        workingDir: '/tmp',
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.first == 'inspect') {
            return ProcessResult(1, 1, '', 'missing');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();

      final create = calls.firstWhere((call) => call[1] == 'create');
      expect(create, isNot(contains('--privileged')));
      expect(create.where((arg) => arg.contains('/host')), isEmpty);
      expect(
        create,
        containsAll([
          '--network',
          'none',
          '--cap-drop',
          'ALL',
          '--read-only',
          '--security-opt',
          'no-new-privileges',
          '-v',
          '/tmp/dartclaw-bridge:/opt/dartclaw/dartclaw-bridge:ro',
        ]),
      );
      // Every -v value the vector carries is one this manager was constructed
      // with — the bridge binary and the generated-state dir — and none of them
      // came out of the config.
      final mounts = [
        for (var i = 0; i < create.length - 1; i++)
          if (create[i] == '-v') create[i + 1],
      ];
      expect(mounts, [
        '/tmp/dartclaw-bridge:/opt/dartclaw/dartclaw-bridge:ro',
        '${manager.generatedStateDir}:/home/dartclaw/.dartclaw:rw',
      ]);
    });

    test('an execution artifacts dir is mounted read-write and translates into the container', () async {
      final calls = <List<String>>[];
      final manager = _manager(
        artifactsDir: '/tmp/data/workflows/runs/run-1/runtime-artifacts/steps/review',
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.first == 'inspect') {
            return ProcessResult(1, 1, '', 'missing');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();

      final create = calls.firstWhere((call) => call[1] == 'create');
      expect(
        create,
        containsAll(['-v', '/tmp/data/workflows/runs/run-1/runtime-artifacts/steps/review:/artifacts:rw']),
      );
      expect(
        manager.containerPathForHostPath('/tmp/data/workflows/runs/run-1/runtime-artifacts/steps/review/report.md'),
        '/artifacts/report.md',
      );
    });

    test('a container without an artifacts dir mounts none', () async {
      final calls = <List<String>>[];
      final manager = _manager(
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.first == 'inspect') {
            return ProcessResult(1, 1, '', 'missing');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();

      expect(calls.firstWhere((call) => call[1] == 'create').join(' '), isNot(contains(containerArtifactsPath)));
    });

    test('a container that died is never recreated in place', () async {
      var running = false;
      final calls = <List<String>>[];
      final manager = _manager(
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.first == 'inspect') {
            return running ? ProcessResult(1, 0, 'true\n', '') : ProcessResult(1, 1, '', 'not running');
          }
          if (arguments.first == 'start') running = true;
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();
      expect(calls.where((call) => call[1] == 'create'), hasLength(1));

      // A harness restart after the container died: recreating it would leave
      // the harness pointing at bridges that died with the old one.
      running = false;
      calls.clear();
      await expectLater(
        manager.start(),
        throwsA(
          isA<ContainerAuthorityLostException>().having(
            (error) => error.message,
            'message',
            allOf(contains('no longer running'), contains('new container authority')),
          ),
        ),
      );
      expect(calls.where((call) => call[1] == 'create'), isEmpty);
      expect(calls.where((call) => call.contains('rm')), isEmpty);
    });

    test('health distinguishes running, not-running, and daemon-error (unknown)', () async {
      ContainerManager managerFor(ProcessResult inspect) => _manager(
        run: (executable, arguments) async => arguments.first == 'inspect' ? inspect : ProcessResult(1, 0, '', ''),
      );

      expect(await managerFor(ProcessResult(1, 0, 'true\n', '')).health(), ContainerHealth.running);
      expect(await managerFor(ProcessResult(1, 0, 'false\n', '')).health(), ContainerHealth.notRunning);
      expect(
        await managerFor(ProcessResult(1, 1, '', 'Error: No such object: x')).health(),
        ContainerHealth.notRunning,
      );
      // A daemon-connection failure exits non-zero exactly like a dead container
      // by exit code alone, but proves nothing — it must read as unknown.
      expect(
        await managerFor(ProcessResult(1, 1, '', 'Cannot connect to the Docker daemon at unix:///var/run/docker.sock'))
            .health(),
        ContainerHealth.unknown,
      );
    });

    test('stop throws when a failed removal cannot be confirmed (daemon unreachable)', () async {
      final manager = _manager(
        run: (executable, arguments) async {
          if (arguments.first == 'rm') return ProcessResult(1, 1, '', 'Cannot connect to the Docker daemon');
          if (arguments.first == 'inspect') return ProcessResult(1, 1, '', 'Cannot connect to the Docker daemon');
          return ProcessResult(1, 0, '', '');
        },
      );

      // An unconfirmable removal must throw, not silently return capacity while
      // the container may still be alive once the daemon recovers.
      await expectLater(
        manager.stop(),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('Failed to destroy container'))),
      );
    });

    test('stop can reclaim an unconfirmed orphan after the daemon recovers', () async {
      var daemonAvailable = false;
      var removals = 0;
      final manager = _manager(
        run: (executable, arguments) async {
          if (arguments.first == 'rm') {
            removals++;
            return daemonAvailable
                ? ProcessResult(1, 0, '', '')
                : ProcessResult(1, 1, '', 'Cannot connect to the Docker daemon');
          }
          if (arguments.first == 'inspect' && !daemonAvailable) {
            return ProcessResult(1, 1, '', 'Cannot connect to the Docker daemon');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await expectLater(manager.stop(), throwsStateError);
      daemonAvailable = true;
      await manager.stop();

      expect(removals, 2);
    });

    test('start rejects local project mounts outside the allowlist', () async {
      final manager = _manager(
        workspaceMounts: const ['/tmp/other:/projects/live:ro'],
        localPathAllowlist: const ['/tmp/allowed'],
        run: (executable, arguments) async => ProcessResult(1, 0, '', ''),
      );

      await expectLater(manager.start(), throwsA(isA<StateError>()));
    });

    test('start accepts local project mounts within the allowlist', () async {
      final calls = <List<String>>[];
      final manager = _manager(
        workspaceMounts: const ['/tmp/allowed/live:/projects/live:ro'],
        localPathAllowlist: const ['/tmp/allowed'],
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.first == 'inspect') {
            return ProcessResult(1, 1, '', 'missing');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();

      expect(calls.any((call) => call[1] == 'create'), isTrue);
    });

    test('containerPathForHostPath resolves real-path descendants under symlinked mount roots', () async {
      final tempDir = Directory.systemTemp.createTempSync('container_manager_symlink_mount_test_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });
      final realRoot = Directory(p.join(tempDir.path, 'real-root'))..createSync(recursive: true);
      final aliasRoot = p.join(tempDir.path, 'alias-root');
      Link(aliasRoot).createSync(realRoot.path);

      final manager = _manager(
        workspaceMounts: ['$aliasRoot:/projects/alias:ro'],
        run: (executable, arguments) async => ProcessResult(1, 0, '', ''),
      );

      final translated = manager.containerPathForHostPath(p.join(realRoot.path, 'new-checkout'));

      expect(translated, '/projects/alias/new-checkout');
    });

    test('stop reports a container it could not destroy', () async {
      final manager = _manager(
        run: (executable, arguments) async {
          if (arguments.first == 'rm') return ProcessResult(1, 1, '', 'device or resource busy');
          if (arguments.first == 'inspect') return ProcessResult(1, 0, 'true\n', '');
          return ProcessResult(1, 0, '', '');
        },
      );

      // A surviving container keeps its authority's mounts and root process,
      // and its per-authority name is never reused, so silence would strand it.
      await expectLater(
        manager.stop(),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('Failed to destroy container'))),
      );
    });

    test('stop stays quiet when removal raced an already-gone container', () async {
      final manager = _manager(
        run: (executable, arguments) async {
          if (arguments.first == 'rm') return ProcessResult(1, 1, '', 'No such container');
          if (arguments.first == 'inspect') return ProcessResult(1, 1, '', 'No such container');
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.stop();
    });

    test('startBridge execs the delivered bridge for the requested surface and port', () async {
      final started = <List<String>>[];
      final manager = _manager(
        run: (executable, arguments) async => ProcessResult(1, 0, '', ''),
        start:
            (
              executable,
              arguments, {
              String? workingDirectory,
              Map<String, String>? environment,
              bool includeParentEnvironment = true,
            }) async {
              started.add([executable, ...arguments]);
              return FakeProcess();
            },
      );

      await manager.startBridge(BridgeSurface.mcp, 8081);

      expect(started.single, [
        'docker',
        'exec',
        '-i',
        workspaceContainerName,
        '/opt/dartclaw/dartclaw-bridge',
        '--surface=mcp',
        '--port=8081',
      ]);
    });

    test('startBridge refuses when no bridge binary was delivered', () async {
      final manager = ContainerManager(
        ownerLabel: 'dartclaw.data-dir=/home/user/.dartclaw',
        config: const ContainerConfig(enabled: true),
        containerName: workspaceContainerName,
        profileId: 'workspace',
        workspaceMounts: const [],
        generatedStateDir: _tempStateDir(),
        buildContextDir: '/tmp/project',
        runCommand: (executable, arguments) async => ProcessResult(1, 0, '', ''),
      );

      await expectLater(
        manager.startBridge(BridgeSurface.provider, 8080),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('no bridge binary'))),
      );
    });

    test('serverArchitecture maps the docker engine arch onto a shipped bridge variant', () async {
      expect(await _manager(run: (_, _) async => ProcessResult(1, 0, 'aarch64\n', '')).serverArchitecture(), 'arm64');
      expect(await _manager(run: (_, _) async => ProcessResult(1, 0, 'amd64\n', '')).serverArchitecture(), 'x64');
      expect(await _manager(run: (_, _) async => ProcessResult(1, 0, 'riscv64\n', '')).serverArchitecture(), isNull);
      expect(await _manager(run: (_, _) async => ProcessResult(1, 1, '', 'boom')).serverArchitecture(), isNull);
    });

    test('start no-ops when container already healthy', () async {
      final calls = <List<String>>[];
      final manager = _manager(
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          if (arguments.first == 'inspect') {
            return ProcessResult(1, 0, 'true', '');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.start();

      expect(calls, [
        ['docker', 'inspect', '--format', '{{.State.Running}}', workspaceContainerName],
      ]);
    });

    test('stop stops and removes container', () async {
      final calls = <List<String>>[];
      final manager = _manager(
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          return ProcessResult(1, 0, '', '');
        },
      );

      await manager.stop();

      expect(calls, [
        ['docker', 'stop', '-t', '5', workspaceContainerName],
        ['docker', 'rm', '-f', '-v', workspaceContainerName],
      ]);
    });

    test('exec passes env vars through docker exec', () async {
      List<String>? capturedArgs;
      bool? capturedIncludeParentEnvironment;
      final manager = _manager(
        run: (executable, arguments) async => ProcessResult(1, 0, '', ''),
        start: (executable, arguments, {workingDirectory, environment, includeParentEnvironment = true}) async {
          capturedArgs = [executable, ...arguments];
          capturedIncludeParentEnvironment = includeParentEnvironment;
          return FakeProcess();
        },
      );

      await manager.exec(['claude', '--version'], env: {'FOO': 'bar'});

      expect(capturedArgs, [
        'docker',
        'exec',
        '-i',
        '-w',
        '/project',
        '-e',
        'FOO=bar',
        workspaceContainerName,
        'claude',
        '--version',
      ]);
      expect(capturedIncludeParentEnvironment, isTrue);
    });

    test('exec uses /tmp working dir for restricted profile', () async {
      List<String>? capturedArgs;
      final manager = _manager(
        containerName: restrictedContainerName,
        profileId: 'restricted',
        workspaceMounts: const [],
        workingDir: '/tmp',
        run: (executable, arguments) async => ProcessResult(1, 0, '', ''),
        start: (executable, arguments, {workingDirectory, environment, includeParentEnvironment = true}) async {
          capturedArgs = [executable, ...arguments];
          return FakeProcess();
        },
      );

      await manager.exec(['claude', '--version']);

      expect(capturedArgs, ['docker', 'exec', '-i', '-w', '/tmp', restrictedContainerName, 'claude', '--version']);
    });

    test('isHealthy returns true only for running container', () async {
      final healthy = _manager(run: (executable, arguments) async => ProcessResult(1, 0, 'true\n', ''));
      final unhealthy = _manager(run: (executable, arguments) async => ProcessResult(1, 0, 'false\n', ''));

      expect(await healthy.isHealthy(), isTrue);
      expect(await unhealthy.isHealthy(), isFalse);
    });
  });
}

ContainerManager _manager({
  ContainerConfig config = const ContainerConfig(enabled: true),
  required RunCommand run,
  StartCommand? start,
  String containerName = 'dartclaw-test1234-workspace',
  String profileId = 'workspace',
  List<String> workspaceMounts = const ['/tmp/workspace:/workspace:rw', '/tmp/project:/project:ro'],
  List<String> localPathAllowlist = const [],
  String buildContextDir = '/tmp/project',
  String workingDir = '/project',
  String? generatedStateDir,
  String? artifactsDir,
  bool hasMcpBridge = false,
  Map<String, String> registryClientEnvironment = const {},
}) {
  return ContainerManager(
    ownerLabel: 'dartclaw.data-dir=/home/user/.dartclaw',
    config: config,
    containerName: containerName,
    profileId: profileId,
    workspaceMounts: workspaceMounts,
    generatedStateDir: generatedStateDir ?? _tempStateDir(),
    artifactsDir: artifactsDir,
    hasMcpBridge: hasMcpBridge,
    registryClientEnvironment: registryClientEnvironment,
    localPathAllowlist: localPathAllowlist,
    bridgeBinaryPath: '/tmp/dartclaw-bridge',
    buildContextDir: buildContextDir,
    workingDir: workingDir,
    runCommand: run,
    startCommand: start ?? _defaultStart,
  );
}

// start() recreates and chmods this dir and stop() deletes it, so a path shared
// with a concurrently running suite races; each test gets its own.
String _tempStateDir([String prefix = 'cm-state-']) {
  final root = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });
  return p.join(root.path, 'authority');
}

Future<Process> _defaultStart(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment = true,
}) async {
  return FakeProcess();
}
