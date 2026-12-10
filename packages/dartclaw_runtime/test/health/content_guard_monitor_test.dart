import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/health/content_guard_monitor.dart';
import 'package:test/test.dart';

void main() {
  late EventBus bus;
  late List<ContentClassifierFailureEvent> fired;
  late DateTime now;
  late ContentGuardMonitor monitor;

  setUp(() {
    bus = EventBus();
    fired = [];
    bus.on<ContentClassifierFailureEvent>().listen(fired.add);
    now = DateTime.utc(2026, 12, 10, 9);
    monitor = ContentGuardMonitor(providerId: 'claude', eventBus: bus, now: () => now);
  });

  tearDown(() => bus.dispose());

  ContentClassificationFailed failure(
    ContentClassifierFailureReason reason, {
    bool blocked = true,
    String detail = 'detail',
  }) => ContentClassificationFailed(reason: reason, detail: detail, blocked: blocked);

  test('a fresh monitor reports only the provider and zero failures', () {
    expect(monitor.status, {'provider': 'claude', 'consecutive_failures': 0});
  });

  test('a blocked exit_nonzero failure fills the failure keys and fires one blocked event', () async {
    monitor.record(failure(ContentClassifierFailureReason.exitNonzero));
    await pumpEventQueue();

    expect(monitor.status, {
      'provider': 'claude',
      'last_failure_at': '2026-12-10T09:00:00.000Z',
      'consecutive_failures': 1,
      'last_failure_reason': 'exit_nonzero',
    });
    expect(fired, hasLength(1));
    expect(fired.single.providerId, 'claude');
    expect(fired.single.reason, ContentClassifierFailureReason.exitNonzero);
    expect(fired.single.blocked, isTrue);
    expect(fired.single.timestamp, now);
  });

  test('a fail-open timeout fires one event marked passed unscanned', () async {
    monitor.record(failure(ContentClassifierFailureReason.timeout, blocked: false));
    await pumpEventQueue();

    expect(fired.single.reason, ContentClassifierFailureReason.timeout);
    expect(fired.single.blocked, isFalse);
    expect(monitor.status['consecutive_failures'], 1);
    expect(monitor.status['last_failure_reason'], 'timeout');
  });

  test('an invalid_label failure fires one blocked event and sets that reason', () async {
    monitor.record(failure(ContentClassifierFailureReason.invalidLabel));
    await pumpEventQueue();

    expect(fired.single.reason, ContentClassifierFailureReason.invalidLabel);
    expect(fired.single.blocked, isTrue);
    expect(monitor.status['last_failure_reason'], 'invalid_label');
  });

  test('a returned label resets the count, sets last pass and keeps the last failure, with no event', () async {
    monitor.record(failure(ContentClassifierFailureReason.exitNonzero));
    now = now.add(const Duration(minutes: 1));
    monitor.record(failure(ContentClassifierFailureReason.spawn));
    await pumpEventQueue();
    fired.clear();
    now = now.add(const Duration(minutes: 1));

    monitor.record(const ContentClassificationPassed('prompt_injection'));
    await pumpEventQueue();

    expect(monitor.status, {
      'provider': 'claude',
      'last_pass_at': '2026-12-10T09:02:00.000Z',
      'last_failure_at': '2026-12-10T09:01:00.000Z',
      'consecutive_failures': 0,
      'last_failure_reason': 'spawn',
    });
    expect(fired, isEmpty);
  });

  test('six failures in a row read six', () {
    for (var i = 0; i < 6; i++) {
      monitor.record(failure(ContentClassifierFailureReason.values[i % ContentClassifierFailureReason.values.length]));
    }

    expect(monitor.status['consecutive_failures'], 6);
  });

  test("the failure detail reaches neither the row nor the event's text", () async {
    monitor.record(failure(ContentClassifierFailureReason.exitNonzero, detail: 'OAuth session expired'));
    await pumpEventQueue();

    expect(jsonEncode(monitor.status), isNot(contains('OAuth session expired')));
    expect(fired.single.toString(), isNot(contains('OAuth session expired')));
  });
}
