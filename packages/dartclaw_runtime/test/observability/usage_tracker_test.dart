import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/observability/usage_tracker.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late KvService kvService;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('usage_tracker_test_');
    kvService = KvService(filePath: '${tempDir.path}/kv.json');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  UsageEvent makeEvent({
    String sessionId = 'sess-1',
    String agentName = 'main',
    int inputTokens = 100,
    int outputTokens = 50,
    int durationMs = 1200,
    DateTime? timestamp,
  }) {
    return UsageEvent(
      timestamp: timestamp ?? DateTime.now(),
      sessionId: sessionId,
      agentName: agentName,
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      durationMs: durationMs,
    );
  }

  group('UsageEvent', () {
    test('toJson serializes exactly the fields the runtime can supply', () {
      final now = DateTime.now();
      final event = UsageEvent(
        timestamp: now,
        sessionId: 'sess-1',
        agentName: 'main',
        inputTokens: 100,
        outputTokens: 50,
        durationMs: 1200,
      );

      final json = event.toJson();
      expect(json['timestamp'], now.toIso8601String());
      expect(json['session_id'], 'sess-1');
      expect(json['agent_name'], 'main');
      expect(json['input_tokens'], 100);
      expect(json['output_tokens'], 50);
      expect(json['token_usage_complete'], isFalse);
      expect(json['duration_ms'], 1200);
      // Pinned key set: a field no harness can populate would serialize as a
      // permanent null or vanish, so it must not be on the record at all.
      expect(
        json.keys,
        unorderedEquals(const [
          'timestamp',
          'session_id',
          'agent_name',
          'input_tokens',
          'output_tokens',
          'token_usage_complete',
          'duration_ms',
        ]),
      );
    });
  });

  test('parallel turns survive rotation, midnight and restart with the warning intact', () async {
    final day = DateTime.utc(2026, 3, 15, 23, 59);
    final midnight = day.add(const Duration(minutes: 1));
    final events = [
      for (var i = 0; i < 50; i++) makeEvent(sessionId: 'session-$i', timestamp: day),
      makeEvent(sessionId: 'session-0', timestamp: midnight),
      makeEvent(sessionId: 'session-0', timestamp: midnight),
    ];
    final tracker = UsageTracker(
      dataDir: tempDir.path,
      kv: kvService,
      maxFileSizeBytes: events.take(30).fold<int>(0, (size, event) => size + jsonEncode(event.toJson()).length + 1),
    );
    final key = tracker.dailyKeyFor(day);
    final records = Future.wait([
      for (final event in events) tracker.record(event),
      tracker.markBudgetWarningPosted(key, timestamp: day),
    ]);
    await tracker.drain();
    await kvService.dispose();
    await records;
    final kv = KvService(filePath: kvService.filePath);
    addTearDown(kv.dispose);
    final reopened = UsageTracker(dataDir: tempDir.path, kv: kv);
    final total = await reopened.dailySummaryForDate(key);
    expect(total?['total_input_tokens'], 5000);
    expect(total?['total_output_tokens'], 2500);
    expect(total?['by_agent'], {
      'main': {'turns': 50, 'input': 5000, 'output': 2500},
    });
    expect(total?['budget_warning_posted_at'], day.toIso8601String());
    final next = await reopened.dailySummaryForDate(reopened.dailyKeyFor(midnight));
    expect(next?['total_input_tokens'], 200);
    expect(next?.containsKey('budget_warning_posted_at'), isFalse);
    expect([
      ...await File('${tracker.usageFilePath}.1').readAsLines(),
      ...await File(tracker.usageFilePath).readAsLines(),
    ], events.map((event) => jsonEncode(event.toJson())));
  });

  group('UsageTracker.dailyKeyFor', () {
    String keyIn(String timezone, DateTime at) =>
        UsageTracker(dataDir: tempDir.path, timezone: timezone).dailyKeyFor(at);

    test('UTC and GMT key by the UTC date', () {
      expect(keyIn('UTC', DateTime.utc(2026, 3, 15, 23, 30)), 'usage_daily:2026-03-15');
      expect(keyIn('GMT', DateTime.utc(2026, 3, 15, 23, 30)), 'usage_daily:2026-03-15');
    });

    test('a fixed offset moves the day boundary', () {
      expect(keyIn('UTC+12', DateTime.utc(2026, 3, 15, 13)), 'usage_daily:2026-03-16');
      expect(keyIn('UTC-3', DateTime.utc(2026, 3, 15, 2)), 'usage_daily:2026-03-14');
    });

    test('an IANA zone applies its DST offset', () {
      // Stockholm is UTC+2 after DST starts on 2026-03-29 and UTC+1 in January.
      expect(keyIn('Europe/Stockholm', DateTime.utc(2026, 3, 29, 22, 30)), 'usage_daily:2026-03-30');
      expect(keyIn('Europe/Stockholm', DateTime.utc(2026, 1, 15, 22, 30)), 'usage_daily:2026-01-15');
    });

    test('pads month and day', () {
      expect(keyIn('UTC', DateTime.utc(2026, 1, 5, 12)), 'usage_daily:2026-01-05');
    });

    test('an unknown zone keys by UTC and warns once, naming the value', () {
      final logs = <LogRecord>[];
      final sub = Logger.root.onRecord.listen(logs.add);
      addTearDown(sub.cancel);
      final tracker = UsageTracker(dataDir: tempDir.path, timezone: 'Not/AReal_Zone');

      expect(tracker.dailyKeyFor(DateTime.utc(2026, 3, 15, 23, 30)), 'usage_daily:2026-03-15');
      tracker.dailyKeyFor(DateTime.utc(2026, 3, 16, 1));

      expect(logs.where((r) => r.message.contains('Unrecognized timezone "Not/AReal_Zone"')), hasLength(1));
    });
  });

  group('UsageTracker', () {
    test('record appends NDJSON line to usage.jsonl', () async {
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      await tracker.record(makeEvent());

      final file = File(tracker.usageFilePath);
      expect(file.existsSync(), isTrue);

      final lines = file.readAsLinesSync().where((l) => l.isNotEmpty).toList();
      expect(lines, hasLength(1));

      final parsed = jsonDecode(lines[0]) as Map<String, dynamic>;
      expect(parsed['session_id'], 'sess-1');
      expect(parsed['agent_name'], 'main');
      expect(parsed['input_tokens'], 100);
      expect(parsed['output_tokens'], 50);
    });

    test('record appends multiple events', () async {
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      await tracker.record(makeEvent(agentName: 'main'));
      await tracker.record(makeEvent(agentName: 'search'));
      await tracker.record(makeEvent(agentName: 'heartbeat'));

      final lines = File(tracker.usageFilePath).readAsLinesSync().where((l) => l.isNotEmpty).toList();
      expect(lines, hasLength(3));
    });

    test('record updates daily KV aggregate', () async {
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      await tracker.record(makeEvent(inputTokens: 100, outputTokens: 50));
      await tracker.record(makeEvent(inputTokens: 200, outputTokens: 100));

      final summary = await tracker.dailySummary();
      expect(summary, isNotNull);
      expect(summary!['total_input_tokens'], 300);
      expect(summary['total_output_tokens'], 150);
    });

    test('daily aggregate tracks per-agent breakdown', () async {
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      await tracker.record(makeEvent(agentName: 'main', inputTokens: 100, outputTokens: 50));
      await tracker.record(makeEvent(agentName: 'search', inputTokens: 200, outputTokens: 100));
      await tracker.record(makeEvent(agentName: 'main', inputTokens: 50, outputTokens: 25));

      final summary = await tracker.dailySummary();
      expect(summary, isNotNull);

      final byAgent = summary!['by_agent'] as Map<String, dynamic>;
      final mainAgent = byAgent['main'] as Map<String, dynamic>;
      expect(mainAgent['input'], 150);
      expect(mainAgent['output'], 75);
      expect(mainAgent['turns'], 2);

      final searchAgent = byAgent['search'] as Map<String, dynamic>;
      expect(searchAgent['input'], 200);
      expect(searchAgent['output'], 100);
      expect(searchAgent['turns'], 1);
    });

    test('budget warning logged when threshold exceeded', () async {
      final warnings = <String>[];
      Logger.root.level = Level.ALL;
      final sub = Logger('UsageTracker').onRecord.listen((r) {
        if (r.level == Level.WARNING) warnings.add(r.message);
      });

      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService, budgetWarningTokens: 100);
      await tracker.record(makeEvent(inputTokens: 60, outputTokens: 50));

      await sub.cancel();

      expect(warnings, anyElement(contains('Daily token budget warning')));
      expect(warnings, anyElement(contains('110 tokens')));
    });

    test('no budget warning when under threshold', () async {
      final warnings = <String>[];
      Logger.root.level = Level.ALL;
      final sub = Logger('UsageTracker').onRecord.listen((r) {
        if (r.level == Level.WARNING) warnings.add(r.message);
      });

      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService, budgetWarningTokens: 1000);
      await tracker.record(makeEvent(inputTokens: 50, outputTokens: 30));

      await sub.cancel();

      expect(warnings.where((w) => w.contains('budget')), isEmpty);
    });

    test('no budget warning when threshold is null', () async {
      final warnings = <String>[];
      Logger.root.level = Level.ALL;
      final sub = Logger('UsageTracker').onRecord.listen((r) {
        if (r.level == Level.WARNING) warnings.add(r.message);
      });

      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      await tracker.record(makeEvent(inputTokens: 999999, outputTokens: 999999));

      await sub.cancel();

      expect(warnings.where((w) => w.contains('budget')), isEmpty);
    });

    test('file rotation when exceeding maxFileSizeBytes', () async {
      final tracker = UsageTracker(
        dataDir: tempDir.path,
        kv: kvService,
        maxFileSizeBytes: 200, // very small threshold for testing
      );

      // Write enough events to exceed 200 bytes
      for (var i = 0; i < 5; i++) {
        await tracker.record(makeEvent(sessionId: 'session-$i'));
      }

      final backupFile = File('${tracker.usageFilePath}.1');
      expect(backupFile.existsSync(), isTrue);
    });

    test('dailySummary returns null when KV is null', () async {
      final tracker = UsageTracker(dataDir: tempDir.path);
      final summary = await tracker.dailySummary();
      expect(summary, isNull);
    });

    test('dailySummary returns null when no events recorded', () async {
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      final summary = await tracker.dailySummary();
      expect(summary, isNull);
    });

    test('record does not throw on file write failure', () async {
      // Use a non-writable path
      final tracker = UsageTracker(dataDir: '/nonexistent/deeply/nested/path');
      // Should complete without throwing
      await tracker.record(makeEvent());
    });

    test('record does not throw on KV failure', () async {
      // Use a tracker with a KV service pointing to a non-writable path
      final badKv = KvService(filePath: '/nonexistent/deeply/nested/kv.json');
      final tracker = UsageTracker(dataDir: tempDir.path, kv: badKv);
      // Should complete without throwing
      await tracker.record(makeEvent());
    });

    test('cron agent name tracked correctly', () async {
      final tracker = UsageTracker(dataDir: tempDir.path, kv: kvService);
      await tracker.record(makeEvent(agentName: 'cron:daily-report'));

      final summary = await tracker.dailySummary();
      final byAgent = summary!['by_agent'] as Map<String, dynamic>;
      expect(byAgent.containsKey('cron:daily-report'), isTrue);
      final cronAgent = byAgent['cron:daily-report'] as Map<String, dynamic>;
      expect(cronAgent['turns'], 1);
    });
  });
}
