import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show NamedCredentialStore, PostgresProvisioning, postgresAdminUrlEnvVar;
import 'package:dartclaw_cli/src/commands/init/init_command.dart';
import 'package:dartclaw_cli/src/commands/init/local_postgres_service.dart';
import 'package:dartclaw_cli/src/commands/init/setup_checks.dart';
import 'package:dartclaw_cli/src/commands/init/setup_state.dart';
import 'package:dartclaw_cli/src/commands/service/service_backend.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'init_test_support.dart';

class _SetupPromptLogger extends Logger {
  final prompts = <String?>[];
  final Map<String, String> answers;

  new({this.answers = const {}}) : super(level: Level.quiet);

  @override
  String prompt(String? message, {Object? defaultValue, bool hidden = false}) {
    prompts.add(message);
    return answers[message] ?? defaultValue?.toString() ?? '';
  }

  @override
  bool confirm(String? message, {bool defaultValue = false}) {
    prompts.add(message);
    return defaultValue;
  }

  @override
  T chooseOne<T extends Object?>(
    String? message, {
    required List<T> choices,
    T? defaultValue,
    String Function(T choice)? display,
  }) {
    prompts.add(message);
    return defaultValue ?? choices.first;
  }
}

SetupChecks _preflightFailureChecks() => SetupChecks(
  databaseReadiness: readyInitDatabase,
  probeBinary: (_) async => (outcome: BinaryProbeOutcome.notFound, version: null),
  configParseable: (_) async => true,
  writeProbeFile: (_) {},
  portFree: (_, _) async => true,
  providerVerified: (_, _, _, {required hostExecution}) async => null,
);

/// `configParseable` is post-write-only, so this fails verification without
/// touching preflight. An executable-keyed `probeBinary` would isolate the same
/// way; `portFree` and `writeProbeFile` would fail preflight first.
SetupChecks _postWriteFailureChecks() => SetupChecks(
  databaseReadiness: readyInitDatabase,
  probeBinary: (_) async => (outcome: BinaryProbeOutcome.responded, version: null),
  configParseable: (_) async => false,
  writeProbeFile: (_) {},
  portFree: (_, _) async => true,
  providerVerified: (_, _, _, {required hostExecution}) async => null,
);

SetupChecks _unverifiedChecks() => SetupChecks(
  databaseReadiness: readyInitDatabase,
  probeBinary: (_) async => (outcome: BinaryProbeOutcome.responded, version: null),
  configParseable: (_) async => true,
  writeProbeFile: (_) {},
  portFree: (_, _) async => true,
  providerVerified: (_, _, _, {required hostExecution}) async => 'not verified',
);

InitCommand _nonInteractiveCmd({
  bool workflowOnly = false,
  List<SetupState>? captureInto,
  List<String>? outputCapture,
  SetupChecks? setupChecks,
  Future<void> Function(String, SetupState)? launchSetup,
  ServiceBackend? serviceBackend,
  DartclawConfig? Function(String? configPath)? loadConfig,
}) {
  return InitCommand(
    environment: manualInitDatabaseEnvironment,
    provisionDatabase: failIfInitProvisionsDatabase,
    workflowOnly: workflowOnly,
    hasTerminal: () => false,
    setupChecks: setupChecks ?? passingInitChecks(),
    applySetup: (state, {databaseCredential}) async {
      captureInto?.add(state);
      return [state.configPath];
    },
    launchSetup: launchSetup,
    writeLine: outputCapture != null ? outputCapture.add : (_) {},
    serviceBackend: serviceBackend,
    loadConfig: loadConfig ?? ((_) => null),
  );
}

/// Records what `init` hands each stage, so the two call sites stay pinned to
/// their positions around `SetupApply.apply`.
class _RecordingChecks extends SetupChecks {
  final List<List<String>> preflightCalls = [];
  final List<bool> preflightWorkflowTrack = [];
  final List<bool> verifySkipPortCheck = [];
  final List<bool> verifyWorkflowTrack = [];
  final List<bool> verifyBootstrap = [];
  final List<List<String>> providerCalls = [];
  final List<String> configCalls = [];

  new({ProviderCredentialCheck? providerVerified})
    : super(
        databaseReadiness: readyInitDatabase,
        probeBinary: (_) async => (outcome: BinaryProbeOutcome.responded, version: null),
        configParseable: (_) async => true,
        writeProbeFile: (_) {},
        portFree: (_, _) async => true,
        providerVerified: providerVerified ?? ((_, _, _, {required hostExecution}) async => null),
      );

  @override
  Future<PreflightResult> preflight({
    required List<String> providers,
    required int port,
    required String instanceDir,
    bool workflowTrack = false,
  }) {
    preflightCalls.add(providers);
    preflightWorkflowTrack.add(workflowTrack);
    return super.preflight(providers: providers, port: port, instanceDir: instanceDir, workflowTrack: workflowTrack);
  }

  @override
  Future<SetupVerificationResult> verify({
    required String configPath,
    required List<String> providerIds,
    required String instanceDir,
    required int port,
    bool skipNetwork = false,
    bool skipPortCheck = false,
    bool workflowTrack = false,
    bool bootstrapDatabase = false,
  }) {
    configCalls.add(configPath);
    providerCalls.add(providerIds);
    verifySkipPortCheck.add(skipPortCheck);
    verifyWorkflowTrack.add(workflowTrack);
    verifyBootstrap.add(bootstrapDatabase);
    return super.verify(
      configPath: configPath,
      providerIds: providerIds,
      instanceDir: instanceDir,
      port: port,
      skipNetwork: skipNetwork,
      skipPortCheck: skipPortCheck,
      workflowTrack: workflowTrack,
      bootstrapDatabase: bootstrapDatabase,
    );
  }
}

class _FakeServiceBackend implements ServiceBackend {
  final List<String> ops = [];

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
    return const ServiceResult(success: true, message: 'installed');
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
    return const ServiceResult(success: true, message: 'started');
  }

  @override
  Future<ServiceResult> stop({required String instanceDir, required ServiceScope scope}) async {
    ops.add('stop:$instanceDir');
    return const ServiceResult(success: true, message: 'stopped');
  }
}

