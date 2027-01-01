import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show SessionType;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../auth/request_auth_context.dart';
import '../conversation/conversation_service.dart';
import '../turn_manager.dart' show TurnManager, presentContextTelemetry;
import 'api_helpers.dart';
import 'session_routes_support.dart' show ModelCatalogueLookup, effectiveContextView, noModelCatalogues;

void registerSessionConversationRoutes(
  Router router, {
  required SessionService sessions,
  required ConversationService conversation,
  required TurnManager turns,
  ProjectService? projects,
  Map<String, EffectiveContextCapabilities> contextCapabilities = const {},
  ModelCatalogueLookup modelCatalogues = noModelCatalogues,
  String defaultProvider = 'claude',
}) {
  router.get('/api/sessions/<id>/conversation-state', (Request request, String id) async {
    if (!requestHasAdminAccess(request)) {
      return errorResponse(403, 'CONVERSATION_FORBIDDEN', 'Conversation state requires operator/admin access');
    }
    final view = request.url.queryParameters['view'];
    if (view != null && view != 'current') return errorResponse(400, 'INVALID_INPUT', 'view must be current');
    final currentOnly = view != null;
    final session = await sessions.getSession(id);
    if (session == null) {
      return errorResponse(404, 'SESSION_NOT_FOUND', 'Session not found');
    }
    final state = await conversation.snapshot(id, currentOnly: currentOnly);
    // Finding the latest visible message reads the whole transcript.
    final latest = currentOnly ? null : (await conversation.visibleMessages(id)).lastOrNull;
    final status = turns.turnStatus(id);
    return jsonResponse(200, {
      ..._snapshotJson(
        id,
        state,
        currentOnly: currentOnly,
        effectiveContext: await effectiveContextView(
          session,
          state,
          projects,
          defaultProvider,
          contextCapabilities,
          catalogues: modelCatalogues,
          ownerWorkspaceDir: conversation.ownerWorkspaceDir,
        ),
      ),
      'activity': {
        'origin': session.channelKey ?? session.type.name,
        'ordinary_controls': session.type == SessionType.user || session.type == SessionType.main,
        if (!currentOnly) ...{'message_id': latest?.id, 'message_cursor': latest?.cursor ?? 0},
        'turn': status.toJson(),
      },
    });
  });

  router.patch('/api/sessions/<id>/context', (Request request, String id) async {
    try {
      if (!requestHasAdminAccess(request)) {
        return errorResponse(403, 'CONVERSATION_FORBIDDEN', 'Context mutation requires operator/admin access');
      }
      final body = await readJsonObject(request);
      if (body.error != null) return errorResponse(400, 'INVALID_INPUT', 'JSON body must be an object');
      final value = body.value!;
      if (value['conversation_revision'] is! int ||
          !value.containsKey('project_id') ||
          (value['project_id'] != null && value['project_id'] is! String) ||
          value['directory'] is! String ||
          value['provider'] is! String) {
        return errorResponse(
          400,
          'INVALID_INPUT',
          'conversation_revision, project_id, directory, and provider are required',
        );
      }
      final state = await conversation.updateContext(
        sessionId: id,
        expectedRevision: value['conversation_revision'] as int,
        projectId: value['project_id'] as String?,
        directory: value['directory'] as String,
        provider: value['provider'] as String,
        model: value['model'] as String?,
        effort: value['effort'] as String?,
        attachments: _objects(value['attachments']),
        references: _objects(value['references']),
      );
      final session = await sessions.getSession(id);
      if (session == null) return errorResponse(404, 'SESSION_NOT_FOUND', 'Session not found');
      final snapshot = presentContextTelemetry(state, id, turns);
      return jsonResponse(
        200,
        _snapshotJson(
          id,
          snapshot,
          effectiveContext: await effectiveContextView(
            session,
            snapshot,
            projects,
            defaultProvider,
            contextCapabilities,
            catalogues: modelCatalogues,
            ownerWorkspaceDir: conversation.ownerWorkspaceDir,
          ),
        ),
      );
    } on ConversationMutationException catch (error) {
      return _mutationError(error);
    } on TypeError {
      return errorResponse(400, 'INVALID_INPUT', 'model and effort must be strings or null');
    }
  });

  router.patch('/api/sessions/<id>/queue/<queueId>', (Request request, String id, String queueId) async {
    try {
      if (!requestHasAdminAccess(request)) {
        return errorResponse(403, 'CONVERSATION_FORBIDDEN', 'Queue mutation requires operator/admin access');
      }
      final body = await readJsonObject(request);
      if (body.error != null) return errorResponse(400, 'INVALID_INPUT', 'JSON body must be an object');
      final value = body.value!;
      final expectedRevision = value['conversation_revision'];
      final revisionId = value['revision_id'];
      final message = value['message'];
      if (expectedRevision is! int || revisionId is! String || message is! String) {
        return errorResponse(400, 'INVALID_INPUT', 'conversation_revision, revision_id, and message are required');
      }
      final result = await conversation.editQueueItem(
        sessionId: id,
        queueId: queueId,
        expectedRevision: expectedRevision,
        revisionId: revisionId,
        message: message,
        attachments: _objects(value['attachments']),
        references: _objects(value['references']),
      );
      return jsonResponse(200, result.toJson());
    } on ConversationMutationException catch (error) {
      return _mutationError(error);
    }
  });

  router.delete('/api/sessions/<id>/queue/<queueId>', (Request request, String id, String queueId) async {
    try {
      if (!requestHasAdminAccess(request)) {
        return errorResponse(403, 'CONVERSATION_FORBIDDEN', 'Queue mutation requires operator/admin access');
      }
      final body = await readJsonObject(request);
      if (body.error != null || body.value?['conversation_revision'] is! int) {
        return errorResponse(400, 'INVALID_INPUT', 'conversation_revision is required');
      }
      final result = await conversation.removeQueueItem(
        sessionId: id,
        queueId: queueId,
        expectedRevision: body.value!['conversation_revision'] as int,
      );
      return jsonResponse(200, result.toJson());
    } on ConversationMutationException catch (error) {
      return _mutationError(error);
    }
  });

  router.post('/api/sessions/<id>/queue/release', (Request request, String id) async {
    try {
      if (!requestHasAdminAccess(request)) {
        return errorResponse(403, 'CONVERSATION_FORBIDDEN', 'Queue release requires operator/admin access');
      }
      final body = await readJsonObject(request);
      if (body.error != null || body.value?['conversation_revision'] is! int) {
        return errorResponse(400, 'INVALID_INPUT', 'conversation_revision is required');
      }
      final result = await conversation.releaseNext(
        sessionId: id,
        expectedRevision: body.value!['conversation_revision'] as int,
      );
      return jsonResponse(202, result.toJson());
    } on ConversationMutationException catch (error) {
      return _mutationError(error);
    }
  });

  router.post('/api/sessions/<id>/steer', (Request request, String id) async {
    try {
      if (!requestHasAdminAccess(request)) {
        return errorResponse(403, 'CONVERSATION_FORBIDDEN', 'Steer requires operator/admin access');
      }
      final session = await sessions.getSession(id);
      if (session == null) return errorResponse(404, 'SESSION_NOT_FOUND', 'Session not found');
      if (session.type != SessionType.user && session.type != SessionType.main) {
        return errorResponse(409, 'STEER_UNSUPPORTED', 'Steer is available only for ordinary conversations');
      }
      final body = await readJsonObject(request);
      if (body.error != null) return errorResponse(400, 'INVALID_INPUT', 'JSON body must be an object');
      final value = body.value!;
      if (value['turn_id'] is! String ||
          value['conversation_revision'] is! int ||
          value['submission_id'] is! String ||
          value['revision_id'] is! String ||
          value['message'] is! String) {
        return errorResponse(
          400,
          'INVALID_INPUT',
          'turn_id, conversation_revision, submission_id, revision_id, and message are required',
        );
      }
      final message = (value['message'] as String).trim();
      if (message.isEmpty) return errorResponse(400, 'INVALID_INPUT', 'message must not be empty');
      final result = await conversation.steer(
        sessionId: id,
        turnId: value['turn_id'] as String,
        expectedRevision: value['conversation_revision'] as int,
        submissionId: value['submission_id'] as String,
        revisionId: value['revision_id'] as String,
        message: message,
        attachments: _objects(value['attachments']),
        references: _objects(value['references']),
      );
      return jsonResponse(202, result.toJson());
    } on ConversationMutationException catch (error) {
      return _mutationError(error);
    }
  });
}

