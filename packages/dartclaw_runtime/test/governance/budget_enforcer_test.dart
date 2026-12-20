import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/observability/usage_tracker.dart' show UsageEvent;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late KvService kvService;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('budget_enforcer_test_');
    kvService = KvService(filePath: '${tempDir.path}/kv.json');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  BudgetEnforcer buildEnforcer({
    int dailyTokens = 1000,
    BudgetAction action = BudgetAction.block,
    String timezone = 'UTC',
  }) {
    final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService, timezone: timezone);
    return BudgetEnforcer(
      usageTracker: tracker,
      config: BudgetConfig(dailyTokens: dailyTokens, action: action, timezone: timezone),
    );
  }

  /// Seeds KV with a daily aggregate for the given date key.
  Future<void> seedTokens(String dateKey, {required int input, required int output}) async {
    final aggregate = {'total_input_tokens': input, 'total_output_tokens': output, 'by_agent': <String, dynamic>{}};
    await kvService.set(dateKey, jsonEncode(aggregate));
  }

  test('concurrent checks consume the daily warning once and include earlier pending records', () async {
    final at = DateTime.utc(2026, 3, 15);
    final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
    await seedTokens(tracker.dailyKeyFor(at), input: 700, output: 0);
    final admitted = await Future.wait([for (var i = 0; i < 2; i++) buildEnforcer().check(now: at)]);
    expect(admitted.map((result) => result.tokensUsed), everyElement(700));
    expect(admitted.map((result) => result.outcome), everyElement(BudgetOutcome.under));
    final pending = Future.wait([
      for (final session in ['a', 'b'])
        tracker.record(
          UsageEvent(
            timestamp: at,
            sessionId: session,
            agentName: 'main',
            inputTokens: 200,
            outputTokens: 0,
            durationMs: 1,
          ),
        ),
    ]);
    final checks = await Future.wait([for (var i = 0; i < 10; i++) buildEnforcer().check(now: at)]);
    await pending;
    expect(checks.where((result) => result.warningIsNew), hasLength(1));
    expect(checks.map((result) => result.tokensUsed), everyElement(1100));
    expect(checks.map((result) => result.outcome), everyElement(BudgetOutcome.exceeded));
    expect((await buildEnforcer().check(now: at)).warningIsNew, isFalse);
  });

  group('BudgetEnforcer reads the day usage was recorded in', () {
    test('a turn recorded across the server-local and budget-zone midnight counts against the budget day', () async {
      // 13:00 UTC is already the next day in UTC+12, but not on a server in any zone west of UTC+11.
      final at = DateTime.utc(2026, 3, 15, 13);
      final enforcer = buildEnforcer(dailyTokens: 1000, action: BudgetAction.block, timezone: 'UTC+12');
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService, timezone: 'UTC+12');
      await tracker.record(
        UsageEvent(
          timestamp: at.toLocal(),
          sessionId: 's1',
          agentName: 'main',
          inputTokens: 600,
          outputTokens: 400,
          durationMs: 1,
        ),
      );

      final result = await enforcer.check(now: at);

      expect(result.tokensUsed, 1000);
      expect(result.outcome, BudgetOutcome.exceeded);
    });
  });

  // ---------------------------------------------------------------------------
  // BudgetEnforcer.check — disabled budget
  // ---------------------------------------------------------------------------

  group('BudgetEnforcer.check — disabled', () {
    test('dailyTokens == 0 → always allow, enabled == false', () async {
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      final enforcer = BudgetEnforcer(
        usageTracker: tracker,
        config: const BudgetConfig.defaults(), // dailyTokens: 0
      );
      final result = await enforcer.check();
      expect(result.outcome, BudgetOutcome.under);
    });
  });

  // ---------------------------------------------------------------------------
  // BudgetEnforcer.check — enforcement logic
  // ---------------------------------------------------------------------------

  group('BudgetEnforcer.check — enforcement', () {
    final t0 = DateTime(2026, 3, 15, 12, 0); // 2026-03-15 12:00 UTC

    test('no data in KV (fresh day) → allow with 0 tokens', () async {
      final enforcer = buildEnforcer(dailyTokens: 1000);
      final result = await enforcer.check(now: t0);
      expect(result.outcome, BudgetOutcome.under);
      expect(result.tokensUsed, 0);
      expect(result.limit, 1000);
      expect(result.percentage, 0);
    });

    test('under 80% → allow', () async {
      await seedTokens('usage_daily:2026-03-15', input: 300, output: 200); // 500/1000 = 50%
      final enforcer = buildEnforcer(dailyTokens: 1000);
      final result = await enforcer.check(now: t0);
      expect(result.outcome, BudgetOutcome.under);
      expect(result.tokensUsed, 500);
      expect(result.percentage, 50);
    });

    test('exactly at 80% → warn (first time)', () async {
      await seedTokens('usage_daily:2026-03-15', input: 480, output: 320); // 800/1000 = 80%
      final enforcer = buildEnforcer(dailyTokens: 1000);
      final result = await enforcer.check(now: t0);
      expect(result.outcome, BudgetOutcome.warning);
      expect(result.warningIsNew, isTrue);
      expect(result.percentage, 80);
    });

    test('at 80% → warn once, then allow (no repeat)', () async {
      await seedTokens('usage_daily:2026-03-15', input: 480, output: 320); // 800/1000 = 80%
      final enforcer = buildEnforcer(dailyTokens: 1000);

      final first = await enforcer.check(now: t0);
      expect(first.outcome, BudgetOutcome.warning);
      expect(first.warningIsNew, isTrue);

      final second = await enforcer.check(now: t0);
      expect(second.outcome, BudgetOutcome.warning);
      expect(second.warningIsNew, isFalse);
    });

    test('warning dedup survives enforcer restart via persisted daily aggregate marker', () async {
      await seedTokens('usage_daily:2026-03-15', input: 480, output: 320); // 800/1000 = 80%

      final firstEnforcer = buildEnforcer(dailyTokens: 1000);
      final first = await firstEnforcer.check(now: t0);
      expect(first.outcome, BudgetOutcome.warning);
      expect(first.warningIsNew, isTrue);

      final secondEnforcer = buildEnforcer(dailyTokens: 1000);
      final second = await secondEnforcer.check(now: t0);
      expect(second.outcome, BudgetOutcome.warning);
      expect(second.warningIsNew, isFalse);
    });

    test('at 100% with block action → block', () async {
      await seedTokens('usage_daily:2026-03-15', input: 600, output: 400); // 1000/1000 = 100%
      final enforcer = buildEnforcer(dailyTokens: 1000, action: BudgetAction.block);
      final result = await enforcer.check(now: t0);
      expect(result.outcome, BudgetOutcome.exceeded);
      expect(enforcer.action, BudgetAction.block);
      expect(result.percentage, 100);
    });

    test('at 100% with warn action → warn (first time), then allow', () async {
      await seedTokens('usage_daily:2026-03-15', input: 600, output: 400); // 1000/1000 = 100%
      final enforcer = buildEnforcer(dailyTokens: 1000, action: BudgetAction.warn);

      final first = await enforcer.check(now: t0);
      expect(first.outcome, BudgetOutcome.exceeded);
      expect(first.warningIsNew, isTrue);

      final second = await enforcer.check(now: t0);
      expect(second.outcome, BudgetOutcome.exceeded);
      expect(second.warningIsNew, isFalse);
    });

    test('over 100% with block action → block', () async {
      await seedTokens('usage_daily:2026-03-15', input: 700, output: 500); // 1200/1000 = 120%
      final enforcer = buildEnforcer(dailyTokens: 1000, action: BudgetAction.block);
      final result = await enforcer.check(now: t0);
      expect(result.outcome, BudgetOutcome.exceeded);
      expect(result.percentage, 120);
    });

    test('warning resets on day rollover', () async {
      await seedTokens('usage_daily:2026-03-15', input: 480, output: 320); // 80% on day 1
      await seedTokens('usage_daily:2026-03-16', input: 480, output: 320); // 80% on day 2

      final enforcer = buildEnforcer(dailyTokens: 1000);

      final day1 = await enforcer.check(now: DateTime(2026, 3, 15, 12, 0));
      expect(day1.outcome, BudgetOutcome.warning);
      expect(day1.warningIsNew, isTrue);

      // Second check same day: no repeat
      final day1b = await enforcer.check(now: DateTime(2026, 3, 15, 14, 0));
      expect(day1b.warningIsNew, isFalse);

      // Day 2: warning resets (different date key)
      final day2 = await enforcer.check(now: DateTime(2026, 3, 16, 12, 0));
      expect(day2.outcome, BudgetOutcome.warning);
      expect(day2.warningIsNew, isTrue);
    });

    test('timezone offset shifts "today" boundary — UTC+12 near midnight', () async {
      // At 2026-03-15 13:00 UTC, UTC+12 is 2026-03-16 01:00 → "today" is 2026-03-16
      await seedTokens('usage_daily:2026-03-16', input: 600, output: 400); // 100% on local day
      final enforcer = buildEnforcer(dailyTokens: 1000, action: BudgetAction.block, timezone: 'UTC+12');
      final utcTime = DateTime(2026, 3, 15, 13, 0); // UTC time
      final result = await enforcer.check(now: utcTime);
      expect(result.outcome, BudgetOutcome.exceeded);
    });

    test('IANA timezone applies DST offset when computing local day', () async {
      // 2026-03-29 22:30 UTC is 2026-03-30 00:30 in Stockholm after DST starts.
      await seedTokens('usage_daily:2026-03-30', input: 600, output: 400);
      final enforcer = buildEnforcer(dailyTokens: 1000, action: BudgetAction.block, timezone: 'Europe/Stockholm');
      final result = await enforcer.check(now: DateTime.utc(2026, 3, 29, 22, 30));
      expect(result.outcome, BudgetOutcome.exceeded);
    });

    test('Not/AReal_Zone falls back to UTC with warning during check', () async {
      await seedTokens('usage_daily:2026-03-15', input: 600, output: 400);
      final logs = <LogRecord>[];
      final sub = Logger.root.onRecord.listen(logs.add);
      addTearDown(sub.cancel);

      final enforcer = buildEnforcer(dailyTokens: 1000, action: BudgetAction.block, timezone: 'Not/AReal_Zone');
      final result = await enforcer.check(now: DateTime.utc(2026, 3, 15, 12));

      expect(result.outcome, BudgetOutcome.exceeded);
      expect(logs.any((r) => r.message.contains('Unrecognized timezone "Not/AReal_Zone"')), isTrue);
    });

    test('config change (higher dailyTokens) → previously blocked turns now allowed', () async {
      await seedTokens('usage_daily:2026-03-15', input: 600, output: 400); // 1000 tokens used

      // Old config: 1000 → blocked
      final oldEnforcer = buildEnforcer(dailyTokens: 1000, action: BudgetAction.block);
      final blocked = await oldEnforcer.check(now: t0);
      expect(blocked.outcome, BudgetOutcome.exceeded);

      // New config (restart with increased budget): 2000 → 50% → allowed
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      final newEnforcer = BudgetEnforcer(
        usageTracker: tracker,
        config: BudgetConfig(dailyTokens: 2000, action: BudgetAction.block),
      );
      final allowed = await newEnforcer.check(now: t0);
      expect(allowed.outcome, BudgetOutcome.under);
    });
  });

  // ---------------------------------------------------------------------------
  // BudgetEnforcer.check — error posture (the daily guardrail never fails open)
  // ---------------------------------------------------------------------------

  group('BudgetEnforcer.check — error posture', () {
    test('a failing usage read surfaces to the caller instead of reporting under budget', () async {
      final tracker = _ThrowingUsageTracker(dataDir: tempDir.path, kv: kvService);
      final enforcer = BudgetEnforcer(usageTracker: tracker, config: const BudgetConfig(dailyTokens: 1000));

      // The failure the daily scope must NOT suppress.
      await expectLater(tracker.dailySummaryForDate('usage_daily:2026-03-15'), throwsA(isA<StateError>()));

      await expectLater(enforcer.check(now: DateTime(2026, 3, 15, 12, 0)), throwsA(isA<StateError>()));
    });

    test('a disabled budget reads no usage and resolves no timezone', () async {
      final logs = <LogRecord>[];
      final sub = Logger.root.onRecord.listen(logs.add);
      addTearDown(sub.cancel);

      final tracker = _ThrowingUsageTracker(dataDir: tempDir.path, kv: kvService, timezone: 'Not/AReal_Zone');
      final enforcer = BudgetEnforcer(
        usageTracker: tracker,
        config: const BudgetConfig(timezone: 'Not/AReal_Zone'), // dailyTokens: 0
      );

      final result = await enforcer.check(now: DateTime(2026, 3, 15, 12, 0));

      expect(result.outcome, BudgetOutcome.under);
      expect(logs.any((r) => r.message.contains('Unrecognized timezone')), isFalse);
    });
  });

  // ---------------------------------------------------------------------------
  // BudgetEnforcer.status
  // ---------------------------------------------------------------------------

  group('BudgetEnforcer.status', () {
    test('disabled → enabled: false', () async {
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      final enforcer = BudgetEnforcer(usageTracker: tracker, config: const BudgetConfig.defaults());
      final status = await enforcer.status();
      expect(status.enabled, isFalse);
    });

    test('enabled → returns correct usage data', () async {
      await seedTokens('usage_daily:2026-03-15', input: 300, output: 100);
      final enforcer = buildEnforcer(dailyTokens: 1000, action: BudgetAction.warn, timezone: 'UTC');
      final status = await enforcer.status(now: DateTime(2026, 3, 15, 12, 0));

      expect(status.enabled, isTrue);
      expect(status.tokensUsed, 400);
      expect(status.budget, 1000);
      expect(status.percentage, 40);
      expect(status.action, BudgetAction.warn);
      expect(status.timezone, 'UTC');
    });

    test('no data → tokensUsed: 0, percentage: 0', () async {
      final enforcer = buildEnforcer(dailyTokens: 1000);
      final status = await enforcer.status(now: DateTime(2026, 3, 15, 12, 0));
      expect(status.tokensUsed, 0);
      expect(status.percentage, 0);
    });

    test('percentage rounds correctly', () async {
      await seedTokens('usage_daily:2026-03-15', input: 100, output: 250); // 350/1000 = 35%
      final enforcer = buildEnforcer(dailyTokens: 1000);
      final status = await enforcer.status(now: DateTime(2026, 3, 15, 12, 0));
      expect(status.percentage, 35);
    });
  });
}

/// A [UsageTracker] whose daily read always fails, standing in for a broken
/// or unreadable KV store.
class _ThrowingUsageTracker extends UsageTracker {
  new({required super.dataDir, required KvService super.kv, super.timezone});

  @override
  Future<Map<String, dynamic>?> dailySummaryForDate(String dateKey) async {
    throw StateError('usage store unavailable');
  }
}
