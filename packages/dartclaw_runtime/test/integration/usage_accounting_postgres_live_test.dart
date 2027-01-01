@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_runtime/src/turn_runner.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/execution_coordinator.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/governance/budget_enforcer.dart';
import 'package:dartclaw_runtime/src/governance/budget_engine.dart';
import 'package:dartclaw_runtime/src/governance/budget_exhausted_exception.dart';
import 'package:dartclaw_runtime/src/observability/usage_tracker.dart';
import 'package:dartclaw_runtime/src/task/task_budget_policy.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/turn_governance_enforcer.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnRunner;
import 'package:dartclaw_workflow/src/workflow/workflow_budget_monitor.dart';
import 'package:test/test.dart';

final before = DateTime.utc(2026, 1, 1, 22, 59, 59);
final after = before.add(const Duration(seconds: 1));

UsageTracker meter(TestPostgresInstallation fixture, PostgresBackend writer) =>
    UsageTracker(dataDir: fixture.root.path, kv: KvService.postgres(writer), timezone: 'UTC+1', dailyTokens: 1000);

Future<void> admit(
  UsageTracker tracker,
  String id, {
  String? session = 'original',
  DateTime? at,
  bool evidence = false,
}) async {
  await tracker.admit(
    id,
    timestamp: at ?? before,
    sessionId: session,
    agentName: evidence ? 'evidence' : 'main',
    provider: 'test',
    evidence: evidence,
  );
}

Future<void> settle(
  UsageTracker tracker,
  String id, {
  int tokens = 100,
  bool complete = true,
  bool estimated = false,
}) => tracker.record(
  UsageEvent(
    timestamp: after,
    sessionId: 'temporary-secret',
    agentName: 'late',
    inputTokens: tokens,
    outputTokens: 0,
    tokenUsageComplete: complete,
    durationMs: 40,
  ),
  attemptId: id,
  estimated: estimated,
  result: TurnResult(
    inputTokens: tokens,
    cacheReadTokens: 45,
    tokenUsageComplete: complete,
    costUsd: 0.5,
    finalText: 'private-reply',
  ),
);

Future<Map<String, dynamic>> committed(PostgresBackend observer, String key) async =>
    jsonDecode((await observer.query('SELECT value FROM server_kv WHERE key=?', [key])).single['value']! as String)
        as Map<String, dynamic>;

