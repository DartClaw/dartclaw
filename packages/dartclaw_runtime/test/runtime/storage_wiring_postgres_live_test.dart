@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';

void main() {
  test('postgres runtime composition owns one prepared backend', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    await (await fixture.open(initialize: true)).close();
    final dataDir = fixture.root;
    final configFile = File('${dataDir.path}/dartclaw.yaml')..writeAsStringSync('# test\n');
    late PostgresBackend opened;
    var opens = 0;
    final config = DartclawConfig(
      agent: const AgentConfig(provider: 'claude'),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
      database: DatabaseConfig(url: fixture.dsn, poolSize: 3),
    );
    await seedCanonicalMemory(config.workspaceDir);
    final runtime = await DartclawRuntime.build(
      config,
      dataDir: dataDir.path,
      port: 0,
      harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
      taskBackendFactory: (_) async {
        opens++;
        return opened = await fixture.open();
      },
      stderrLine: (_) {},
      exitFn: (code) => throw StateError('unexpected exit($code)'),
      resolvedConfigPath: configFile.path,
      messageRedactor: MessageRedactor(),
      resolvedAssets: const ResolvedAssets.embedded(),
      providerAuthPreflight: FakeProviderAuthPreflight(),
    );
    addTearDown(runtime.shutdown);
    final task = await runtime.taskService.create(
      id: 'pg-task',
      title: 'Postgres',
      description: 'round trip',
      origin: const RunOrigin(surface: 'api'),
    );
    expect((await runtime.taskService.get(task.id))?.title, 'Postgres');
    expect(opens, 1);
    expect(File(config.dartclawDbPath).existsSync(), isFalse);
    expect(File(p.join(config.server.dataDir, 'search.db')).existsSync(), isFalse);

    await runtime.shutdown();
    await expectLater(() => opened.execute('SELECT 1'), throwsStateError);
    await opened.close();
  });

  test('PostgreSQL storage hands the scheduler a prompt-job run record on its backend; standalone has none', () async {
    await withPostgresBackend((backend, _) async {
      final dataDir = Directory.systemTemp.createTempSync('postgres_prompt_job_runs_');
      final wiring = StorageWiring(
        config: DartclawConfig(server: ServerConfig(dataDir: dataDir.path)),
        eventBus: EventBus(),
        personalMemoryEnabled: false,
        serving: true,
        taskBackendFactory: (_) async => backend,
        exitFn: (code) => throw StateError('unexpected exit($code)'),
      );
      try {
        await wiring.wire();
        final runs = wiring.promptJobRuns;
        expect(runs, isNotNull);
        await runs!.store(
          PromptJobRun(
            id: 'wired',
            jobId: 'daily-summary',
            startedAt: DateTime.utc(2026, 11, 26),
            status: PromptJobRunStatus.running,
          ),
        );
        expect((await PromptJobRunRepository(backend).getById('wired'))?.jobId, 'daily-summary');
      } finally {
        await wiring.dispose();
        dataDir.deleteSync(recursive: true);
      }
    });

    final standaloneDir = Directory.systemTemp.createTempSync('standalone_prompt_job_runs_');
    final standalone = StorageWiring(
      config: DartclawConfig(server: ServerConfig(dataDir: standaloneDir.path)),
      eventBus: EventBus(),
      personalMemoryEnabled: false,
      taskBackendFactory: (_) => fail('Standalone must ignore even an injected PostgreSQL backend'),
      exitFn: (code) => throw StateError('unexpected exit($code)'),
    );
    try {
      await standalone.wire();
      expect(standalone.promptJobRuns, isNull);
    } finally {
      await standalone.dispose();
      standaloneDir.deleteSync(recursive: true);
    }
  });

  test('prepared serving storage still checks the configured PostgreSQL search language', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final config = DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      database: DatabaseConfig(url: fixture.dsn, ftsLanguage: 'unavailable_fixture_language'),
    );
    final owner = await fixture.open(initialize: true);
    await seedCanonicalMemory(config.workspaceDir);
    final errors = <Object?>[];
    final subscription = Logger.root.onRecord.listen((record) => errors.add(record.error));
    addTearDown(subscription.cancel);
    final storage = StorageWiring(
      config: config,
      eventBus: EventBus(),
      serving: true,
      taskBackendFactory: (_) async => owner,
      exitFn: (code) => throw _RuntimeExit(code),
    );
    await expectLater(storage.wire(), throwsA(isA<_RuntimeExit>()));
    expect(errors.whereType<StorageConfigurationException>().single.key, 'database.fts_language');
  });

  test('runtime authentication refusal is secret-free and audited once', () async {
    final base = _configuredDsn();
    final nonce = DateTime.now().microsecondsSinceEpoch;
    final username = 'missing_runtime_$nonce';
    const password = 'RuntimeAuthFixturePasswordX9';
    final dsn = base.replace(userInfo: '$username:$password').toString();
    final dataDir = Directory.systemTemp.createTempSync('postgres_runtime_auth_refusal_');
    try {
      final capture = await _captureFailedBuild(dsn: dsn, dataDir: dataDir);
      final entries = _auditEntries(dataDir);

      expect(capture.error, isA<_RuntimeExit>().having((error) => error.code, 'code', 1));
      expect(entries, hasLength(1));
      expect(entries.single, containsPair('guard', 'DatabaseEgress'));
      expect(entries.single, containsPair('hook', 'connection'));
      expect(entries.single, containsPair('verdict', 'deny'));
      expect(entries.single, containsPair('decision', 'auth_failure'));
      expect(entries.single, containsPair('credentialRef', 'DARTCLAW_DATABASE_URL'));
      _expectCredentialAbsent(capture.observable(entries), [username, password, dsn]);
    } finally {
      if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
    }
  });

  test('runtime schema refusal closes the audited connection without leaking credentials', () async {
    final base = _configuredDsn();
    final nonce = '${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(1 << 20)}';
    final role = 'dc_schema_user_$nonce';
    final database = 'dc_schema_db_$nonce';
    const password = 'RuntimeSchemaFixturePasswordY8';
    final dsn = base.replace(userInfo: '$role:$password', path: '/$database').toString();
    final dataDir = Directory.systemTemp.createTempSync('postgres_runtime_schema_refusal_');
    final admin = await PostgresBackend.open(dsn: base.toString(), poolSize: 1);
    PostgresBackend? fixture;
    try {
      await admin.execute('CREATE ROLE "$role" LOGIN PASSWORD \'$password\' NOSUPERUSER');
      await admin.execute('CREATE DATABASE "$database" OWNER "$role"');
      fixture = await PostgresBackend.open(dsn: dsn, poolSize: 1);
      await fixture.execute('CREATE TABLE unrelated_table (id bigint PRIMARY KEY)');
      await fixture.close();
      fixture = null;

      final capture = await _captureFailedBuild(dsn: dsn, dataDir: dataDir);
      final entries = _auditEntries(dataDir);

      expect(capture.error, isA<_RuntimeExit>().having((error) => error.code, 'code', 1));
      expect(capture.formattedLogs, contains(contains('SchemaIncompatibleException')));
      expect(entries.map((entry) => entry['decision']), ['open', 'close']);
      for (final entry in entries) {
        expect(entry, containsPair('guard', 'DatabaseEgress'));
        expect(entry, containsPair('hook', 'connection'));
        expect(entry, containsPair('verdict', 'allow'));
        expect(entry, containsPair('credentialRef', 'DARTCLAW_DATABASE_URL'));
      }
      expect(entries.where((entry) => entry['decision'] == 'auth_failure'), isEmpty);
      _expectCredentialAbsent(capture.observable(entries), [role, password, dsn]);
    } finally {
      await fixture?.close();
      await admin.execute('DROP DATABASE IF EXISTS "$database" WITH (FORCE)');
      await admin.execute('DROP ROLE IF EXISTS "$role"');
      await admin.close();
      if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
    }
  });
}

