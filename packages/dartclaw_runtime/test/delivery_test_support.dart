import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';

/// Capture-only [DeliveryService] for delivery/scheduling tests.
///
/// Records each [deliver] call in [calls] instead of dispatching. The injected
/// [ChannelManager] uses a no-op dispatcher since delivery never reaches it.
class RecordingDeliveryService extends DeliveryService {
  new({required super.sessions})
    : super(
        channelManager: ChannelManager(
          queue: MessageQueue(dispatcher: noopTestChannelDispatch),
          config: const ChannelConfig.defaults(),
        ),
        sseBroadcast: SseBroadcast(),
      );

  final List<({DeliveryMode mode, String jobId, String result, String? webhookUrl})> calls = [];

  @override
  Future<DeliveryOutcome> deliver({
    required DeliveryMode mode,
    required String jobId,
    required String result,
    String? webhookUrl,
    String? sessionId,
  }) async {
    calls.add((mode: mode, jobId: jobId, result: result, webhookUrl: webhookUrl));
    return .delivered;
  }
}

Future<String> noopTestChannelDispatch(
  String sessionKey,
  String message, {
  required ChannelType channelType,
  String? senderJid,
  String? senderDisplayName,
  String? groupJid,
  String? recipientId,
  String? threadId,
  List<ChannelAttachment> attachments = const [],
  List<ChannelMessage> originals = const [],
}) async => '';