const _workflowArguments = 'implement-plan --var FEATURE=<plan directory or story spec>';

void main() {
  group('InitCommand', () {
    test('registers the expected command surface', () {
      final options = InitCommand().argParser.options.keys;
      expect(
        options,
        containsAll([
          'workflow',
          'personalize',
          'apply-drafts',
          'provider',
          'primary-provider',
          'auth-claude',
          'auth-codex',
          'model-claude',
        ]),
      );
    });

    test('personalize re-seeds onboarding without running setup preflight', () async {
      final tempDir = Directory.systemTemp.createTempSync('init_personalize_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final checks = _RecordingChecks();
      final output = <String>[];
      final cmd = _nonInteractiveCmd(outputCapture: output, setupChecks: checks);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run(['init', '--personalize', '--instance-dir', tempDir.path]);

      expect(checks.preflightCalls, isEmpty);
      final onboarding = File('${tempDir.path}/workspace/ONBOARDING.md');
      expect(onboarding.existsSync(), isTrue);
      expect(onboarding.readAsStringSync(), contains('Rerun: true'));
      expect(output, contains('Onboarding re-seeded for ${tempDir.path}'));
    });

    test('apply-drafts applies onboarding drafts without running full setup', () async {
      final tempDir = Directory.systemTemp.createTempSync('init_apply_drafts_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final workspace = Directory('${tempDir.path}/workspace')..createSync(recursive: true);
      File('${workspace.path}/USER.md').writeAsStringSync('# User Context\n\n## Identity\n\nOld\n');
      File('${workspace.path}/USER.md.draft').writeAsStringSync('# User Context\n\n## Identity\n\nNew\n');
      final checks = _RecordingChecks();
      final output = <String>[];
      final cmd = _nonInteractiveCmd(outputCapture: output, setupChecks: checks);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run(['init', '--apply-drafts', '--instance-dir', tempDir.path]);

      expect(checks.preflightCalls, isEmpty);
      expect(File('${workspace.path}/USER.md').readAsStringSync(), contains('New'));
      expect(File('${workspace.path}/USER.md.draft').existsSync(), isFalse);
      expect(output, contains('Applied onboarding drafts:'));
    });

    test('apply-drafts leaves SOUL draft in non-interactive mode', () async {
      final tempDir = Directory.systemTemp.createTempSync('init_apply_soul_drafts_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final workspace = Directory('${tempDir.path}/workspace')..createSync(recursive: true);
      File('${workspace.path}/SOUL.md').writeAsStringSync('Curated soul\n');
      File('${workspace.path}/SOUL.md.draft').writeAsStringSync('New soul\n');
      final output = <String>[];
      final cmd = _nonInteractiveCmd(outputCapture: output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run(['init', '--apply-drafts', '--instance-dir', tempDir.path]);

      expect(File('${workspace.path}/SOUL.md').readAsStringSync(), 'Curated soul\n');
      expect(File('${workspace.path}/SOUL.md.draft').existsSync(), isTrue);
      expect(output, contains('SOUL.md.draft requires interactive confirmation; left unchanged.'));
    });

    test('workflow non-interactive flow resolves minimal standalone setup state', () async {
      final captured = <SetupState>[];
      final output = <String>[];
      final checks = _RecordingChecks(providerVerified: (_, _, _, {required hostExecution}) async => null);
      final cmd = _nonInteractiveCmd(captureInto: captured, outputCapture: output, setupChecks: checks);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run([
        'init',
        '--workflow',
        '--non-interactive',
        '--provider',
        'claude',
        '--auth-claude',
        'oauth',
        '--model-claude',
        'sonnet',
      ]);

      final state = captured.single;
      expect(state.workflowTrack, isTrue);
      expect(state.instanceDir, p.join(Directory.current.path, '.dartclaw'));
      expect(state.configPath, p.join(Directory.current.path, '.dartclaw', 'dartclaw.yaml'));
      expect(state.provider, 'claude');
      expect(state.providers, ['claude']);
      expect(state.authMethod, 'oauth');
      expect(state.model, 'sonnet');
      expect(checks.preflightWorkflowTrack.single, isTrue);
      expect(checks.verifyWorkflowTrack.single, isTrue);
      expect(
        checks.verifySkipPortCheck.single,
        isTrue,
        reason: 'the workflow track skips the port check in both stages',
      );
      expect(output, contains('Run a workflow: dartclaw workflow run --standalone $_workflowArguments'));
      expect(output.any((line) => line.contains('Start the server')), isFalse);
    });

    test('S04 S05 lean init forces workflow setup and prints the flat path', () async {
      final captured = <SetupState>[];
      final output = <String>[];
      final cmd = _nonInteractiveCmd(workflowOnly: true, captureInto: captured, outputCapture: output);
      final runner = CommandRunner<void>('dartclaw-workflow', 'test')..addCommand(cmd);
      for (final option in ['--launch', '--port', '--gateway-auth']) {
        expect(cmd.usage, isNot(contains(option)));
      }
      await runner.run([
        'init',
        '--non-interactive',
        '--provider',
        'claude',
        '--auth-claude',
        'oauth',
        '--model-claude',
        'sonnet',
      ]);
      expect(captured.single.workflowTrack, isTrue);
      expect(output, contains('Run a workflow: dartclaw-workflow run --standalone $_workflowArguments'));
      expect(output.any((line) => line.contains('Start the server')), isFalse);
    });

    for (final workflowOnly in [true, false]) {
      test('S05 interactive init selects workflowOnly=$workflowOnly without a workflow flag', () async {
        final logger = _SetupPromptLogger();
        final states = <SetupState>[];
        final command = InitCommand(
          environment: manualInitDatabaseEnvironment,
          provisionDatabase: failIfInitProvisionsDatabase,
          workflowOnly: workflowOnly,
          hasTerminal: () => true,
          logger: logger,
          setupChecks: passingInitChecks(),
          loadConfig: (_) => null,
          writeLine: (_) {},
          applySetup: (state, {databaseCredential}) async {
            states.add(state);
            return [state.configPath];
          },
        );
        final runner = CommandRunner<void>(workflowOnly ? 'dartclaw-workflow' : 'dartclaw', 'test')
          ..addCommand(command);
        await runner.run(['init']);
        expect(states.single.workflowTrack, workflowOnly);
        if (workflowOnly) {
          expect(logger.prompts, [
            'AI provider',
            'Claude auth method',
            'Claude model',
            'Config folder (where DartClaw stores its data)',
          ]);
        } else {
          expect(logger.prompts, containsAll(['HTTP server port', 'HTTP gateway auth', 'Launch after setup']));
        }
      });
    }

    test('the Full-track isolation prompt preselects the existing value, and No without one', () async {
      for (final existing in <bool?>[null, false, true]) {
        final logger = _SetupPromptLogger();
        final states = <SetupState>[];
        final command = InitCommand(
          environment: manualInitDatabaseEnvironment,
          provisionDatabase: failIfInitProvisionsDatabase,
          hasTerminal: () => true,
          logger: logger,
          setupChecks: passingInitChecks(),
          loadConfig: (_) => existing == null ? null : DartclawConfig(container: ContainerConfig(enabled: existing)),
          writeLine: (_) {},
          applySetup: (state, {databaseCredential}) async {
            states.add(state);
            return [state.configPath];
          },
        );
        final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

        await runner.run(['init', '--track', 'full']);

        expect(logger.prompts, contains('Enable Docker container isolation?'));
        expect(states.single.containerEnabled, existing ?? false, reason: 'existing: $existing');
      }
    });

    test('the port prompt advances past a port the setup checks report in use', () async {
      final logger = _SetupPromptLogger();
      final states = <SetupState>[];
      final command = InitCommand(
        environment: manualInitDatabaseEnvironment,
        provisionDatabase: failIfInitProvisionsDatabase,
        hasTerminal: () => true,
        logger: logger,
        setupChecks: SetupChecks(
          databaseReadiness: readyInitDatabase,
          probeBinary: (_) async => (outcome: BinaryProbeOutcome.responded, version: null),
          configParseable: (_) async => true,
          writeProbeFile: (_) {},
          portFree: (_, port) async => port != 3333,
          providerVerified: (_, _, _, {required hostExecution}) async => null,
        ),
        loadConfig: (_) => null,
        writeLine: (_) {},
        applySetup: (state, {databaseCredential}) async {
          states.add(state);
          return [state.configPath];
        },
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(command);

      await runner.run(['init']);

      expect(states.single.port, 3334);
    });

    test('workflow init writes a discoverable .dartclaw config and allowlist gitignore', () async {
      final tempDir = Directory.systemTemp.createTempSync('init_workflow_dotdir_test_');
      final savedCwd = Directory.current;
      addTearDown(() {
        Directory.current = savedCwd;
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      Directory.current = tempDir;
      final output = <String>[];
      final cmd = InitCommand(
        environment: manualInitDatabaseEnvironment,
        provisionDatabase: failIfInitProvisionsDatabase,
        hasTerminal: () => false,
        setupChecks: passingInitChecks(),
        writeLine: output.add,
        loadConfig: (_) => null,
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run([
        'init',
        '--workflow',
        '--non-interactive',
        '--provider',
        'claude',
        '--auth-claude',
        'oauth',
        '--model-claude',
        'sonnet',
      ]);

      final configPath = p.join(tempDir.path, '.dartclaw', 'dartclaw.yaml');
      expect(File(configPath).existsSync(), isTrue);
      final config = DartclawConfig.load(configPath: configPath, env: {'HOME': tempDir.path});
      expect(config.server.dataDir, p.join(tempDir.path, '.dartclaw'));
      expect(config.standaloneExecutionPath, p.join(tempDir.path, '.dartclaw', 'standalone', 'execution.json'));
      expect(File(configPath).readAsStringSync(), isNot(contains('database:')));
      expect(Directory(p.join(tempDir.path, 'dartclaw')).existsSync(), isFalse);
      expect(
        File(p.join(tempDir.path, '.dartclaw', '.gitignore')).readAsStringSync(),
        '*\n!.gitignore\n!dartclaw.yaml\n!checks/\n!checks/**\n!workflows/\n!workflows/**\nworkflows/**/.DS_Store\nworkflows/runs/\n',
      );
      final init = await Process.run('git', ['init', '-q'], workingDirectory: tempDir.path);
      expect(init.exitCode, 0, reason: '${init.stderr}');
      final ignored = await Process.run('git', [
        'check-ignore',
        '--no-index',
        '.dartclaw/checks/fast',
      ], workingDirectory: tempDir.path);
      expect(ignored.exitCode, 1, reason: '${ignored.stdout}${ignored.stderr}');
      expect(output, contains('Run a workflow: dartclaw workflow run --standalone $_workflowArguments'));
      expect(output.any((line) => line.contains('--config')), isFalse);
    });

    test('workflow track with a custom instance dir prints the --config next-step form', () async {
      final captured = <SetupState>[];
      final output = <String>[];
      final checks = _RecordingChecks(providerVerified: (_, _, _, {required hostExecution}) async => null);
      final cmd = _nonInteractiveCmd(captureInto: captured, outputCapture: output, setupChecks: checks);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run([
        'init',
        '--workflow',
        '--non-interactive',
        '--instance-dir',
        '/tmp/custom-dc',
        '--provider',
        'claude',
        '--auth-claude',
        'oauth',
        '--model-claude',
        'sonnet',
      ]);

      // A non-default config folder is not found by the bare standalone resolver,
      // so the next step must carry --config pointing at the written config.
      expect(
        output,
        contains(
          'Run a workflow: dartclaw workflow run --standalone --config /tmp/custom-dc/dartclaw.yaml $_workflowArguments',
        ),
      );
    });

    test('non-interactive single-provider flow resolves setup state from flags', () async {
      final captured = <SetupState>[];
      final cmd = _nonInteractiveCmd(captureInto: captured);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run([
        'init',
        '--non-interactive',
        '--provider',
        'claude',
        '--auth-claude',
        'env',
        '--model-claude',
        'sonnet',
        '--port',
        '4000',
        '--instance-dir',
        '/tmp/test-instance',
        '--instance-name',
        'MyBot',
        '--gateway-auth',
        'none',
      ]);

      final state = captured.single;
      expect(state.provider, 'claude');
      expect(state.providers, ['claude']);
      expect(state.authMethod, 'env');
      expect(state.model, 'sonnet');
      expect(state.port, 4000);
      expect(state.instanceDir, '/tmp/test-instance');
      expect(state.instanceName, 'MyBot');
      expect(state.gatewayAuthMode, 'none');
    });

    for (final (label, workflowOnly, args) in [
      ('server', false, <String>[]),
      ('workflow', false, ['--workflow']),
      ('workflow executable', true, <String>[]),
    ]) {
      test('$label Codex setup without a guard model stops before preflight or apply', () async {
        final states = <SetupState>[];
        final checks = _RecordingChecks();
        final runner = CommandRunner<void>('dartclaw', 'test')
          ..addCommand(_nonInteractiveCmd(workflowOnly: workflowOnly, captureInto: states, setupChecks: checks));
        await expectLater(
          runner.run([
            'init',
            ...args,
            '--non-interactive',
            '--provider',
            'codex',
            '--auth-codex',
            'oauth',
            '--model-codex',
            'gpt-5',
          ]),
          throwsA(isA<UsageException>().having((error) => error.message, 'message', contains('--content-guard-model'))),
        );
        expect(checks.preflightCalls, isEmpty);
        expect(states, isEmpty);
      });
    }

    for (final (track, args) in [
      ('quick', ['--track', 'quick']),
      ('full', ['--track', 'full']),
      ('workflow', ['--workflow']),
    ]) {
      test('interactive $track Codex setup prompts for a separate guard model and writes it', () async {
        final directory = Directory.systemTemp.createTempSync('init_guard_model_');
        addTearDown(() => directory.deleteSync(recursive: true));
        final logger = _SetupPromptLogger(answers: {'Codex content guard model (e.g. gpt-6-luna)': 'guard-model'});
        final runner = CommandRunner<void>('dartclaw', 'test')
          ..addCommand(
            InitCommand(
              environment: manualInitDatabaseEnvironment,
              provisionDatabase: failIfInitProvisionsDatabase,
              hasTerminal: () => true,
              setupChecks: passingInitChecks(),
              logger: logger,
              loadConfig: (_) => null,
              writeLine: (_) {},
            ),
          );
        await runner.run([
          'init',
          '--provider',
          'codex',
          '--model-codex',
          'agent-model',
          ...args,
          '--instance-dir',
          directory.path,
          '--launch',
          'skip',
        ]);
        final config = File(p.join(directory.path, 'dartclaw.yaml')).readAsStringSync();
        expect(config, contains('model: agent-model'));
        expect(config, contains('guards:\n  content:\n'));
        expect(config, contains('    model: guard-model'));
        expect(logger.prompts, contains('Codex content guard model (e.g. gpt-6-luna)'));
      });
    }

    test('non-interactive multi-provider flow requires primary provider and captures per-provider config', () async {
      final captured = <SetupState>[];
      final cmd = _nonInteractiveCmd(captureInto: captured);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run([
        'init',
        '--non-interactive',
        '--provider',
        'claude',
        '--provider',
        'codex',
        '--auth-claude',
        'oauth',
        '--auth-codex',
        'env',
        '--model-claude',
        'haiku',
        '--model-codex',
        'gpt-5',
        '--primary-provider',
        'codex',
        '--content-guard-model',
        ' guard-model ',
      ]);

      final state = captured.single;
      expect(state.provider, 'codex');
      expect(state.providers, containsAll(['claude', 'codex']));
      expect(state.providerAuthMethods['claude'], 'oauth');
      expect(state.providerAuthMethods['codex'], 'env');
      expect(state.providerModels['claude'], 'haiku');
      expect(state.providerModels['codex'], 'gpt-5');
      expect(state.contentGuardModel, 'guard-model');
    });

    test('non-interactive Codex setup can explicitly disable content guarding', () async {
      final states = <SetupState>[];
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(_nonInteractiveCmd(captureInto: states));
      await runner.run([
        'init',
        '--provider',
        'codex',
        '--auth-codex',
        'oauth',
        '--model-codex',
        'gpt-5',
        '--no-content-guard',
      ]);
      expect(states.single.contentGuardEnabled, isFalse);
      expect(states.single.contentGuardModel, isNull);
    });

    test('a new instance directory needs its own Codex guard model', () async {
      final directory = Directory.systemTemp.createTempSync('init_new_guard_config_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final otherFile = DartclawConfig(
        server: ServerConfig(dataDir: directory.path),
        security: const SecurityConfig(contentGuardModel: 'model-from-other-file'),
      );
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..addCommand(_nonInteractiveCmd(loadConfig: (path) => path == null ? otherFile : null));
      await expectLater(
        runner.run([
          'init',
          '--provider',
          'codex',
          '--auth-codex',
          'oauth',
          '--model-codex',
          'gpt-5',
          '--instance-dir',
          directory.path,
        ]),
        throwsA(isA<UsageException>().having((error) => error.message, 'message', contains('--content-guard-model'))),
      );
    });

    test('an enabled guard on a configured Codex alias needs a model even with a Claude agent', () async {
      final config = DartclawConfig(
        security: const SecurityConfig(contentGuardProvider: 'classifier'),
        providers: const ProvidersConfig(entries: {'classifier': ProviderEntry(executable: '/opt/bin/codex')}),
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(_nonInteractiveCmd(loadConfig: (_) => config));
      await expectLater(
        runner.run(['init', '--provider', 'claude', '--auth-claude', 'oauth', '--model-claude', 'sonnet']),
        throwsA(isA<UsageException>().having((error) => error.message, 'message', contains('--content-guard-model'))),
      );
    });

    test('missing required non-interactive inputs are reported precisely', () async {
      final cmd = _nonInteractiveCmd();
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await expectLater(
        runner.run(['init', '--non-interactive', '--provider', 'claude']),
        throwsA(isA<UsageException>().having((error) => error.message, 'message', contains('--model-claude'))),
      );
    });

    test('non-terminal fallback announces that it is running non-interactively', () async {
      final output = <String>[];
      final cmd = _nonInteractiveCmd(outputCapture: output);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run(['init', '--provider', 'claude', '--auth-claude', 'oauth', '--model-claude', 'sonnet']);

      expect(output, anyElement(contains('No terminal detected - running in non-interactive mode.')));
    });

    test('explicit-config rerun defaults are loaded from the provided config path', () async {
      final captured = <SetupState>[];
      final config = DartclawConfig(
        server: const ServerConfig(name: 'Existing', dataDir: '/tmp/existing', port: 4444),
        agent: const AgentConfig(provider: 'codex', model: 'gpt-5'),
        gateway: const GatewayConfig(authMode: 'none'),
        security: const SecurityConfig(contentGuardModel: 'existing-guard-model'),
        providers: const ProvidersConfig(
          entries: {
            'codex': ProviderEntry(executable: 'codex', options: {'auth_method': 'oauth', 'model': 'gpt-5'}),
          },
        ),
      );
      final cmd = _nonInteractiveCmd(
        captureInto: captured,
        loadConfig: (configPath) {
          expect(configPath, '/tmp/custom.yaml');
          return config;
        },
      );
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..argParser.addOption('config')
        ..addCommand(cmd);

      await runner.run(['--config', '/tmp/custom.yaml', 'init']);

      final state = captured.single;
      expect(state.instanceName, 'Existing');
      expect(state.instanceDir, '/tmp/existing');
      expect(state.port, 4444);
      expect(state.provider, 'codex');
      expect(state.model, 'gpt-5');
      expect(state.gatewayAuthMode, 'none');
      expect(state.contentGuardModel, isNull, reason: 'setup leaves the existing guard model in place');
    });

    test('explicit-config rerun preserves selected config target through apply and verify', () async {
      final captured = <SetupState>[];
      final checks = _RecordingChecks(providerVerified: (_, _, _, {required hostExecution}) async => null);
      final config = DartclawConfig(
        server: const ServerConfig(name: 'Existing', dataDir: '/tmp/existing', port: 4444),
        agent: const AgentConfig(provider: 'codex', model: 'gpt-5'),
        gateway: const GatewayConfig(authMode: 'none'),
        security: const SecurityConfig(contentGuardModel: 'existing-guard-model'),
        providers: const ProvidersConfig(
          entries: {
            'codex': ProviderEntry(executable: 'codex', options: {'auth_method': 'oauth', 'model': 'gpt-5'}),
          },
        ),
      );
      final cmd = _nonInteractiveCmd(captureInto: captured, setupChecks: checks, loadConfig: (_) => config);
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..argParser.addOption('config')
        ..addCommand(cmd);

      await runner.run(['--config', '/tmp/custom.yaml', 'init']);

      expect(captured.single.configPath, '/tmp/custom.yaml');
      expect(checks.configCalls, ['/tmp/custom.yaml']);
    });

    test('preflight failure stops before apply', () async {
      var applyCalled = false;
      final cmd = InitCommand(
        environment: manualInitDatabaseEnvironment,
        provisionDatabase: failIfInitProvisionsDatabase,
        hasTerminal: () => false,
        setupChecks: _preflightFailureChecks(),
        applySetup: (_, {databaseCredential}) async {
          applyCalled = true;
          return [];
        },
        writeLine: (_) {},
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await expectLater(
        runner.run([
          'init',
          '--non-interactive',
          '--provider',
          'claude',
          '--auth-claude',
          'oauth',
          '--model-claude',
          'sonnet',
        ]),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            'Setup preflight failed — fix the issues above and re-run.',
          ),
        ),
      );
      expect(applyCalled, isFalse);
    });

    test('verification failure after apply returns UsageException', () async {
      final applied = <SetupState>[];
      final cmd = _nonInteractiveCmd(captureInto: applied, setupChecks: _postWriteFailureChecks());
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await expectLater(
        runner.run([
          'init',
          '--non-interactive',
          '--provider',
          'claude',
          '--auth-claude',
          'oauth',
          '--model-claude',
          'sonnet',
        ]),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            'Post-setup verification failed — fix the issues above.',
          ),
        ),
      );
      expect(applied, hasLength(1), reason: 'the post-write stage reports after the files are written');
    });

    test('empty PostgreSQL schema refuses all immediate launch modes after configuring', () async {
      final checks = SetupChecks(
        databaseReadiness: (_, {required bootstrap, required environment}) async => const [
          DiagnosticRow(
            id: 'database.connection',
            status: DiagnosticStatus.pass,
            summary: 'PostgreSQL connection is ready.',
          ),
          DiagnosticRow(
            id: 'database.schema',
            status: DiagnosticStatus.fail,
            summary: 'PostgreSQL application schema is empty.',
            fixable: true,
          ),
        ],
        probeBinary: (_) async => (outcome: BinaryProbeOutcome.responded, version: null),
        configParseable: (_) async => true,
        writeProbeFile: (_) {},
        portFree: (_, _) async => true,
        providerVerified: (_, _, _, {required hostExecution}) async => null,
      );
      for (final launch in ['foreground', 'background', 'service']) {
        final applied = <SetupState>[];
        final launched = <String>[];
        final output = <String>[];
        final cmd = _nonInteractiveCmd(
          captureInto: applied,
          outputCapture: output,
          setupChecks: checks,
          launchSetup: (mode, _) async => launched.add(mode),
        );
        final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

        await expectLater(
          runner.run([
            'init',
            '--non-interactive',
            '--provider',
            'claude',
            '--auth-claude',
            'oauth',
            '--model-claude',
            'sonnet',
            '--launch',
            launch,
          ]),
          throwsA(
            isA<UsageException>().having(
              (error) => error.message,
              'message',
              allOf(contains('doctor --fix'), contains('retry --launch $launch')),
            ),
          ),
        );
        expect(applied, hasLength(1));
        expect(output, contains('Status: configured but unverified'));
        expect(launched, isEmpty);
      }
    });

    test('configured but unverified state is surfaced when provider verification fails', () async {
      final output = <String>[];
      final cmd = _nonInteractiveCmd(outputCapture: output, setupChecks: _unverifiedChecks());
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run([
        'init',
        '--non-interactive',
        '--provider',
        'claude',
        '--auth-claude',
        'oauth',
        '--model-claude',
        'sonnet',
      ]);

      expect(output.join('\n'), contains('configured but unverified'));
    });

    test('multi-provider verification checks every configured provider', () async {
      final output = <String>[];
      final checks = _RecordingChecks(
        providerVerified: (providerId, _, _, {required hostExecution}) async =>
            providerId == 'claude' ? null : 'not verified',
      );
      final cmd = _nonInteractiveCmd(outputCapture: output, setupChecks: checks);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run([
        'init',
        '--non-interactive',
        '--provider',
        'claude',
        '--provider',
        'codex',
        '--auth-claude',
        'oauth',
        '--auth-codex',
        'oauth',
        '--model-claude',
        'sonnet',
        '--model-codex',
        'gpt-5',
        '--primary-provider',
        'claude',
      ]);

      expect(checks.providerCalls.single, ['claude', 'codex']);
      expect(output.join('\n'), contains('configured but unverified'));
      expect(output.join('\n'), contains('codex'));
    });

    test('launch=service installs and starts the selected instance service', () async {
      final backend = _FakeServiceBackend();
      final cmd = _nonInteractiveCmd(serviceBackend: backend);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run([
        'init',
        '--non-interactive',
        '--provider',
        'claude',
        '--auth-claude',
        'oauth',
        '--model-claude',
        'sonnet',
        '--launch',
        'service',
        '--instance-dir',
        '/tmp/service-instance',
      ]);

      expect(backend.ops, contains('install:/tmp/service-instance:user'));
      expect(backend.ops, contains('start:/tmp/service-instance:user'));
    });

    test('full-track flags populate supported advanced fields', () async {
      final captured = <SetupState>[];
      final cmd = _nonInteractiveCmd(captureInto: captured);
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(cmd);

      await runner.run([
        'init',
        '--non-interactive',
        '--provider',
        'claude',
        '--auth-claude',
        'oauth',
        '--model-claude',
        'sonnet',
        '--google-chat',
        '--google-chat-service-account',
        '/etc/sa.json',
        '--google-chat-audience-type',
        'project-number',
        '--google-chat-audience',
        '123456789',
        '--no-content-guard',
      ]);

      final state = captured.single;
      expect(state.googleChatEnabled, isTrue);
      expect(state.googleChatAudienceType, 'project-number');
      expect(state.googleChatAudience, '123456789');
      expect(state.contentGuardEnabled, isFalse);
    });

    test('full-track rerun hydrates advanced defaults from existing config', () async {
      final captured = <SetupState>[];
      final config = DartclawConfig(
        server: const ServerConfig(name: 'Existing', dataDir: '/tmp/existing', port: 4444),
        agent: const AgentConfig(provider: 'claude', model: 'sonnet'),
        gateway: const GatewayConfig(authMode: 'token'),
        providers: const ProvidersConfig(
          entries: {
            'claude': ProviderEntry(executable: 'claude', options: {'auth_method': 'oauth', 'model': 'sonnet'}),
          },
        ),
        channels: const ChannelConfig(
          channelConfigs: {
            'whatsapp': {'enabled': true, 'gowa_executable': 'wa-bin', 'gowa_port': 3100},
          },
        ),
        container: const ContainerConfig(enabled: true, image: 'dartclaw-agent:v2'),
        security: const SecurityConfig(contentGuardEnabled: false),
      );
      final cmd = _nonInteractiveCmd(captureInto: captured, loadConfig: (_) => config);
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..argParser.addOption('config')
        ..addCommand(cmd);

      await runner.run(['--config', '/tmp/custom.yaml', 'init', '--track', 'full']);

      final state = captured.single;
      expect(state.manageAdvancedSettings, isTrue);
      expect(state.whatsappEnabled, isTrue);
      expect(state.gowaExecutable, 'wa-bin');
      expect(state.gowaPort, 3100);
      // A non-interactive run never puts the isolation question, so it answers
      // nothing and the apply leaves the existing `container:` section alone.
      expect(state.containerEnabled, isNull);
      expect(state.contentGuardEnabled, isFalse);
    });

    test('a parsed --container-image alone keeps the existing container.enabled and writes the image', () async {
      final captured = <SetupState>[];
      final config = DartclawConfig(
        server: const ServerConfig(name: 'Existing', dataDir: '/tmp/existing', port: 4444),
        agent: const AgentConfig(provider: 'codex', model: 'gpt-5'),
        gateway: const GatewayConfig(authMode: 'none'),
        security: const SecurityConfig(contentGuardModel: 'existing-guard-model'),
        providers: const ProvidersConfig(
          entries: {
            'codex': ProviderEntry(executable: 'codex', options: {'auth_method': 'oauth', 'model': 'gpt-5'}),
          },
        ),
        container: const ContainerConfig(enabled: true, image: 'dartclaw-agent:v2'),
      );
      final cmd = _nonInteractiveCmd(captureInto: captured, loadConfig: (_) => config);
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..argParser.addOption('config')
        ..addCommand(cmd);

      await runner.run(['--config', '/tmp/custom.yaml', 'init', '--container-image', 'foo']);

      final state = captured.single;
      expect(state.containerEnabled, isTrue);
      expect(state.containerImage, 'foo');
    });
  });

  group('PostgreSQL provisioning', () {
    const nonInteractiveArgs = [
      'init',
      '--non-interactive',
      '--provider',
      'claude',
      '--auth-claude',
      'oauth',
      '--model-claude',
      'sonnet',
    ];
    late Directory instanceDir;
    late _ProvisionRecorder provisioner;
    late _RecordingChecks checks;
    late List<String?> appliedCredentials;
    late List<String> output;
    late _FakeLocalPostgres localPostgres;

    setUp(() {
      localPostgres = _FakeLocalPostgres();
      instanceDir = Directory.systemTemp.createTempSync('init_provision_test_');
      provisioner = _ProvisionRecorder();
      checks = _RecordingChecks();
      appliedCredentials = [];
      output = [];
    });

    tearDown(() {
      if (instanceDir.existsSync()) instanceDir.deleteSync(recursive: true);
    });

    InitCommand command({
      Map<String, String> environment = const {},
      DartclawConfig? existingConfig,
      bool terminal = false,
      Logger? logger,
      String? Function(String prompt)? readSecret,
    }) => InitCommand(
      hasTerminal: () => terminal,
      logger: logger,
      setupChecks: checks,
      environment: environment,
      provisionDatabase: provisioner.call,
      readSecret: readSecret,
      localPostgres: localPostgres,
      loadConfig: (_) => existingConfig,
      writeLine: output.add,
      applySetup: (state, {databaseCredential}) async {
        appliedCredentials.add(databaseCredential);
        return [state.configPath];
      },
    );

    Future<void> run(InitCommand cmd, [List<String> extra = const []]) => (CommandRunner<void>(
      'dartclaw',
      'test',
    )..addCommand(cmd)).run([...nonInteractiveArgs, '--instance-dir', instanceDir.path, ...extra]);

    String? storedDsn() => NamedCredentialStore.readOnly(
      credentialsDir: DartclawConfig.credentialsDirFor(instanceDir.path),
      environment: const {},
    ).read(provisionedDatabaseCredential)?.secret;

    test('with no database configured, provisions through the local socket and configures the credential', () async {
      await run(command());

      expect(provisioner.calls.single, (adminUrl: null, storedRuntimeDsn: null, resetPassword: false));
      expect(storedDsn(), _ProvisionRecorder.generatedDsn);
      expect(appliedCredentials, [provisionedDatabaseCredential]);
      expect(checks.verifyBootstrap, [true], reason: 'the empty schema is bootstrapped without doctor --fix');
      expect(output, contains(contains('created role dartclaw, created database dartclaw, created schema dartclaw')));
      expect(output.join('\n'), isNot(contains('GeneratedSecretX9')));
    });

    test('the administrator URL comes from its environment variable and is never stored or printed', () async {
      const adminUrl = 'postgresql://postgres:AdminSecretX9@127.0.0.1:5432/postgres?sslmode=disable';
      await run(command(environment: {postgresAdminUrlEnvVar: adminUrl}));

      expect(provisioner.calls.single.adminUrl, adminUrl);
      expect(storedDsn(), _ProvisionRecorder.generatedDsn);
      expect(output.join('\n'), isNot(contains('AdminSecretX9')));
    });

    test('a rerun hands the stored runtime URL back instead of minting a new password', () async {
      await run(command());
      await run(command(), ['--provision-database']);

      expect(provisioner.calls.last.storedRuntimeDsn, _ProvisionRecorder.generatedDsn);
      expect(storedDsn(), _ProvisionRecorder.generatedDsn);
      expect(output, contains(contains('already in place')));
    });

    test('--reset-database-password provisions even with a configured reference and stores the new URL', () async {
      const existing = DartclawConfig(database: DatabaseConfig(credential: provisionedDatabaseCredential));
      await run(command(existingConfig: existing), ['--reset-database-password']);

      expect(provisioner.calls.single.resetPassword, isTrue);
      expect(storedDsn(), _ProvisionRecorder.resetDsn);
      expect(output, contains(contains('reset the password of role dartclaw')));
    });

    test('an exported DARTCLAW_DATABASE_URL keeps the manual path', () async {
      await run(command(environment: manualInitDatabaseEnvironment));

      expect(provisioner.calls, isEmpty);
      expect(appliedCredentials, [null]);
      expect(checks.verifyBootstrap, [false]);
    });

    test('an existing database reference is left alone unless provisioning is requested', () async {
      const existing = DartclawConfig(database: DatabaseConfig(credential: 'my-db'));
      await run(command(existingConfig: existing));
      expect(provisioner.calls, isEmpty);

      await run(command(existingConfig: existing), ['--provision-database']);
      expect(provisioner.calls, hasLength(1));
    });

    test('--no-provision-database never provisions', () async {
      await run(command(), ['--no-provision-database']);

      expect(provisioner.calls, isEmpty);
      expect(appliedCredentials, [null]);
    });

    test('a non-interactive failure names both ways forward and writes nothing', () async {
      provisioner.failures.add(
        StorageConnectionException(operation: 'connect administrator', guidance: 'No local PostgreSQL socket.'),
      );

      await expectLater(
        run(command()),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            allOf(contains('No local PostgreSQL socket'), contains(postgresAdminUrlEnvVar), contains('postgresql.md')),
          ),
        ),
      );
      expect(appliedCredentials, isEmpty);
      expect(storedDsn(), isNull);
      expect(Directory(DartclawConfig.credentialsDirFor(instanceDir.path)).existsSync(), isFalse);
    });

    test('interactively, a failed local connection asks for an administrator URL through the masked prompt', () async {
      provisioner.failures.add(
        StorageConnectionException(operation: 'connect administrator', guidance: 'No local PostgreSQL socket.'),
      );
      final prompts = <String>[];
      final logger = _SetupPromptLogger();

      await (CommandRunner<void>('dartclaw', 'test')..addCommand(
            command(
              terminal: true,
              logger: logger,
              readSecret: (prompt) {
                prompts.add(prompt);
                return 'postgresql://postgres:TypedSecretX9@127.0.0.1:5432/postgres?sslmode=disable';
              },
            ),
          ))
          .run(['init', '--instance-dir', instanceDir.path]);

      expect(logger.prompts, contains('Create the PostgreSQL database now?'));
      expect(prompts, hasLength(1));
      expect(provisioner.calls.map((call) => call.adminUrl), [
        null,
        'postgresql://postgres:TypedSecretX9@127.0.0.1:5432/postgres?sslmode=disable',
      ]);
      expect(appliedCredentials, [provisionedDatabaseCredential]);
      expect(output.join('\n'), isNot(contains('TypedSecretX9')));
    });

    test('interactively, an installed but stopped local server is started once and provisioning retried', () async {
      localPostgres.command = ['brew', 'services', 'start', 'postgresql@18'];
      provisioner.failures.add(
        StorageConnectionException(operation: 'connect administrator', guidance: 'No local PostgreSQL socket.'),
      );
      final logger = _SetupPromptLogger();

      await (CommandRunner<void>('dartclaw', 'test')..addCommand(
            command(terminal: true, logger: logger, readSecret: (_) => fail('must not ask for an administrator URL')),
          ))
          .run(['init', '--instance-dir', instanceDir.path]);

      expect(logger.prompts, contains(contains('Start it now with "brew services start postgresql@18"?')));
      expect(localPostgres.started, [
        ['brew', 'services', 'start', 'postgresql@18'],
      ]);
      expect(provisioner.calls, hasLength(2));
      expect(appliedCredentials, [provisionedDatabaseCredential]);
    });

    test('a server that does not come up falls through to the administrator URL prompt', () async {
      localPostgres
        ..command = ['brew', 'services', 'start', 'postgresql@18']
        ..startSucceeds = false;
      provisioner.failures.add(
        StorageConnectionException(operation: 'connect administrator', guidance: 'No local PostgreSQL socket.'),
      );
      final prompts = <String>[];

      await (CommandRunner<void>('dartclaw', 'test')..addCommand(
            command(
              terminal: true,
              logger: _SetupPromptLogger(),
              readSecret: (prompt) {
                prompts.add(prompt);
                return '';
              },
            ),
          ))
          .run(['init', '--instance-dir', instanceDir.path]);

      expect(localPostgres.started, hasLength(1));
      expect(prompts, hasLength(1));
      expect(appliedCredentials, [null]);
    });

    test('non-interactively, a stopped local server is named with its start command, never started', () async {
      localPostgres.command = ['brew', 'services', 'start', 'postgresql@18'];
      provisioner.failures.add(
        StorageConnectionException(operation: 'connect administrator', guidance: 'No local PostgreSQL socket.'),
      );

      await expectLater(
        run(command()),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            contains('installed but not running; start it with "brew services start postgresql@18"'),
          ),
        ),
      );
      expect(localPostgres.started, isEmpty);
    });

    test('interactively, a malformed administrator URL is asked for again', () async {
      provisioner.failures
        ..add(StorageConnectionException(operation: 'connect administrator', guidance: 'No local socket.'))
        ..add(StorageConnectionException(operation: 'connect', guidance: 'Use a postgres or postgresql URI.'));
      final answers = ['not a url', 'postgresql://postgres:x@127.0.0.1/postgres?sslmode=disable'];

      await (CommandRunner<void>('dartclaw', 'test')
            ..addCommand(command(terminal: true, logger: _SetupPromptLogger(), readSecret: (_) => answers.removeAt(0))))
          .run(['init', '--instance-dir', instanceDir.path]);

      expect(provisioner.calls, hasLength(3));
      expect(appliedCredentials, [provisionedDatabaseCredential]);
    });

    test('interactively, an empty administrator URL falls back to the manual path', () async {
      provisioner.failures.add(
        StorageConnectionException(operation: 'connect administrator', guidance: 'No local PostgreSQL socket.'),
      );

      await (CommandRunner<void>('dartclaw', 'test')
            ..addCommand(command(terminal: true, logger: _SetupPromptLogger(), readSecret: (_) => '')))
          .run(['init', '--instance-dir', instanceDir.path]);

      expect(appliedCredentials, [null]);
      expect(output, contains(contains('Database provisioning skipped')));
    });

    test('interactively, a refusal about existing objects is not retried with another administrator', () async {
      provisioner.failures.add(
        StorageConnectionException(operation: 'provision', guidance: 'Role "dartclaw" already exists.'),
      );

      await expectLater(
        (CommandRunner<void>('dartclaw', 'test')..addCommand(
              command(terminal: true, logger: _SetupPromptLogger(), readSecret: (_) => fail('must not prompt')),
            ))
            .run(['init', '--instance-dir', instanceDir.path]),
        throwsA(isA<UsageException>().having((e) => e.message, 'message', contains('already exists'))),
      );
    });
  });
}

class _ProvisionRecorder {
  static const generatedDsn = 'postgresql://dartclaw:GeneratedSecretX9@127.0.0.1:5432/dartclaw?sslmode=disable';

  static const resetDsn = 'postgresql://dartclaw:ResetSecretX9@127.0.0.1:5432/dartclaw?sslmode=disable';

  final calls = <({String? adminUrl, String? storedRuntimeDsn, bool resetPassword})>[];
  final failures = <StorageException>[];

  Future<PostgresProvisioning> call({
    String? adminUrl,
    String? storedRuntimeDsn,
    bool resetPassword = false,
    required Map<String, String> environment,
  }) async {
    calls.add((adminUrl: adminUrl, storedRuntimeDsn: storedRuntimeDsn, resetPassword: resetPassword));
    if (failures.isNotEmpty) throw failures.removeAt(0);
    if (resetPassword) {
      return const PostgresProvisioning(
        runtimeDsn: resetDsn,
        databaseIdentity: '127.0.0.1:5432/dartclaw',
        changes: ['reset the password of role dartclaw'],
      );
    }
    return PostgresProvisioning(
      runtimeDsn: storedRuntimeDsn ?? generatedDsn,
      databaseIdentity: '127.0.0.1:5432/dartclaw',
      changes: storedRuntimeDsn == null
          ? const ['created role dartclaw', 'created database dartclaw', 'created schema dartclaw']
          : const [],
    );
  }
}

class _FakeLocalPostgres implements LocalPostgresService {
  List<String>? command;
  bool startSucceeds = true;
  final started = <List<String>>[];

  @override
  Future<List<String>?> startCommand() async => command;

  @override
  Future<bool> start(List<String> command) async {
    started.add(command);
    return startSucceeds;
  }
}
