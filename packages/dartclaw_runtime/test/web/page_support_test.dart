import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_runtime/src/web/page_support.dart';
import 'package:dartclaw_runtime/src/web/channel_status.dart';
import 'package:test/test.dart';

import '../signal_test_support.dart';

void main() {
  group('getStatus without HealthService', () {
    final cases = <(WorkerState?, String)>[
      (WorkerState.idle, 'healthy'),
      (WorkerState.busy, 'healthy'),
      (WorkerState.stopped, 'unhealthy'),
      (WorkerState.crashed, 'degraded'),
      (null, 'degraded'),
    ];

    for (final (workerState, expectedStatus) in cases) {
      test('maps ${workerState?.name ?? 'unknown'} to $expectedStatus', () async {
        final status = await getStatus(null, workerState == null ? null : () => workerState, 3);

        expect(status['status'], expectedStatus);
        expect(status['worker_state'], workerState?.name ?? 'unknown');
        expect(status['session_count'], 3);
      });
    }
  });

  test('indeterminate Signal registration is a connection error', () async {
    final sidecar = FakeSignalCliManager(fakeRegistrationState: SignalRegistrationState.unknown);
    final channel = SignalChannel(
      sidecar: sidecar,
      config: const SignalConfig(enabled: true, phoneNumber: '+15551234567'),
      dmAccess: DmAccessController(mode: DmAccessMode.open),
      mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: '+15551234567'),
    );

    expect(await signalChannelStatus(channel), ChannelStatus.connectionError);
    expect(sidecar.linkUriRequests, 0);
  });

  test('a live Google Chat channel is enabled, not connected, because a webhook has no connection to check', () {
    final channel = GoogleChatChannel(
      config: const GoogleChatConfig(enabled: true),
      restClient: FakeGoogleChatRestClient(),
    );

    expect(googleChatChannelStatus(channel, enabledInConfig: true), ChannelStatus.enabled);
    expect(googleChatChannelStatus(null, enabledInConfig: true), ChannelStatus.configured);
  });
}
