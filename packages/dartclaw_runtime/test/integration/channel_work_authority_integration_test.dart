import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/config/config_load.dart';
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart' show ChannelWiring;
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/mcp/review_feedback_tool.dart';
import 'package:dartclaw_runtime/src/mcp/task_tools.dart';
import 'package:dartclaw_runtime/src/mcp/workflow_run_control_tools.dart';
import 'package:dartclaw_runtime/src/task/channel_work_authority.dart';
import 'package:dartclaw_runtime/src/task/delegated_turn_provenance.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_runtime/src/task/task_review_service.dart';
import 'package:dartclaw_runtime/src/runtime/service_wiring.dart' show wireRunControl;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/testing.dart';
import 'package:test/test.dart';

import '../guard_audit_test_support.dart';
import '../mcp/mcp_test_support.dart';
import '../runtime/channel_wiring_test_support.dart';

RunOrigin _origin(ChannelWiring channels, String space, {String? thread, bool dm = false}) {
  final threadId = thread == null ? null : 'spaces/$space/threads/$thread';
  return RunOrigin(
    surface: 'googlechat',
    channelType: 'googlechat',
    recipientId: 'spaces/$space',
    threadId: threadId,
    workBindingProof: testChannelWorkBindingProof(channels.config),
    sessionKey: channels.channelManager!.deriveSessionKey(
      ChannelMessage(
        channelType: ChannelType.googlechat,
        senderJid: 'users/123',
        groupJid: dm ? null : 'spaces/$space',
        text: '',
        metadata: {'spaceName': 'spaces/$space', threadIdMetadataKey: ?threadId},
      ),
    ),
    senderId: 'users/123',
    admittingRow: AllowlistRowRef(
      ChannelType.googlechat,
      dm ? AllowlistKind.dm : AllowlistKind.group,
      dm ? 'users/123' : 'spaces/$space',
    ),
    requestId: 'spaces/$space/messages/start',
  );
}

TurnProvenance _caller(RunOrigin origin) => TurnProvenance.channel(
  channelType: ChannelType.googlechat,
  sessionKey: origin.sessionKey,
  recipientId: origin.recipientId,
  threadId: origin.threadId,
  admittingRow: origin.admittingRow,
  workBindingProof: origin.workBindingProof,
  senderId: 'users/123',
);

Future<
  ({
    Directory directory,
    InMemoryTaskRepository taskRepository,
    InMemoryWorkflowRunRepository runs,
    TaskService tasks,
    WorkflowService workflows,
    ChannelWiring channels,
    ThreadBindingStore bindings,
    Stream<String> commandReplies,
    ChannelWorkAuthority authority,
    RecordingReviewFeedbackRepository feedback,
  })
>
_work() async {
  final directory = await Directory.systemTemp.createTemp('work-authority-');
  addTearDown(() => directory.delete(recursive: true));
  final events = EventBus();
  addTearDown(events.dispose);
  final taskRepository = InMemoryTaskRepository();
  final runs = InMemoryWorkflowRunRepository();
  final feedback = RecordingReviewFeedbackRepository();
  final tasks = TaskService(
    taskRepository,
    workflowRuns: runs,
    reviewFeedback: feedback,
    executionTransactor: const InMemoryExecutionRepositoryTransactor(),
  );
  addTearDown(tasks.dispose);
  final workflows = WorkflowService.lifecycleOnly(
    repository: runs,
    taskService: tasks,
    messageService: MessageService(baseDir: directory.path),
    eventBus: events,
    kvService: KvService(filePath: '${directory.path}/kv.json'),
    dataDir: directory.path,
  );
  addTearDown(workflows.dispose);
  final config = loadDartclawConfig(
    configPath: 'dartclaw.yaml',
    fileReader: (path) => path != 'dartclaw.yaml'
        ? null
        : '''
data_dir: ${directory.path}
features:
  thread_binding:
    enabled: true
governance:
  admin_senders: [users/123]
channels:
  google_chat:
    enabled: true
    dm_access: open
    dm_allowlist:
      - id: users/123
        development: true
    group_access: allowlist
    group_allowlist:
      - id: spaces/TEAM
        development: true
      - id: spaces/OTHER
        development: true
''',
    env: {'HOME': directory.path},
  );
  final (:channels, storage: _) = await wireTestChannels(
    config,
    runtimeCwd: directory.path,
    eventBus: events,
    taskRepository: taskRepository,
    buildAgentBinder: () => testChannelAgentBinder(config),
  );
  final manager = channels.channelManager!;
  addTearDown(manager.queue.dispose);
  final replies = StreamController<String>.broadcast();
  addTearDown(replies.close);
  final transport = FakeGoogleChatRestClient(
    onSend:
        ({
          required spaceName,
          text,
          card,
          threadKey,
          threadName,
          quotedMessageName,
          quotedMessageLastUpdateTime,
          textWithoutQuote,
          fallbackOnQuoteFailure = true,
        }) async {
          if (text != null) replies.add(text);
          return (messageName: '$spaceName/messages/reply', threadName: threadName, usedQuotedMessageMetadata: false);
        },
  );
  manager.registerChannel(
    GoogleChatChannel(
      config: const GoogleChatConfig(enabled: true),
      restClient: transport,
      dmAccess: DmAccessController(mode: DmAccessMode.open, allowlist: {'users/123'}),
    ),
  );
  final authority = ChannelWorkAuthority(channels.currentWorkRowFor);

  return (
    directory: directory,
    taskRepository: taskRepository,
    runs: runs,
    tasks: tasks,
    workflows: workflows,
    channels: channels,
    bindings: channels.taskThreadBindingStore!,
    commandReplies: replies.stream,
    authority: authority,
    feedback: feedback,
  );
}

