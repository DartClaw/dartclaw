@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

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

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('a failed fire is recorded once and survives a restart', () async {
    await _withServe((backend, serve) async {
      final harness = serve.harness;
      final runtime = await serve.start();
      final failures = <ScheduledJobFailedEvent>[];
      final subscription = runtime.eventBus.on<ScheduledJobFailedEvent>().listen(failures.add);
      addTearDown(subscription.cancel);

      await _runOnDemand(runtime);
      for (final (attempt, input, output, cacheRead, cacheWrite) in [(1, 100, 10, 40, 4), (2, 300, 30, 60, 6)]) {
        await harness.turnInvoked;
        harness.completeSuccess(
          TurnResult(
            stopReason: 'error',
            error: 'provider overloaded on attempt $attempt',
            inputTokens: input,
            outputTokens: output,
            cacheReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
          ),
        );
      }
      final failed = await _eventuallyFinished(backend);
      await _eventually(() => failures.isNotEmpty);
      final cronSession = (await runtime.sessionService.listSessions(type: SessionType.cron)).single;
      await serve.stop();

      void expectFailedRecord(PromptJobRun run) {
        expect(run.jobId, 'daily-summary');
        expect(run.status, PromptJobRunStatus.failed);
        expect(run.startedAt.isBefore(run.endedAt!), isTrue);
        expect(run.sessionId, cronSession.id);
        expect(run.error, contains('provider overloaded on attempt 2'));
        expect(_tokens(run), (400, 40, 100, 10));
      }

      expectFailedRecord(failed);
      expect(failures, hasLength(1));
      expect(failures.single.error, failed.error);

      await serve.start();
      await serve.stop();
      expectFailedRecord((await PromptJobRunRepository(backend).list(const PromptJobRunFilter())).single);
    });
  });

  test('a completed fire carries its session and tokens, and usage.jsonl still gains its cron line', () async {
    await _withServe((backend, serve) async {
      final harness = serve.harness;
      final runtime = await serve.start();

      await _runOnDemand(runtime);
      await harness.turnInvoked;
      harness.completeSuccess(
        const TurnResult(
          finalText: 'Summary ready.',
          inputTokens: 1000,
          outputTokens: 200,
          cacheReadTokens: 500,
          cacheWriteTokens: 50,
        ),
      );
      final completed = await _eventuallyFinished(backend);
      final cronSession = (await runtime.sessionService.listSessions(type: SessionType.cron)).single;
      final usage = File(p.join(serve.dataDir.path, 'usage.jsonl'));
      await _eventually(() => usage.existsSync() && usage.readAsLinesSync().isNotEmpty);
      await serve.stop();

      expect(completed.status, PromptJobRunStatus.completed);
      expect(completed.sessionId, cronSession.id);
      expect(completed.error, isNull);
      expect(_tokens(completed), (1000, 200, 500, 50));
      final lines = [for (final line in usage.readAsLinesSync()) jsonDecode(line) as Map<String, dynamic>];
      expect(lines.where((line) => line['agent_name'] == 'cron:daily-summary'), hasLength(1));
    });
  });

  test('Dreaming writes a content-free empty fire and reports its interrupted predecessor', () async {
    await _withServe((backend, serve) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final records = PromptJobRunRepository(backend);
      final earlier = PromptJobRun(
        id: 'interrupted-dreaming',
        jobId: 'dreaming',
        startedAt: DateTime.utc(2026, 12, 14),
        status: PromptJobRunStatus.running,
      );
      await records.insert(earlier);
      final runtime = await serve.start(dreaming: true);
      final interrupted = (await records.getById(earlier.id))!;
      expect(interrupted.status, PromptJobRunStatus.failed);
      expect(interrupted.endedAt, isNull);
      expect(interrupted.details, isNull);

      final response = await runtime.server!.handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/scheduling/jobs/dreaming/run'),
          headers: const {'host': 'localhost'},
        ),
      );
      expect(response.statusCode, 202, reason: await response.readAsString());
      final latest = await _eventuallyFinished(backend, ignoring: {earlier.id});
      expect(latest.details?.outcome, PromptJobOutcome.empty);
      expect(latest.details?.calls, 0);
      expect(latest.details?.reviewed, 0);
      expect(latest.details?.deferred, 0);
      expect(latest.details?.costUsd, 0);
      expect(latest.sessionId, isNull);
      expect(latest.error, isNull);
      await serve.stop();
      final reopened = await serve.start(dreaming: true);
      final schedule = await reopened.server!.handler(Request('GET', Uri.parse('http://localhost/scheduling')));
      expect(await schedule.readAsString(), contains('No new exchanges'));
      final runs = await reopened.server!.handler(Request('GET', Uri.parse('http://localhost/runs?background=1')));
      expect(await runs.readAsString(), contains('Interrupted, resumes from saved progress'));
      expect((await records.getById(latest.id))?.details?.outcome, PromptJobOutcome.empty);
    });
  });

  test('a fire cut off by a server stop reads failed after the restart', () async {
    await _withServe((backend, serve) async {
      final harness = serve.harness;
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final records = PromptJobRunRepository(backend);
      final started = DateTime.utc(2026, 11, 25, 8);
      final completed = PromptJobRun(
        id: 'earlier-completed',
        jobId: 'daily-summary',
        startedAt: started,
        endedAt: started.add(const Duration(minutes: 1)),
        status: PromptJobRunStatus.completed,
        sessionId: 'session-a',
        inputTokens: 5,
      );
      final failed = PromptJobRun(
        id: 'earlier-failed',
        jobId: 'daily-summary',
        startedAt: started.add(const Duration(hours: 1)),
        endedAt: started.add(const Duration(hours: 1, minutes: 1)),
        status: PromptJobRunStatus.failed,
        error: 'Turn failed: provider overloaded',
      );
      for (final run in [
        completed,
        failed,
        PromptJobRun(
          id: 'cut-off',
          jobId: 'daily-summary',
          startedAt: started.add(const Duration(hours: 2)),
          status: PromptJobRunStatus.running,
        ),
      ]) {
        await records.insert(run);
      }

      final runtime = await serve.start();
      final cutOff = (await records.getById('cut-off'))!;
      expect(cutOff.status, PromptJobRunStatus.failed);
      expect(cutOff.endedAt, isNull);
      expect(cutOff.error, contains('server stopped before the fire finished'));
      expect(_fields((await records.getById('earlier-completed'))!), _fields(completed));
      expect(_fields((await records.getById('earlier-failed'))!), _fields(failed));

      await _runOnDemand(runtime);
      await harness.turnInvoked;
      harness.completeSuccess(const TurnResult(finalText: 'Summary ready.', inputTokens: 9));
      final next = await _eventuallyFinished(backend, ignoring: {'earlier-completed', 'earlier-failed', 'cut-off'});
      await serve.stop();
      expect(next.status, PromptJobRunStatus.completed);
      expect(next.inputTokens, 9);
    });
  });
}

