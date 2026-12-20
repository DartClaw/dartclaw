@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';

const _injectedDsn = 'postgresql://runtime:PostgresProbeSecretX9@injected.invalid/dartclaw';
const _webhookSecret = 'signed-webhook-probe-secret';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('PostgreSQL serve interrupts killed work and handles a turn and webhook without local databases', () async {
    await withPostgresBackend((backend, namespace) async {
      final dataDir = Directory.systemTemp.createTempSync('postgres_serve_probe_');
      DartclawRuntime? runtime;
      try {
        final harness = FakeAgentHarness();
        final config = _config(dataDir);
        await seedCanonicalMemory(config.workspaceDir);
        final configFile = File(p.join(dataDir.path, 'dartclaw.yaml'))..writeAsStringSync('# PostgreSQL probe\n');
        final key = 1000000 + Random.secure().nextInt(1000000000);

        await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
        final timeline = TaskEventService(backend);
        await _killAfterCheckout(namespace);
        expect((await DatabaseTaskRepository(backend).getById('orphan'))?.status, TaskStatus.running);

        runtime = await DartclawRuntime.build(
          config,
          dataDir: dataDir.path,
          port: 0,
          harnessFactory: HarnessFactory()..register('claude', (_) => harness),
          taskBackendFactory: (_) async => backend,
          stderrLine: (_) {},
          exitFn: (code) => throw StateError('Unexpected serve exit($code)'),
          resolvedConfigPath: configFile.path,
          messageRedactor: MessageRedactor(),
          resolvedAssets: const ResolvedAssets.embedded(),
          postgresInterlockFactory: () => PostgresInterlock(key: key),
          runWorkflowSkillsBootstrap: false,
          providerAuthPreflight: FakeProviderAuthPreflight(),
        );
        final recovered = (await runtime.taskService.get('orphan'))!;
        expect(recovered.status, TaskStatus.interrupted);
        expect(recovered.version, 3);
        expect(recovered.completedAt, isNull);
        expect(recovered.agentExecution?.startedAt, isNotNull);
        expect(recovered.agentExecution?.completedAt, isNull);
        final history = await timeline.listForTask('orphan');
        expect(history.last.details['trigger'], 'restart');
        expect(history.map((event) => event.details['newStatus']), ['queued', 'running', 'interrupted']);
        final server = runtime.server!;

        final createResponse = await server.handler(
          Request('POST', Uri.parse('http://localhost/api/sessions'), headers: const {'host': 'localhost'}),
        );
        expect(createResponse.statusCode, 201);
        final session = jsonDecode(await createResponse.readAsString()) as Map<String, dynamic>;
        final sessionId = session['id'] as String;

        final sendResponse = await server.handler(
          Request(
            'POST',
            Uri.parse('http://localhost/api/sessions/$sessionId/send'),
            headers: const {'host': 'localhost', 'content-type': 'application/json'},
            body: jsonEncode({'message': 'Prove the PostgreSQL runtime turn.'}),
          ),
        );
        expect(sendResponse.statusCode, 200, reason: await sendResponse.readAsString());
        await harness.turnInvoked;
        harness.emit(DeltaEvent('PostgreSQL turn complete.'));
        harness.completeSuccess();
        final messages = await _eventuallyMessages(server, sessionId, expectedCount: 2);
        expect((messages.last as Map<String, dynamic>)['content'], 'PostgreSQL turn complete.');

        const webhookBody = '{"zen":"postgres serve probe"}';
        final digest = Hmac(sha256, utf8.encode(_webhookSecret)).convert(utf8.encode(webhookBody));
        final webhookResponse = await server.handler(
          Request(
            'POST',
            Uri.parse('http://localhost/webhook/github'),
            headers: {
              'host': 'localhost',
              'content-type': 'application/json',
              'x-github-event': 'ping',
              'x-github-delivery': 'postgres-serve-probe-delivery',
              'x-hub-signature-256': 'sha256=$digest',
            },
            body: webhookBody,
          ),
        );
        expect(webhookResponse.statusCode, 200);
        expect(jsonDecode(await webhookResponse.readAsString()), containsPair('ignored', true));

        await runtime.shutdown();
        runtime = null;
        expect(_databaseArtifacts(dataDir), isEmpty);
      } finally {
        await runtime?.shutdown();
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
      }
    });
  });
}

Future<void> _killAfterCheckout(String namespace) async {
  final library = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
  final fixture = library!.resolve('../test/integration/_fixtures/task_checkout_probe.dart');
  final child = await Process.start(Platform.resolvedExecutable, [fixture.toFilePath(), namespace]);
  final errors = child.stderr.transform(utf8.decoder).join();
  try {
    final lines = child.stdout.transform(utf8.decoder).transform(const LineSplitter());
    expect(await lines.first.timeout(const Duration(seconds: 20)), 'checked out');
  } finally {
    final killed = child.kill(ProcessSignal.sigkill);
    final exitCode = await child.exitCode;
    final diagnostics = await errors;
    if (diagnostics.isNotEmpty) printOnFailure(diagnostics);
    expect(killed, isTrue);
    expect(exitCode, isNot(0));
  }
}

DartclawConfig _config(Directory dataDir) => DartclawConfig(
  agent: const AgentConfig(provider: 'claude'),
  credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
  providers: ProvidersConfig(entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)}),
  gateway: const GatewayConfig(authMode: 'none'),
  extensions: const {'github': GitHubWebhookConfig(enabled: true, webhookSecret: _webhookSecret)},
  database: const DatabaseConfig(url: _injectedDsn, urlEnvVars: ['DARTCLAW_TEST_POSTGRES_URL'], poolSize: 3),
  server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
);

Future<List<dynamic>> _eventuallyMessages(DartclawServer server, String sessionId, {required int expectedCount}) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    final response = await server.handler(
      Request('GET', Uri.parse('http://localhost/api/sessions/$sessionId/messages')),
    );
    final messages = jsonDecode(await response.readAsString()) as List<dynamic>;
    if (messages.length >= expectedCount) return messages;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('The completed turn did not persist before the live-test deadline.');
}

List<String> _databaseArtifacts(Directory dataDir) => dataDir
    .listSync(recursive: true, followLinks: false)
    .whereType<File>()
    .where((file) => file.uri.pathSegments.last.contains('.db'))
    .map((file) => file.path)
    .toList(growable: false);
