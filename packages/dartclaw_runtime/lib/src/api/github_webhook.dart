import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowDefinition, WorkflowDefinitionLoadException, WorkflowDefinitionSource, WorkflowRun, WorkflowService;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import '../auth/auth_utils.dart';
import '../task/workflow_start_precondition_exception.dart';
import 'api_helpers.dart';

final _log = Logger('GitHubWebhookHandler');

/// Handles signed GitHub webhook deliveries and routes them to workflows.
class GitHubWebhookHandler {
  final GitHubWebhookConfig config;
  final WorkflowService workflows;
  final WorkflowDefinitionSource definitions;
  final ProjectService? projects;
  final EventBus? eventBus;
  final List<String> trustedProxies;
  final WebhookDeliveryStore? deliveryStore;

  new({
    required this.config,
    required this.workflows,
    required this.definitions,
    this.projects,
    this.eventBus,
    this.trustedProxies = const [],
    this.deliveryStore,
  });

  Future<Response> handle(Request request) async {
    final body = await readBounded(request, maxWebhookPayloadBytes);
    if (body == null) {
      _log.warning('GitHub webhook payload exceeds size limit');
      return Response(413);
    }

    if (!_validSignature(request.headers['x-hub-signature-256'], body)) {
      fireFailedAuthEvent(
        eventBus,
        request,
        source: 'webhook',
        reason: 'invalid_github_signature',
        trustedProxies: trustedProxies,
      );
      return Response.forbidden('');
    }

    final deliveryId = request.headers['x-github-delivery'];
    if (deliveryId == null || deliveryId.trim().isEmpty) {
      _log.warning('GitHub webhook missing x-github-delivery header');
      return errorResponse(400, 'MISSING_DELIVERY_ID', 'Missing x-github-delivery header');
    }

    final Map<String, dynamic> payload;
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        return errorResponse(400, 'INVALID_INPUT', 'GitHub webhook payload must be a JSON object');
      }
      payload = decoded;
    } on FormatException {
      return errorResponse(400, 'INVALID_INPUT', 'Invalid GitHub webhook JSON payload');
    }

    final eventName = request.headers['x-github-event'] ?? '';
    if (eventName != 'pull_request') {
      return jsonResponse(200, {'ignored': true});
    }

    final action = payload['action']?.toString() ?? '';
    final pullRequest = payload['pull_request'] as Map<String, dynamic>?;
    final repository = payload['repository'] as Map<String, dynamic>?;
    if (pullRequest == null || repository == null) {
      return errorResponse(400, 'INVALID_INPUT', 'Missing pull_request payload');
    }

    final labelNames = ((pullRequest['labels'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .map((label) => label['name']?.toString())
        .whereType<String>()
        .toSet();

    GitHubWorkflowTrigger? trigger;
    for (final candidate in config.triggers) {
      final matches =
          candidate.event == eventName &&
          (candidate.actions.isEmpty || candidate.actions.contains(action)) &&
          (candidate.labels.isEmpty || candidate.labels.every(labelNames.contains));
      if (matches) {
        trigger = candidate;
        break;
      }
    }
    if (trigger == null) {
      return jsonResponse(200, {'ignored': true});
    }

    final prNumber = pullRequest['number']?.toString() ?? '';
    final repoSlug = repository['full_name']?.toString() ?? '';
    // The repository names the run's project, so that project's own definition
    // of the trigger's workflow is the one to run.
    final repoProjectId = await _resolveProjectId(repoSlug);
    final WorkflowDefinition? definition;
    try {
      definition = definitions.getByName(trigger.workflow, projectId: repoProjectId);
    } on WorkflowDefinitionLoadException catch (error) {
      _log.warning('GitHub webhook delivery $deliveryId started no run: ${error.message}');
      return errorResponse(422, 'DEFINITION_LOAD_FAILED', error.message, {'path': error.path, 'errors': error.errors});
    }
    if (definition == null) {
      return errorResponse(404, 'DEFINITION_NOT_FOUND', 'Workflow definition not found: ${trigger.workflow}');
    }

    final requiresProject = definition.variables.containsKey('PROJECT');
    final projectId = requiresProject ? repoProjectId : null;
    if (requiresProject && projectId == null) {
      return errorResponse(
        400,
        'PROJECT_RESOLUTION_FAILED',
        'No unique configured project matched repository slug: $repoSlug',
      );
    }

    final claims = workflows.webhookAdmissions;
    if (claims != null) {
      if (await WebhookDeliveryStore.runFor(claims, deliveryId) case final String receipt) {
        return jsonResponse(200, {'ok': true, 'deduped': true, 'runId': receipt});
      }
    }
    if (await _isDuplicate(trigger.workflow, prNumber, projectId: projectId, repoSlug: repoSlug)) {
      return jsonResponse(200, {'ok': true, 'deduped': true});
    }

    final store = claims == null ? deliveryStore : null;
    PostgresInterlock.current?.checkAdmission();
    final reservation = store?.reservePending(deliveryId);
    if (store != null && reservation == WebhookDeliveryReservation.duplicate) {
      _log.fine('GitHub webhook delivery $deliveryId already processed or pending — ignoring replay');
      return jsonResponse(200, {'ok': true, 'deduped': true});
    }
    if (store != null &&
        reservation == WebhookDeliveryReservation.reservedReclaimed &&
        await _isDuplicate(
          trigger.workflow,
          prNumber,
          projectId: projectId,
          repoSlug: repoSlug,
          includeTerminal: true,
        )) {
      PostgresInterlock.current?.checkAdmission();
      _markProcessedBestEffort(store, deliveryId);
      return jsonResponse(200, {'ok': true, 'deduped': true});
    }

    final head = pullRequest['head'] as Map<String, dynamic>?;
    final base = pullRequest['base'] as Map<String, dynamic>?;
    final variables = <String, String>{
      'TARGET': pullRequest['title']?.toString() ?? '',
      'PR_NUMBER': prNumber,
      'BRANCH': head?['ref']?.toString() ?? '',
      'BASE_BRANCH': base?['ref']?.toString() ?? '',
      if (!requiresProject) 'REPO': repoSlug,
    };
    if (projectId != null) {
      variables['PROJECT'] = projectId;
    }

    final WorkflowRun run;
    try {
      PostgresInterlock.current?.checkAdmission();
      run = await workflows.start(
        definition,
        variables,
        projectId: projectId,
        origin: RunOrigin(surface: 'github', starter: 'github', requestId: claims == null ? null : deliveryId),
      );
    } on RepeatedIngress {
      final original = await WebhookDeliveryStore.runFor(claims!, deliveryId);
      return jsonResponse(200, {'ok': true, 'deduped': true, 'runId': original});
    } catch (error) {
      if (reservation != null && reservation != WebhookDeliveryReservation.duplicate) {
        PostgresInterlock.current?.checkAdmission();
        store?.releasePending(deliveryId);
      }
      final refusal = switch (error) {
        ArgumentError(:final message) => (400, 'INVALID_INPUT', '$message'),
        WorkflowStartPreconditionException(:final message) => (409, 'WORKFLOW_PRECONDITION_FAILED', message),
        _ => null,
      };
      if (refusal == null) rethrow;
      final (status, code, message) = refusal;
      _log.warning('GitHub webhook delivery $deliveryId started no run: $message');
      return errorResponse(status, code, message);
    }

    PostgresInterlock.current?.checkAdmission();
    store?.commitProcessed(deliveryId);
    return jsonResponse(200, {'ok': true, 'runId': run.id});
  }

  bool _validSignature(String? signatureHeader, String body) {
    final secret = config.webhookSecret;
    if (secret == null || secret.isEmpty) {
      return false;
    }
    if (signatureHeader == null || !signatureHeader.startsWith('sha256=')) {
      return false;
    }
    final digest = Hmac(sha256, utf8.encode(secret)).convert(utf8.encode(body)).toString();
    return constantTimeEquals(signatureHeader, 'sha256=$digest');
  }

  void _markProcessedBestEffort(WebhookDeliveryStore store, String deliveryId) {
    try {
      store.commitProcessed(deliveryId);
    } catch (e, st) {
      _log.warning('Failed to mark deduped GitHub webhook delivery $deliveryId as processed', e, st);
    }
  }

  Future<bool> _isDuplicate(
    String workflowName,
    String prNumber, {
    String? projectId,
    required String repoSlug,
    bool includeTerminal = false,
  }) async {
    final runs = await workflows.list(definitionName: workflowName);
    return runs.any(
      (run) =>
          (includeTerminal || !run.status.terminal) &&
          WebhookDeliveryStore.sameReview(run.variablesJson, prNumber, projectId: projectId, repo: repoSlug),
    );
  }

  Future<String?> _resolveProjectId(String repoSlug) async {
    if (repoSlug.trim().isEmpty) return null;

    final projectService = projects;
    if (projectService == null) {
      return null;
    }

    final target = repoSlug.toLowerCase();
    final allProjects = await projectService.getAll();
    final matches = allProjects
        .where((project) => _repoSlugFromRemote(project.remoteUrl) == target)
        .map((project) => project.id)
        .toList(growable: false);
    if (matches.length != 1) {
      return null;
    }
    return matches.single;
  }

  String? _repoSlugFromRemote(String remoteUrl) {
    final trimmed = remoteUrl.trim();
    if (trimmed.isEmpty) return null;

    final ssh = RegExp(r'^[^@]+@[^:]+:([^/]+)/(.+?)(?:\.git)?$').firstMatch(trimmed);
    if (ssh != null) {
      return '${ssh.group(1)}/${ssh.group(2)}'.toLowerCase();
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.length < 2) return null;
    final owner = segments[0];
    final repo = segments[1].replaceFirst(RegExp(r'\.git$'), '');
    return '$owner/$repo'.toLowerCase();
  }
}
