import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/task/channel_work_authority.dart';

/// Unit subscriber tests isolate the loaded route at the channel edge.
const loadedNotificationOrigin = ChannelWorkAuthority(_loadedRow);

GroupEntry? _loadedRow(RunOrigin origin) => origin.chat == null ? null : GroupEntry(id: origin.recipientId!);

RunOrigin testWorkOrigin(ChannelType channel, String recipient, {String? threadId, String sender = 'U-A'}) => RunOrigin(
  surface: channel.name,
  channelType: channel.name,
  recipientId: recipient,
  sessionKey: SessionKey.groupShared(channelType: channel.name, groupId: recipient, threadId: threadId),
  senderId: sender,
  threadId: threadId,
  admittingRow: AllowlistRowRef(channel, AllowlistKind.group, recipient),
);
