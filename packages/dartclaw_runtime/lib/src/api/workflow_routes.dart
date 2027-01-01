import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart'
    show
        EventBus,
        LoopIterationCompletedEvent,
        MapIterationCompletedEvent,
        MapStepCompletedEvent,
        ParallelGroupCompletedEvent,
        ProjectService,
        RunOrigin,
        Task,
        TaskStatusChangedEvent,
        WorkflowApprovalRequestedEvent,
        WorkflowApprovalResolvedEvent,
        WorkflowCliTurnProgressEvent,
        WorkflowLifecycleEvent,
        WorkflowRunStatusChangedEvent,
        WorkflowStepCompletedEvent;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowDefinition,
        WorkflowDefinitionLoadException,
        WorkflowDefinitionSource,
        WorkflowRun,
        WorkflowService,
        WorkflowSummary,
        WorkflowTaskType,
        missingRequiredWorkflowVariables,
        missingRequiredWorkflowVariablesMessage,
        stepStatusFromTask,
        workflowContextValue,
        workflowFollowUp;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../runtime/workflow_definition_lookup.dart';
import '../runtime/workflow_preview.dart';
import '../task/task_service.dart';
import '../task/workflow_run_control.dart';
import '../task/workflow_start_precondition_exception.dart';
import '../workflow_approval_metadata.dart';
import 'api_helpers.dart';
import 'sse_broadcast.dart';

final _log = Logger('WorkflowRoutes');
const _maxWorkflowJsonBodyBytes = 256 * 1024;
const _maxWorkflowFormBodyBytes = 256 * 1024;