void main() {
  test('counts each attempt once across midnight and replacement', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final tracker = meter(fixture, db);
    await admit(tracker, 'turn');
    await admit(tracker, 'evidence', evidence: true);
    await admit(tracker, 'next', at: after, session: 'rotated');
    await Future.wait([
      for (final id in ['evidence', 'turn', 'next', 'turn']) settle(tracker, id),
    ]);
    final observer = await fixture.observe();
    final first = await committed(observer, tracker.dailyKeyFor(before));
    expect(first['total_input_tokens'], 200);
    expect(first['by_agent'], {
      'main': {'input': 100, 'output': 0, 'turns': 1},
      'evidence': {'input': 100, 'output': 0, 'turns': 1},
    });
    expect((await committed(observer, tracker.dailyKeyFor(after)))['total_input_tokens'], 100);
    final prior = await committed(observer, 'session_cost:original');
    expect(prior['total_tokens'], 200);
    expect(prior['cache_read_tokens'], 90);
    expect(prior['estimated_cost_usd'], 1);
    expect((await committed(observer, 'session_cost:rotated'))['total_tokens'], 100);
    expect((await observer.query('SELECT reading FROM usage_events')), hasLength(3));
    await observer.close();
    await db.close();
    final copy = await fixture.database('copy', source: fixture.dsn);
    final replacement = await fixture.root.createTemp('usage-');
    await secureWriteFile(
      PostgresInstallation(replacement).marker,
      await PostgresInstallation(fixture.root).marker.readAsString(),
    );
    final restored = await fixture.open(dsn: copy, dataDir: replacement);
    final fresh = UsageTracker(dataDir: replacement.path, kv: KvService.postgres(restored));
    await restored.execute(
      "CREATE FUNCTION reject_update() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RAISE EXCEPTION ''unexpected write''; END'",
    );
    await restored.execute(
      'CREATE TRIGGER saved BEFORE UPDATE OR DELETE ON server_kv FOR EACH ROW EXECUTE FUNCTION reject_update()',
    );
    for (final id in ['turn', 'evidence', 'next']) {
      await settle(fresh, id);
    }
    expect(await fresh.dailySummaryForDate(tracker.dailyKeyFor(before)), first);
    await restored.execute('DROP TRIGGER saved ON server_kv');
    await admit(fresh, 'temporary', session: null);
    await settle(fresh, 'temporary');
    final rows = await restored.query('SELECT * FROM usage_events');
    expect(rows, hasLength(4));
    expect(rows.singleWhere((row) => row['id'] == 'temporary')['session_id'], isNull);
    expect((await fresh.dailySummaryForDate(fresh.dailyKeyFor(before)))?['total_input_tokens'], 300);
    expect(
      jsonEncode([...rows, ...await restored.query('SELECT * FROM server_kv')]),
      isNot(anyOf(contains('temporary-secret'), contains('private-reply'))),
    );
    await _dispatch(fresh, replacement, restored);
  });

  test('reconciles usage after ownership loss', () async {
    for (final cut in PostgresCut.values.take(2)) {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final observer = await fixture.observe();
      final proxy = await PostgresWireCut.listen(cut);
      addTearDown(proxy.close);
      final backend = await const InstallationOpener()(
        DartclawConfig(
          server: ServerConfig(dataDir: fixture.root.path),
          database: DatabaseConfig(url: Uri.parse(fixture.dsn).replace(port: proxy.port).toString()),
        ),
        initialize: true,
      );
      final tracker = meter(fixture, backend);
      final day = tracker.dailyKeyFor(before);
      await admit(tracker, 'lost');
      var dispatches = 0;
      Future<void> provider() async {
        dispatches++;
        await settle(tracker, 'lost', tokens: 800);
      }

      proxy.armAfter = 'UPDATE usage_events SET reading';
      final effect = expectLater(provider(), throwsA(isA<StorageException>()));
      await proxy.intercepted.future.timeout(const Duration(seconds: 5));
      final missing = cut == PostgresCut.commitRequest;
      final reading = (await observer.query('SELECT reading FROM usage_events')).single['reading'];
      expect(reading == null, missing);
      final summary = await committed(observer, day);
      expect(summary['missing_attempts'], missing ? 1 : 0);
      expect(summary['token_usage_complete'], !missing);
      expect(summary['total_input_tokens'], missing ? 0 : 800);
      expect(summary['warning_attempt_id'], missing ? isNull : 'lost');
      expect((await committed(observer, 'session_cost:original'))['total_tokens'], missing ? isNull : 800);
      proxy.disconnect();
      await effect;
      await backend.close();
      final fresh = meter(fixture, await fixture.open());
      await expectLater(settle(tracker, 'lost'), throwsA(anything));
      await settle(fresh, 'lost', tokens: 800);
      await settle(fresh, 'lost', tokens: 800);
      expect(dispatches, 1);
      expect((await fresh.dailySummaryForDate(day))?['total_input_tokens'], 800);
      for (final id in ['partial', 'estimate', 'zero', 'unknown']) {
        await admit(fresh, id);
      }
      await settle(fresh, 'partial', complete: false, tokens: 3);
      await settle(fresh, 'estimate', estimated: true, tokens: 4);
      await settle(fresh, 'zero', tokens: 0);
      final result = await fresh.dailySummaryForDate(day);
      expect(result?['total_input_tokens'], 807);
      expect(result?['token_usage_complete'], isFalse);
      expect(result?['missing_attempts'], 1);
      expect(result?['estimated_attempts'], 1);
      expect(result?['partial_attempts'], 1);
      expect(
        (await BudgetEnforcer(usageTracker: fresh, config: const BudgetConfig(dailyTokens: 1000)).status(now: before))
            .tokenUsageComplete,
        isFalse,
      );
      expect(await fresh.reading('unknown'), isNull);
      expect((await fresh.reading('zero'))?['input_tokens'], 0);
      expect((await fresh.reading('estimate'))?['estimated'], true);
    }
  });

  test('checks committed usage before admission', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final tracker = meter(fixture, db);
    BudgetEnforcer budget(UsageTracker tracker, [BudgetAction action = BudgetAction.block]) => BudgetEnforcer(
      usageTracker: tracker,
      config: BudgetConfig(dailyTokens: 1000, action: action, timezone: 'UTC+1'),
    );
    final now = DateTime.now();
    final observer = await fixture.observe();
    final warnings = <int>[];
    TurnGovernanceEnforcer guard(UsageTracker tracker, [BudgetAction action = BudgetAction.block]) =>
        TurnGovernanceEnforcer(
          budgetEnforcer: budget(tracker, action),
          globalRateLimiter: null,
          loopDetector: null,
          loopAction: null,
          sseBroadcast: null,
          eventBus: null,
          budgetWarningNotifier: (session, result, {required blocking, provenance, taskId}) async {
            expect((await committed(observer, tracker.dailyKeyFor(now)))['budget_warning_posted_at'], isA<String>());
            warnings.add(result.tokensUsed);
          },
        );
    await admit(tracker, 'threshold', at: now);
    await settle(tracker, 'threshold', tokens: 800);
    final owner = guard(tracker);
    await Future.wait([for (var i = 0; i < 8; i++) owner.checkBudget('original')]);
    expect(warnings, [800]);
    await admit(tracker, 'limit', at: now);
    await settle(tracker, 'limit', tokens: 200);
    await expectLater(owner.checkBudget('original'), throwsA(isA<BudgetExhaustedException>()));
    await guard(tracker, BudgetAction.warn).checkBudget('original');
    final kv = KvService.postgres(db);
    final tasks = TaskService(InMemoryTaskRepository());
    addTearDown(tasks.dispose);
    final task = await tasks.create(id: 'capped', title: 'Task', description: 'Enforce limit', maxTokens: 1000);
    TaskFailureKind? failed;
    final policy = TaskBudgetPolicy(
      tasks: tasks,
      kv: kv,
      budgetConfig: null,
      eventBus: null,
      dataDir: null,
      failTask: (_, {required errorSummary, required kind, required retryable}) async {
        expect(retryable, isFalse);
        failed = kind;
      },
    );
    expect((await policy.readSessionCost('original'))?.totalTokens, 1000);
    expect((await policy.checkBudget(task, 'original')).$1, BudgetOutcome.exceeded);
    expect(failed, TaskFailureReason.budgetExceeded);
    expect(await readSessionTokens(kv, 'original'), 1000);
    final day = tracker.dailyKeyFor(now);
    final saved = await kv.get(day);
    await kv.set(day, '{}');
    await expectLater(owner.checkBudget('original'), throwsA(isA<StateError>()));
    await kv.delete(day);
    await expectLater(owner.checkBudget('original'), throwsA(isA<StateError>()));
    await kv.set(day, saved!);
    await db.close();
    await expectLater(owner.checkBudget('original'), throwsA(anything));
    final reopened = meter(fixture, await fixture.open());
    expect((await budget(reopened).check(now: now)).warningIsNew, isFalse);
    final next = now.add(const Duration(days: 1));
    await admit(reopened, 'tomorrow', at: next);
    await settle(reopened, 'tomorrow', tokens: 800);
    final checks = await Future.wait([for (var i = 0; i < 8; i++) budget(reopened).check(now: next)]);
    expect(checks.where((e) => e.warningIsNew), hasLength(1));
  });
}

