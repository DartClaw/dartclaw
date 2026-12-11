import 'dart:io';

import 'package:dartclaw_runtime/src/runtime/security_wiring.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

// No test here classifies content, so the content guard stays off.
const _baseSecurityConfig = SecurityConfig(
  guards: GuardConfig(enabled: true, failOpen: false),
  contentGuardEnabled: false,
);
const _baseConfig = DartclawConfig(security: _baseSecurityConfig);

/// Builds a [SecurityWiring] registered with [configNotifier] so that
/// [ConfigNotifier.reload] routes through the security seam.
SecurityWiring _buildRegisteredWiring({
  required String dataDir,
  required EventBus eventBus,
  required ConfigNotifier configNotifier,
  MessageRedactor? messageRedactor,
  GuardAuditLogger? auditLogger,
}) {
  return SecurityWiring(
    config: _baseConfig,
    dataDir: dataDir,
    localRepositoryDir: dataDir,
    eventBus: eventBus,
    exitFn: (code) => throw Exception('exitFn called with $code'),
    configNotifier: configNotifier,
    messageRedactor: messageRedactor,
    auditLogger: auditLogger ?? GuardAuditLogger(dataDir: dataDir),
    providerProbeEnvironment: (_) => throw UnimplementedError('this test classifies no content'),
  );
}