/// Creates a [Router] exposing workflow lifecycle API endpoints.
///
/// All endpoints require authentication (handled by the server pipeline).
/// Business logic delegated to [WorkflowService] — routes are thin
/// request/response translators. Resume and cancel go through [runControl],
/// which audits them as web resolutions. A definition preview resolves its steps
/// against [config].
Router workflowRoutes(
  WorkflowService workflows,
  TaskService tasks,
  WorkflowDefinitionSource definitions, {
  required WorkflowRunControl runControl,
  ProjectService? projects,
  EventBus? eventBus,
  DartclawConfig config = const DartclawConfig.defaults(),
}) {
  final router = Router();

  // POST /api/workflows/run
  router.post('/api/workflows/run', (Request request) async {
    final parsed = await _parseWorkflowRunJsonRequest(request, definitions, projects);
    return _startWorkflowResponse(parsed, workflows);
  });

  // POST /api/workflows/run-form
  router.post('/api/workflows/run-form', (Request request) async {
    final parsed = await _parseWorkflowRunFormRequest(request, definitions, projects);
    return _startWorkflowResponse(parsed, workflows, htmlResponse: true);
  });

  // GET /api/workflows/runs
  router.get('/api/workflows/runs', (Request request) async {
    try {
      final params = request.url.queryParameters;
      final statusParam = params['status'];
      final status = statusParam != null ? WorkflowRunStatus.values.asNameMap()[statusParam] : null;
      final definitionName = params['definition'];

      final limit = int.tryParse(params['limit'] ?? '100');
      final offset = int.tryParse(params['offset'] ?? '0');
      if (limit == null || limit < 1 || limit > 500 || offset == null || offset < 0) {
        return errorResponse(400, 'INVALID_PAGE', 'Expected limit 1–500 and a non-negative offset');
      }
      final runs = await workflows.summaries(
        status: status,
        definitionName: definitionName,
        limit: limit,
        offset: offset,
      );
      return jsonResponse(200, [
        for (final run in runs)
          {
            'id': run.id,
            'definitionName': run.definitionName,
            'status': run.status.name,
            'startedAt': run.startedAt.toIso8601String(),
            'updatedAt': run.updatedAt.toIso8601String(),
            'completedAt': ?run.completedAt?.toIso8601String(),
            'currentStepIndex': run.currentStepIndex,
            'totalTokens': run.totalTokens,
            'tokenUsageComplete': run.tokenUsageComplete,
            'origin': run.origin.toJson(),
          },
      ]);
    } catch (e, st) {
      _log.severe('Failed to list workflow runs', e, st);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to list workflow runs');
    }
  });

  // GET /api/workflows/runs/<id>
  router.get('/api/workflows/runs/<id>', (Request request, String id) async {
    try {
      final run = await workflows.get(id);
      if (run == null) {
        return errorResponse(404, 'WORKFLOW_RUN_NOT_FOUND', 'Workflow run not found: $id');
      }
      final enriched = await _enrichRunDetail(run, tasks);
      return jsonResponse(200, enriched);
    } catch (e, st) {
      _log.severe('Failed to get workflow run $id', e, st);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to get workflow run');
    }
  });

  // POST /api/workflows/runs/<id>/pause
  router.post('/api/workflows/runs/<id>/pause', (Request request, String id) async {
    try {
      final existing = await workflows.get(id);
      if (existing == null) {
        return errorResponse(404, 'WORKFLOW_RUN_NOT_FOUND', 'Workflow run not found: $id');
      }
      final run = await workflows.pause(id);
      return jsonResponse(200, run.toJson());
    } on StateError catch (e) {
      return errorResponse(409, 'INVALID_TRANSITION', e.message);
    } catch (e, st) {
      _log.severe('Failed to pause workflow run $id', e, st);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to pause workflow run');
    }
  });

  // POST /api/workflows/runs/<id>/resume
  router.post('/api/workflows/runs/<id>/resume', (Request request, String id) async {
    final candidate = request.url.queryParameters['executionSurfaceCandidate'];
    return switch (await runControl.resumeFromWeb(id, executionSurfaceCandidate: candidate)) {
      RunControlResolved(:final run) => jsonResponse(200, run!.toJson()),
      RunControlNotFound() => errorResponse(404, 'WORKFLOW_RUN_NOT_FOUND', 'Workflow run not found: $id'),
      RunControlRefused(:final message) => errorResponse(409, 'INVALID_TRANSITION', message),
      RunControlFailed() => errorResponse(500, 'INTERNAL_ERROR', 'Failed to resume workflow run'),
    };
  });

  // POST /api/workflows/runs/<id>/retry
  router.post('/api/workflows/runs/<id>/retry', (Request request, String id) async {
    try {
      final existing = await workflows.get(id);
      if (existing == null) {
        return errorResponse(404, 'WORKFLOW_RUN_NOT_FOUND', 'Workflow run not found: $id');
      }
      final run = await workflows.retry(id);
      return jsonResponse(200, run.toJson());
    } on StateError catch (e) {
      return errorResponse(409, 'INVALID_TRANSITION', e.message);
    } catch (e, st) {
      _log.severe('Failed to retry workflow run $id', e, st);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to retry workflow run');
    }
  });

  // POST /api/workflows/runs/<id>/cancel
  router.post('/api/workflows/runs/<id>/cancel', (Request request, String id) async {
    // Optional rejection feedback: `{"feedback": "..."}` from the API and CLI, or the run page's form-encoded
    // `feedback` field, which its Reject button sends.
    Object? feedbackField;
    final contentType = request.headers['content-type'] ?? '';
    if (contentType.contains('application/json')) {
      final body = await readJsonObject(request, maxBytes: _maxWorkflowJsonBodyBytes);
      if (body.error != null) return body.error;
      feedbackField = body.value?['feedback'];
    } else if (contentType.contains('application/x-www-form-urlencoded')) {
      final form = await readFormFields(request, maxBytes: _maxWorkflowFormBodyBytes);
      if (form.error != null) return form.error;
      feedbackField = form.fields['feedback']?.firstOrNull;
    }
    final feedback = feedbackField is String && feedbackField.trim().isNotEmpty ? feedbackField.trim() : null;
    return switch (await runControl.cancelFromWeb(id, feedback: feedback)) {
      RunControlResolved() => Response(204),
      RunControlNotFound() => errorResponse(404, 'WORKFLOW_RUN_NOT_FOUND', 'Workflow run not found: $id'),
      RunControlRefused(:final message) => errorResponse(409, 'INVALID_TRANSITION', message),
      RunControlFailed() => errorResponse(500, 'INTERNAL_ERROR', 'Failed to cancel workflow run'),
    };
  });

  // POST /api/workflows/runs/<id>/request-changes
  router.post('/api/workflows/runs/<id>/request-changes', (Request request, String id) async {
    final body = await readJsonObject(request, maxBytes: _maxWorkflowJsonBodyBytes);
    if (body.error != null) return body.error;
    final feedback = body.value?['feedback'];
    return switch (await runControl.requestChangesFromWeb(id, feedback: feedback is String ? feedback : '')) {
      RunControlResolved(:final run) => jsonResponse(200, run!.toJson()),
      RunControlNotFound() => errorResponse(404, 'WORKFLOW_RUN_NOT_FOUND', 'Workflow run not found: $id'),
      RunControlRefused(:final reason, :final message) =>
        reason == RunControlRefusal.feedbackRequired
            ? errorResponse(400, 'INVALID_INPUT', message)
            : errorResponse(409, 'INVALID_TRANSITION', message),
      RunControlFailed() => errorResponse(500, 'INTERNAL_ERROR', 'Failed to request changes at workflow run'),
    };
  });

  // GET /api/workflows/definitions
  router.get('/api/workflows/definitions', (Request request) async {
    try {
      final summaries = definitions.listSummaries();
      return jsonResponse(200, summaries.map(_summaryToJson).toList());
    } catch (e, st) {
      _log.severe('Failed to list workflow definitions', e, st);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to list workflow definitions');
    }
  });

  // GET /api/workflows/definitions/<name>: what a start with the same project and variables runs.
  // Query params:
  //   project=<id>         → previews a start for that project
  //   var=KEY=VALUE        → (repeatable) a variable the start would pass
  //   resolve=true         → applies stepDefaults, variables and each agent step's configured provider, model, effort
  //   step=<id>            → (with resolve=true) slices to a single resolved step
  //   format=json          → the preview document, naming the definition's source, instead of its YAML
  router.get('/api/workflows/definitions/<name>', (Request request, String name) async {
    try {
      final params = request.url.queryParameters;
      final variables = <String, String>{};
      for (final assignment in request.url.queryParametersAll['var'] ?? const <String>[]) {
        final separator = assignment.indexOf('=');
        if (separator < 1) {
          return errorResponse(400, 'INVALID_INPUT', 'Invalid variable "$assignment" (expected KEY=VALUE)');
        }
        variables[assignment.substring(0, separator)] = assignment.substring(separator + 1);
      }
      final preview = await previewWorkflow(
        definitions,
        projects,
        config,
        name,
        projectId: params['project'],
        variables: variables,
        resolved: params['resolve'] == 'true',
        stepId: params['step'],
      );
      if (preview == null) {
        return errorResponse(404, 'DEFINITION_NOT_FOUND', 'Workflow definition not found: $name');
      }
      if (params['format'] == 'json') return jsonResponse(200, preview.toJson());
      return Response.ok(preview.yaml, headers: {'content-type': 'application/yaml; charset=utf-8'});
    } on WorkflowDefinitionLoadException catch (e) {
      return _definitionLoadFailed(e);
    } on LaunchProjectNotFoundError catch (e) {
      return errorResponse(400, 'INVALID_INPUT', '${e.message}');
    } on WorkflowStepNotFoundException catch (e) {
      return errorResponse(404, 'STEP_NOT_FOUND', e.message);
    } catch (e, st) {
      _log.severe('Failed to get workflow definition $name', e, st);
      return errorResponse(500, 'INTERNAL_ERROR', 'Failed to get workflow definition');
    }
  });

  // GET /api/workflows/runs/<id>/events — per-run SSE stream.
  router.get('/api/workflows/runs/<id>/events', (Request request, String id) async {
    final bus = eventBus;
    if (bus == null) {
      return errorResponse(503, 'SERVICE_UNAVAILABLE', 'Event bus not configured');
    }
    return _workflowRunSseHandler(id, workflows, tasks, bus);
  });

  return router;
}

