import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/health/content_guard_monitor.dart';
import 'package:dartclaw_runtime/src/health/health_service.dart';
import 'package:dartclaw_runtime/src/runtime/security_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class _Exit implements Exception {
  final int code;
  const new(this.code);
}

void main() {
  late Directory tempDir;
  late String binDir;
  late EventBus eventBus;
  late List<LogRecord> severe;
  late void Function() stopLogging;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('sw_content_scan_test_');
    binDir = (Directory(p.join(tempDir.path, 'bin'))..createSync()).path;
    eventBus = EventBus();
    severe = [];
    final subscription = Logger.root.onRecord
        .where((record) => record.level >= Level.SEVERE && record.loggerName == 'SecurityWiring')
        .listen(severe.add);
    stopLogging = subscription.cancel;
  });

  tearDown(() async {
    stopLogging();
    await eventBus.dispose();
    try {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    } catch (_) {
      // Guard audit logs may be written asynchronously; ignore teardown errors.
    }
  });

  /// Puts an executable named [name] on the wiring environment's only PATH entry.
  void onPath(String name) {
    final file = File(p.join(binDir, name))..writeAsStringSync('#!/bin/sh\necho safe\n');
    if (!Platform.isWindows) Process.runSync('chmod', ['+x', file.path]);
  }

  DartclawConfig configWith({
    bool enabled = true,
    bool failOpen = false,
    int maxBytes = 50 * 1024,
    String agentProvider = 'claude',
    String? provider,
    String? model,
    Map<String, ProviderEntry> providers = const {},
  }) => DartclawConfig(
    agent: AgentConfig(provider: agentProvider),
    providers: ProvidersConfig(entries: providers),
    security: SecurityConfig(
      guards: const GuardConfig(enabled: true, failOpen: false),
      contentGuardEnabled: enabled,
      contentGuardProvider: provider,
      contentGuardModel: model,
      contentGuardFailOpen: failOpen,
      contentGuardMaxBytes: maxBytes,
    ),
  );

  Future<SecurityWiring> wire(DartclawConfig config, {Map<String, ProviderEntry> declared = const {}}) async {
    final wiring = SecurityWiring(
      config: config,
      dataDir: tempDir.path,
      localRepositoryDir: tempDir.path,
      eventBus: eventBus,
      exitFn: (code) => throw _Exit(code),
      environment: {'PATH': binDir},
      declaredProviderEntries: declared,
      auditLogger: GuardAuditLogger(dataDir: tempDir.path),
      providerProbeEnvironment: (_) => throw UnimplementedError('this test classifies no content'),
    );
    await wiring.wire(agentDefs: const []);
    return wiring;
  }

  /// The exit code [config] stops startup with, and the one severe line it logged.
  Future<(int, String)> refusal(DartclawConfig config, {Map<String, ProviderEntry> declared = const {}}) async {
    try {
      await wire(config, declared: declared);
    } on _Exit catch (exit) {
      expect(severe, hasLength(1), reason: 'one actionable error line');
      return (exit.code, severe.single.message);
    }
    fail('startup was not refused');
  }

  group('SecurityWiring.contentScan', () {
    // One instance is the whole point: if ContentGuard held its own scan, the
    // fail policy would be decided in more than one place again.
    test('is built from guards.content.* and is the instance handed to ContentGuard', () async {
      onPath('claude');
      final wiring = await wire(configWith(failOpen: true, maxBytes: 4096));

      final scan = wiring.contentScan;
      expect(scan, isNotNull);
      expect(scan!.failOpen, isTrue);
      expect(scan.maxContentBytes, 4096);
      expect(wiring.contentGuard!.scan, same(scan));
      expect(wiring.contentGuardProviderId, 'claude');
      expect(wiring.contentGuardModel, 'haiku');
      expect(scan.onOutcome, isNotNull);
      expect(wiring.contentGuardMonitor!.status, {'provider': 'claude', 'consecutive_failures': 0});
    });

    test('is null when content classification is disabled', () async {
      final wiring = await wire(configWith(enabled: false));
      expect(wiring.contentScan, isNull);
      expect(wiring.contentGuard, isNull);
      expect(wiring.contentGuardMonitor, isNull);
      expect(wiring.contentGuardProviderId, isNull);
      expect(wiring.contentGuardModel, isNull);
    });
  });

  group('the content_guard health row', () {
    Future<Map<String, dynamic>> healthWith(ContentGuardMonitor? monitor) {
      final health = HealthService(worker: FakeAgentHarness(), sessionsDir: p.join(tempDir.path, 'sessions'))
        ..contentGuardMonitor = monitor;
      return health.getStatus();
    }

    test('is absent from /health while the guard is disabled', () async {
      final wiring = await wire(configWith(enabled: false));

      final status = await healthWith(wiring.contentGuardMonitor);

      expect(status.containsKey('content_guard'), isFalse);
      expect(status['status'], 'healthy');
    });

    test("is the wired monitor's row while the guard is enabled", () async {
      onPath('claude');
      final wiring = await wire(configWith());

      final status = await healthWith(wiring.contentGuardMonitor);

      expect(status['content_guard'], {'provider': 'claude', 'consecutive_failures': 0});
    });
  });

  group('refuses a content-guard provider that cannot classify', () {
    test('an executable that resolves on no PATH entry names the provider and the executable', () async {
      final (code, message) = await refusal(
        configWith(providers: {'claude': ProviderEntry(executable: 'claude-missing')}),
      );

      expect(code, 1);
      expect(message, contains('"claude"'));
      expect(message, contains('"claude-missing"'));
    });

    test('a Codex provider with no model names guards.content.model', () async {
      onPath('codex');
      final (code, message) = await refusal(
        configWith(
          agentProvider: 'codex',
          providers: {'codex': ProviderEntry(executable: 'codex')},
        ),
      );

      expect(code, 1);
      expect(message, contains('guards.content.model'));
    });

    test('an explicit provider id with no entry names guards.content.provider and the value', () async {
      onPath('claude');
      final (code, message) = await refusal(configWith(provider: 'claud'));

      expect(code, 1);
      expect(message, contains('guards.content.provider'));
      expect(message, contains('"claud"'));
    });

    test('a provider of another family names guards.content.provider and the family', () async {
      onPath('gemini');
      final (code, message) = await refusal(
        configWith(
          provider: 'gemini',
          providers: {'gemini': ProviderEntry(executable: 'gemini')},
        ),
      );

      expect(code, 1);
      expect(message, contains('guards.content.provider'));
      expect(message, contains('"gemini"'));
    });

    test('a disabled guard runs none of the checks', () async {
      final wiring = await wire(
        configWith(enabled: false, agentProvider: 'claude-code-acp', provider: 'claud'),
        declared: {'claude-code-acp': ProviderEntry(executable: 'claude-code-acp')},
      );

      expect(wiring.contentScan, isNull);
      expect(severe, isEmpty);
    });

    test('the agent.provider id needs no providers entry', () async {
      onPath('claude');
      final wiring = await wire(configWith(provider: 'claude'));

      expect(wiring.contentGuardProviderId, 'claude');
      expect(severe, isEmpty);
    });
  });
}