Uri _configuredDsn() {
  final configured = Platform.environment['DARTCLAW_TEST_POSTGRES_URL'];
  if (configured == null || configured.isEmpty) {
    throw StateError('DARTCLAW_TEST_POSTGRES_URL is required');
  }
  final uri = Uri.parse(configured);
  return uri.replace(queryParameters: {...uri.queryParameters, 'sslmode': 'disable'});
}

Future<_FailedStartup> _captureFailedBuild({required String dsn, required Directory dataDir}) async {
  final stderrLines = <String>[];
  final stdoutLines = <String>[];
  final records = <LogRecord>[];
  final previousLevel = Logger.root.level;
  Logger.root.level = Level.ALL;
  final subscription = Logger.root.onRecord.listen(records.add);
  Object? error;
  StackTrace? stackTrace;
  DartclawRuntime? runtime;
  try {
    final configFile = File('${dataDir.path}/dartclaw.yaml')..writeAsStringSync('# live refusal fixture\n');
    final config = DartclawConfig(
      agent: const AgentConfig(provider: 'claude'),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
      database: DatabaseConfig(url: dsn, urlEnvVars: const ['DARTCLAW_DATABASE_URL'], poolSize: 1),
    );
    await runZoned(() async {
      runtime = await DartclawRuntime.build(
        config,
        dataDir: dataDir.path,
        port: 0,
        harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
        stderrLine: stderrLines.add,
        exitFn: (code) => throw _RuntimeExit(code),
        resolvedConfigPath: configFile.path,
        messageRedactor: MessageRedactor(),
        resolvedAssets: const ResolvedAssets.embedded(),
        headless: false,
      );
    }, zoneSpecification: ZoneSpecification(print: (_, _, _, line) => stdoutLines.add(line)));
    error = StateError('Expected runtime startup to fail');
  } catch (caught, caughtStackTrace) {
    error = caught;
    stackTrace = caughtStackTrace;
  } finally {
    await runtime?.shutdown();
    await subscription.cancel();
    Logger.root.level = previousLevel;
  }
  final formatter = HumanFormatter(redactor: LogRedactor(redactor: MessageRedactor()));
  return _FailedStartup(
    error: error,
    stackTrace: stackTrace,
    stderrLines: stderrLines,
    stdoutLines: stdoutLines,
    formattedLogs: records.map(formatter.format).toList(growable: false),
  );
}