/// Starter a run launched through the web form or the JSON API records, as its task twin records `operator` in
/// `createdBy`.
const _operatorStarter = 'operator';

typedef _ParsedWorkflowRunRequest = ({
  WorkflowDefinition? definition,
  Map<String, String> variables,
  String? projectId,
  WorkflowApprovalPolicy? approvals,
  bool allowDirtyLocalPath,
  bool inline,
  RunOrigin? origin,
  Response? error,
});

_ParsedWorkflowRunRequest _workflowRunRequestError(Response error) => (
  definition: null,
  variables: const <String, String>{},
  projectId: null,
  approvals: null,
  allowDirtyLocalPath: false,
  inline: false,
  origin: null,
  error: error,
);

/// Resolves a launch request's definition name, for both encodings.
///
/// [htmlResponse] picks only the rendering: the form route answers a swappable
/// HTTP 200 fragment where the JSON route answers `404 DEFINITION_NOT_FOUND` or
/// `422 DEFINITION_LOAD_FAILED`.
Future<({WorkflowDefinition? definition, Response? error})> _resolveWorkflowDefinition(
  WorkflowDefinitionSource definitions,
  ProjectService? projects,
  String definitionName, {
  required String? projectId,
  required Map<String, String> variables,
  required bool htmlResponse,
}) async {
  final WorkflowDefinition? definition;
  try {
    definition = await resolveLaunchDefinition(
      definitions,
      projects,
      definitionName.trim(),
      projectId: projectId,
      variables: variables,
    );
  } on WorkflowDefinitionLoadException catch (e) {
    return (definition: null, error: _definitionLoadFailed(e, htmlResponse: htmlResponse));
  }
  if (definition != null) return (definition: definition, error: null);
  final message = 'Workflow definition not found: $definitionName';
  return (
    definition: null,
    error: htmlResponse ? _workflowFormError(message) : errorResponse(404, 'DEFINITION_NOT_FOUND', message),
  );
}