/// Runs [body] on a fresh PostgreSQL namespace; [body]'s backend reads it, and each serve opens its own backend there,
/// because shutting `dartclaw serve` down closes the backend it was given.
Future<void> _withServe(Future<void> Function(PostgresBackend backend, _Serve serve) body) async {
  await withPostgresBackend((backend, namespace) async {
    final serve = _Serve(namespace, Directory.systemTemp.createTempSync('prompt_job_run_live_'));
    try {
      await body(backend, serve);
    } finally {
      await serve.stop();
      if (serve.dataDir.existsSync()) serve.dataDir.deleteSync(recursive: true);
    }
  });
}

/// One data directory and fake harness that `dartclaw serve` is started on, stopped and started again.
final class _Serve {
  new(this._namespace, this.dataDir);

  final String _namespace;
  final Directory dataDir;
  final harness = FakeAgentHarness(supportsCachedTokens: true);
  DartclawRuntime? _current;

  Future<DartclawRuntime> start({bool dreaming = false}) async {
    final uri = Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);
    final dsn = uri.replace(queryParameters: {...uri.queryParameters, 'sslmode': 'disable'}).toString();
    final backend = await PostgresBackend.open(dsn: dsn, poolSize: 3, namespace: _namespace);
    return _current = await _build(backend, dataDir, harness, dreaming: dreaming);
  }

  Future<void> stop() async {
    final runtime = _current;
    _current = null;
    await runtime?.shutdown();
  }
}

Future<DartclawRuntime> _build(
  PostgresBackend backend,
  Directory dataDir,
  FakeAgentHarness harness, {
  required bool dreaming,
}) async {
  final config = DartclawConfig(
    agent: const AgentConfig(provider: 'claude'),
    credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
    providers: ProvidersConfig(
      entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
    ),
    memory: MemoryConfig(dreamingEnabled: dreaming),
    gateway: const GatewayConfig(authMode: 'none'),
    database: const DatabaseConfig(url: _injectedDsn, urlEnvVars: ['DARTCLAW_TEST_POSTGRES_URL'], poolSize: 3),
    server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
    scheduling: const SchedulingConfig(
      heartbeatEnabled: false,
      jobs: [
        {
          'id': 'daily-summary',
          'prompt': 'Summarize the day.',
          'schedule': {'type': 'interval', 'minutes': 60},
          'delivery': 'none',
          'retry': {'attempts': 1, 'delay_seconds': 0},
        },
      ],
    ),
  );
  await seedCanonicalMemory(config.workspaceDir);
  final configFile = File(p.join(dataDir.path, 'dartclaw.yaml'));
  if (!configFile.existsSync()) configFile.writeAsStringSync('# prompt-job run probe\n');
  return DartclawRuntime.build(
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
    postgresInterlockFactory: () => PostgresInterlock(key: 1000000 + Random.secure().nextInt(1000000000)),
    runWorkflowSkillsBootstrap: false,
    providerAuthPreflight: FakeProviderAuthPreflight(),
  );
}

Future<void> _runOnDemand(DartclawRuntime runtime) async {
  final response = await runtime.server!.handler(
    Request(
      'POST',
      Uri.parse('http://localhost/api/scheduling/jobs/daily-summary/run'),
      headers: const {'host': 'localhost'},
    ),
  );
  expect(response.statusCode, 202, reason: await response.readAsString());
}

/// The one record, other than [ignoring], once its fire has ended.
Future<PromptJobRun> _eventuallyFinished(PostgresBackend backend, {Set<String> ignoring = const {}}) async {
  final records = PromptJobRunRepository(backend);
  for (var attempt = 0; attempt < 500; attempt++) {
    final runs = (await records.list(const PromptJobRunFilter())).where((run) => !ignoring.contains(run.id)).toList();
    expect(runs.length, lessThanOrEqualTo(1), reason: 'one fire leaves one record');
    if (runs.isNotEmpty && runs.single.status != PromptJobRunStatus.running) return runs.single;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('The fire did not finish its run record before the live-test deadline.');
}

Future<void> _eventually(bool Function() condition) async {
  for (var attempt = 0; attempt < 500; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Condition not met before the live-test deadline.');
}

(int, int, int, int) _tokens(PromptJobRun run) =>
    (run.inputTokens, run.outputTokens, run.cacheReadTokens, run.cacheWriteTokens);

Object _fields(PromptJobRun run) =>
    (run.id, run.jobId, run.startedAt, run.endedAt, run.status, run.sessionId, run.error, _tokens(run));
