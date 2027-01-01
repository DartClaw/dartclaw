import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../behavior/heartbeat_job.dart';
import '../config/runtime_toggle_applier.dart';
import '../runtime_config.dart';
import '../scheduling/schedule_service.dart';
import 'api_helpers.dart';

/// Runtime control endpoints: the heartbeat toggle and run-now for scheduled jobs.
///
/// The toggle is ephemeral — state resets on process restart.
Router configRoutes({
  required RuntimeConfig runtimeConfig,
  ScheduleService? scheduleService,
  int heartbeatIntervalMinutes = 30,
}) {
  final router = Router();
  final toggles = RuntimeToggleApplier(runtimeConfig: runtimeConfig, scheduleService: scheduleService);

  // POST /api/settings/heartbeat/toggle
  router.post('/api/settings/heartbeat/toggle', (Request request) async {
    // Pause/resume silently no-op for an unregistered id, so an SDK host that
    // wires a scheduler without the heartbeat must refuse rather than report 200
    // over a heartbeat that will never fire.
    if (scheduleService == null || !scheduleService.hasJob(heartbeatJobId)) {
      return errorResponse(404, 'NOT_AVAILABLE', 'Heartbeat service not configured');
    }

    final parsed = await _parseBody(request);
    if (parsed.error != null) return parsed.error!;
    final body = parsed.value!;

    final enabled = body['enabled'];
    if (enabled is! bool) {
      return errorResponse(400, 'INVALID_INPUT', '"enabled" must be a boolean');
    }

    toggles.setHeartbeatEnabled(enabled);

    return jsonResponse(200, {'enabled': enabled, 'intervalMinutes': heartbeatIntervalMinutes});
  });

  router.post('/api/scheduling/jobs/<name>/run', (Request request, String encodedName) {
    if (scheduleService == null) {
      return errorResponse(404, 'NOT_AVAILABLE', 'Schedule service not configured');
    }

    final name = decodePathSegment(encodedName);

    return switch (scheduleService.runJobNow(name)) {
      RunScheduledJobResult.started => jsonResponse(202, {'name': name, 'status': 'started'}),
      RunScheduledJobResult.alreadyRunning => errorResponse(409, 'CONFLICT', 'Job "$name" is already running'),
      RunScheduledJobResult.notFound => errorResponse(
        404,
        'NOT_FOUND',
        'Job "$name" is not present in the running scheduler or is not runnable on demand. '
            'Check the server logs for the configuration error that kept it from loading.',
      ),
    };
  });

  return router;
}

/// Parses request body as JSON or form-encoded data, read through the shared
/// capped reader.
///
/// An empty body means an empty map here, not a rejection: the route validates
/// its own `"enabled"` field and publishes that message.
/// Form-encoded `"true"`/`"false"` strings are coerced to [bool].
Future<({Map<String, dynamic>? value, Response? error})> _parseBody(Request request) async {
  final ct = request.headers['content-type'] ?? '';
  final bodyResult = await readRequestBody(request, maxBytes: defaultMaxJsonBodyBytes);
  if (bodyResult.error != null) return (value: null, error: bodyResult.error);
  final body = bodyResult.body!;

  if (ct.startsWith('application/json')) {
    if (body.isEmpty) return (value: <String, dynamic>{}, error: null);
    return decodeJsonObject(body, invalidMessage: 'Invalid request body');
  }

  // Default: form-encoded (HTMX sends application/x-www-form-urlencoded)
  return (value: Uri.splitQueryString(body).map((k, v) => MapEntry(k, _coerceBool(v))), error: null);
}

dynamic _coerceBool(String v) {
  if (v == 'true') return true;
  if (v == 'false') return false;
  return v;
}