Response _definitionLoadFailed(WorkflowDefinitionLoadException e, {bool htmlResponse = false}) => htmlResponse
    ? _workflowFormError(e.message)
    : errorResponse(422, 'DEFINITION_LOAD_FAILED', e.message, {'path': e.path, 'errors': e.errors});

/// Injects `PROJECT` and validates required variables once, whichever encoding
/// assembled [variables].
_ParsedWorkflowRunRequest _shapeWorkflowRunRequest(
  WorkflowDefinition definition, {
  required Map<String, String> variables,
  required String? projectId,
  required WorkflowApprovalPolicy? approvals,
  required bool allowDirtyLocalPath,
  required bool inline,
  required RunOrigin origin,
  required bool htmlResponse,
}) {
  if (projectId != null && definition.variables.containsKey('PROJECT') && !variables.containsKey('PROJECT')) {
    variables['PROJECT'] = projectId;
  }
  return (
    definition: definition,
    variables: variables,
    projectId: projectId,
    approvals: approvals,
    allowDirtyLocalPath: allowDirtyLocalPath,
    inline: inline,
    origin: origin,
    error: _validateWorkflowVariables(definition, variables, htmlResponse: htmlResponse),
  );
}

Future<_ParsedWorkflowRunRequest> _parseWorkflowRunJsonRequest(
  Request request,
  WorkflowDefinitionSource definitions,
  ProjectService? projects,
) async {
  final body = await readJsonObject(request, maxBytes: _maxWorkflowJsonBodyBytes);
  if (body.error != null) return _workflowRunRequestError(body.error!);
  final fields = body.value!;

  final definitionField = fields['definition'];
  if (definitionField == null) {
    return _workflowRunRequestError(errorResponse(400, 'INVALID_INPUT', 'Missing required field: definition'));
  }
  if (definitionField is! String || definitionField.trim().isEmpty) {
    return _workflowRunRequestError(
      errorResponse(400, 'INVALID_INPUT', 'Field "definition" must be a non-empty string'),
    );
  }

  final variablesField = fields['variables'];
  if (variablesField != null && variablesField is! Map) {
    return _workflowRunRequestError(
      errorResponse(400, 'INVALID_INPUT', 'Field "variables" must be an object', {'field': 'variables'}),
    );
  }
  final variables = {
    for (final entry in (variablesField as Map? ?? const {}).entries) entry.key.toString(): entry.value.toString(),
  };
  final projectField = fields['project'];
  final projectId = projectField is String && projectField.trim().isNotEmpty ? projectField.trim() : null;

  final resolved = await _resolveWorkflowDefinition(
    definitions,
    projects,
    definitionField,
    projectId: projectId,
    variables: variables,
    htmlResponse: false,
  );
  if (resolved.error != null) return _workflowRunRequestError(resolved.error!);

  final approvalsResult = _parseApprovalPolicy(fields['approvals']);
  if (approvalsResult.error != null) return _workflowRunRequestError(approvalsResult.error!);
  final marker = parseSurfaceMarker(fields['surface']);
  if (marker.error != null) return _workflowRunRequestError(marker.error!);

  return _shapeWorkflowRunRequest(
    resolved.definition!,
    variables: variables,
    projectId: projectId,
    approvals: approvalsResult.policy,
    allowDirtyLocalPath: fields['allowDirtyLocalPath'] == true,
    inline: fields['inline'] == true,
    origin: RunOrigin(surface: marker.surface!, starter: _operatorStarter),
    htmlResponse: false,
  );
}

