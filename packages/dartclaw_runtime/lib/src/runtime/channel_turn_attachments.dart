import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart'
    show ChannelAttachment, ChannelClaims, ChannelMessage, MessageService, admittedRequestIdKey;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Message;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../conversation/admitted_exchanges.dart';
import '../conversation/turn_attachments.dart';
import '../conversation/turn_completion.dart';

final _log = Logger('ChannelTurnAttachments');

/// Stages [attachments] into [sessionId]'s `attachments/` directory in the web composer's on-disk form.
///
/// Returns each staged file as a resolved attachment (with inlined text where the type allows it). A file that cannot
/// be staged is logged and skipped: the turn still runs on the message text.
Future<List<Map<String, dynamic>>> stageChannelAttachments(
  MessageService messages,
  String sessionId,
  List<ChannelAttachment> attachments, {
  String? sender,
  String? scope,
  String? source,
}) async {
  if (attachments.isEmpty) return const [];
  final directory = p.join(messages.baseDir, sessionId, 'attachments');
  final staged = <Map<String, dynamic>>[];
  for (final attachment in attachments) {
    final id = const Uuid().v4();
    try {
      final metadata = stagedAttachmentMetadata(
        id: id,
        filename: attachment.filename,
        mediaType: attachment.mediaType,
        bytes: attachment.bytes,
        owner: 'accepted',
      );
      if (messages.conversations?.attachments case final store?) {
        await store.stage(sessionId, {
          ...metadata,
          'senderId': ?sender,
          'scope': ?scope,
          'sourceId': ?source,
        }, attachment.bytes);
        staged.add(metadata);
      } else {
        await writeStagedAttachment(directory, metadata, attachment.bytes);
        staged.add({...await readStagedAttachment(directory, id), 'state': 'accepted'});
      }
    } catch (error) {
      if (messages.conversations != null) rethrow;
      _log.warning('Could not stage a channel attachment for session $sessionId (${error.runtimeType})');
    }
  }
  return staged;
}

/// Metadata from the admitting sender and staged attachment manifest.
String? channelMessageMetadata(
  String? senderId,
  String? senderDisplayName,
  List<Map<String, dynamic>> staged, {
  List<Map<String, dynamic>> channelSources = const [],
}) {
  final metadata = <String, dynamic>{
    'senderId': ?senderId,
    'senderDisplayName': ?senderDisplayName,
    if (staged.isNotEmpty) ...{'richInput': true, 'attachments': staged},
    if (channelSources.isNotEmpty) 'channelSources': channelSources,
  };
  return metadata.isEmpty ? null : jsonEncode(metadataWithoutAttachmentContent(metadata));
}

/// Stages each source separately so its manifest keeps the right files even if one fails to stage.
Future<({List<Map<String, dynamic>> attachments, List<Map<String, dynamic>> sources})> stageChannelSources(
  MessageService messages,
  String sessionId,
  List<ChannelMessage> originals,
  List<ChannelAttachment> attachments, {
  String? sender,
  String? scope,
}) async {
  if (originals.isEmpty) {
    return (
      attachments: await stageChannelAttachments(messages, sessionId, attachments, sender: sender, scope: scope),
      sources: const <Map<String, dynamic>>[],
    );
  }
  final staged = <Map<String, dynamic>>[];
  final sources = <Map<String, dynamic>>[];
  for (final original in originals) {
    final files =
        ChannelClaims.staged(original) ??
        await stageChannelAttachments(
          messages,
          sessionId,
          original.attachments,
          sender: original.senderJid,
          scope: scope,
          source: original.id,
        );
    staged.addAll(files);
    sources.add(
      metadataWithoutAttachmentContent({
        'id': original.id,
        'text': original.text,
        'senderId': original.senderJid,
        'senderDisplayName': ?original.senderDisplayName,
        'attachments': files,
      }),
    );
  }
  return (attachments: staged, sources: sources);
}

/// Frames the admitted request and its staged attachments. The runner selects prior exchanges.
Future<Map<String, dynamic>> channelTurnEntry(
  MessageService messages, {
  required Message active,
  required List<Map<String, dynamic>> staged,
  required String? replayScope,
}) async {
  final directory = p.join(messages.baseDir, active.sessionId, 'attachments');
  if (messages.conversations?.attachments case final store?) {
    staged = [for (final file in staged) await readProtectedAttachment(store, active.sessionId, file['id'] as String)];
  }
  final activeEntry = admittedUserEntry(active, staged: staged, channel: true);
  final images = await turnImages(directory, staged);
  return {
    ...activeEntry,
    admittedRequestIdKey: active.id,
    channelReplayScopeKey: ?replayScope,
    if (images.isNotEmpty) 'images': images,
  };
}
