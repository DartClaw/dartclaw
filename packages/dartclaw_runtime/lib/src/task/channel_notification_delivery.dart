import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:logging/logging.dart';

import '../knowledge/source_link_sharing.dart';
import 'channel_work_authority.dart';

/// The page at [path] on the deployment's public [baseUrl], or `null` when it declares none.
String? publicPageUrl(String? baseUrl, String path) {
  final base = baseUrl?.trim();
  if (base == null || base.isEmpty) return null;
  return '${base.endsWith('/') ? base.substring(0, base.length - 1) : base}$path';
}

/// Delivers channel notifications for both notification subscribers: plain text,
/// or through a channel's [ThreadedNotifications] with the failure handling both
/// share.
///
/// A delivery never throws and never blocks its caller on a refusal. Warnings
/// that would repeat for every post of one subject (a run, a task) are logged
/// once until [forget] is called for it. Every post that lands is logged at
/// INFO with its subject ID, event kind, event time and the time since the
/// event, which is how the five-second posting bound is measured.
class ChannelNotificationDelivery {
  static final _log = Logger('ChannelNotificationDelivery');

  final ChannelClaims? claims;

  new({
    this.claims,
    ChannelWorkAuthority authority = const ChannelWorkAuthority.unavailable(),
    SourceLinkSharing? sourceLinks,
  }) : _authority = authority,
       _sourceLinks = sourceLinks;

  final ChannelWorkAuthority _authority;
  final SourceLinkSharing? _sourceLinks;
  final Set<String> _warned = {};

  /// Reuses the loaded origin and its live check throughout a queued send or edit.
  ({Channel channel, ChannelActionRoute route, bool Function() canDeliver})? originRoute(
    ChannelManager channels,
    RunOrigin origin,
    String subject,
  ) {
    final chat = origin.chat;
    final channel = channels.channels.where((item) => item.type.name == chat?.channelType).firstOrNull;
    bool canDeliver() => _authority.isCurrent(origin);
    if (chat == null ||
        channel == null ||
        (origin.threadId != null && channel.threadedNotifications == null) ||
        !canDeliver()) {
      if (_warned.add('$subject|origin')) {
        _log.warning('Delivery refused for $subject: original conversation unavailable');
      }
      return null;
    }
    return (
      channel: channel,
      route: (channelType: chat.channelType, recipientId: chat.recipientId, threadId: origin.threadId),
      canDeliver: canDeliver,
    );
  }

  /// Carries the existing response through the last authorization check at the transport.
  ChannelResponse guard(ChannelResponse response, bool Function() canDeliver, {AllowlistRowRef? recipient}) =>
      ChannelResponse(
        text: _sourceLinks?.filter(response.text, recipient) ?? response.text,
        mediaAttachments: response.mediaAttachments,
        metadata: response.metadata,
        structuredPayload: switch (response.structuredPayload) {
          final payload? => _sourceLinks?.filterPayload(payload, recipient) ?? payload,
          null => null,
        },
        canDeliver: () => response.mayDeliver && canDeliver(),
      );

  /// Sends a budget, loop, or feedback message through the same confined route as work notices.
  Future<void> sendTextToOrigin(
    ChannelManager channels,
    RunOrigin origin,
    String text,
    String subject, {
    bool Function()? stillActive,
  }) async {
    final destination = originRoute(channels, origin, subject);
    if (destination == null) return;
    final (:channel, :route, :canDeliver) = destination;
    try {
      final thread = route.threadId;
      var part = 0;
      for (final chunk in channel.formatResponse(_sourceLinks?.filter(text, origin.admittingRow) ?? text)) {
        final response = guard(
          chunk,
          () => (stillActive?.call() ?? true) && canDeliver(),
          recipient: origin.admittingRow,
        );
        if (!response.mayDeliver) {
          _warnOnce(subject, 'origin', channel, route.recipientId, null, refused: true);
          return;
        }
        final key = [subject, part++];
        final target = [channel.type.name, route.recipientId, thread, response.text];
        final accepted = await ChannelClaims.send(
          channels.queue.claims,
          key,
          target,
          () => response.mayDeliver,
          () async {
            if (thread == null) {
              await channel.sendMessage(route.recipientId, response);
              return response.mayDeliver;
            }
            final post = await channel.threadedNotifications!.sendToThread(
              route.recipientId,
              response,
              threadId: thread,
            );
            if (post?.threadId != thread) return false;
            ChannelClaims.received(post!.messageId);
            return true;
          },
        );
        if (accepted != true) {
          _warnOnce(subject, 'origin', channel, route.recipientId, null, refused: !response.mayDeliver);
          return;
        }
      }
    } catch (error) {
      _warnOnce(subject, 'origin', channel, route.recipientId, error);
    }
  }

