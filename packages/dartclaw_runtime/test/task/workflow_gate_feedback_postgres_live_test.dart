@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/task/workflow_run_control.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        DatabaseWorkflowRunRepository,
        WorkflowApprovalInteraction,
        WorkflowApprovalPost,
        WorkflowDefinition,
        WorkflowRun,
        WorkflowStep,
        WorkflowTaskType,
        workflowContextValue;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';

const _gate = 'plan-approval';
const _injectedDsn = 'postgresql://runtime:PostgresProbeSecretX9@injected.invalid/dartclaw';
const _post = WorkflowApprovalPost(channelType: 'slack', recipientId: 'C1', messageId: '1700.01');

/// `plan` (a bash step, so no agent runs) then the gate that revises it.
const _definition = WorkflowDefinition(
  name: 'gate-feedback',
  description: 'A plan and the gate that sends it back',
  steps: [
    WorkflowStep(id: 'plan', name: 'Plan', taskType: WorkflowTaskType.bash, prompts: ['echo planned']),
    WorkflowStep(
      id: _gate,
      name: 'Plan approval',
      taskType: WorkflowTaskType.approval,
      prompts: ['Review the plan'],
      revise: 'plan',
      maxRevisions: 3,
    ),
  ],
);

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('connected resume refuses an unconfirmed stop loaded from PostgreSQL', () async {
    await _withServe((serve) async {
      final runs = DatabaseWorkflowRunRepository(serve.backend);
      final now = DateTime.now();
      const runId = 'held-run';
      await runs.insert(
        WorkflowRun(
          id: runId,
          definitionName: _definition.name,
          status: WorkflowRunStatus.running,
          definitionJson: _definition.toJson(),
          startedAt: now,
          updatedAt: now,
        ),
      );
      final running = (await runs.getById(runId))!;
      final held = running.copyWith(
        status: WorkflowRunStatus.paused,
        contextJson: {
          WorkflowRun.stopPendingKey: ['unconfirmed-task'],
        },
        updatedAt: DateTime.now(),
      );
      expect(await runs.update(held, expectedStatus: running.status, expectedUpdatedAt: running.updatedAt), isTrue);

      final runtime = await serve.start();
      await serve.post(runId, 'resume', status: 409);

      final saved = (await runtime.workflowService.get(runId))!;
      expect(saved.status, WorkflowRunStatus.paused);
      expect(saved.executionStopPending, isTrue);
      expect(saved.unconfirmedStopTaskIds, ['unconfirmed-task']);
      expect(saved.currentStepIndex, held.currentStepIndex);
      expect(await runtime.taskService.listByWorkflowRunIds([runId]), isEmpty);
    });
  });

  test('two change requests and an approval from the run page are three rows, read back by run', () async {
    await _withServe((serve) async {
      await serve.hold('run-1');
      final runtime = await serve.start();

      await serve.post('run-1', 'request-changes', body: {'feedback': 'Split the migration into its own story'});
      await serve.awaitGate('run-1');
      await serve.post('run-1', 'request-changes', body: {'feedback': 'Name the rollback'});
      await serve.awaitGate('run-1');
      await serve.post('run-1', 'resume');

      final rows = await ReviewFeedbackRepository(serve.backend).list(const ReviewFeedbackFilter(runId: 'run-1'));
      expect(
        [
          for (final row in rows)
            (row.resolution, row.text, row.revision, row.runId, row.stepId, row.projectId, row.taskId),
        ],
        [
          (ReviewFeedbackResolution.approved, '', 2, 'run-1', _gate, 'acme', null),
          (ReviewFeedbackResolution.changesRequested, 'Name the rollback', 2, 'run-1', _gate, 'acme', null),
          (
            ReviewFeedbackResolution.changesRequested,
            'Split the migration into its own story',
            1,
            'run-1',
            _gate,
            'acme',
            null,
          ),
        ],
      );
      expect(
        rows.map((row) => (row.resolver.kind, row.resolver.surface)),
        everyElement((ReviewResolverKind.admin, 'web')),
      );
      final run = (await runtime.workflowService.get('run-1'))!;
      expect(
        rows.first.createdAt,
        DateTime.parse(workflowContextValue(run, '$_gate.approval.resolved_at') as String).toUtc(),
      );
      expect(
        [
          for (final key in ['status', 'feedback', 'revision']) workflowContextValue(run, '$_gate.approval.$key'),
        ],
        ['approved', 'Name the rollback', 2],
      );
    });
  });

  test('a rejection through the API or the Reject button keeps one rejected row', () async {
    await _withServe((serve) async {
      await serve.hold('api-reject');
      await serve.hold('button-reject');
      final runtime = await serve.start();

      await serve.post('api-reject', 'cancel', body: {'feedback': ' Wrong scope '});
      await serve.post('button-reject', 'cancel');

      final rows = await ReviewFeedbackRepository(serve.backend).list(const ReviewFeedbackFilter());
      expect(
        {for (final row in rows) row.runId: (row.resolution, row.text, row.resolver.kind, row.resolver.surface)},
        {
          'api-reject': (ReviewFeedbackResolution.rejected, 'Wrong scope', ReviewResolverKind.admin, 'web'),
          'button-reject': (ReviewFeedbackResolution.rejected, '', ReviewResolverKind.admin, 'web'),
        },
      );
      for (final id in ['api-reject', 'button-reject']) {
        expect((await runtime.workflowService.get(id))?.status, WorkflowRunStatus.cancelled);
      }
    });
  });

  test('a resolution whose row cannot be written leaves the gate pending, and succeeds once it can', () async {
    await _withServe((serve) async {
      await serve.hold('run-1', timeoutDeadline: DateTime.now().add(const Duration(hours: 1)));
      final runtime = await serve.start();
      final resolvedEvents = <WorkflowApprovalResolvedEvent>[];
      final subscription = runtime.eventBus.on<WorkflowApprovalResolvedEvent>().listen(resolvedEvents.add);
      addTearDown(subscription.cancel);
      final workflows = runtime.workflowService;
      final interaction = (await workflows.issueApprovalInteraction('run-1', _gate))!;
      await workflows.bindApprovalPost('run-1', nonce: interaction.nonce, post: _post);
      final control = WorkflowRunControl(
        workflows: workflows,
        configuredNotifications: const WorkflowChatNotificationsConfig(channel: ChannelType.slack, recipient: 'C1'),
        isAdmin: (_) => true,
        channelResolver: (channelType, senderId, displayName) => channelReviewResolver(
          channelType: channelType,
          senderId: senderId,
          displayName: displayName,
          adminSenders: const [],
        ),
        auditLogger: GuardAuditLogger(),
      );
      final before = (await workflows.get('run-1'))!.toJson();

      await serve.backend.execute('ALTER TABLE review_feedback RENAME TO review_feedback_away');
      try {
        await serve.post('run-1', 'resume', status: 500);
        await serve.post('run-1', 'cancel', body: {'feedback': 'Wrong scope'}, status: 500);
        await serve.post('run-1', 'request-changes', body: {'feedback': 'Name the rollback'}, status: 500);
        expect(await control.handleApproval(_approve(interaction)), isA<ChannelRunApprovalFailed>());
      } finally {
        await serve.backend.execute('ALTER TABLE review_feedback_away RENAME TO review_feedback');
      }

      final after = (await workflows.get('run-1'))!;
      expect(after.toJson(), before);
      expect(WorkflowApprovalInteraction.of(after)!.isResolved, isFalse);
      expect(resolvedEvents, isEmpty);
      expect(await ReviewFeedbackRepository(serve.backend).list(const ReviewFeedbackFilter()), isEmpty);

      expect(await control.handleApproval(_approve(interaction)), isA<ChannelRunApprovalResolved>());

      final row = (await ReviewFeedbackRepository(serve.backend).list(const ReviewFeedbackFilter())).single;
      expect(
        (row.resolution, row.resolver.kind, row.resolver.surface, row.resolver.id, row.resolver.displayName),
        (ReviewFeedbackResolution.approved, ReviewResolverKind.channel, 'slack', 'U-ADA', 'Ada'),
      );
      expect(resolvedEvents, hasLength(1));
    });
  });
}