Future<_ParsedWorkflowRunRequest> _parseWorkflowRunFormRequest(
  Request request,
  WorkflowDefinitionSource definitions,
  ProjectService? projects,
) async {
  final bodyResult = await readRequestBody(request, maxBytes: _maxWorkflowFormBodyBytes);
  if (bodyResult.error != null) return _workflowRunRequestError(bodyResult.error!);
  final fields = Uri.splitQueryString(bodyResult.body!);

  final definitionName = fields['definition']?.trim();
  if (definitionName == null || definitionName.isEmpty) {
    return _workflowRunRequestError(_workflowFormError('Workflow definition is required.'));
  }

  final variables = {
    for (final entry in fields.entries)
      if (entry.key.startsWith('var_') && entry.value.trim().isNotEmpty) entry.key.substring(4): entry.value.trim(),
  };
  final projectField = fields['project']?.trim();
  final projectId = projectField != null && projectField.isNotEmpty ? projectField : null;

  final resolved = await _resolveWorkflowDefinition(
    definitions,
    projects,
    definitionName,
    projectId: projectId,
    variables: variables,
    htmlResponse: true,
  );
  if (resolved.error != null) return _workflowRunRequestError(resolved.error!);

  return _shapeWorkflowRunRequest(
    resolved.definition!,
    variables: variables,
    projectId: projectId,
    approvals: null,
    allowDirtyLocalPath: switch (fields['allowDirtyLocalPath']?.trim().toLowerCase()) {
      '1' || 'true' || 'on' => true,
      _ => false,
    },
    inline: false,
    origin: const RunOrigin(surface: 'web', starter: _operatorStarter),
    htmlResponse: true,
  );
}

({WorkflowApprovalPolicy? policy, Response? error}) _parseApprovalPolicy(Object? raw) {
  if (raw == null) return (policy: null, error: null);
  if (raw is! String || raw.trim().isEmpty) {
    return (
      policy: null,
      error: errorResponse(400, 'INVALID_INPUT', 'Field "approvals" must be one of: manual, auto-on-stall, auto', {
        'field': 'approvals',
        'allowedValues': ['manual', 'auto-on-stall', 'auto'],
      }),
    );
  }
  final policy = WorkflowApprovalPolicy.fromYaml(raw);
  if (policy != null) return (policy: policy, error: null);
  return (
    policy: null,
    error: errorResponse(400, 'INVALID_INPUT', 'Field "approvals" must be one of: manual, auto-on-stall, auto', {
      'field': 'approvals',
      'allowedValues': ['manual', 'auto-on-stall', 'auto'],
    }),
  );
}

