import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../auth/request_auth_context.dart';
import '../conversation/session_findings.dart';
import '../web/web_utils.dart' show handledNotFoundContextKey;
import 'api_helpers.dart';

void registerSessionSummaryRoutes(Router router, SessionFindings service) {
  final guarded = const Pipeline()
      .addMiddleware(
        (inner) => (request) {
          if (!requestHasAdminAccess(request)) {
            return errorResponse(403, 'SUMMARY_FORBIDDEN', 'Session summary requires operator access');
          }
          return inner(request);
        },
      )
      .addMiddleware(
        (inner) =>
            (request) async => (await inner(request)).change(headers: {'cache-control': 'no-store'}),
      )
      .addHandler((request) async {
        final path = request.params;
        final id = path['id']!;
        final summaryId = path['summary'];
        final original = path['original'];
        final review = path['review'];
        if (request.method == 'POST') {
          if (review != null) return respondToMemoryReviewDecision(request, service, id, review);
          final result = await service.prepare(id);
          return jsonResponse(200, {'status': result.status.name, 'summary': result.summary?.toJson()});
        }
        if (original != null) {
          final source = review == null
              ? await service.openSource(id, summaryId!, original)
              : await service.openReviewSource(id, review, original);
          final raw = request.url.queryParameters['offset'];
          final offset = raw == null ? null : int.tryParse(raw);
          if (source == null || raw != null && (offset == null || offset < 0 || offset > source.text.length)) {
            return _unavailable();
          }
          return jsonResponse(200, source.excerpt(offset ?? SessionFindings.excerptOffset(source)));
        }
        if (review != null) {
          final detail = await service.reviewDetail(id, review);
          return detail == null
              ? jsonResponse(404, const {
                  'status': 'unavailable',
                  'message': 'Review unavailable',
                }).change(context: const {handledNotFoundContextKey: true})
              : jsonResponse(200, detail);
        }
        final summary = await service.openSummary(id, summaryId!);
        return summary == null ? _unavailable() : jsonResponse(200, summary.toJson());
      });
  const base = '/api/sessions/<id>/summary';
  router.post(base, guarded);
  router.get('$base/<summary>', guarded);
  router.get('$base/<summary>/sources/<original>', guarded);
  router.get('/api/sessions/<id>/private-reviews/<review>', guarded);
  router.post('/api/sessions/<id>/private-reviews/<review>/decision', guarded);
  router.get('/api/sessions/<id>/private-reviews/<review>/sources/<original>', guarded);
}

Future<Response> respondToMemoryReviewDecision(
  Request request,
  SessionFindings service,
  String id,
  String reviewId, {
  String? principal,
}) async {
  if (!requestHasAdminAccess(request)) return jsonResponse(403, const {'status': 'unavailable'});
  final decoded = await readJsonObject(request, maxBytes: 1024);
  if (decoded.error != null) return decoded.error!;
  final value = decoded.value!;
  final action = MemoryReviewAction.values.where((action) => action.name == value['action']).firstOrNull;
  final decision = value['decision'];
  if (value.length != 2 || action == null || decision is! String) {
    return jsonResponse(400, const {'status': 'invalid'});
  }
  final result = await service.decideReview(id, reviewId, action, decision, principal: principal);
  return jsonResponse(
    _memoryReviewStatusCode(result.status),
    result.toJson(),
  ).change(headers: {'cache-control': 'no-store'});
}

int _memoryReviewStatusCode(MemoryReviewStatus status) => switch (status) {
  MemoryReviewStatus.unavailable => 404,
  MemoryReviewStatus.sourceChanged || MemoryReviewStatus.baseChanged || MemoryReviewStatus.invalid => 409,
  MemoryReviewStatus.outcomeUnknown => 503,
  _ => 200,
};

Response _unavailable() => errorResponse(
  404,
  'SUMMARY_UNAVAILABLE',
  'That summary or source is no longer available',
).change(context: const {handledNotFoundContextKey: true});