ChannelRunApprovalRequest _approve(WorkflowApprovalInteraction interaction) => ChannelRunApprovalRequest(
  action: ChannelRunApprovalAction.approve,
  runId: 'run-1',
  stepId: interaction.stepId,
  nonce: interaction.nonce,
  senderId: 'U-ADA',
  senderDisplayName: 'Ada',
  channelType: _post.channelType,
  postMessageId: _post.messageId,
  route: (channelType: _post.channelType, recipientId: _post.recipientId, threadId: _post.threadId),
);

Future<void> _withServe(Future<void> Function(_Serve serve) body) async {
  await withPostgresBackend((backend, namespace) async {
    await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
    final serve = _Serve(backend, namespace, Directory.systemTemp.createTempSync('workflow_gate_feedback_live_'));
    try {
      await body(serve);
    } finally {
      await serve.stop();
      if (serve.dataDir.existsSync()) serve.dataDir.deleteSync(recursive: true);
    }
  });
}

/// `dartclaw serve` on one PostgreSQL namespace, read through [backend], which it never closes.
final class _Serve {
  new(this.backend, this._namespace, this.dataDir);

  final PostgresBackend backend;
  final String _namespace;
  final Directory dataDir;
  DartclawRuntime? _current;

  /// Inserts run [id] of `PROJECT=acme` waiting at the gate, as the executor leaves it.
  Future<void> hold(String id, {DateTime? timeoutDeadline}) async {
    final now = DateTime.now();
    await DatabaseWorkflowRunRepository(backend).insert(
      WorkflowRun(
        id: id,
        origin: const RunOrigin(surface: 'api'),
        definitionName: _definition.name,
        status: WorkflowRunStatus.awaitingApproval,
        startedAt: now,
        updatedAt: now,
        currentStepIndex: 2,
        variablesJson: const {'PROJECT': 'acme'},
        definitionJson: _definition.toJson(),
        contextJson: {
          '_approval.pending.stepId': _gate,
          '_approval.pending.stepIndex': 1,
          '$_gate.approval.status': 'pending',
          if (timeoutDeadline != null) '$_gate.approval.timeout_deadline': timeoutDeadline.toIso8601String(),
          'data': <String, dynamic>{'plan.status': 'accepted', '$_gate.approval.status': 'pending'},
          'variables': <String, dynamic>{'PROJECT': 'acme'},
        },
      ),
    );
  }