Future<Map<String, dynamic>> call(
  McpProtocolHandler handler,
  String tool, [
  Map<String, dynamic> args = const {},
]) async => toolResult(await callTool(handler, tool, arguments: args));

void main() {
  // ADR-071 keeps granted tools subject to the actor's current reader and target scope.
  test('scopes granted work tools before projection and limits', () async {
    final (
      :taskRepository,
      :runs,
      :tasks,
      :workflows,
      :channels,
      :authority,
      :feedback,
      directory: _,
      bindings: _,
      commandReplies: _,
    ) = await _work();
    final dispatch = McpProtocolHandler()
      ..registerTool(TaskListTool(tasks: tasks, authority: authority))
      ..registerTool(ReviewListTool(tasks: tasks, authority: authority))
      ..registerTool(FeedbackListTool(feedback: feedback, tasks: tasks, workflows: workflows, authority: authority))
      ..registerTool(WorkflowStatusTool(workflows: workflows, authority: authority));
    final original = _origin(channels, 'TEAM', thread: 'A');
    final sibling = _origin(channels, 'TEAM', thread: 'B');
    final dm = _origin(channels, 'DM', dm: true);
    final now = DateTime.utc(2026, 12, 1);
    Future<void> seed(String suffix, RunOrigin origin, DateTime at) async {
      await taskRepository.insert(
        Task(
          id: 'task-$suffix',
          title: 'Title for $suffix',
          description: 'Same project',
          projectId: 'same-project',
          status: TaskStatus.review,
          createdAt: at,
          configJson: {'origin': origin.toJson()},
        ),
      );
      await runs.insert(
        WorkflowRun(
          id: 'run-$suffix',
          definitionName: 'build',
          status: WorkflowRunStatus.awaitingApproval,
          startedAt: at,
          updatedAt: at,
          currentStepIndex: 0,
          definitionJson: const {},
          contextJson: {'_approval.pending.stepId': 'approval', 'approval.approval.message': 'Approval for $suffix'},
          errorMessage: 'Failure for $suffix',
          origin: origin,
        ),
      );
      feedback.rows = [
        ReviewFeedback(
          id: 'feedback-$suffix',
          taskId: 'task-$suffix',
          projectId: 'same-project',
          resolution: ReviewFeedbackResolution.pushBack,
          text: 'Comment and link https://test.invalid/$suffix',
          resolver: systemReviewResolver,
          createdAt: at,
        ),
        ...feedback.rows,
      ];
    }

    final primary = dispatch.forCaller(harnessRunning(() => _caller(original)));
    await seed('visible', original, now);
    const listTools = [
      ('task_list', <String, dynamic>{'limit': 1}),
      ('review_list', <String, dynamic>{}),
      ('feedback_list', <String, dynamic>{'limit': 1}),
    ];
    final alone = [for (final (name, args) in listTools) await call(primary, name, args)];
    expect(resultPayload(alone.first)['tasks'], hasLength(1));
    expect(resultPayload(alone.last)['feedback'], hasLength(1));

    await seed('sibling', sibling, now.add(const Duration(seconds: 1)));
    await seed('foreign-group', _origin(channels, 'OTHER', thread: 'C'), now.add(const Duration(seconds: 2)));
    await seed('private-dm', dm, now.add(const Duration(seconds: 3)));
    final step = Task(
      id: 'step',
      title: '',
      description: '',
      createdAt: now,
      workflowRunId: 'run-visible',
      configJson: {'origin': dm.toJson()},
    );
    final turn = await delegatedTurnProvenance(step, runs);
    final delegated = dispatch.forCaller(harnessRunning(() => turn));
    for (final caller in [primary, delegated]) {
      expect([for (final (name, args) in listTools) await call(caller, name, args)], alone);
      final visible = resultPayload(await call(caller, 'workflow_status', {'run_id': 'run-visible'}));
      expect((visible['pending_approval'] as Map)['message'], 'Approval for visible');
      final hidden = await call(caller, 'workflow_status', {'run_id': 'run-sibling'});
      expect(hidden['isError'], isTrue);
      expect(resultText(hidden), isNot(contains('Approval for sibling')));
      expect(
        resultPayload(hidden)['reason'],
        resultPayload(await call(caller, 'workflow_status', {'run_id': 'run-missing'}))['reason'],
      );
    }
    for (final (origin, id) in [(sibling, 'task-sibling'), (dm, 'task-private-dm')]) {
      final results = resultPayload(await call(dispatch.forCaller(harnessRunning(() => _caller(origin))), 'task_list'));
      expect((results['tasks'] as List).map((row) => (row as Map)['task_id']), [id]);
    }
    expect(resultPayload(await call(dispatch, 'task_list'))['tasks'], hasLength(4));
    expect(resultPayload(await call(dispatch, 'review_list'))['reviews'], hasLength(4));
    expect(resultPayload(await call(dispatch, 'feedback_list'))['feedback'], hasLength(4));
    expect((await call(dispatch, 'workflow_status', {'run_id': 'run-sibling'}))['isError'], isNot(true));
  });

  test('requires the acting sender and authorized target across controls', () async {
    final (
      :directory,
      :taskRepository,
      :runs,
      :tasks,
      :workflows,
      :channels,
      :bindings,
      :commandReplies,
      :authority,
      :feedback,
    ) = await _work();
    final reviews = TaskReviewService(tasks: tasks, workAuthority: authority);
    final config = loadDartclawConfig(
      configPath: 'dartclaw.yaml',
      fileReader: (path) => path == 'dartclaw.yaml' ? 'governance:\n  admin_senders: [users/123]' : null,
      env: {'HOME': directory.path},
    );
    final control = wireRunControl(
      config: config,
      workflows: workflows,
      auditLogger: RecordingGuardAuditLogger(),
      workAuthority: authority,
    );
    final handler = McpProtocolHandler()
      ..registerTool(TaskReviewTool(reviews: reviews, isAdmin: config.governance.isAdmin))
      ..registerTool(
        TaskBindTool(
          tasks: tasks,
          bindings: bindings,
          channels: channels.channelManager!,
          authority: authority,
          isAdmin: config.governance.isAdmin,
        ),
      )
      ..registerTool(
        TaskUnbindTool(tasks: tasks, bindings: bindings, authority: authority, isAdmin: config.governance.isAdmin),
      )
      ..registerTool(WorkflowResumeTool(control: control))
      ..registerTool(WorkflowCancelTool(control: control))
      ..registerTool(WorkflowRequestChangesTool(control: control));

    final a = _origin(channels, 'TEAM', thread: 'A');
    final b = _origin(channels, 'TEAM', thread: 'B');
    final now = DateTime.utc(2026, 12, 1);
    Future<void> seed(String id, RunOrigin origin) async {
      await taskRepository.insert(
        Task(
          id: 'task-$id',
          title: 'Private $id',
          description: 'Same project',
          status: TaskStatus.review,
          createdAt: now,
          configJson: {'origin': origin.toJson()},
        ),
      );
      await runs.insert(
        WorkflowRun(
          id: 'run-$id',
          definitionName: 'build',
          status: WorkflowRunStatus.awaitingApproval,
          startedAt: now,
          updatedAt: now,
          currentStepIndex: 0,
          definitionJson: const {},
          contextJson: const {'_approval.pending.stepId': 'approval', 'approval.approval.message': 'Private gate'},
          origin: origin,
        ),
      );
    }

    await seed('a', a);
    await seed('b', b);
    await seed('legacy', RunOrigin.unknown);
    await bindings.create(
      ThreadBinding.task(
        channelType: 'googlechat',
        threadId: b.threadId!,
        taskId: 'task-b',
        createdAt: now,
        lastActivity: now,
      ),
    );

    final admin = handler.forCaller(harnessRunning(() => _caller(a)));
    final delegated = handler.forCaller(harnessRunning(() => originProvenance(a)));
    final regular = handler.forCaller(
      harnessRunning(
        () => TurnProvenance.channel(
          channelType: ChannelType.googlechat,
          sessionKey: a.sessionKey,
          recipientId: a.recipientId,
          threadId: a.threadId,
          admittingRow: a.admittingRow,
          workBindingProof: a.workBindingProof,
          senderId: 'users/456',
        ),
      ),
    );
    for (final (name, idField, additional) in [
      ('task_review', 'task_id', <String, dynamic>{'action': 'reject'}),
      ('task_bind', 'task_id', <String, dynamic>{'channel_type': 'googlechat', 'thread_id': a.threadId}),
      ('task_unbind', 'task_id', <String, dynamic>{}),
      ('workflow_resume', 'run_id', <String, dynamic>{}),
      ('workflow_cancel', 'run_id', <String, dynamic>{}),
      ('workflow_request_changes', 'run_id', <String, dynamic>{'feedback': 'Revise'}),
    ]) {
      final prefix = idField == 'task_id' ? 'task' : 'run';
      Future<Map<String, dynamic>> act(McpProtocolHandler caller, String suffix) =>
          call(caller, name, {idField: '$prefix-$suffix', ...additional});
      final absent = await act(admin, 'missing');
      final reason = resultPayload(absent)['reason'];
      expect(absent['isError'], isTrue, reason: name);
      for (final suffix in ['b', 'legacy']) {
        final foreign = await act(admin, suffix);
        expect(foreign['isError'], isTrue, reason: name);
        expect(resultPayload(foreign)['reason'], reason, reason: name);
        expect(resultText(foreign).replaceAll('$prefix-$suffix', '$prefix-missing'), resultText(absent), reason: name);
      }
      expect((await act(delegated, 'a'))['isError'], isTrue, reason: name);
      expect((await act(regular, 'a'))['isError'], isTrue, reason: name);
    }
    Future<String> command(String text, {String sender = 'users/123'}) async {
      final reply = commandReplies.first.timeout(const Duration(seconds: 5));
      channels.channelManager!.handleInboundMessage(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: sender,
          groupJid: a.recipientId,
          text: text,
          metadata: {'spaceName': a.recipientId, threadIdMetadataKey: a.threadId},
        ),
      );
      return reply;
    }

    expect(await command('/bind task-b'), 'Task task-b not found.');
    expect(await command('/bind task-missing'), 'Task task-missing not found.');
    expect(await command('/bind task-a', sender: 'users/456'), 'Only admin senders can use this command.');
    expect(await command('/unbind'), 'No binding found for this thread.');
    await bindings.create(
      ThreadBinding.task(
        channelType: 'googlechat',
        threadId: a.threadId!,
        taskId: 'task-b',
        createdAt: now,
        lastActivity: now,
      ),
    );
    expect(await command('/unbind'), 'No binding found for this thread.');
    expect(bindings.lookupByThread('googlechat', a.threadId!)?.targetId, 'task-b');
    await bindings.delete('googlechat', a.threadId!);
    expect(await command('/bind task-a'), 'Bound to task task-a.');
    expect(await command('/unbind'), contains('Unbound from task task-a.'));

    expect((await tasks.list()).map((task) => task.status), everyElement(TaskStatus.review));
    expect((await runs.list()).map((run) => run.status), everyElement(WorkflowRunStatus.awaitingApproval));
    expect(bindings.lookupByThread('googlechat', a.threadId!), isNull);
    expect(bindings.lookupByThread('googlechat', b.threadId!)?.targetId, 'task-b');
    expect(feedback.appended, isEmpty);
    final accepted = await call(admin, 'task_review', {'task_id': 'task-a', 'action': 'reject'});
    expect(accepted['isError'], isNot(true));
    expect((await tasks.get('task-a'))!.status, TaskStatus.rejected);
    expect((await call(admin, 'task_review', {'task_id': 'task-a', 'action': 'reject'}))['isError'], isTrue);
    expect(feedback.appended.single.taskId, 'task-a');
  });
}
