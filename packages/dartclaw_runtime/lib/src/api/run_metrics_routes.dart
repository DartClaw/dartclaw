import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../observability/run_metrics.dart';
import '../observability/run_metrics_query.dart';
import 'api_helpers.dart';

final _log = Logger('RunMetricsRoutes');

/// Creates a [Router] serving `GET /api/metrics/runs`, the run metrics report over one range.
///
/// Query: `since` and `until` (ISO-8601, inclusive; the last 30 days by default), `projectId`, `kind` (`task`,
/// `workflow` or `prompt_job`) and `workflow` (a definition name, implying kind `workflow`). An unknown kind, a
/// `workflow` beside another kind, an unparsable time or `since` after `until` answers 400 `INVALID_PARAM` naming the
/// field before the query runs.
Router runMetricsRoutes(RunMetricsQuery query) {
  final router = Router();

  router.get('/api/metrics/runs', (Request request) async {
    final params = request.url.queryParameters;
    Response invalid(String field, String message) => errorResponse(400, 'INVALID_PARAM', message, {'field': field});

    RunMetricsKind? kind;
    if (params['kind'] case final raw?) {
      kind = RunMetricsKind.tryParse(raw);
      if (kind == null) {
        return invalid(
          'kind',
          'kind must be one of: ${RunMetricsKind.values.map((value) => value.wireName).join(', ')}',
        );
      }
    }
    final workflow = _present(params['workflow']);
    if (workflow != null && kind != null && kind != RunMetricsKind.workflow) {
      return invalid(
        'workflow',
        'workflow selects workflow runs only and cannot be combined with kind ${kind.wireName}',
      );
    }
    final times = <String, DateTime>{};
    for (final field in const ['since', 'until']) {
      final raw = params[field];
      if (raw == null) continue;
      final parsed = DateTime.tryParse(raw);
      if (parsed == null) return invalid(field, '$field must be a valid ISO 8601 date-time');
      times[field] = parsed;
    }
    if ((times['since'], times['until']) case (final since?, final until?) when since.isAfter(until)) {
      return invalid('until', 'until must not be before since');
    }

    try {
      final report = await query.run(
        RunMetricsFilter(
          since: times['since'],
          until: times['until'],
          projectId: _present(params['projectId']),
          kind: kind,
          workflow: workflow,
        ),
      );
      return Response.ok(jsonEncode(report.toJson()), headers: {'content-type': 'application/json; charset=utf-8'});
    } catch (e, st) {
      _log.warning('Run metrics query failed', e, st);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to query run metrics');
    }
  });

  return router;
}

/// An empty query value reads as unset.
String? _present(String? value) => value == null || value.isEmpty ? null : value;
