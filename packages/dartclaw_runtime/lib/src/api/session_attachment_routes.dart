import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:uuid/uuid.dart';

import '../session/session_display_title.dart';
import '../concurrency/session_mutation_coordinator.dart';
import '../conversation/admitted_exchanges.dart';
import '../conversation/conversation_service.dart';
import '../conversation/turn_attachments.dart';
import 'api_helpers.dart';
import 'reference_suggestions.dart';
import 'session_routes_support.dart';

final _log = Logger('SessionAttachmentRoutes');
const _maxAttachmentBytes = 10 * 1024 * 1024;
const _maxAttachmentJsonBytes = 15 * 1024 * 1024;

/// Owns the bounded, process-only attachment bytes for temporary sessions.
final class ProcessAttachmentOwner {
  final Map<String, Map<String, ({Map<String, dynamic> metadata, List<int> bytes})>> _sessions = {};

  void put(String sessionId, Map<String, dynamic> metadata, List<int> bytes) {
    final entries = _sessions.putIfAbsent(sessionId, () => {});
    if (entries.length >= 20) throw StateError('Temporary attachment capacity reached');
    entries[metadata['id'] as String] = (metadata: Map.unmodifiable(metadata), bytes: List.unmodifiable(bytes));
  }

  bool remove(String sessionId, String attachmentId) => _sessions[sessionId]?.remove(attachmentId) != null;

  void clearSession(String sessionId) => _sessions.remove(sessionId);

  bool contains(String sessionId, String attachmentId) => _sessions[sessionId]?.containsKey(attachmentId) ?? false;

  Map<String, dynamic>? resolve(String sessionId, String attachmentId) {
    final entry = _sessions[sessionId]?[attachmentId];
    if (entry == null) return null;
    return {...entry.metadata, 'bytes': entry.bytes};
  }

  void copy(String sourceSessionId, String destinationSessionId, List<String> ids) {
    final source = _sessions[sourceSessionId];
    final entries = [
      for (final id in ids) source?[id] ?? (throw StateError('Temporary attachment $id is unavailable')),
    ];
    final destination = _sessions.putIfAbsent(destinationSessionId, () => {});
    if ({...destination.keys, ...ids}.length > 20) throw StateError('Temporary attachment capacity reached');
    for (var index = 0; index < ids.length; index++) {
      final entry = entries[index];
      destination[ids[index]] = (metadata: Map.unmodifiable({...entry.metadata, 'owner': 'draft'}), bytes: entry.bytes);
    }
  }
}