void main() {
  late Directory tempDir;
  late String dataDir;
  late EventBus eventBus;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('sw_seam_integration_test_');
    dataDir = tempDir.path;
    eventBus = EventBus();
  });

  tearDown(() async {
    await eventBus.dispose();
    try {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    } catch (_) {
      // Guard audit logs may be written asynchronously; ignore teardown errors.
    }
  });

  // ---------------------------------------------------------------------------
  // TI03 — Valid reload updates active protections through the security seam
  // ---------------------------------------------------------------------------

  group('security reload seam — valid reload', () {
    test('uses the audit logger supplied by the composition root', () async {
      final logger = GuardAuditLogger(dataDir: dataDir);
      final wiring = _buildRegisteredWiring(
        dataDir: dataDir,
        eventBus: eventBus,
        configNotifier: ConfigNotifier(_baseConfig),
        auditLogger: logger,
      );
      await wiring.wire(agentDefs: []);

      expect(wiring.auditLogger, same(logger));
      await wiring.dispose();
    });

    test('logical-agent session-control policy uses the configured deny set', () async {
      final configNotifier = ConfigNotifier(_baseConfig);
      final wiring = _buildRegisteredWiring(dataDir: dataDir, eventBus: eventBus, configNotifier: configNotifier);
      await wiring.wire(
        agentDefs: const [
          AgentDefinition(id: 'search', description: 'Search', prompt: 'Search', deniedTools: {'sessions_spawn'}),
        ],
      );

      expect(wiring.toolPolicyCascade.isAllowed('search', 'sessions_spawn'), isFalse);
      expect(wiring.toolPolicyCascade.isAllowed('search', 'sessions_send'), isTrue);
      expect(wiring.toolPolicyCascade.isAllowed('search', 'web_search'), isTrue);
    });

    test('guard events preserve logical-agent and canonical tool identity', () async {
      final configNotifier = ConfigNotifier(_baseConfig);
      final wiring = _buildRegisteredWiring(dataDir: dataDir, eventBus: eventBus, configNotifier: configNotifier);
      await wiring.wire(
        agentDefs: const [
          AgentDefinition(id: 'search', description: 'Search', prompt: 'Search', allowedTools: {'web_search'}),
        ],
      );
      final events = <GuardBlockEvent>[];
      final subscription = eventBus.on<GuardBlockEvent>().listen(events.add);
      addTearDown(subscription.cancel);

      final verdict = await wiring.guardChain!.evaluateBeforeToolCall(
        'shell',
        const {'command': 'pwd'},
        sessionId: 'logical-agent-session',
        agentId: 'search',
        rawProviderToolName: 'Bash',
      );
      await pumpEventQueue();

      expect(verdict, isA<GuardBlock>());
      expect(events, hasLength(1));
      expect(events.single.agentId, 'search');
      expect(events.single.toolName, 'shell');
      expect(events.single.rawProviderToolName, 'Bash');
      expect(events.single.sessionId, 'logical-agent-session');
    });

    test('a blocked shell call carries its command to the event; other tools carry none', () async {
      final wiring = _buildRegisteredWiring(
        dataDir: dataDir,
        eventBus: eventBus,
        configNotifier: ConfigNotifier(_baseConfig),
      );
      await wiring.wire(
        agentDefs: const [
          AgentDefinition(id: 'search', description: 'Search', prompt: 'Search', allowedTools: {'web_search'}),
        ],
      );
      addTearDown(wiring.dispose);
      final events = <GuardBlockEvent>[];
      final subscription = eventBus.on<GuardBlockEvent>().listen(events.add);
      addTearDown(subscription.cancel);

      const command = "perl -e 'print 1'";
      final shellVerdict = await wiring.guardChain!.evaluateBeforeToolCall('shell', const {'command': command});
      // The agent's allowlist refuses the file write; the stray `command` key is not a shell command.
      final fileVerdict = await wiring.guardChain!.evaluateBeforeToolCall('file_write', const {
        'file_path': 'notes.md',
        'command': command,
      }, agentId: 'search');
      await pumpEventQueue();

      expect(shellVerdict, isA<GuardBlock>());
      expect(fileVerdict, isA<GuardBlock>());
      expect(events.map((event) => event.command), [command, null]);
    });

    test('ConfigNotifier.reload with changed security config triggers SecurityWiring via watchKeys', () async {
      final configNotifier = ConfigNotifier(_baseConfig);
      final wiring = _buildRegisteredWiring(dataDir: dataDir, eventBus: eventBus, configNotifier: configNotifier);
      await wiring.wire(agentDefs: []);

      final originalChain = wiring.guardChain!;
      final originalCount = originalChain.guards.length;

      // Add a new allowed network domain — changes the security section.
      const updatedSecurity = SecurityConfig(
        guards: GuardConfig(enabled: true, failOpen: false),
        guardsYaml: {
          'network': {
            'extra_allowed_domains': ['example.com'],
          },
        },
      );
      const updatedConfig = DartclawConfig(security: updatedSecurity);

      // Reload via ConfigNotifier — must route through SecurityWiring.reconfigure().
      final delta = configNotifier.reload(updatedConfig);

      expect(delta, isNotNull, reason: 'Security section changed, so delta should be non-null');
      expect(delta!.hasChanged('security.*'), isTrue);

      // Same chain instance — replaceGuards was called, not a new GuardChain.
      expect(wiring.guardChain, same(originalChain));
      // Guard count identical — same guard types, config updated.
      expect(wiring.guardChain!.guards.length, equals(originalCount));
    });

    test('ConfigNotifier.reload with changed security config activates new CommandGuard extra patterns', () async {
      final configNotifier = ConfigNotifier(_baseConfig);
      final wiring = _buildRegisteredWiring(dataDir: dataDir, eventBus: eventBus, configNotifier: configNotifier);
      await wiring.wire(agentDefs: []);

      // Baseline: custom pattern not blocked
      final originalChain = wiring.guardChain!;
      final beforeVerdict = await originalChain.evaluateBeforeToolCall('shell', {
        'command': 'deploy --secret-backdoor',
      }, sessionId: 'test-session');
      expect(beforeVerdict, isA<GuardPass>(), reason: 'Custom pattern should not block before reload');

      // Add an extra command pattern via security reload.
      const updatedSecurity = SecurityConfig(
        guards: GuardConfig(enabled: true, failOpen: false),
        guardsYaml: {
          'command': {
            'extra_blocked_patterns': [r'--secret-backdoor'],
          },
        },
      );
      const updatedConfig = DartclawConfig(security: updatedSecurity);
      configNotifier.reload(updatedConfig);

      // After reload: same chain instance, now blocks the new pattern.
      expect(wiring.guardChain, same(originalChain), reason: 'replaceGuards updates chain in-place');
      final afterVerdict = await wiring.guardChain!.evaluateBeforeToolCall('shell', {
        'command': 'deploy --secret-backdoor',
      }, sessionId: 'test-session');
      expect(afterVerdict, isA<GuardBlock>(), reason: 'New extra pattern should block after reload');
    });

    test('MessageRedactor adapter registers and recompiles on logging.* reload', () async {
      final redactor = MessageRedactor();
      final configNotifier = ConfigNotifier(_baseConfig);
      final wiring = _buildRegisteredWiring(
        dataDir: dataDir,
        eventBus: eventBus,
        configNotifier: configNotifier,
        messageRedactor: redactor,
      );
      await wiring.wire(agentDefs: []);

      const pattern = r'SECRETXYZ-\S+';
      const input = 'SECRETXYZ-abc123';

      // Before reload: not redacted.
      expect(redactor.redact(input), equals(input));

      // Update logging.redact_patterns via ConfigNotifier.
      const updatedLogging = LoggingConfig(redactPatterns: [pattern]);
      const updatedConfig = DartclawConfig(logging: updatedLogging);
      configNotifier.reload(updatedConfig);

      // After reload: redacted via _MessageRedactorAdapter.
      expect(redactor.redact(input), isNot(equals(input)));
      expect(redactor.redact(input), contains('***'));
    });
  });

  // ---------------------------------------------------------------------------
  // TI04 — Invalid reload preserves the live guard chain (fail-safe)
  // ---------------------------------------------------------------------------

  group('security reload seam — invalid reload preserves live chain', () {
    test('invalid regex in guards config via ConfigNotifier does not weaken active guard chain', () async {
      final configNotifier = ConfigNotifier(_baseConfig);
      final wiring = _buildRegisteredWiring(dataDir: dataDir, eventBus: eventBus, configNotifier: configNotifier);
      await wiring.wire(agentDefs: []);

      final originalChain = wiring.guardChain!;
      final originalCount = originalChain.guards.length;

      // Destructive command blocked before reload.
      final before = await originalChain.evaluateBeforeToolCall('shell', {
        'command': 'rm -rf /tmp/dartclaw-test',
      }, sessionId: 'test-session');
      expect(before, isA<GuardBlock>(), reason: 'Destructive command must be blocked before invalid reload');

      // Push an invalid security config through the notifier.
      const badSecurity = SecurityConfig(
        guards: GuardConfig(enabled: true, failOpen: false),
        guardsYaml: {
          'command': {
            'extra_blocked_patterns': ['[invalid regex here'],
          },
        },
      );
      const badConfig = DartclawConfig(security: badSecurity);
      configNotifier.reload(badConfig);

      // Chain instance unchanged — replaceGuards was NOT called.
      expect(wiring.guardChain, same(originalChain));
      expect(wiring.guardChain!.guards.length, equals(originalCount));

      // Same destructive command is still blocked — live protections preserved.
      final after = await wiring.guardChain!.evaluateBeforeToolCall('shell', {
        'command': 'rm -rf /tmp/dartclaw-test',
      }, sessionId: 'test-session');
      expect(after, isA<GuardBlock>(), reason: 'Destructive command must still be blocked after invalid reload');
    });

    test('reload with guards.enabled=false via ConfigNotifier does not clear live chain', () async {
      final configNotifier = ConfigNotifier(_baseConfig);
      final wiring = _buildRegisteredWiring(dataDir: dataDir, eventBus: eventBus, configNotifier: configNotifier);
      await wiring.wire(agentDefs: []);

      expect(wiring.guardChain, isNotNull);
      final originalChain = wiring.guardChain!;

      // Attempt to disable guards via ConfigNotifier — requires restart, must be ignored.
      const disabledConfig = DartclawConfig(security: SecurityConfig(guards: GuardConfig(enabled: false)));
      configNotifier.reload(disabledConfig);

      // Chain preserved — disabling guards mid-flight requires a server restart.
      expect(
        wiring.guardChain,
        same(originalChain),
        reason: 'Disabling guards requires restart, chain must be preserved',
      );

      // Active protections still block destructive commands.
      final verdict = await wiring.guardChain!.evaluateBeforeToolCall('shell', {
        'command': 'rm -rf /important/data',
      }, sessionId: 'test-session');
      expect(verdict, isA<GuardBlock>());
    });
  });
}