List<Map<String, dynamic>> _auditEntries(Directory dataDir) {
  final files =
      dataDir
          .listSync()
          .whereType<File>()
          .where((file) => file.uri.pathSegments.last.startsWith('audit-') && file.path.endsWith('.ndjson'))
          .toList()
        ..sort((left, right) => left.path.compareTo(right.path));
  return files
      .expand((file) => file.readAsLinesSync())
      .where((line) => line.trim().isNotEmpty)
      .map((line) => jsonDecode(line) as Map<String, dynamic>)
      .toList(growable: false);
}

void _expectCredentialAbsent(String observable, List<String> forbidden) {
  for (final value in forbidden.where((value) => value.isNotEmpty)) {
    if (observable.contains(value)) {
      fail('A database credential value appeared on an observable startup surface.');
    }
  }
}

final class _FailedStartup {
  const new({
    required this.error,
    required this.stackTrace,
    required this.stderrLines,
    required this.stdoutLines,
    required this.formattedLogs,
  });

  final Object error;
  final StackTrace? stackTrace;
  final List<String> stderrLines;
  final List<String> stdoutLines;
  final List<String> formattedLogs;

  String observable(List<Map<String, dynamic>> entries) => [
    ...stdoutLines,
    ...stderrLines,
    ...formattedLogs,
    '$error',
    if (stackTrace != null) '$stackTrace',
    jsonEncode(entries),
  ].join('\n');
}

final class _RuntimeExit implements Exception {
  const new(this.code);

  final int code;
}