/// Registers session attachment-upload and reference-lookup endpoints.
///
/// Routes registered:
/// - `POST /api/sessions/<id>/attachments` — upload an attachment.
/// - `GET  /api/sessions/<id>/attachments/limits` — return the authoritative upload limits.
/// - `DELETE /api/sessions/<id>/attachments/<attachmentId>` — remove an unaccepted attachment.
/// - `GET  /api/sessions/<id>/references` — reference autocomplete suggestions.
void registerSessionAttachmentRoutes(
  Router router, {
  required SessionService sessions,
  required MessageService messages,
  required SessionMutationCoordinator sessionMutations,
  required ConversationService conversation,
  ProjectService? projectService,
  AttachmentWriteFailpoint? failpoint,
  String Function()? attachmentIdFactory,
  required ProcessAttachmentOwner processAttachments,
}) {
  // POST /api/sessions/<id>/attachments
  router.post('/api/sessions/<id>/attachments', (Request request, String id) async {
    try {
      final lifetime = await sessionMutations.run(id, () async {
        if (await sessions.getSession(id) == null) return null;
        return (await sessions.getConversationState(id, withRecords: false)).lifetime;
      });
      if (lifetime == null) return errorResponse(404, 'SESSION_NOT_FOUND', 'Session not found');
      final parsed = await parseJsonObjectBody(request, maxBytes: _maxAttachmentJsonBytes);
      if (parsed.error != null) return parsed.error!;
      final metadata = _validateAttachmentPayload(parsed.json, attachmentIdFactory: attachmentIdFactory);
      if (metadata.error != null) return metadata.error!;

      return await sessionMutations.run(id, () async {
        final session = await sessions.getSession(id);
        if (session == null) return errorResponse(404, 'SESSION_NOT_FOUND', 'Session not found');
        final state = await sessions.getConversationState(id, withRecords: false);
        if (state.lifetime != lifetime) {
          return errorResponse(
            409,
            'STALE_CONVERSATION_LIFETIME',
            'Conversation was cleared before the file was accepted',
          );
        }
        if (session.type == SessionType.archive || state.clearing) {
          return errorResponse(409, 'ATTACHMENT_SESSION_UNAVAILABLE', 'Conversation is unavailable for new files');
        }
        final attachment = metadata.attachment!;
        final bytes = metadata.bytes!;
        if (session.retention == ConversationRetention.process) {
          if (sessions.temporaryEndState(id) != 'active') {
            return errorResponse(409, 'TEMPORARY_ENDING', 'Temporary conversation is ending');
          }
          processAttachments.put(id, attachment, bytes);
        } else if (messages.conversations?.attachments case final store?) {
          try {
            await store.stage(
              id,
              attachment,
              bytes,
              expectedLifetime: lifetime,
              afterWrite: failpoint == null ? null : (key) async => failpoint('attachment_data', key),
            );
          } on StateError catch (error) {
            return errorResponse(409, 'UNRESOLVED_ATTACHMENT', error.message);
          } on FileSystemException {
            return errorResponse(503, 'ATTACHMENT_STORAGE_UNAVAILABLE', 'Attachment storage unavailable');
          }
        } else {
          await writeStagedAttachment(
            p.join(messages.baseDir, id, 'attachments'),
            attachment,
            bytes,
            failpoint: failpoint,
          );
        }
        return jsonResponse(201, attachment);
      });
    } catch (e) {
      _log.warning('Failed to add attachment for $id: $e', e);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to add attachment');
    }
  });

  router.get('/api/sessions/<id>/attachments/limits', (Request request, String id) async {
    if (await sessions.getSession(id) == null) {
      return errorResponse(404, 'SESSION_NOT_FOUND', 'Session not found');
    }
    return jsonResponse(200, {'max_attachment_bytes': _maxAttachmentBytes});
  });

  router.delete('/api/sessions/<id>/attachments/<attachmentId>', (
    Request request,
    String id,
    String attachmentId,
  ) async {
    if (!isValidUuid(attachmentId)) {
      return errorResponse(400, 'INVALID_ATTACHMENT_ID', 'Attachment ID must be a lowercase UUID');
    }
    try {
      return await sessionMutations.run(id, () async {
        final session = await sessions.getSession(id);
        if (session == null) {
          return errorResponse(404, 'SESSION_NOT_FOUND', 'Session not found');
        }
        final state = await sessions.getConversationState(id, withRecords: false);
        final claimed = state.submissions.any(
          (submission) => submission.attachments.any((attachment) => attachment.id == attachmentId),
        );
        if (claimed ||
            selectAdmittedExchanges(await messages.getMessages(id)).any(
              (exchange) => originalAttachments(exchange.request).any((attachment) => attachment.id == attachmentId),
            )) {
          return errorResponse(409, 'ATTACHMENT_ACCEPTED', 'Accepted attachment cannot be removed from a draft');
        }
        if (session.retention == ConversationRetention.process) {
          if (!processAttachments.remove(id, attachmentId)) {
            return errorResponse(404, 'ATTACHMENT_NOT_FOUND', 'Attachment not found');
          }
          return jsonResponse(200, {'status': 'removed', 'id': attachmentId});
        }
        if (messages.conversations?.attachments case final store?) {
          if (!await store.discard(id, attachmentId, state.lifetime)) {
            return errorResponse(404, 'ATTACHMENT_NOT_FOUND', 'Attachment not found');
          }
          return jsonResponse(200, {'status': 'removed', 'id': attachmentId});
        }
        final directory = p.join(messages.baseDir, id, 'attachments');
        final metadata = File(p.join(directory, '$attachmentId.json'));
        final data = File(p.join(directory, '$attachmentId.data'));
        if (!metadata.existsSync() && !data.existsSync()) {
          return errorResponse(404, 'ATTACHMENT_NOT_FOUND', 'Attachment not found');
        }
        if (metadata.existsSync()) await metadata.delete();
        if (data.existsSync()) await data.delete();
        return jsonResponse(200, {'status': 'removed', 'id': attachmentId});
      });
    } catch (e) {
      _log.warning('Failed to remove attachment $attachmentId for $id: $e', e);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to remove attachment');
    }
  });

  // GET /api/sessions/<id>/references
  router.get('/api/sessions/<id>/references', (Request request, String id) async {
    try {
      final session = await sessions.getSession(id);
      if (session == null) {
        return errorResponse(404, 'SESSION_NOT_FOUND', 'Session not found');
      }
      final query = request.url.queryParameters['q']?.trim() ?? '';
      final context = await conversation.snapshot(id);
      final references = await _referenceSuggestions(
        sessions,
        projectService,
        query,
        referenceRoot: context.nextContext?.referenceRoot,
        projectId: context.nextContext?.projectId,
      );
      return jsonResponse(200, {'references': references});
    } catch (e) {
      _log.warning('Failed to lookup references for $id: $e', e);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to lookup references');
    }
  });
}

