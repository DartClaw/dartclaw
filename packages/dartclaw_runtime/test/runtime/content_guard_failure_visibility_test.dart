/// One failed classification through the composed runtime: the content guard
/// wired by `SecurityWiring`, the health row `HarnessWiring` hands
/// `HealthService`, and an `AlertRouter` on the runtime's own event bus.
///
/// The classifier is a stand-in `#!/bin/sh` script spawned for real; it
/// answers the version and auth probes and fails every classification.
@TestOn('posix')
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness, openPreparedTaskBackend;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../alerts/alert_test_support.dart';
import '../test_utils.dart';

final class _Exit implements Exception {
  final int code;
  const new(this.code);
}

const _cliOutput = 'OAuth session expired';
const _target = AlertTarget(channel: 'whatsapp', recipient: '+1000');

void main() {
  late Directory tempDir;
  late String dataDir;
  late String binDir;
  late String homeDir;

  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_content_guard_visibility_');
    dataDir = (Directory(p.join(tempDir.path, 'data'))..createSync()).path;
    binDir = (Directory(p.join(tempDir.path, 'bin'))..createSync()).path;
    homeDir = (Directory(p.join(tempDir.path, 'home'))..createSync()).path;
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Map<String, String> environment() => {'PATH': '$binDir:/usr/bin:/bin', 'HOME': homeDir, 'USER': 'operator'};

  /// A Claude stand-in whose classifications exit 1 after writing [_cliOutput] to stdout.
  ///
  /// Named by absolute path: `Process.start` resolves a bare name on the test
  /// process's own PATH, which holds the developer's real CLI.
  String failingClaude() {
    final script = File(p.join(binDir, 'claude'))
      ..writeAsStringSync('''
#!/bin/sh
for a in "\$@"; do
  if [ "\$a" = "--print" ]; then
    echo '$_cliOutput'
    exit 1
  fi
done
echo '2.1.339 (Claude Code)'
''');
    Process.runSync('chmod', ['+x', script.path]);
    return script.path;
  }

  DartclawConfig config({bool contentGuard = true}) => DartclawConfig(
    gateway: const GatewayConfig(authMode: 'none'),
    server: ServerConfig(dataDir: dataDir, claudeExecutable: failingClaude()),
    security: SecurityConfig(contentGuardEnabled: contentGuard),
  );

  Future<DartclawRuntime> build(DartclawConfig config) async {
    SubscriptionCredentialStore.open(
      credentialsDir: config.credentialsDir,
      environment: environment(),
    ).storeClaudeSetupToken('sk-ant-oat01-agent');
    final runtime = await DartclawRuntime.build(
      config,
      dataDir: dataDir,
      port: 0,
      harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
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

  /// An [AlertRouter] with one target on [runtime]'s bus, delivering into the returned adapter.
  FakeAlertDeliveryAdapter alertsOn(DartclawRuntime runtime, {required bool enabled}) {
    final adapter = FakeAlertDeliveryAdapter();
    final router = AlertRouter(
      bus: runtime.eventBus,
      adapter: adapter,
      config: AlertsConfig(enabled: enabled, targets: const [_target]),
    );
    addTearDown(router.cancel);
    return adapter;
  }

  Future<String> get(DartclawRuntime runtime, String path) async {
    final response = await runtime.server!.handler(Request('GET', Uri.parse('http://localhost$path')));
    expect(response.statusCode, 200, reason: path);
    return response.readAsString();
  }

  test('one failed classification blocks, alerts once and fills the /health row and the Health page card', () async {
    final runtime = await build(config());
    final adapter = alertsOn(runtime, enabled: true);

    final verdict = await runtime.contentScan!.evaluate('fetched page');
    await pumpEventQueue();

    expect(verdict.blocked, isTrue);
    expect(verdict.failureReason, 'exit_nonzero');

    expect(adapter.delivered, hasLength(1));
    final alert = adapter.delivered.single.$2.text;
    expect(alert, "[CRITICAL] Content Classifier Failure: Provider 'claude': exit_nonzero, content blocked");

    final healthBody = await get(runtime, '/health');
    final health = jsonDecode(healthBody) as Map<String, dynamic>;
    expect(health['status'], 'healthy');
    final row = health['content_guard'] as Map<String, dynamic>;
    expect(row.keys, unorderedEquals(['provider', 'last_failure_at', 'consecutive_failures', 'last_failure_reason']));
    expect(row['provider'], 'claude');
    expect(row['consecutive_failures'], 1);
    expect(row['last_failure_reason'], 'exit_nonzero');
    final failedAt = DateTime.parse(row['last_failure_at'] as String);
    expect(failedAt.isUtc, isTrue);
    expect(DateTime.now().difference(failedAt).inMinutes, lessThan(1));

    expect(alert, isNot(contains(_cliOutput)));
    expect(healthBody, isNot(contains(_cliOutput)));

    final page = await get(runtime, '/health-dashboard');
    expect(page, contains('<span class="card-title">Content Guard</span>'));
    expect(page, contains('class="status-badge status-badge-error">failing<'));
    expect(page, isNot(contains(_cliOutput)));
  });

  test('with alerts disabled a failure delivers nothing and still counts on the row', () async {
    final runtime = await build(config());
    final adapter = alertsOn(runtime, enabled: false);

    await runtime.contentScan!.evaluate('fetched page');
    await pumpEventQueue();

    expect(adapter.delivered, isEmpty);
    final row = (jsonDecode(await get(runtime, '/health')) as Map<String, dynamic>)['content_guard'] as Map;
    expect(row['consecutive_failures'], 1);
    expect(row['last_failure_reason'], 'exit_nonzero');
  });

  test('a disabled guard has no /health row and no Health page card', () async {
    final runtime = await build(config(contentGuard: false));

    final health = jsonDecode(await get(runtime, '/health')) as Map<String, dynamic>;
    expect(health.containsKey('content_guard'), isFalse);
    expect(await get(runtime, '/health-dashboard'), isNot(contains('Content Guard')));
  });
}