Future<void> _dispatch(UsageTracker tracker, Directory root, PostgresBackend db) async {
  final sessions = SessionService(baseDir: root.path);
  final messages = MessageService(baseDir: root.path);
  addTearDown(messages.dispose);
  final session = await sessions.createSession();
  final kv = KvService.postgres(db);
  TurnRunner runner(FakeAgentHarness worker) => TurnRunner(
    providerId: 'claude',
    harness: worker,
    sessions: sessions,
    messages: messages,
    kv: kv,
    usageTracker: tracker,
    behavior: BehaviorFileService(workspaceDir: root.path, personalMemoryEnabled: false),
    taskToolFilterGuard: TaskToolFilterGuard(denyEmptyAllowlist: true),
    turnLimits: const TurnLimitsConfig.defaults(),
  );
  final worker = FakeAgentHarness();
  final primary = runner(worker);
  final evidence = FakeAgentHarness(supportsStructuredOutput: true, supportsNoWorkTools: true);
  final executions = ExecutionCoordinator(
    primary: primary,
    providerCapacities: const {'claude': 2},
    admitExecution: (request) => primary.admitTurn(request.sessionId, isHumanInput: false),
    releaseAdmission: primary.releaseAdmission,
    createWorker: (_) async => runner(evidence),
  );
  addTearDown(executions.dispose);
  final id = await primary.startTurn(session.id, [
    {'role': 'user', 'content': 'private-input'},
  ]);
  await worker.turnInvoked.timeout(const Duration(seconds: 3));
  expect(await tracker.reading(id), isNull);
  worker.completeSuccess(const TurnResult(inputTokens: 100, tokenUsageComplete: true));
  await primary.waitForCompletion(session.id);
  final pending = runIsolatedEvidenceTurn(
    executions: executions,
    source: session,
    provider: 'claude',
    policy: const ExecutionPolicy.host(),
    agentName: null,
    provenance: null,
    directory: null,
    model: null,
    effort: null,
    purpose: 'review',
    input: 'private-input',
    prompt: 'private-prompt',
    schema: {'type': 'object'},
    stillAllowed: () async => true,
    deadline: const Duration(seconds: 10),
    outputTokens: 20,
  );
  await evidence.turnInvoked.timeout(const Duration(seconds: 3));
  final attempts = await db.query('SELECT id,reading FROM usage_events WHERE session_id=?', [session.id]);
  expect(attempts, hasLength(2));
  expect(attempts.singleWhere((row) => row['id'] != id)['reading'], isNull);
  evidence.completeSuccess(
    const TurnResult(inputTokens: 100, tokenUsageComplete: true, structuredOutput: {'value': true}),
  );
  expect((await pending).status, IsolatedEvidenceStatus.ready);
  expect(await readSessionTokens(kv, session.id), 200);
  final temporary = await sessions.createSession(retention: ConversationRetention.process);
  final privateWorker = FakeAgentHarness();
  final isolated = runner(privateWorker);
  final ephemeralId = await isolated.startTurn(temporary.id, [
    {'role': 'user', 'content': 'private-input'},
  ]);
  await privateWorker.turnInvoked.timeout(const Duration(seconds: 3));
  privateWorker.completeSuccess(
    const TurnResult(inputTokens: 11, tokenUsageComplete: true, finalText: 'private-reply'),
  );
  await isolated.waitForCompletion(temporary.id);
  expect((await tracker.reading(ephemeralId))?['input_tokens'], 11);
  expect(await kv.get('session_cost:${temporary.id}'), isNull);
  final metering = jsonEncode([
    ...await db.query('SELECT * FROM usage_events'),
    ...await db.query('SELECT * FROM server_kv'),
  ]);
  for (final secret in [temporary.id, 'private-input', 'private-reply', 'private-prompt']) {
    expect(metering, isNot(contains(secret)));
  }
}