({Map<String, dynamic>? attachment, List<int>? bytes, Response? error}) _validateAttachmentPayload(
  Map<String, dynamic> json, {
  String Function()? attachmentIdFactory,
}) {
  final filename = trimmedOrNull(json['filename'] as String?);
  final mediaType = trimmedOrNull(json['mediaType'] as String?);
  final size = json['size'];
  final contentBase64 = trimmedOrNull(json['contentBase64'] as String?);
  if (filename == null || mediaType == null || size is! int || contentBase64 == null) {
    return (
      attachment: null,
      bytes: null,
      error: errorResponse(400, 'INVALID_ATTACHMENT', 'filename, mediaType, size, and contentBase64 are required'),
    );
  }
  if (size <= 0) {
    return (
      attachment: null,
      bytes: null,
      error: errorResponse(400, 'INVALID_ATTACHMENT', 'attachment must not be empty'),
    );
  }
  if (size > _maxAttachmentBytes) {
    return (
      attachment: null,
      bytes: null,
      error: errorResponse(413, 'ATTACHMENT_TOO_LARGE', 'attachment must not exceed 10 MiB'),
    );
  }
  final bytes = _decodeAttachmentBytes(contentBase64);
  if (bytes == null || bytes.length != size) {
    return (
      attachment: null,
      bytes: null,
      error: errorResponse(400, 'INVALID_ATTACHMENT', 'attachment content does not match declared size'),
    );
  }
  return (
    attachment: stagedAttachmentMetadata(
      id: attachmentIdFactory?.call() ?? const Uuid().v4(),
      filename: filename,
      mediaType: mediaType,
      bytes: bytes,
      owner: 'draft',
    ),
    bytes: bytes,
    error: null,
  );
}

List<int>? _decodeAttachmentBytes(String value) {
  try {
    return base64Decode(value);
  } on FormatException {
    return null;
  }
}

Future<List<Map<String, dynamic>>> _referenceSuggestions(
  SessionService sessions,
  ProjectService? projectService,
  String query, {
  String? referenceRoot,
  String? projectId,
}) async {
  final normalizedQuery = query.toLowerCase();
  bool matches(String value) => normalizedQuery.isEmpty || value.toLowerCase().contains(normalizedQuery);

  final references = <Map<String, dynamic>>[];
  final sessionList = await sessions.listSessions();
  for (final session in sessionList.take(20)) {
    final label = displaySessionTitle(session.title, session.type, emptyTitle: session.id);
    if (matches(label) || matches(session.id)) {
      references.add({'type': 'session', 'id': session.id, 'label': label});
    }
  }

  final projects = projectService == null ? const <Project>[] : await projectService.getAll();
  for (final project in projects.where((project) => project.id == projectId && project.id != '_local').take(20)) {
    if (matches(project.name) || matches(project.id)) {
      references.add({'type': 'project', 'id': project.id, 'label': project.name});
    }
  }

  final root = referenceRoot == null ? null : Directory(referenceRoot);
  if (root != null && await root.exists()) {
    references.addAll(await collectFileReferenceSuggestions(root, normalizedQuery));
  }

  for (final tool in const ['memory_search', 'memory_read', 'kg_query', 'kg_timeline', 'workflow']) {
    if (matches(tool)) {
      references.add({'type': 'tool', 'id': tool, 'label': tool});
    }
  }

  if (matches('MEMORY.md')) {
    references.add({'type': 'memory', 'id': 'MEMORY.md', 'label': 'MEMORY.md'});
  }

  return references;
}