Response? _validateWorkflowVariables(
  WorkflowDefinition definition,
  Map<String, String> variables, {
  bool htmlResponse = false,
}) {
  final missing = missingRequiredWorkflowVariables(definition, variables);
  if (missing.isEmpty) {
    return null;
  }
  final message = missingRequiredWorkflowVariablesMessage(missing);
  return htmlResponse
      ? _workflowFormError(message)
      : errorResponse(400, 'INVALID_INPUT', message, {'missingVariables': missing});
}

Future<Response> _startWorkflowResponse(
  _ParsedWorkflowRunRequest parsed,
  WorkflowService workflows, {
  bool htmlResponse = false,
}) async {
  if (parsed.error != null) {
    return parsed.error!;
  }
  final definition = parsed.definition!;
  try {
    final run = await workflows.start(
      definition,
      parsed.variables,
      projectId: parsed.projectId,
      approvals: parsed.approvals,
      allowDirtyLocalPath: parsed.allowDirtyLocalPath,
      inline: parsed.inline,
      origin: parsed.origin!,
    );
    if (htmlResponse) {
      final location = '/workflows/${run.id}';
      return Response(201, headers: {'HX-Location': location, 'content-type': 'text/html; charset=utf-8'});
    }
    return jsonResponse(201, run.toJson());
  } on ArgumentError catch (e) {
    return htmlResponse
        ? _workflowFormError(e.message.toString())
        : errorResponse(400, 'INVALID_INPUT', e.message.toString());
  } on WorkflowStartPreconditionException catch (e) {
    return htmlResponse ? _workflowFormError(e.message) : errorResponse(409, 'WORKFLOW_PRECONDITION_FAILED', e.message);
  } on StateError catch (e) {
    _log.severe('Failed to start workflow', e);
    return htmlResponse
        ? _workflowFormError('Failed to start workflow')
        : errorResponse(500, 'INTERNAL_ERROR', 'Failed to start workflow');
  } catch (e, st) {
    _log.severe('Failed to start workflow', e, st);
    return htmlResponse
        ? _workflowFormError('Failed to start workflow')
        : errorResponse(500, 'INTERNAL_ERROR', 'Failed to start workflow');
  }
}

/// Renders an inline workflow-form error as an HTMX-swappable fragment.
///
/// Returns HTTP 200 (not 4xx/5xx) so HTMX's default `responseHandling` swaps
/// the fragment into the form's `hx-target`; on a 4xx/5xx the body is dropped
/// and the launch error vanishes from the UI. The JSON API path surfaces the
/// real status code via [errorResponse] instead.
Response _workflowFormError(String message) {
  return Response(
    200,
    body: '<span class="form-error-text">${htmlEscape.convert(message)}</span>',
    headers: {'content-type': 'text/html; charset=utf-8'},
  );
}

/// Enriches a [WorkflowRun] with per-step status and child task IDs.
Future<Map<String, dynamic>> _enrichRunDetail(WorkflowRun run, TaskService tasks) async {
  WorkflowDefinition definition;
  try {
    definition = WorkflowDefinition.fromJson(run.definitionJson);
  } catch (e) {
    _log.warning('Failed to deserialize definitionJson for run ${run.id}: $e');
    return run.toJson();
  }

  final childTasks = await tasks.listByWorkflowRunIds([run.id]);
  final tasksByStepIndex = <int, Task>{
    for (final t in childTasks)
      if (t.stepIndex != null) t.stepIndex!: t,
  };

  final steps = <Map<String, dynamic>>[];
  for (var i = 0; i < definition.steps.length; i++) {
    final step = definition.steps[i];
    final task = tasksByStepIndex[i];
    final stepEntry = <String, dynamic>{
      'index': i,
      'id': step.id,
      'name': step.name,
      'type': step.taskType.toJson(),
      'status': stepStatusFromTask(run, i, task, stepId: step.id),
      'taskId': task?.id,
      // Only what the task recorded: the config may have changed since, so nothing is resolved here.
      'provider': task?.provider,
      'model': task?.model,
      'effort': task?.configJson['effort'],
      'tokenCount': workflowContextValue(run, '${step.id}.tokenCount'),
      'reason':
          workflowContextValue(run, 'step.${step.id}.outcome.reason') ?? workflowContextValue(run, '${step.id}.error'),
    };
    // Attach approval metadata for approval-type steps.
    if (step.taskType == WorkflowTaskType.approval) {
      final approvalStatus = workflowContextValue(run, '${step.id}.approval.status');
      if (approvalStatus != null) {
        stepEntry['approval'] = workflowApprovalMetadata(run, step.id, approvalStatus);
      }
    }
    steps.add(stepEntry);
  }

  final childTaskIds = childTasks.map((t) => t.id).toList();
  final pendingApprovalStepId = run.contextJson['_approval.pending.stepId'] as String?;
  return run.toJson()
    ..['steps'] = steps
    ..['childTaskIds'] = childTaskIds
    ..['isApprovalPaused'] = pendingApprovalStepId != null
    ..['pendingApprovalStepId'] = pendingApprovalStepId
    ..['followUpTaskId'] = workflowFollowUp(run)?.taskId;
}

