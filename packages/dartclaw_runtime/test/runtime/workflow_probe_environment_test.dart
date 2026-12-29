import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_acp/dartclaw_acp.dart';
import 'package:dartclaw_runtime/src/runtime/provider_resolution.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show SubscriptionCredentialStore;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show CodexRefreshAuthority;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show ProviderProbeEnvironment;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// What a workflow provider *probe* — skill introspection and the CLI auth
/// preflight — hands the vendor CLI.
///
/// A probe runs the vendor binary itself: there is no harness and no one-shot
/// provider driver behind it to point `CODEX_HOME` at the dedicated store. So
/// unlike an execution-lane environment, a probe environment that omits the
/// store is a probe that authenticates on whatever ambient login it finds — or,
/// on a deployment whose only credential is a stored ChatGPT subscription, one
/// that fails the turn and reports it as a skill-introspection error.
void main() {
  late Directory tempDir;
  late SubscriptionCredentialStore store;
  late String credentialsDir;
  late DateTime clock;
  late int vendorRefreshes;

  String jwt(DateTime exp) {
    String segment(Map<String, Object?> value) => base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
    return '${segment({'alg': 'RS256', 'typ': 'JWT'})}'
        '.${segment({'exp': exp.millisecondsSinceEpoch ~/ 1000, 'sub': 'chatgpt-account'})}'
        '.cHJvYmUtZW52aXJvbm1lbnQ';
  }

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_probe_environment_');
    clock = DateTime.utc(2026, 8, 16, 12);
    vendorRefreshes = 0;
    credentialsDir = p.join(tempDir.path, 'credentials');
    store = SubscriptionCredentialStore.open(
      credentialsDir: credentialsDir,
      environment: {'HOME': (Directory(p.join(tempDir.path, 'operator-home'))..createSync(recursive: true)).path},
    );
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  /// Writes `auth.json` the way the vendor CLI does, far outside the freshness
  /// gate's near-expiry window so the stored token is presented as-is.
  void storeCodexSubscription() {
    File(store.codexAuthPath).writeAsStringSync(
      jsonEncode({
        'tokens': {
          'access_token': jwt(clock.add(const Duration(hours: 12))),
          'refresh_token': 'rt-must-never-be-read',
          'account_id': 'acct-probe',
        },
        'last_refresh': clock.toIso8601String(),
      }),
    );
  }

  CodexRefreshAuthority authority() =>
      CodexRefreshAuthority(store: store, vendorRefresh: (_) async => vendorRefreshes++, now: () => clock);

  CredentialRegistry registry({
    Map<String, String> env = const {},
    ProvidersConfig providers = const ProvidersConfig.defaults(),
  }) => CredentialRegistry(
    credentials: const CredentialsConfig(),
    env: env,
    providers: providers,
    subscriptions: store.readAll(),
  );

  final forcedCodexSubscription = ProvidersConfig(
    entries: {'codex': ProviderEntry(executable: 'codex', auth: ProviderAuth.subscription)},
  );

  Future<ProviderProbeEnvironment> probeEnvironment({
    String providerId = 'codex',
    String providerFamily = ProviderIdentity.codex,
    AcpAgentConfig? acpAgent,
    CredentialsConfig configuredCredentials = const CredentialsConfig(),
    Map<String, dynamic> providerOptions = const {},
    Map<String, String> baseEnvironment = const {'PATH': '/usr/bin', 'USER': 'tobias'},
    required CredentialRegistry credentials,
  }) => buildProviderProbeEnvironment(
    target: ResolvedProviderTarget(
      providerId: providerId,
      executable: providerFamily,
      options: providerOptions,
      family: providerFamily,
      registeredEntry: acpAgent == null ? null : ProviderEntry(executable: acpAgent.binary),
    ),
    registry: credentials,
    registrarOverlay: acpAgent == null
        ? null
        : (id, Map<String, String> environment) =>
              overlayAcpCredential(environment: environment, credentials: configuredCredentials, agent: acpAgent),
    baseEnvironment: baseEnvironment,
    codexRefresh: authority(),
    credentialsDir: credentialsDir,
  );

  test('a stored Codex subscription points the probe at the dedicated store', () async {
    storeCodexSubscription();

    final probe = await probeEnvironment(credentials: registry(providers: forcedCodexSubscription));
    addTearDown(probe.dispose);
    final environment = probe.environment;

    expect(
      environment['CODEX_HOME'],
      store.codexHome,
      reason: 'the probe would have run the vendor CLI against its own ambient login',
    );
    // The subscription is presented by the home alone: also overlaying the key
    // would authenticate the probe on the credential the resolution ruled out.
    expect(environment.containsKey('OPENAI_API_KEY'), isFalse);
    expect(vendorRefreshes, 0, reason: 'a token far from expiry must not be rotated to run a probe');
  });

  test('a stored subscription reaches the probe with no forced auth selection', () async {
    // The headline deployment: `dartclaw auth codex`, no API key, no
    // `providers.codex.auth` written by hand. The stored token still decides.
    storeCodexSubscription();

    final probe = await probeEnvironment(credentials: registry());
    addTearDown(probe.dispose);
    final environment = probe.environment;

    expect(environment['CODEX_HOME'], store.codexHome);
  });

  test('a stored subscription reads plugins from the operator home its dedicated home mirrors', () async {
    storeCodexSubscription();
    final customHome = p.join(tempDir.path, 'operator-codex');

    for (final base in [
      {'PATH': '/usr/bin', 'CODEX_HOME': customHome},
      const {'PATH': '/usr/bin'},
    ]) {
      final probe = await probeEnvironment(credentials: registry(), baseEnvironment: base);
      addTearDown(probe.dispose);

      expect(probe.environment['CODEX_HOME'], store.codexHome);
      expect(probe.pluginEnvironment['CODEX_HOME'], base['CODEX_HOME']);
      expect(probe.pluginEnvironment['PATH'], '/usr/bin');
    }
  });

  test('an API-key Codex deployment overlays no dedicated home', () async {
    final probe = await probeEnvironment(credentials: registry(env: const {'OPENAI_API_KEY': 'sk-openai-test'}));
    addTearDown(probe.dispose);
    final environment = probe.environment;

    expect(environment.containsKey('CODEX_HOME'), isFalse);
    expect(environment['OPENAI_API_KEY'], 'sk-openai-test');
  });

  test('a forced Codex subscription with nothing stored refuses and names the store', () async {
    // Never a probe on the ruled-out credential, and never one on the
    // operator's own login: the refusal has to carry the searched directory or
    // the operator re-runs an auth command that already succeeded.
    await expectLater(
      probeEnvironment(
        credentials: registry(env: const {'OPENAI_API_KEY': 'sk-openai-test'}, providers: forcedCodexSubscription),
      ),
      throwsA(
        isA<StateError>().having(
          (error) => '$error',
          'message',
          allOf(contains(credentialsDir), contains('dartclaw auth')),
        ),
      ),
    );
  });

  test('an ACP registration under a codex-named id is not gated on the Codex store', () async {
    // The store gate refuses on behalf of a first-party `providers.<id>.auth`
    // selection. An ACP registration has none — it presents only the key its own
    // `credential:` names — so refusing here would block a probe over a
    // credential decision that was never made for it, and admitting it with a
    // `CODEX_HOME` would hand a third-party client the dedicated store.
    final probe = await probeEnvironment(
      acpAgent: AcpAgentConfig(binary: '/opt/goose', credential: 'vendor'),
      configuredCredentials: const CredentialsConfig(
        entries: {
          'vendor': CredentialEntry(apiKey: 'vendor-key', envVars: ['VENDOR_API_KEY']),
        },
      ),
      credentials: registry(env: const {'OPENAI_API_KEY': 'sk-openai-test'}, providers: forcedCodexSubscription),
    );
    addTearDown(probe.dispose);
    final environment = probe.environment;

    expect(environment.containsKey('CODEX_HOME'), isFalse);
    expect(environment.containsKey('OPENAI_API_KEY'), isFalse);
    expect(environment['VENDOR_API_KEY'], 'vendor-key');
  });

  test('a Claude probe is untouched by the Codex subscription lane', () async {
    storeCodexSubscription();

    final probe = await probeEnvironment(
      providerId: 'claude',
      providerFamily: ProviderIdentity.claude,
      credentials: registry(env: const {'ANTHROPIC_API_KEY': 'sk-ant-test'}),
    );
    addTearDown(probe.dispose);
    final environment = probe.environment;

    expect(environment.containsKey('CODEX_HOME'), isFalse);
    expect(environment['ANTHROPIC_API_KEY'], 'sk-ant-test');
    expect(environment['USER'], 'tobias', reason: 'the keychain-OAuth invariant must survive the probe overlay');
  });

  test('a Claude probe can use the vendor login when no credential was selected', () async {
    final probe = await probeEnvironment(
      providerId: 'claude',
      providerFamily: ProviderIdentity.claude,
      credentials: registry(),
    );
    addTearDown(probe.dispose);

    expect(probe.environment['USER'], 'tobias');
    expect(probe.environment.containsKey('ANTHROPIC_API_KEY'), isFalse);
    expect(probe.environment.containsKey('CLAUDE_CODE_OAUTH_TOKEN'), isFalse);
  });

  test('an isolated Codex probe uses the worker home lifecycle and cleans it up', () async {
    final operatorHome = Directory(p.join(tempDir.path, 'isolated-operator'))..createSync();
    final defaultCodexHome = Directory(p.join(operatorHome.path, '.codex'))..createSync();
    File(p.join(defaultCodexHome.path, 'auth.json')).writeAsStringSync('{"source":"default"}');
    final customCodexHome = Directory(p.join(tempDir.path, 'isolated-custom'))..createSync();
    File(p.join(customCodexHome.path, 'auth.json')).writeAsStringSync('{"source":"custom"}');

    final probe = await probeEnvironment(
      credentials: registry(),
      providerOptions: const {'use_system_codex_home': false},
      baseEnvironment: {
        'HOME': operatorHome.path,
        'CODEX_HOME': customCodexHome.path,
        'PATH': '/usr/bin',
        'USER': 'tobias',
      },
    );
    final probeHome = probe.environment['CODEX_HOME']!;

    expect(probeHome, isNot(customCodexHome.path));
    expect(File(p.join(probeHome, 'auth.json')).readAsStringSync(), '{"source":"custom"}');

    await probe.dispose();

    expect(Directory(probeHome).existsSync(), isFalse);
    expect(customCodexHome.existsSync(), isTrue);
  });

  test('a system-home Codex probe retains the operator custom home without owning it', () async {
    final customCodexHome = Directory(p.join(tempDir.path, 'system-custom'))..createSync();

    final probe = await probeEnvironment(
      credentials: registry(),
      baseEnvironment: {
        'HOME': p.join(tempDir.path, 'system-operator'),
        'CODEX_HOME': customCodexHome.path,
        'PATH': '/usr/bin',
      },
    );

    expect(probe.environment['CODEX_HOME'], customCodexHome.path);
    await probe.dispose();
    expect(customCodexHome.existsSync(), isTrue);
  });

  test('a dedicated subscription home wins over isolated-home configuration', () async {
    storeCodexSubscription();

    final probe = await probeEnvironment(
      credentials: registry(providers: forcedCodexSubscription),
      providerOptions: const {'use_system_codex_home': false},
      baseEnvironment: {
        'HOME': p.join(tempDir.path, 'dedicated-operator'),
        'CODEX_HOME': p.join(tempDir.path, 'operator-custom'),
        'PATH': '/usr/bin',
      },
    );

    expect(probe.environment['CODEX_HOME'], store.codexHome);
    await probe.dispose();
    expect(Directory(store.codexHome).existsSync(), isTrue);
  });
}