Response _mutationError(ConversationMutationException error) => errorResponse(
  error.statusCode,
  error.code,
  error.message,
  {if (error.current != null) 'current': _snapshotJson('', error.current!)},
);

List<Map<String, dynamic>> _objects(Object? value) {
  if (value == null) return const [];
  if (value is! List) throw const ConversationMutationException(400, 'INVALID_INPUT', 'Expected a JSON array');
  return value
      .map((item) {
        if (item is! Map) throw const ConversationMutationException(400, 'INVALID_INPUT', 'Expected JSON objects');
        return Map<String, dynamic>.from(item);
      })
      .toList(growable: false);
}

/// [currentOnly] drops settled work and history that [state] may still hold:
/// a dispatch view keeps the latest settled submission, and a file-backed session keeps everything.
Map<String, Object> _snapshotJson(
  String sessionId,
  ConversationState state, {
  Map<String, dynamic>? effectiveContext,
  bool currentOnly = false,
}) => {
  if (sessionId.isNotEmpty) 'session_id': sessionId,
  'revision': state.revision,
  'submissions': [
    for (final submission in state.submissions)
      if (!currentOnly || !submission.workState.isTerminal) submission.toJson(),
  ],
  'queue': [
    for (final submission in state.queue)
      if (!currentOnly || !submission.workState.isTerminal) submission.toJson(),
  ],
  'records': [
    for (final record in state.records)
      if (!currentOnly || record.isPendingApproval) record.toJson(),
  ],
  if (!currentOnly) 'branches': state.branches.map((branch) => branch.toJson()).toList(growable: false),
  if (state.currentContext != null) 'current_context': state.currentContext!.toJson(),
  if (state.nextContext != null) 'next_context': state.nextContext!.toJson(),
  if (state.telemetry != null) 'telemetry': state.telemetry!.toJson(),
  'effective_context': ?effectiveContext,
};