Map<String, dynamic> _summaryToJson(WorkflowSummary s) => {
  'name': s.name,
  'project': ?s.projectId,
  'description': s.description,
  'stepCount': s.stepCount,
  'variables': {
    for (final entry in s.variables.entries)
      entry.key: {
        'required': entry.value.required,
        'description': entry.value.description,
        'default': entry.value.defaultValue,
      },
  },
  'hasLoops': s.hasLoops,
  'maxTokens': s.maxTokens,
};

/// Per-run SSE handler — streams workflow lifecycle and child task status events.
Future<Response> _workflowRunSseHandler(
  String runId,
  WorkflowService workflows,
  TaskService tasks,
  EventBus eventBus,
) async {
  final run = await workflows.get(runId);
  if (run == null) {
    return errorResponse(404, 'WORKFLOW_RUN_NOT_FOUND', 'Workflow run not found: $runId');
  }

  final controller = StreamController<List<int>>();
  final runStatusSub = eventBus.on<WorkflowRunStatusChangedEvent>().where((e) => e.runId == runId).listen((
    event,
  ) async {
    final current = await workflows.get(runId);
    sendSseData(controller, {
      ...event.toJson(),
      'totalTokens': current?.totalTokens ?? run.totalTokens,
      'tokenUsageComplete': current?.tokenUsageComplete ?? run.tokenUsageComplete,
      'currentStepIndex': current?.currentStepIndex ?? run.currentStepIndex,
    });
  });
  final stepCompletedSub = eventBus.on<WorkflowStepCompletedEvent>().where((e) => e.runId == runId).listen((
    event,
  ) async {
    final task = event.taskId.isEmpty ? null : await tasks.get(event.taskId);
    final displayScope = event.displayScope ?? _taskDisplayScope(task);
    sendSseData(controller, _workflowEventPayload(event, displayScope: displayScope));
  });
  final parallelSub = eventBus.on<ParallelGroupCompletedEvent>().where((e) => e.runId == runId).listen((event) {
    sendSseData(controller, event.toJson());
  });
  final loopSub = eventBus.on<LoopIterationCompletedEvent>().where((e) => e.runId == runId).listen((event) {
    sendSseData(controller, event.toJson());
  });
  final mapIterationSub = eventBus.on<MapIterationCompletedEvent>().where((e) => e.runId == runId).listen((event) {
    sendSseData(controller, event.toJson());
  });
  final mapStepSub = eventBus.on<MapStepCompletedEvent>().where((e) => e.runId == runId).listen((event) {
    sendSseData(controller, event.toJson());
  });
  final taskStatusSub = eventBus.on<TaskStatusChangedEvent>().listen((event) async {
    final task = await tasks.get(event.taskId);
    if (task?.workflowRunId != runId) return;
    final displayScope = _taskDisplayScope(task);
    final payload = <String, dynamic>{
      'type': 'task_status_changed',
      'taskId': event.taskId,
      'oldStatus': event.oldStatus.name,
      'newStatus': event.newStatus.name,
    };
    final stepIndex = task?.stepIndex;
    if (stepIndex != null) {
      payload['stepIndex'] = stepIndex;
    }
    if (displayScope != null) {
      payload['displayScope'] = displayScope;
    }
    sendSseData(controller, payload);
  });
  final tokenProgressSub = eventBus.on<WorkflowCliTurnProgressEvent>().listen((event) async {
    final task = await tasks.get(event.taskId);
    if (task?.workflowRunId != runId) return;
    sendSseData(controller, {
      'type': 'workflow_cli_turn_progress',
      'taskId': event.taskId,
      'cumulativeTokens': event.cumulativeTokens,
    });
  });
  final approvalRequestedSub = eventBus.on<WorkflowApprovalRequestedEvent>().where((e) => e.runId == runId).listen((
    event,
  ) {
    sendSseData(controller, event.toJson());
  });
  final approvalResolvedSub = eventBus.on<WorkflowApprovalResolvedEvent>().where((e) => e.runId == runId).listen((
    event,
  ) {
    sendSseData(controller, event.toJson());
  });

  Future<void> cancelSubscriptions() => Future.wait([
    runStatusSub.cancel(),
    stepCompletedSub.cancel(),
    parallelSub.cancel(),
    loopSub.cancel(),
    mapIterationSub.cancel(),
    mapStepSub.cancel(),
    taskStatusSub.cancel(),
    tokenProgressSub.cancel(),
    approvalRequestedSub.cancel(),
    approvalResolvedSub.cancel(),
  ]);
  controller.onCancel = cancelSubscriptions;

  late final List<Task> allTasks;
  late final WorkflowRun snapshotRun;
  try {
    allTasks = await tasks.listByWorkflowRunIds([runId]);
    snapshotRun = await workflows.get(runId) ?? run;
  } catch (_) {
    await cancelSubscriptions();
    unawaited(controller.close());
    rethrow;
  }

  // Build connected payload with current run state and step statuses.
  WorkflowDefinition definition;
  try {
    definition = WorkflowDefinition.fromJson(snapshotRun.definitionJson);
  } catch (e) {
    _log.warning('Failed to deserialize definitionJson for run $runId: $e');
    definition = WorkflowDefinition(name: run.definitionName, description: '', steps: const [], variables: const {});
  }
  final tasksByStepIndex = <int, Task>{
    for (final t in allTasks)
      if (t.stepIndex != null) t.stepIndex!: t,
  };
  final stepsPayload = [
    for (var i = 0; i < definition.steps.length; i++)
      {
        'index': i,
        'id': definition.steps[i].id,
        'name': definition.steps[i].name,
        'status': stepStatusFromTask(snapshotRun, i, tasksByStepIndex[i], stepId: definition.steps[i].id),
        'reason':
            workflowContextValue(snapshotRun, 'step.${definition.steps[i].id}.outcome.reason') ??
            workflowContextValue(snapshotRun, '${definition.steps[i].id}.error'),
        'taskId': tasksByStepIndex[i]?.id,
        'tokenCount': workflowContextValue(snapshotRun, '${definition.steps[i].id}.tokenCount'),
      },
  ];
  sendSseData(controller, {
    'type': 'connected',
    'run': {
      'id': snapshotRun.id,
      'status': snapshotRun.status.name,
      'currentStepIndex': snapshotRun.currentStepIndex,
      'totalTokens': snapshotRun.totalTokens,
      'tokenUsageComplete': snapshotRun.tokenUsageComplete,
      'errorMessage': snapshotRun.errorMessage,
    },
    'steps': stepsPayload,
  });

  return sseResponse(controller.stream);
}

String? _taskDisplayScope(Task? task) {
  final scope = task?.configJson['displayScope'];
  if (scope is! String) return null;
  final trimmed = scope.trim();
  return trimmed.isEmpty ? null : trimmed;
}

Map<String, dynamic> _workflowEventPayload(WorkflowLifecycleEvent event, {String? displayScope}) {
  final payload = event.toJson();
  if (displayScope != null) {
    payload['displayScope'] = displayScope;
  }
  return payload;
}