  Future<T?> _post<T>(
    Channel channel,
    String recipientId,
    String? thread,
    ChannelNotification notification,
    ChannelResponse response,
    Future<T> Function() invoke,
  ) => ChannelClaims.send(
    claims,
    [notification.kind.name, notification.id, notification.status, notification.updatedAt?.toUtc().toIso8601String()],
    [channel.type.name, recipientId, thread, response.text],
    () => response.mayDeliver,
    invoke,
  );

  /// Sends the plain text of [notification] to [recipientId].
  Future<void> sendPlain(
    Channel channel,
    String recipientId,
    ChannelNotification notification, {
    required String subject,
  }) {
    return sendRendered(
      channel,
      recipientId,
      guard(ChannelResponse(text: notification.text), () => true),
      notification: notification,
      subject: subject,
    );
  }

  /// Sends an already rendered [response] of [notification] to [recipientId] outside any thread.
  Future<void> sendRendered(
    Channel channel,
    String recipientId,
    ChannelResponse response, {
    required ChannelNotification notification,
    required String subject,
  }) async {
    try {
      if (response.mayDeliver) {
        await _post(
          channel,
          recipientId,
          null,
          notification,
          response,
          () => channel.sendMessage(recipientId, response),
        );
      }
      if (response.mayDeliver) {
        _logPosted(channel, recipientId, notification);
      } else {
        _warnOnce(subject, 'recipient', channel, recipientId, null, refused: true);
      }
    } catch (error) {
      _log.warning('Failed to notify ${channel.type.name} recipient $recipientId for $subject (${error.runtimeType})');
    }
  }

  /// Opens a new thread for [subject] with [response], returning where it landed.
  ///
  /// Installed deliveries with missing receipts require reconciliation. Only the standalone transport
  /// retries as text when the thread identity is unavailable.
  Future<ThreadedPost?> sendInNewThread(
    Channel channel,
    ThreadedNotifications threads,
    String recipientId,
    ChannelResponse response, {
    required ChannelNotification notification,
    required String threadKey,
    required String subject,
  }) async {
    Object? failure;
    try {
      final post = await _post(
        channel,
        recipientId,
        threadKey,
        notification,
        response,
        () => threads.sendToNewThread(recipientId, response, threadKey: threadKey),
      );
      if (post != null) {
        _logPosted(channel, recipientId, notification);
        return post;
      }
    } catch (error) {
      failure = error;
    }
    _warnOnce(subject, 'new thread', channel, recipientId, failure);
    if (claims != null) return null;
    await sendRendered(
      channel,
      recipientId,
      ChannelResponse(text: response.text, canDeliver: () => response.mayDeliver),
      notification: notification,
      subject: subject,
    );
    return null;
  }

  /// Sends [response] into the existing thread [threadId], returning where it
  /// landed, or `null` when the send failed.
  ///
  /// A failed send is dropped, never repeated as a plain message, and logged
  /// once for [subject].
  Future<ThreadedPost?> sendInThread(
    Channel channel,
    ThreadedNotifications threads,
    String recipientId,
    ChannelResponse response, {
    required ChannelNotification notification,
    required String threadId,
    required String subject,
  }) async {
    Object? failure;
    if (!response.mayDeliver) {
      _warnOnce(subject, 'thread', channel, recipientId, null, refused: true);
      return null;
    }
    try {
      final post = await _post(
        channel,
        recipientId,
        threadId,
        notification,
        response,
        () => threads.sendToThread(recipientId, response, threadId: threadId),
      );
      if (post != null && post.threadId == threadId) {
        _logPosted(channel, recipientId, notification);
        return post;
      }
    } catch (error) {
      failure = error;
    }
    _warnOnce(subject, 'thread', channel, recipientId, failure, refused: !response.mayDeliver);
    return null;
  }

  void _logPosted(Channel channel, String recipientId, ChannelNotification notification) {
    final eventAt = notification.updatedAt;
    final timing = eventAt == null
        ? ''
        : ' (event at ${eventAt.toUtc().toIso8601String()}, ${DateTime.now().difference(eventAt).inMilliseconds} ms after)';
    _log.info(
      'Posted ${notification.kind.name} ${notification.id} ${notification.status} to '
      '${channel.type.name} $recipientId$timing',
    );
  }

  /// Lets the next miss for [subject] log again.
  void forget(String subject) => _warned.removeWhere((key) => key.startsWith('$subject|'));

  void _warnOnce(
    String subject,
    String what,
    Channel channel,
    String recipientId,
    Object? failure, {
    bool refused = false,
  }) {
    if (!_warned.add('$subject|$what')) return;
    final cause = refused
        ? 'original conversation unavailable'
        : failure == null
        ? 'the channel did not confirm delivery'
        : 'failed (${failure.runtimeType})';
    _log.warning('Could not post $subject to $what in ${channel.type.name} $recipientId ($cause)');
  }
}
