import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'package:dartclaw_core/dartclaw_core.dart';

import 'api_helpers.dart';

final _log = Logger('ReviewFeedbackRoutes');

/// Creates a [Router] serving `GET /api/feedback`, the review feedback record newest first.
///
/// Query: `projectId`, `taskId`, `runId`, `stepId`, `resolution`, `resolverKind`, `since`, `until` (ISO-8601,
/// inclusive), `limit` (default 50, at most 500) and `offset`. An invalid value answers 400 `INVALID_PARAM` naming the
/// field before the record is read.
Router reviewFeedbackRoutes(ReviewFeedbackRepository feedback) {
  final router = Router();

  router.get('/api/feedback', (Request request) async {
    final params = request.url.queryParameters;
    Response invalid(String field, String message) => errorResponse(400, 'INVALID_PARAM', message, {'field': field});

    ReviewFeedbackResolution? resolution;
    if (params['resolution'] case final raw?) {
      resolution = ReviewFeedbackResolution.tryParse(raw);
      if (resolution == null) {
        final allowed = ReviewFeedbackResolution.values.map((value) => value.wireName).join(', ');
        return invalid('resolution', 'resolution must be one of: $allowed');
      }
    }
    ReviewResolverKind? resolverKind;
    if (params['resolverKind'] case final raw?) {
      resolverKind = ReviewResolverKind.tryParse(raw);
      if (resolverKind == null) {
        final allowed = ReviewResolverKind.values.map((value) => value.name).join(', ');
        return invalid('resolverKind', 'resolverKind must be one of: $allowed');
      }
    }
    final times = <String, DateTime?>{};
    for (final field in const ['since', 'until']) {
      final raw = params[field];
      if (raw == null) continue;
      final parsed = DateTime.tryParse(raw);
      if (parsed == null) return invalid(field, '$field must be a valid ISO 8601 date-time');
      times[field] = parsed;
    }
    final paging = <String, int>{'limit': 50, 'offset': 0};
    for (final field in paging.keys.toList()) {
      final raw = params[field];
      if (raw == null) continue;
      final parsed = int.tryParse(raw);
      if (parsed == null || parsed < 0) return invalid(field, '$field must be a non-negative integer');
      paging[field] = parsed;
    }

    try {
      final rows = await feedback.list(
        ReviewFeedbackFilter(
          projectId: params['projectId'],
          taskId: params['taskId'],
          runId: params['runId'],
          stepId: params['stepId'],
          resolution: resolution,
          resolverKind: resolverKind,
          since: times['since'],
          until: times['until'],
        ),
        limit: paging['limit']!.clamp(0, 500),
        offset: paging['offset']!,
      );
      return Response.ok(
        jsonEncode({'feedback': rows.map((row) => row.toJson()).toList()}),
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    } catch (e, st) {
      _log.warning('Review feedback query failed', e, st);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to query review feedback');
    }
  });

  return router;
}
