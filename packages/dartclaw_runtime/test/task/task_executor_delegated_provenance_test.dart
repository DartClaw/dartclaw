import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/mcp/knowledge_write_gate.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/mcp/task_tools.dart';
import 'package:dartclaw_runtime/src/mcp/wiki_write_tool.dart';
import 'package:dartclaw_runtime/src/task/delegated_turn_provenance.dart';
import 'package:dartclaw_runtime/src/task/review_resolvers.dart';
import 'package:dartclaw_runtime/src/mcp/workflow_run_control_tools.dart';
import 'package:dartclaw_runtime/src/task/workflow_run_control.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryTaskRepository, InMemoryTemporalKnowledgeGraphService;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun, WorkflowService;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../guard_audit_test_support.dart';
import '../mcp/mcp_test_support.dart';
import 'task_executor_test_support.dart';

const _admin = 'admin-a';
const _member = 'member-b';

final class _ContextRecordingWorker extends FakeTaskWorker implements HarnessTurnContextSink {
  HarnessTurnContext? _active;
  final contexts = <HarnessTurnContext>[];

  @override
  HarnessTurnContext? get activeTurnContext => _active;

  @override
  void setTurnContext(HarnessTurnContext? context) {
    _active = context;
    if (context != null) contexts.add(context);
  }
}

TurnProvenance _slackTurn(String sender, {bool delegated = false}) => TurnProvenance.channel(
  channelType: ChannelType.slack,
  sessionKey: 'agent:main:group:slack:C1',
  recipientId: 'C1',
  senderId: sender,
  delegated: delegated,
);