  Future<DartclawRuntime> start() async {
    final uri = Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);
    final dsn = uri.replace(queryParameters: {...uri.queryParameters, 'sslmode': 'disable'}).toString();
    // The runtime closes the backend it is handed, so it gets its own on the same namespace.
    final owned = await PostgresBackend.open(dsn: dsn, poolSize: 3, namespace: _namespace);
    return _current = await _build(owned, dataDir);
  }

  Future<void> stop() async {
    final runtime = _current;
    _current = null;
    await runtime?.shutdown();
  }

  /// Posts the run page's [action] for run [id] and expects [status].
  Future<void> post(String id, String action, {Map<String, Object?>? body, int? status}) async {
    final response = await _current!.server!.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/workflows/runs/$id/$action'),
        headers: {'host': 'localhost', if (body != null) 'content-type': 'application/json'},
        body: body == null ? null : jsonEncode(body),
      ),
    );
    final expected = status ?? (action == 'cancel' ? 204 : 200);
    expect(response.statusCode, expected, reason: await response.readAsString());
  }

  /// Waits until run [id] is back at the gate after its revise step ran.
  Future<void> awaitGate(String id) async {
    for (var attempt = 0; attempt < 500; attempt++) {
      final run = await _current!.workflowService.get(id);
      if (run?.status == WorkflowRunStatus.awaitingApproval) return;
      if (run != null && run.status.terminal) fail('Run $id ended ${run.status.name}: ${run.errorMessage}');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('Run $id did not return to its gate before the live-test deadline.');
  }
}

Future<DartclawRuntime> _build(PostgresBackend backend, Directory dataDir) async {
  final config = DartclawConfig(
    agent: const AgentConfig(provider: 'claude'),
    credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
    providers: ProvidersConfig(
      entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
    ),
    gateway: const GatewayConfig(authMode: 'none'),
    database: const DatabaseConfig(url: _injectedDsn, urlEnvVars: ['DARTCLAW_TEST_POSTGRES_URL'], poolSize: 3),
    server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
    scheduling: const SchedulingConfig(heartbeatEnabled: false),
    workflow: WorkflowConfig(workspaceDir: dataDir.path),
  );
  await seedCanonicalMemory(config.workspaceDir);
  final configFile = File(p.join(dataDir.path, 'dartclaw.yaml'));
  if (!configFile.existsSync()) configFile.writeAsStringSync('# workflow gate feedback probe\n');
  return DartclawRuntime.build(
    config,
    dataDir: dataDir.path,
    port: 0,
    harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
    taskBackendFactory: (_) async => backend,
    stderrLine: (_) {},
    exitFn: (code) => throw StateError('Unexpected serve exit($code)'),
    resolvedConfigPath: configFile.path,
    messageRedactor: MessageRedactor(),
    resolvedAssets: const ResolvedAssets.embedded(),
    postgresInterlockFactory: () => PostgresInterlock(key: 1000000 + Random.secure().nextInt(1000000000)),
    runWorkflowSkillsBootstrap: false,
    providerAuthPreflight: FakeProviderAuthPreflight(),
  );
}
