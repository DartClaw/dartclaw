import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';

import '../health/health_service.dart';
import '../restart_service.dart' show readRestartPending;
import '../templates/restart_banner.dart';
import 'channel_status.dart';

/// Returns a status payload describing health, worker state, and session count.
Future<Map<String, dynamic>> getStatus(
  HealthService? healthService,
  WorkerState? Function()? workerStateGetter,
  int sessionCount,
) async {
  if (healthService != null) return healthService.getStatus();
  final ws = workerStateGetter?.call();
  return {
    'status': healthStatusForWorkerState(ws),
    'uptime_s': 0,
    'worker_state': ws?.name ?? 'unknown',
    'session_count': sessionCount,
    'version': 'unknown',
  };
}

/// Resolves the [ChannelStatus] for the WhatsApp gowa sidecar.
Future<ChannelStatus> whatsAppChannelStatus(WhatsAppChannel? channel) async {
  if (channel == null) return ChannelStatus.disabled;
  final gowa = channel.gowa;
  if (!gowa.isRunning) {
    if (gowa.restartCount > 0) return ChannelStatus.reconnecting;
    return gowa.wasPaired ? ChannelStatus.connectionError : ChannelStatus.notRunning;
  }
  try {
    final status = await gowa.status();
    return status.isLoggedIn ? ChannelStatus.connected : ChannelStatus.pairingNeeded;
  } catch (e) {
    return ChannelStatus.pairingNeeded;
  }
}

/// Resolves the [ChannelStatus] for the Signal sidecar.
Future<ChannelStatus> signalChannelStatus(SignalChannel? channel) async {
  if (channel == null) return ChannelStatus.disabled;
  final sidecar = channel.sidecar;
  if (!sidecar.isRunning) {
    if (sidecar.restartCount > 0) return ChannelStatus.reconnecting;
    return sidecar.wasPaired ? ChannelStatus.connectionError : ChannelStatus.notRunning;
  }
  try {
    return switch (await sidecar.registrationState()) {
      SignalRegistrationState.registered => ChannelStatus.connected,
      SignalRegistrationState.unregistered => ChannelStatus.pairingNeeded,
      SignalRegistrationState.unknown => ChannelStatus.connectionError,
    };
  } catch (e) {
    return ChannelStatus.connectionError;
  }
}

/// Resolves the [ChannelStatus] for the Google Chat channel.
///
/// Google Chat posts to a webhook, so there is no connection to report: a live
/// [channel] is [ChannelStatus.enabled], and [enabledInConfig] without one is
/// [ChannelStatus.configured]. Shared by the settings card and the channel
/// detail page so both surfaces report the same status.
ChannelStatus googleChatChannelStatus(GoogleChatChannel? channel, {required bool enabledInConfig}) {
  if (channel != null) return ChannelStatus.enabled;
  return enabledInConfig ? ChannelStatus.configured : ChannelStatus.disabled;
}

/// Resolves the [ChannelStatus] for the Slack channel.
///
/// Only Socket Mode holds a connection; in events mode Slack posts to a
/// webhook, so a live [channel] is [ChannelStatus.enabled].
ChannelStatus slackChannelStatus(SlackChannel? channel, {required bool enabledInConfig}) {
  if (channel == null) return enabledInConfig ? ChannelStatus.configured : ChannelStatus.disabled;
  if (channel.eventsHandler != null) return ChannelStatus.enabled;
  return switch (channel.connectionState) {
    SocketModeState.connected => ChannelStatus.connected,
    SocketModeState.connecting => ChannelStatus.reconnecting,
    SocketModeState.disconnected =>
      channel.lastConnectedAt == null ? ChannelStatus.connectionError : ChannelStatus.reconnecting,
  };
}

/// Renders pending DM pairing entries as JSON-ready maps for the dashboard.
List<Map<String, dynamic>> pendingPairingsData(DmAccessController controller) {
  final now = DateTime.now();
  return controller.pendingPairings.map((p) {
    final remaining = p.expiresAt.difference(now).inMinutes;
    return {
      'code': p.code,
      'senderId': p.jid,
      'displayName': p.displayName,
      'remainingLabel': remaining > 0 ? '${remaining}m' : '<1m',
    };
  }).toList();
}

/// Renders the restart-pending banner HTML, or an empty string when no restart is queued.
String restartBannerHtml(String? dataDir) {
  if (dataDir == null) return '';
  final pending = readRestartPending(dataDir);
  if (pending == null) return '';
  final fields = (pending['fields'] as List<dynamic>?)?.whereType<String>().toList() ?? [];
  return restartBannerTemplate(pendingFields: fields);
}
