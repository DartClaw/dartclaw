import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/alerts/alert_classifier.dart';
import 'package:dartclaw_runtime/src/alerts/alert_formatter.dart';
import 'package:dartclaw_runtime/src/alerts/alert_router.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'alert_test_support.dart';

const _target = AlertTarget(channel: 'whatsapp', recipient: '+1000');

ContentClassifierFailureEvent _event(ContentClassifierFailureReason reason, {required bool blocked}) =>
    ContentClassifierFailureEvent(providerId: 'claude', reason: reason, blocked: blocked, timestamp: DateTime.now());

void main() {
  group('classifyAlert for a content classifier failure', () {
    test('a blocked failure is a critical alert naming provider, reason and outcome blocked', () {
      final result = classifyAlert(_event(ContentClassifierFailureReason.exitNonzero, blocked: true))!;

      expect(result.alertType, 'content_classifier_failure');
      expect(result.severity, AlertSeverity.critical);
      expect(result.body, "Provider 'claude': exit_nonzero, content blocked");
      expect(result.details, {'Provider': 'claude', 'Reason': 'exit_nonzero', 'Outcome': 'blocked'});
      expect(
        const AlertFormatter().format(classification: result, channelType: 'whatsapp').text,
        startsWith('[CRITICAL] Content Classifier Failure: '),
      );
    });

    test('a fail-open failure names the outcome passed unscanned', () {
      final result = classifyAlert(_event(ContentClassifierFailureReason.timeout, blocked: false))!;

      expect(result.alertType, 'content_classifier_failure');
      expect(result.severity, AlertSeverity.critical);
      expect(result.details, {'Provider': 'claude', 'Reason': 'timeout', 'Outcome': 'passed unscanned'});
      expect(
        const AlertFormatter().format(classification: result, channelType: 'whatsapp').text,
        "[CRITICAL] Content Classifier Failure: Provider 'claude': timeout, content passed unscanned",
      );
    });

    test('an unrecognised label carries reason invalid_label and outcome blocked', () {
      final result = classifyAlert(_event(ContentClassifierFailureReason.invalidLabel, blocked: true))!;

      expect(result.details, {'Provider': 'claude', 'Reason': 'invalid_label', 'Outcome': 'blocked'});
    });
  });

  test('six failures with mixed reasons inside the cooldown deliver one alert, then one critical summary', () {
    fakeAsync((async) {
      final bus = EventBus();
      final adapter = FakeAlertDeliveryAdapter();
      final router = AlertRouter(
        bus: bus,
        adapter: adapter,
        config: const AlertsConfig(enabled: true, targets: [_target], cooldownSeconds: 300, burstThreshold: 5),
      );
      const reasons = [
        ContentClassifierFailureReason.exitNonzero,
        ContentClassifierFailureReason.timeout,
        ContentClassifierFailureReason.spawn,
        ContentClassifierFailureReason.environment,
        ContentClassifierFailureReason.invalidLabel,
        ContentClassifierFailureReason.unexpected,
      ];

      for (final reason in reasons) {
        bus.fire(_event(reason, blocked: true));
        async.flushMicrotasks();
      }

      expect(adapter.delivered.map((delivery) => delivery.$2.text), [
        "[CRITICAL] Content Classifier Failure: Provider 'claude': exit_nonzero, content blocked",
      ]);

      async.elapse(const Duration(seconds: 301));

      expect(adapter.delivered, hasLength(2));
      expect(
        adapter.delivered.last.$2.text,
        '[CRITICAL] Content Classifier Failure Summary: 5 alerts in last 5 minutes',
      );

      router.cancel();
      bus.dispose();
    });
  });
}
