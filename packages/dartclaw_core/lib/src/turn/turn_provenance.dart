import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ChannelType;

import '../scoping/allowlist_row_ref.dart';

/// Where an agent turn came from, built by the host and never supplied by a model.
///
/// [surface] is a [ChannelType] name for a chat or web-chat turn, or `cron` for a scheduled prompt, which names the
/// job it fires in [jobId]. A turn with no [senderId] is not a channel turn (web chat, scheduled), so a sender gate
/// refuses or bypasses it by its own rule.
/// A [delegated] turn is autonomous work carrying its requester's identity, never a live message from that sender.
final class TurnProvenance {
  /// A chat-channel turn: [surface] and [channelType] both name [channelType].
  new channel({
    required ChannelType channelType,
    required this.sessionKey,
    this.recipientId,
    this.threadId,
    this.senderId,
    this.initiatingSenderId,
    this.admittingRow,
    this.requestId,
    this.workBindingProof,
    this.delegated = false,
  }) : surface = channelType.name,
       channelType = channelType.name,
       jobId = null;

  /// A web-chat turn: the session's own key and nothing channel-shaped.
  const new web({this.sessionKey})
    : surface = 'web',
      channelType = null,
      recipientId = null,
      threadId = null,
      senderId = null,
      initiatingSenderId = null,
      admittingRow = null,
      requestId = null,
      workBindingProof = null,
      delegated = false,
      jobId = null;

  /// A scheduled prompt turn fired for job [jobId].
  const new cron({required String this.jobId})
    : surface = 'cron',
      channelType = null,
      recipientId = null,
      threadId = null,
      sessionKey = null,
      senderId = null,
      initiatingSenderId = null,
      admittingRow = null,
      requestId = null,
      workBindingProof = null,
      delegated = false;

  /// A [ChannelType] name, or `cron`.
  final String surface;

  /// Channel type name of a chat turn.
  final String? channelType;

  /// Recipient the chat turn replies to.
  final String? recipientId;

  /// Thread within [recipientId], when the channel threads.
  final String? threadId;

  /// Key of the session the turn runs in.
  final String? sessionKey;

  /// Sender of the inbound chat message.
  final String? senderId;

  /// Original requester of a continuation whose feedback has no live channel sender.
  final String? initiatingSenderId;

  /// Loaded allowlist row that admitted the turn, if one matched.
  final AllowlistRowRef? admittingRow;

  /// Host-captured identity of the initiating channel message.
  final String? requestId;

  /// Host proof of the effective execution binding of the admitting channel.
  final String? workBindingProof;

  /// Whether a task or workflow step runs this turn on behalf of the requester [senderId] names, rather than
  /// the requester writing it live. Set only where the host builds a delegated turn's provenance.
  final bool delegated;

  /// Id of the scheduled job a `cron` turn fires for; null on every other surface.
  final String? jobId;

  @override
  bool operator ==(Object other) =>
      other is TurnProvenance &&
      other.surface == surface &&
      other.channelType == channelType &&
      other.recipientId == recipientId &&
      other.threadId == threadId &&
      other.sessionKey == sessionKey &&
      other.senderId == senderId &&
      other.initiatingSenderId == initiatingSenderId &&
      other.admittingRow == admittingRow &&
      other.requestId == requestId &&
      other.workBindingProof == workBindingProof &&
      other.delegated == delegated &&
      other.jobId == jobId;

  @override
  int get hashCode => Object.hash(
    surface,
    channelType,
    recipientId,
    threadId,
    sessionKey,
    senderId,
    initiatingSenderId,
    admittingRow,
    requestId,
    workBindingProof,
    delegated,
    jobId,
  );

  @override
  String toString() =>
      'TurnProvenance($surface, recipient: $recipientId, thread: $threadId, session: $sessionKey, sender: $senderId'
      '${admittingRow == null ? '' : ', admitting row: $admittingRow'}'
      '${delegated ? ', delegated' : ''}${jobId == null ? '' : ', job: $jobId'})';
}