void main() {
  late _ContextRecordingWorker worker;
  late WorkflowTaskExecutorTestContext ctx;
  late InMemoryTaskRepository taskRepository;

  setUp(() async {
    worker = _ContextRecordingWorker()..responseText = 'Done.';
    ctx = WorkflowTaskExecutorTestContext(worker);
    taskRepository = InMemoryTaskRepository();
    await ctx.setUp(taskRepository: taskRepository);
  });

  tearDown(() => ctx.tearDown(workerDispose: worker.dispose));

  Future<void> runQueued() async {
    await ctx.executor.pollOnce();
    await ctx.executor.drain();
    await pumpEventQueue();
  }

  /// The provenance of the turn a task runs after [requester]'s live chat turn asked [tools] to create it.
  Future<TurnProvenance?> delegatedTaskTurn(McpProtocolHandler tools, String requester) async {
    worker.contexts.clear();
    final created = resultPayload(
      toolResult(
        await callTool(
          tools.forCaller(harnessRunning(() => _slackTurn(requester))),
          'task_create',
          arguments: {'title': 'Delegated work', 'description': 'Record this.', 'auto_start': true},
        ),
      ),
    );
    expect(created['status'], 'queued');
    await runQueued();
    return worker.contexts.single.provenance;
  }

  Future<void> startRun(String runId, RunOrigin origin) async {
    final now = DateTime.now();
    await ctx.workflowRuns.insert(
      WorkflowRun(
        id: runId,
        definitionName: 'delegated-provenance',
        status: WorkflowRunStatus.running,
        startedAt: now,
        updatedAt: now,
        definitionJson: const {'name': 'delegated-provenance', 'steps': []},
        variablesJson: const {'PROJECT': '_local'},
        origin: origin,
      ),
    );
  }

  Future<void> queueStep(String id, String runId) async {
    await ctx.tasks.create(
      id: id,
      title: 'Workflow step $id',
      description: 'Run $id.',
      autoStart: true,
      agentExecutionId: 'ae-$id',
      workflowRunId: runId,
      provider: 'claude',
      configJson: const {'needsWorktree': false},
    );
    await ctx.seedWorkflowExecution(id, agentExecutionId: 'ae-$id', workflowRunId: runId);
  }

  RunOrigin chatOrigin(String? sender) => RunOrigin(
    surface: ChannelType.slack.name,
    channelType: ChannelType.slack.name,
    sessionKey: 'agent:main:group:slack:C1',
    recipientId: 'C1',
    senderId: sender,
  );

  group('a delegated turn carries its requester', () {
    final admittingRow = AllowlistRowRef.parse('channel:slack:group:C0ENG');

    test('a task carries its stored admitting row', () async {
      await ctx.tasks.create(
        id: 'labelled-task',
        title: 'Channel task',
        description: 'Started from the engineering row.',
        autoStart: true,
        origin: RunOrigin(
          surface: 'slack',
          channelType: 'slack',
          recipientId: 'C0ENG',
          sessionKey: 'agent:main:group:slack:C0ENG',
          senderId: _member,
          admittingRow: admittingRow,
        ),
      );

      await runQueued();

      expect(worker.contexts.single.provenance?.admittingRow, admittingRow);
    });

    test('a workflow step carries its run origin admitting row', () async {
      await startRun(
        'labelled-run',
        RunOrigin(surface: 'slack', channelType: 'slack', recipientId: 'C0ENG', admittingRow: admittingRow),
      );
      await queueStep('labelled-step', 'labelled-run');

      await runQueued();

      expect(worker.contexts.single.provenance?.admittingRow, admittingRow);
    });

    for (final invalid in ['owner', null]) {
      test('a task with an unreadable row $invalid does not start a turn', () async {
        final task = await ctx.tasks.create(
          id: 'unreadable-row',
          title: 'Broken origin',
          description: 'Never grant owner access.',
          autoStart: true,
        );
        await taskRepository.update(
          task.copyWith(
            configJson: {
              ...task.configJson,
              'origin': {...chatOrigin(_member).toJson(), 'admittingRow': invalid},
            },
          ),
        );

        await runQueued();

        expect(worker.contexts, isEmpty);
        final failed = (await ctx.tasks.get(task.id))!;
        expect(failed.status, TaskStatus.failed);
        expect(failed.configJson['errorSummary'], contains('origin'));
      });
    }

    test('a workflow step with an admitting row but no origin channel does not start a turn', () async {
      await startRun('missing-channel', RunOrigin(surface: 'slack', admittingRow: admittingRow));
      await queueStep('missing-channel-step', 'missing-channel');

      await runQueued();

      expect(worker.contexts, isEmpty);
      final failed = (await ctx.tasks.get('missing-channel-step'))!;
      expect(failed.status, TaskStatus.failed);
      expect(failed.configJson['errorSummary'], contains('origin'));
    });

    test('a task with a chat origin runs as that sender on that channel', () async {
      await ctx.tasks.create(
        id: 'chat-task',
        title: 'Chat task',
        description: 'Started from chat.',
        autoStart: true,
        origin: chatOrigin(_member),
      );

      await runQueued();

      expect(worker.contexts.map((context) => context.provenance), [_slackTurn(_member, delegated: true)]);
    });

    test('a task with no origin keeps a turn with no provenance', () async {
      await ctx.tasks.create(id: 'plain-task', title: 'Plain', description: 'No origin.', autoStart: true);

      await runQueued();

      expect(worker.contexts.map((context) => context.provenance), [null]);
    });

    test('a task with an mcp origin keeps a turn with no provenance', () async {
      await ctx.tasks.create(
        id: 'mcp-task',
        title: 'MCP',
        description: 'From an MCP client.',
        autoStart: true,
        origin: const RunOrigin(surface: 'mcp'),
      );

      await runQueued();

      expect(worker.contexts.map((context) => context.provenance), [null]);
    });

    test('a stored chat origin naming no ChannelType fails the delegated turn', () async {
      final task = Task(
        id: 'bogus-task',
        title: 'Bogus',
        description: 'Stored with an unknown channel.',
        configJson: const {
          'origin': {
            'surface': 'slack',
            'channelType': 'bogus',
            'sessionKey': 'agent:main:dm:bogus:x',
            'recipientId': 'x',
          },
        },
        createdAt: DateTime.parse('2026-03-13T10:00:00Z'),
      );

      expect(() => delegatedTurnProvenance(task, null), throwsArgumentError);
    });

    test('a workflow step runs as the sender of the chat run it belongs to, thread included', () async {
      await startRun(
        'wf-chat',
        const RunOrigin(
          surface: 'slack',
          channelType: 'slack',
          recipientId: 'C1',
          threadId: '1700000000.000100',
          sessionKey: 'agent:main:group:slack:C1',
          senderId: _member,
        ),
      );
      await queueStep('chat-step', 'wf-chat');

      await runQueued();

      expect(worker.contexts.single.provenance, isNotNull);
      final provenance = worker.contexts.single.provenance!;
      expect(
        (
          provenance.channelType,
          provenance.senderId,
          provenance.recipientId,
          provenance.threadId,
          provenance.delegated,
        ),
        ('slack', _member, 'C1', '1700000000.000100', true),
      );
    });

    test('a workflow step keeps its channel requester when the stored origin has no reply destination', () async {
      await startRun(
        'partial-chat',
        RunOrigin.fromJson({'surface': 'slack', 'channelType': 'slack', 'senderId': _member}),
      );
      await queueStep('partial-chat-step', 'partial-chat');

      await runQueued();

      final provenance = worker.contexts.single.provenance;
      expect(provenance?.channelType, 'slack');
      expect(provenance?.senderId, _member);
      expect(provenance?.delegated, isTrue);
      expect(provenance?.sessionKey, isNull);
    });

    test('an unknown workflow channel fails even without a reply destination', () async {
      await startRun('invalid-chat', RunOrigin.fromJson({'surface': 'slack', 'channelType': 'unknown-channel'}));
      await queueStep('invalid-chat-step', 'invalid-chat');
      final task = (await ctx.tasks.get('invalid-chat-step'))!;

      await expectLater(delegatedTurnProvenance(task, ctx.workflowRuns), throwsArgumentError);
    });

    test('a workflow step of a run started outside chat stays non-channel', () async {
      for (final surface in ['web', 'api', 'cli', 'github', 'cron', 'unknown']) {
        worker.contexts.clear();
        await startRun('wf-$surface', RunOrigin(surface: surface));
        await queueStep('step-$surface', 'wf-$surface');

        await runQueued();

        expect(worker.contexts.map((context) => context.provenance), [null], reason: surface);
      }
    });
  });

  group('the shared-knowledge write gate over a delegated turn', () {
    late Directory workspace;
    late RecordingGuardAuditLogger audit;
    late McpProtocolHandler base;

    setUp(() {
      workspace = Directory.systemTemp.createTempSync('delegated_write_gate_');
      audit = RecordingGuardAuditLogger();
      final gate = KnowledgeWriteGate(
        isAdmin: const GovernanceConfig(adminSenders: [_admin]).isAdmin,
        auditLogger: audit,
        refuseFirst: (_) async => null,
      );
      base = McpProtocolHandler()
        ..registerTool(TaskCreateTool(tasks: ctx.tasks))
        ..registerTool(
          WikiWriteTool(
            authority: KnowledgeReadAuthority(kg: InMemoryTemporalKnowledgeGraphService(), mcpClients: const []),
            wiki: WikiPageStore(workspaceDir: workspace.path),
            contextualWriteGuard: gate.guardFor('wiki_write'),
          ),
        );
    });

    tearDown(() => workspace.deleteSync(recursive: true));

    Future<Map<String, dynamic>> wikiWriteDuring(TurnProvenance? turn, String slug) async => toolResult(
      await callTool(
        base.forCaller(harnessRunning(() => turn)),
        'wiki_write',
        arguments: {
          'slug': slug,
          'title': 'Delegated',
          'body': 'Written by a task.',
          'sources': ['delegated-test'],
        },
      ),
    );

    Future<TurnProvenance?> delegatedTurnOf(String requester) => delegatedTaskTurn(base, requester);

    File page(String slug) => File(p.join(workspace.path, 'wiki', '$slug.md'));

    test('a task a non-admin asked for cannot write the wiki, and the refusal is audited', () async {
      final turn = await delegatedTurnOf(_member);

      final refusal = await wikiWriteDuring(turn, 'by-member-task');

      expect(refusal['isError'], isTrue);
      expect(resultText(refusal), contains('admin_senders'));
      expect(page('by-member-task').existsSync(), isFalse);
      expect(audit.entries.map((entry) => (entry.guard, entry.tool, entry.channel, entry.peerId, entry.decision)), [
        ('KnowledgeWriteGate', 'wiki_write', 'slack', _member, 'deny'),
      ]);
    });

    test('a task an admin asked for can write the wiki, and the write is audited', () async {
      final turn = await delegatedTurnOf(_admin);

      final written = await wikiWriteDuring(turn, 'by-admin-task');

      expect(written['isError'], isNot(true));
      expect(page('by-admin-task').existsSync(), isTrue);
      expect(audit.entries.map((entry) => (entry.peerId, entry.decision)), [(_admin, 'allow')]);
    });

    test('a workflow step of a non-admin chat run cannot write the wiki', () async {
      await startRun(
        'wf-gated',
        const RunOrigin(
          surface: 'slack',
          channelType: 'slack',
          recipientId: 'C1',
          sessionKey: 'agent:main:group:slack:C1',
          senderId: _member,
        ),
      );
      await queueStep('gated-step', 'wf-gated');
      await runQueued();

      final refusal = await wikiWriteDuring(worker.contexts.single.provenance, 'by-member-step');

      expect(refusal['isError'], isTrue);
      expect(page('by-member-step').existsSync(), isFalse);
      expect(audit.entries.map((entry) => (entry.peerId, entry.decision)), [(_member, 'deny')]);
    });

    test('a workflow step of an admin chat run can write the wiki', () async {
      await startRun(
        'wf-admin',
        const RunOrigin(
          surface: 'slack',
          channelType: 'slack',
          recipientId: 'C1',
          sessionKey: 'agent:main:group:slack:C1',
          senderId: _admin,
        ),
      );
      await queueStep('admin-step', 'wf-admin');
      await runQueued();

      final written = await wikiWriteDuring(worker.contexts.single.provenance, 'by-admin-step');

      expect(written['isError'], isNot(true));
      expect(page('by-admin-step').existsSync(), isTrue);
    });

    test('a task created from a web turn records only its web origin and stays ungated like a web turn', () async {
      await callTool(
        base.forCaller(harnessRunning(() => const TurnProvenance.web(sessionKey: 'agent:main:web:abc'))),
        'task_create',
        arguments: {'title': 'Web task', 'description': 'From the web.'},
      );

      final task = (await ctx.tasks.list()).single;

      expect(task.origin, const RunOrigin(surface: 'web', sessionKey: 'agent:main:web:abc'));
      expect(await delegatedTurnProvenance(task, null), isNull);
    });
  });

  group('run control over a delegated turn', () {
    late RecordingGuardAuditLogger audit;
    late EventBus eventBus;
    late WorkflowService workflows;
    late McpProtocolHandler tools;

    setUp(() async {
      audit = RecordingGuardAuditLogger();
      eventBus = EventBus();
      workflows = WorkflowService.lifecycleOnly(
        repository: ctx.workflowRuns,
        taskService: ctx.tasks,
        messageService: ctx.messages,
        eventBus: eventBus,
        kvService: ctx.kvService,
        dataDir: ctx.tempDir.path,
      );
      final control = WorkflowRunControl(
        workflows: workflows,
        isAdmin: const GovernanceConfig(adminSenders: [_admin]).isAdmin,
        channelResolver: (channelType, senderId, displayName) => channelReviewResolver(
          channelType: channelType,
          senderId: senderId,
          displayName: displayName,
          adminSenders: const [_admin],
        ),
        auditLogger: audit,
      );
      tools = McpProtocolHandler()
        ..registerTool(TaskCreateTool(tasks: ctx.tasks))
        ..registerTool(WorkflowResumeTool(control: control))
        ..registerTool(WorkflowCancelTool(control: control))
        ..registerTool(WorkflowRequestChangesTool(control: control));
      await startRun('wf-held', const RunOrigin(surface: 'web'));
    });

    tearDown(() async {
      await workflows.dispose();
      await eventBus.dispose();
    });

    Future<Map<String, dynamic>> callRunControl(TurnProvenance? turn, String tool) async => toolResult(
      await callTool(
        tools.forCaller(harnessRunning(() => turn)),
        tool,
        arguments: {'run_id': 'wf-held', if (tool == 'workflow_request_changes') 'feedback': 'redo it'},
      ),
    );

    const controlTools = ['workflow_resume', 'workflow_cancel', 'workflow_request_changes'];

    test('a task an admin asked for cannot resume, cancel or request changes, and each refusal is audited', () async {
      final turn = await delegatedTaskTurn(tools, _admin);

      for (final tool in controlTools) {
        final refusal = await callRunControl(turn, tool);
        expect(refusal['isError'], isTrue, reason: tool);
        expect(resultText(refusal), contains('chat turn'), reason: tool);
      }

      expect(audit.entries.map((entry) => (entry.guard, entry.hook, entry.tool, entry.decision)), [
        ('RunApprovalGate', 'tool', 'resume', 'deny'),
        ('RunApprovalGate', 'tool', 'cancel', 'deny'),
        ('RunApprovalGate', 'tool', 'requestChanges', 'deny'),
      ]);
      expect((await ctx.workflowRuns.getById('wf-held'))!.status, WorkflowRunStatus.running);
    });

    test('a workflow step of an admin chat run cannot resume, cancel or request changes either', () async {
      await startRun(
        'wf-admin-run',
        const RunOrigin(
          surface: 'slack',
          channelType: 'slack',
          recipientId: 'C1',
          sessionKey: 'agent:main:group:slack:C1',
          senderId: _admin,
        ),
      );
      await queueStep('admin-run-step', 'wf-admin-run');
      await runQueued();
      final turn = worker.contexts.single.provenance;

      for (final tool in controlTools) {
        expect((await callRunControl(turn, tool))['isError'], isTrue, reason: tool);
      }

      expect(audit.entries.map((entry) => entry.decision), everyElement('deny'));
      expect(audit.entries, hasLength(3));
    });

    test('a live admin chat turn is not refused for being delegated', () async {
      final live = await callRunControl(_slackTurn(_admin), 'workflow_resume');

      expect(resultText(live), isNot(contains('needs a chat turn')));
      expect(audit.entries.single.peerId, _admin);
      expect(audit.entries.single.reason, isNot('Run control needs a chat turn'));
    });
  });
}
