import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/init/init_command.dart';
import 'package:dartclaw_cli/src/commands/service/service_backend.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show PostgresProvisioning;
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'init_test_support.dart';

class _RecordingLogger extends Logger {
  final List<String> errors = [];

  @override
  void err(String? message, {LogStyle? style}) => errors.add(message ?? '');
}

class _FakeServiceBackend implements ServiceBackend {
  final List<String> ops = [];
  final String? installFailure;
  final String? startFailure;

  new({this.installFailure, this.startFailure});

  @override
  Future<ServiceResult> install({
    required String binPath,
    required String configPath,
    required int port,
    required String instanceDir,
    required ServiceScope scope,
    String? sourceDir,
    String? serviceUser,
  }) async {
    ops.add('install:$instanceDir:${scope.name}');
    return ServiceResult(success: installFailure == null, message: installFailure ?? 'installed');
  }

  @override
  Future<ServiceResult> uninstall({required String instanceDir, required ServiceScope scope}) async {
    ops.add('uninstall:$instanceDir');
    return const ServiceResult(success: true, message: 'uninstalled');
  }

  @override
  Future<ServiceStatus> status({required String instanceDir, required ServiceScope scope}) async =>
      ServiceStatus.stopped;

  @override
  Future<ServiceResult> start({required String instanceDir, required ServiceScope scope}) async {
    ops.add('start:$instanceDir:${scope.name}');
    return ServiceResult(success: startFailure == null, message: startFailure ?? 'started');
  }

  @override
  Future<ServiceResult> stop({required String instanceDir, required ServiceScope scope}) async {
    ops.add('stop:$instanceDir');
    return const ServiceResult(success: true, message: 'stopped');
  }
}

Future<PostgresProvisioning> _provision({
  String? adminUrl,
  String? storedRuntimeDsn,
  bool resetPassword = false,
  required Map<String, String> environment,
}) async => const PostgresProvisioning(
  runtimeDsn: 'postgresql://dartclaw:GeneratedSecretX9@127.0.0.1:5432/dartclaw?sslmode=disable',
  databaseIdentity: '127.0.0.1:5432/dartclaw',
  changes: [],
);

void main() {
  late String instanceDir;
  late List<String> output;
  late _RecordingLogger logger;
  late List<Uri> polled;

  setUp(() {
    final directory = Directory.systemTemp.createTempSync('init_launch_');
    addTearDown(() => directory.deleteSync(recursive: true));
    instanceDir = directory.path;
    output = [];
    logger = _RecordingLogger();
    polled = [];
    addTearDown(() => exitCode = 0);
  });

  Future<void> run(String mode, {required bool answers, ServiceBackend? backend, StartDetached? startServer}) =>
      (CommandRunner<void>('dartclaw', 'test')..addCommand(
            InitCommand(
              environment: const {},
              provisionDatabase: _provision,
              hasTerminal: () => false,
              setupChecks: passingInitChecks(),
              applySetup: (state, {databaseCredential, configurationOnly = false}) async => [state.configPath],
              loadConfig: missingInitConfig,
              logger: logger,
              writeLine: output.add,
              serviceBackend: backend,
              startServer: startServer ?? (_, _, _) async => fail('started a detached server'),
              waitForServer: (baseUri) async {
                polled.add(baseUri);
                return answers;
              },
            ),
          ))
          .run([
            'init',
            '--non-interactive',
            '--provider',
            'claude',
            '--auth-claude',
            'oauth',
            '--model-claude',
            'sonnet',
            '--port',
            '4567',
            '--launch',
            mode,
            '--instance-dir',
            instanceDir,
          ]);

  test('background reports a started server only once it answers', () async {
    final started = <List<String>>[];
    await run('background', answers: true, startServer: (_, arguments, _) async => started.add(arguments));

    expect(started.single.take(3), ['serve', '--config', p.join(instanceDir, 'dartclaw.yaml')]);
    expect(polled, [Uri.parse('http://localhost:4567')]);
    expect(output, contains('Server started: http://localhost:4567'));
    expect(exitCode, 0);
  });

  test('background fails with the next command when the server never answers', () async {
    await run('background', answers: false, startServer: (_, _, _) async {});

    expect(output.join('\n'), isNot(contains('Server started')));
    expect(logger.errors.single, contains('http://localhost:4567/health'));
    expect(output.last, contains('dartclaw serve --config ${p.join(instanceDir, 'dartclaw.yaml')}'));
    expect(exitCode, 1);
  });

  test('background fails when the binary cannot be started', () async {
    await run(
      'background',
      answers: true,
      startServer: (_, _, _) async => throw const ProcessException('dartclaw', [], 'No such file'),
    );

    expect(logger.errors.single, contains('No such file'));
    expect(polled, isEmpty);
    expect(exitCode, 1);
  });

  test('service installs and starts the selected instance service', () async {
    final backend = _FakeServiceBackend();
    await run('service', answers: true, backend: backend);

    expect(backend.ops, contains('install:$instanceDir:user'));
    expect(backend.ops, contains('start:$instanceDir:user'));
    expect(output, contains('Server started: http://localhost:4567'));
    expect(exitCode, 0);
  });

  for (final (failure, backend, answers) in [
    ('install', _FakeServiceBackend(installFailure: 'no launchd'), true),
    ('start', _FakeServiceBackend(startFailure: 'no launchd'), true),
    ('health check', _FakeServiceBackend(), false),
  ]) {
    test('service exits 1 when the $failure fails', () async {
      await run('service', answers: answers, backend: backend);

      expect(output.join('\n'), isNot(contains('Server started')));
      expect(logger.errors.single, contains(answers ? 'no launchd' : '/health'));
      expect(exitCode, 1);
    });
  }
}
