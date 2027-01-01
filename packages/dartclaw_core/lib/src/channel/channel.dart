import 'package:uuid/uuid.dart';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'threaded_notifications.dart';
import 'channel_claims.dart';

/// A file an inbound message carried, already downloaded by the channel adapter.
class ChannelAttachment {
  /// File name as the sender's platform reports it. Untrusted.
  final String filename;

  /// Media type as the sender's platform reports it.
  final String mediaType;

  /// The file's content.
  final List<int> bytes;

  /// Creates a downloaded inbound attachment.
  const new({required this.filename, required this.mediaType, required this.bytes});
}

/// Normalized inbound message from any channel.
class ChannelMessage {
  /// Unique identifier assigned by the channel adapter.
  final String id;

  /// Channel transport that produced this message.
  final ChannelType channelType;

  /// Sender identifier normalized by the channel adapter.
  final String senderJid;

  /// Group identifier for group messages, or `null` for direct messages.
  final String? groupJid;

  /// Message body forwarded to the runtime.
  final String text;

  /// Timestamp when the source channel reported the message.
  final DateTime timestamp;

  /// Channel-specific identifiers explicitly mentioned in the message.
  final List<String> mentionedJids;

  /// Opaque channel-specific metadata preserved for downstream consumers.
  final Map<String, dynamic> metadata;

  /// Files the message carried, in the order the sender attached them.
  final List<ChannelAttachment> attachments;

  /// Creates a normalized inbound channel message.
  new({
    String? id,
    required this.channelType,
    required this.senderJid,
    this.groupJid,
    required this.text,
    DateTime? timestamp,
    this.mentionedJids = const [],
    this.metadata = const {},
    this.attachments = const [],
  }) : id = id ?? const Uuid().v4(),
       timestamp = timestamp ?? DateTime.now();

  /// Identifier of the thread this message belongs to ([threadIdMetadataKey]),
  /// or `null` outside a thread.
  String? get threadId => switch (metadata[threadIdMetadataKey]) {
    final String id when id.isNotEmpty => id,
    _ => null,
  };

  /// Extracts a human-readable sender display name from channel-specific
  /// [metadata] keys.
  ///
  /// Checks in priority order:
  /// - `senderDisplayName` (Google Chat)
  /// - `pushname` (WhatsApp)
  /// - `sourceName` (Signal)
  ///
  /// Returns `null` if no display name is available.
  String? get senderDisplayName {
    final gchatName = metadata['senderDisplayName'];
    if (gchatName is String && gchatName.isNotEmpty) return gchatName;
    final waName = metadata['pushname'];
    if (waName is String && waName.isNotEmpty) return waName;
    final sigName = metadata['sourceName'];
    if (sigName is String && sigName.isNotEmpty) return sigName;
    return null;
  }
}

/// Outbound response to send via a channel.
class ChannelResponse {
  /// Text payload to deliver to the recipient.
  ///
  /// When [structuredPayload] is present, this should contain the preferred
  /// plain-text fallback for channels that cannot render structured content.
  final String text;

  /// Filesystem paths or logical handles for media attachments.
  final List<String> mediaAttachments;

  /// Opaque metadata preserved between formatting and delivery.
  final Map<String, dynamic> metadata;

  /// Optional channel-specific structured payload.
  ///
  /// Channels that support structured rendering can prefer this over [text].
  /// Other channels ignore it and continue sending [text]. The producer that
  /// builds the payload supplies [text] as its own delivery fallback; adapters
  /// do not re-derive one from the payload. An adapter handed a payload with an
  /// empty [text] may deliver a generic placeholder rather than nothing.
  final Map<String, dynamic>? structuredPayload;

  final bool Function()? _canDeliver;

  /// Whether this reply can still be emitted to its admitted destination.
  bool get mayDeliver => ChannelClaims.writerCurrent && (_canDeliver?.call() ?? true);

  /// Creates a channel response chunk ready for delivery.
  const new({
    required this.text,
    this.mediaAttachments = const [],
    this.metadata = const {},
    this.structuredPayload,
    bool Function()? canDeliver,
  }) : _canDeliver = canDeliver;
}

/// Metadata key used to retain the originating inbound message id per response.
const sourceMessageIdMetadataKey = 'sourceMessageId';

/// Metadata key an adapter stamps on an inbound [ChannelMessage] with the id of
/// the thread it belongs to.
///
/// [ChannelManager.deriveSessionKey] gives each thread its own session, and the
/// key is copied onto every reply to that message so the adapter can post it
/// into the same thread.
const threadIdMetadataKey = 'threadId';

/// Abstract base class for messaging channel integrations.
///
/// Concrete implementations (WhatsApp, Signal, Google Chat) extend this class.
abstract class Channel {
  /// Stable runtime name for this channel implementation.
  String get name;

  /// Transport type handled by this channel.
  ChannelType get type;

  /// Starts any long-lived resources required to receive or send messages.
  Future<void> connect();

  /// Sends [response] to the given channel-specific recipient identifier.
  Future<void> sendMessage(String recipientJid, ChannelResponse response);

  /// Attempts to show a typing indicator for [recipientJid].
  ///
  /// The default implementation is a no-op for integrations without typing support.
  Future<void> startTyping(String recipientJid) async {}

  /// Starts typing for the actual turn, including the message a threaded reply targets.
  Future<void> startReplyTyping(String recipientJid, ChannelMessage message) => startTyping(recipientJid);

  /// Attempts to clear the typing indicator for [recipientJid].
  ///
  /// The default implementation is a no-op for integrations without typing support.
  Future<void> stopTyping(String recipientJid) async {}

  /// Returns `true` when this channel is responsible for [jid].
  bool ownsJid(String jid);

  /// Releases resources and stops any long-lived channel connections.
  Future<void> disconnect();

  /// The declaration that this channel threads, or `null` when it does not.
  ///
  /// Its presence is the only answer to whether the channel can hold a thread
  /// binding; it does not depend on the channel being connected.
  ThreadedNotifications? get threadedNotifications => null;

  /// Whether [sendMessage] delivers [ChannelResponse.mediaAttachments].
  ///
  /// Callers with a file to send skip a channel that answers `false`. A channel
  /// that answers `true` throws from [sendMessage] when a file does not send.
  bool get sendsFiles => false;

  /// Format raw agent output for this channel's delivery requirements.
  /// Default: wrap in a single [ChannelResponse].
  List<ChannelResponse> formatResponse(String text) => [ChannelResponse(text: text)];
}
