import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/context/context_monitor.dart';
import 'package:test/test.dart';

SessionContextTelemetry _reading(int? used, int? window, {bool measured = true}) => SessionContextTelemetry(
  sessionId: 'conversation',
  source: 'codex',
  observedAt: DateTime.utc(2026, 12, 15),
  availability: measured ? ContextMeasurementAvailability.measured : ContextMeasurementAvailability.unavailable,
  usedTokens: used,
  contextWindowTokens: window,
);

void main() {
  test('missing or invalid paired readings earn neither host decision', () {
    final monitor = ContextMonitor();
    for (final reading in [
      _reading(null, 100000),
      _reading(90000, null),
      _reading(90000, 0),
      _reading(-1, 100000),
      _reading(90000, 100000, measured: false),
    ]) {
      expect(reading.usagePercent, isNull);
      expect(monitor.shouldWarn(reading), isFalse);
      expect(monitor.withinReserve(reading), isFalse);
    }
  });

  test('threshold and reserve use independent parts of the same reading', () {
    final monitor = ContextMonitor();
    final warningOnly = _reading(160000, 200000);
    expect(warningOnly.usagePercent, 80);
    expect(monitor.shouldWarn(warningOnly), isTrue);
    expect(monitor.withinReserve(warningOnly), isFalse);
    final captureOnly = _reading(45000, 60000);
    expect(captureOnly.usagePercent, 75);
    expect(monitor.shouldWarn(captureOnly), isFalse);
    expect(monitor.withinReserve(captureOnly), isTrue);
    expect(monitor.withinReserve(_reading(180000, 200000)), isFalse);
    expect(monitor.withinReserve(_reading(180001, 200000)), isTrue);
  });
}
