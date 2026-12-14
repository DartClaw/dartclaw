/// The content guard wired by the composition root onto its provider: which
/// provider and credential each classification spawns with, and which
/// providers stop startup before any classifier exists.
///
/// Every classifier here is a stand-in `#!/bin/sh` script that records its
/// working directory, arguments and environment, then answers a label – the
/// real spawn is what is observed, not a process seam.
@TestOn('posix')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness, openPreparedTaskBackend;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class _Exit implements Exception {
  final int code;
  const new(this.code);
}

/// Declares one ACP provider, as `dartclaw_acp`'s registrar does.
final class _AcpRegistrar implements HarnessRegistrar {
  var activated = false;

  static const providerId = 'claude-code-acp';

  @override
  HarnessRegistration declare(DartclawConfig config) =>
      HarnessRegistration(providerEntries: {providerId: ProviderEntry(executable: providerId)});

  @override
  void primeConfigSections(DartclawConfig config) {}

  @override
  Future<HarnessRegistration> activate(DartclawConfig config, HarnessFactory factory) async {
    activated = true;
    return declare(config);
  }
}

/// One stand-in spawn: its working directory, the first line of each argument and its environment.
typedef _Spawn = ({String cwd, List<String> args, Map<String, String> env});

void main() {
  late Directory tempDir;
  late String dataDir;
  late String binDir;
  late String shadowBinDir;
  late String homeDir;
  late List<LogRecord> severe;
  late StreamSubscription<LogRecord> logs;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_content_guard_provider_');
    dataDir = (Directory(p.join(tempDir.path, 'data'))..createSync()).path;
    binDir = (Directory(p.join(tempDir.path, 'bin'))..createSync()).path;
    shadowBinDir = (Directory(p.join(tempDir.path, 'shadow-bin'))..createSync()).path;
    homeDir = (Directory(p.join(tempDir.path, 'home'))..createSync()).path;
    severe = [];
    logs = Logger.root.onRecord.where((record) => record.level >= Level.SEVERE).listen(severe.add);
  });

  tearDown(() async {
    await logs.cancel();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Map<String, String> environment() => {
    'PATH': '$shadowBinDir:$binDir:/usr/bin:/bin',
    'HOME': homeDir,
    'USER': 'operator',
    'CODEX_HOME': p.join(homeDir, 'operator-codex'),
  };

  String recordPath(String name) => p.join(tempDir.path, '$name.record');

  /// Writes a stand-in named [name] that records each spawn and prints [answer], and returns its absolute path.
  ///
  /// Tests use the absolute path when provider-status probes also need to
  /// spawn the stand-in. On macOS those probes look up bare names on the host PATH.
  String standIn(String name, {String answer = 'safe'}) {
    final script = File(p.join(binDir, name))
      ..writeAsStringSync('''
#!/bin/sh
{
  echo "---"
  echo "cwd=\$(pwd)"
  for a in "\$@"; do printf '%s\\n' "\$a" | head -n 1 | sed 's/^/arg=/'; done
  env | sed 's/^/env=/'
} >> '${recordPath(name)}'
echo '$answer'
''');
    Process.runSync('chmod', ['+x', script.path]);
    return script.path;
  }

  List<_Spawn> allSpawns(String name) {
    final file = File(recordPath(name));
    if (!file.existsSync()) return const [];
    final blocks = file.readAsStringSync().split('---\n').where((block) => block.trim().isNotEmpty);
    return [
      for (final block in blocks)
        () {
          final lines = const LineSplitter().convert(block);
          return (
            cwd: lines.firstWhere((line) => line.startsWith('cwd=')).substring(4),
            args: [
              for (final line in lines)
                if (line.startsWith('arg=')) line.substring(4),
            ],
            env: {
              for (final line in lines)
                if (line.startsWith('env=') && line.contains('=', 4))
                  line.substring(4, line.indexOf('=', 4)): line.substring(line.indexOf('=', 4) + 1),
            },
          );
        }(),
    ];
  }

  /// The classifier spawns [name] recorded, leaving out the version and auth probes provider status runs.
  List<_Spawn> spawns(String name) =>
      allSpawns(name).where((spawn) => spawn.args.contains('--print') || spawn.args.firstOrNull == 'exec').toList();

  SubscriptionCredentialStore store(DartclawConfig config) =>
      SubscriptionCredentialStore.open(credentialsDir: config.credentialsDir, environment: environment());

  /// Writes `auth.json` the way the vendor CLI does, far from the refresh gate's near-expiry window.
  void storeCodexSubscription(DartclawConfig config) {
    String segment(Map<String, Object?> value) => base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
    final exp = DateTime.now().add(const Duration(days: 2)).millisecondsSinceEpoch ~/ 1000;
    final jwt = '${segment({'alg': 'RS256'})}.${segment({'exp': exp, 'sub': 'chatgpt-account'})}.c2ln';
    final authFile = File(store(config).codexAuthPath)..parent.createSync(recursive: true);
    authFile.writeAsStringSync(
      jsonEncode({
        'tokens': {'access_token': jwt, 'refresh_token': 'rt-never-read', 'account_id': 'acct'},
        'last_refresh': DateTime.now().toUtc().toIso8601String(),
      }),
    );
  }

  DartclawConfig config({
    String agentProvider = 'claude',
    String? guardProvider,
    String? guardModel,
    Map<String, ProviderEntry> providers = const {},
    CredentialsConfig credentials = const CredentialsConfig(),
    String claudeExecutable = 'claude',
  }) => DartclawConfig(
    agent: AgentConfig(provider: agentProvider),
    providers: ProvidersConfig(entries: providers),
    credentials: credentials,
    gateway: const GatewayConfig(authMode: 'none'),
    server: ServerConfig(dataDir: dataDir, claudeExecutable: claudeExecutable),
    security: SecurityConfig(contentGuardProvider: guardProvider, contentGuardModel: guardModel),
  );

  Future<DartclawRuntime> build(DartclawConfig config, {List<HarnessRegistrar> registrars = const []}) async {
    final factory = HarnessFactory()
      ..register('claude', (_) => FakeAgentHarness())
      ..register('codex', (_) => FakeAgentHarness());
    final runtime = await DartclawRuntime.build(
      config,
      dataDir: dataDir,
      port: 0,
      harnessFactory: factory,
      harnessRegistrars: registrars,
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      stderrLine: (_) {},
      exitFn: (code) => throw _Exit(code),
      resolvedConfigPath: (File(p.join(tempDir.path, 'dartclaw.yaml'))..writeAsStringSync('# test\n')).path,
      messageRedactor: MessageRedactor(),
      resolvedAssets: const ResolvedAssets.embedded(),
      runWorkflowSkillsBootstrap: false,
      runtimeCwd: tempDir.path,
      environment: environment(),
    );
    addTearDown(runtime.shutdown);
    return runtime;
  }

  test('an ACP provider reached through agent.provider or guards.content.provider refuses startup', () async {
    standIn('claude');
    for (final arm in [
      config(agentProvider: _AcpRegistrar.providerId),
      config(guardProvider: _AcpRegistrar.providerId),
    ]) {
      severe.clear();
      final registrar = _AcpRegistrar();

      await expectLater(
        build(arm, registrars: [registrar]),
        throwsA(isA<_Exit>().having((exit) => exit.code, 'code', 1)),
      );

      expect(registrar.activated, isFalse, reason: 'startup stops before harness wiring');
      final contentGuardErrors = severe.where((record) => record.loggerName == 'SecurityWiring').toList();
      expect(contentGuardErrors, hasLength(1));
      expect(contentGuardErrors.single.message, contains('guards.content.provider'));
      expect(contentGuardErrors.single.message, contains('"${_AcpRegistrar.providerId}"'));
      expect(contentGuardErrors.single.message, isNot(contains('executable')));
      expect(contentGuardErrors.single.message, isNot(contains('guards.content.model')));
    }
  });

  group('classification spawns the content-guard provider with its own credential', () {
    for (final shadowed in [false, true]) {
      final scenario = shadowed ? 'skips a non-executable path candidate' : 'uses the path found at classifier startup';
      test('a bare executable $scenario', () async {
        final name = 'claude-guard-path-test-$pid';
        standIn(name);
        if (shadowed) File(p.join(shadowBinDir, name)).writeAsStringSync('#!/bin/sh\necho safe\n');
        final cfg = config(
          claudeExecutable: standIn('claude'),
          guardProvider: 'claude-guard',
          providers: {'claude-guard': ProviderEntry(executable: name)},
        );
        store(cfg).storeClaudeSetupToken('sk-ant-oat01-test');
        final runtime = await build(cfg);

        expect((await runtime.contentScan!.evaluate('tool result')).blocked, isFalse);
        expect(spawns(name), hasLength(1));
      });
    }

    test('a Claude deployment with no providers section presents the setup-token stored at each classification, '
        'on haiku', () async {
      final cfg = config(claudeExecutable: standIn('claude'));
      store(cfg).storeClaudeSetupToken('sk-ant-oat01-first');
      final runtime = await build(cfg);

      final first = await runtime.contentScan!.evaluate('fetched page one');
      store(cfg).storeClaudeSetupToken('sk-ant-oat01-rotated');
      final second = await runtime.contentScan!.evaluate('fetched page two');

      expect(first.blocked, isFalse);
      expect(second.blocked, isFalse);
      final recorded = spawns('claude');
      expect(recorded, hasLength(2));
      for (final spawn in recorded) {
        expect(spawn.args, containsAllInOrder(['--model', 'haiku']));
        expect(p.isWithin(Directory(dataDir).resolveSymbolicLinksSync(), spawn.cwd), isTrue, reason: spawn.cwd);
        expect(spawn.env.containsKey('ANTHROPIC_API_KEY'), isFalse);
      }
      expect(recorded[0].env['CLAUDE_CODE_OAUTH_TOKEN'], 'sk-ant-oat01-first');
      expect(recorded[1].env['CLAUDE_CODE_OAUTH_TOKEN'], 'sk-ant-oat01-rotated');
    });

    test('an explicit provider with auth: api_key receives its key through the provider authority', () async {
      final executable = standIn('claude-standin');
      final codex = standIn('codex');
      final runtime = await build(
        config(
          agentProvider: 'codex',
          guardProvider: 'claude-work',
          guardModel: 'sonnet',
          providers: {
            'codex': ProviderEntry(executable: codex),
            'claude-work': ProviderEntry(executable: executable, auth: ProviderAuth.apiKey),
          },
          credentials: const CredentialsConfig(
            entries: {
              'anthropic': CredentialEntry(apiKey: 'sk-ant-api-key', envVars: ['ANTHROPIC_API_KEY']),
              'openai': CredentialEntry(apiKey: 'sk-openai-key', envVars: ['OPENAI_API_KEY']),
            },
          ),
        ),
      );

      expect((await runtime.contentScan!.evaluate('tool result')).blocked, isFalse);

      final spawn = spawns('claude-standin').single;
      expect(spawn.args, containsAllInOrder(['--model', 'sonnet']));
      expect(spawn.env['ANTHROPIC_API_KEY'], 'sk-ant-api-key');
      expect(spawn.env.containsKey('CODEX_HOME'), isFalse);
      expect(spawn.env.containsKey('OPENAI_API_KEY'), isFalse);
      expect(spawns('codex'), isEmpty);
    });

    test('a Codex deployment classifies through its dedicated store', () async {
      final codex = standIn('codex', answer: '{"label":"safe"}');
      final cfg = config(
        agentProvider: 'codex',
        guardModel: 'gpt-5-mini',
        providers: {'codex': ProviderEntry(executable: codex)},
      );
      storeCodexSubscription(cfg);
      final runtime = await build(cfg);

      final verdict = await runtime.contentScan!.evaluate('tool result');

      expect(verdict.blocked, isFalse);
      expect(verdict.failureReason, isNull);
      final spawn = spawns('codex').single;
      expect(spawn.args.first, 'exec');
      expect(spawn.args, containsAllInOrder(['-m', 'gpt-5-mini']));
      expect(spawn.env['CODEX_HOME'], store(cfg).codexHome);
    });
  });

  for (final auth in [ProviderAuth.subscription, ProviderAuth.apiKey]) {
    test('a Claude provider missing its forced ${auth.name} credential never spawns', () async {
      final cfg = config(
        agentProvider: 'codex',
        guardProvider: 'claude-guard',
        providers: {
          'codex': ProviderEntry(executable: standIn('codex')),
          'claude-guard': ProviderEntry(executable: standIn('claude-guard'), auth: auth),
        },
      );
      storeCodexSubscription(cfg);
      final runtime = await build(cfg);

      final verdict = await runtime.contentScan!.evaluate('tool result');

      expect(verdict.failureReason, 'environment');
      expect(verdict.blocked, isTrue);
      expect(spawns('claude-guard'), isEmpty);
    });
  }

  test('an unpresentable credential blocks with reason environment', () async {
    final cfg = config(
      guardProvider: 'codex-guard',
      guardModel: 'gpt-5-mini',
      providers: {
        'claude': ProviderEntry(executable: standIn('claude')),
        'codex-guard': ProviderEntry(executable: standIn('codex-guard-cli'), auth: ProviderAuth.subscription),
      },
    );
    store(cfg).storeClaudeSetupToken('sk-ant-oat01-agent');
    // Stored at startup and gone by classification time: the startup health
    // probe records the provider healthy, so the classifier's refusal is a
    // transition the single health writer announces rather than an unchanged state.
    storeCodexSubscription(cfg);
    final runtime = await build(cfg);
    final health = <CredentialHealthChangedEvent>[];
    final subscription = runtime.eventBus.on<CredentialHealthChangedEvent>().listen(health.add);
    addTearDown(subscription.cancel);
    File(store(cfg).codexAuthPath).deleteSync();

    final verdict = await runtime.contentScan!.evaluate('tool result');
    await pumpEventQueue();

    expect(verdict.blocked, isTrue);
    expect(verdict.failureReason, 'environment');
    expect(spawns('codex-guard-cli'), isEmpty, reason: 'no classifier process is spawned');
    expect(health.where((event) => event.providerId == 'codex-guard').map((event) => event.state), [
      CredentialHealthState.reauthRequired,
    ]);
  });
}
