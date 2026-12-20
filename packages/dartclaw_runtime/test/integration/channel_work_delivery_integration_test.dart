import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show channelReviewResolver;
import 'package:dartclaw_runtime/src/runtime/service_wiring.dart' show sendNotificationToOriginChannel;
import 'package:dartclaw_runtime/src/task/task_notification_subscriber.dart';
import 'package:dartclaw_runtime/src/task/channel_notification_delivery.dart';
import 'package:dartclaw_runtime/src/task/channel_work_authority.dart';
import 'package:dartclaw_runtime/src/task/delegated_turn_provenance.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_runtime/src/task/workflow_run_control.dart';
import 'package:dartclaw_runtime/src/task/workflow_run_notification_subscriber.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../guard_audit_test_support.dart';

const _origin = RunOrigin(
  surface: 'googlechat',
  channelType: 'googlechat',
  recipientId: 'spaces/TEAM',
  threadId: 'spaces/TEAM/threads/A',
  sessionKey: 'agent:main:group:googlechat:spaces/TEAM:thread:spaces/TEAM/threads/A',
  senderId: 'users/123',
  admittingRow: AllowlistRowRef(ChannelType.googlechat, AllowlistKind.group, 'spaces/TEAM'),
  requestId: 'spaces/TEAM/messages/start',
);

void main() {
  // ADR-072 requires a recheck at delivery and forbids redirecting a revoked route.
  test('keeps work and delivery associated with the authorized origin', () async {
    final directory = await Directory.systemTemp.createTemp('work-delivery-');
    addTearDown(() => directory.delete(recursive: true));
    final events = EventBus();
    addTearDown(events.dispose);
    final tasks = TaskService(InMemoryTaskRepository());
    addTearDown(tasks.dispose);
    final sessions = InMemorySessionService();
    final threads = FakeThreadedNotifications(threadMetadataKey: threadIdMetadataKey);
    final chat = FakeChannel(type: ChannelType.googlechat, ownsAllJids: true, threadedNotifications: threads);
    final configured = FakeChannel(type: ChannelType.whatsapp, ownsAllJids: true);
    final manager = ChannelManager(queue: RecordingMessageQueue(), config: const ChannelConfig.defaults())
      ..registerChannel(chat)
      ..registerChannel(configured);
    final bindings = ThreadBindingStore(File('${directory.path}/bindings.json'));
    final now = DateTime.utc(2026, 12, 1);
    final session = await sessions.getOrCreateByKey(_origin.sessionKey!, type: SessionType.channel);
    final task = await tasks.create(
      id: 'task',
      title: 'Private work',
      description: 'First task',
      sessionId: session.id,
      origin: _origin,
    );
    await bindings.create(
      ThreadBinding.task(
        channelType: 'googlechat',
        threadId: 'spaces/TEAM/threads/B',
        taskId: task.id,
        createdAt: now,
        lastActivity: now,
      ),
    );
    var current = true;
    final authority = ChannelWorkAuthority(
      (origin) =>
          current &&
              origin.admittingRow != null &&
              (origin.sessionKey?.contains(':thread:') != true || origin.threadId != null)
          ? GroupEntry(id: origin.admittingRow!.rowId)
          : null,
    );
    final deliveryWarnings = <String>[];
    final logs = Logger.root.onRecord.listen((record) {
      if (record.loggerName == 'ChannelNotificationDelivery' && record.level >= Level.WARNING) {
        deliveryWarnings.add(record.message);
      }
    });
    addTearDown(logs.cancel);
    final delivery = ChannelNotificationDelivery(authority: authority);
    final subscriber = TaskNotificationSubscriber(tasks: tasks, channelManager: manager, authority: authority)
      ..subscribe(events);
    addTearDown(subscriber.dispose);
    events.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: TaskStatus.running,
        newStatus: TaskStatus.review,
        trigger: 'test',
        timestamp: now,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(threads.sends.single.threadId, _origin.threadId);

    await sendNotificationToOriginChannel(
      sessionId: session.id,
      text: 'budget notice',
      label: 'budget',
      taskService: tasks,
      taskId: task.id,
      channelManager: manager,
      delivery: delivery,
    );
    expect(threads.sends.last.threadId, _origin.threadId);

    final unthreaded = RunOrigin(
      surface: _origin.surface,
      channelType: _origin.channelType,
      recipientId: 'spaces/PLAIN',
      sessionKey: 'agent:main:group:googlechat:spaces/PLAIN',
      senderId: _origin.senderId,
      admittingRow: const AllowlistRowRef(ChannelType.googlechat, AllowlistKind.group, 'spaces/PLAIN'),
    );
    final runs = <String, WorkflowRun>{
      for (final (id, origin) in [('plain', unthreaded), ('operator', const RunOrigin(surface: 'api'))])
        id: WorkflowRun(
          id: id,
          definitionName: 'build',
          status: WorkflowRunStatus.completed,
          startedAt: now,
          updatedAt: now,
          currentStepIndex: 0,
          definitionJson: const {},
          contextJson: const {},
          origin: origin,
        ),
    };
    final workflowSubscriber = WorkflowRunNotificationSubscriber(
      lookupRun: (id) async => runs[id],
      channelManager: manager,
      threadBindings: bindings,
      authority: authority,
      configured: const WorkflowChatNotificationsConfig(channel: ChannelType.whatsapp, recipient: '+46700000001'),
    )..subscribe(events);
    addTearDown(workflowSubscriber.dispose);
    for (final run in runs.values) {
      events.fire(
        WorkflowRunStatusChangedEvent(
          runId: run.id,
          definitionName: run.definitionName,
          oldStatus: WorkflowRunStatus.running,
          newStatus: run.status,
          timestamp: now,
        ),
      );
    }
    await pumpEventQueue();
    await workflowSubscriber.settled();
    expect(chat.sentMessages.last.$1, 'spaces/PLAIN');
    expect(configured.sentMessages.single.$1, '+46700000001');

    final malformed = await tasks.create(
      id: 'missing-thread',
      title: 'Private work',
      description: 'First task',
      origin: RunOrigin(
        surface: _origin.surface,
        channelType: _origin.channelType,
        recipientId: _origin.recipientId,
        sessionKey: _origin.sessionKey,
        senderId: _origin.senderId,
        admittingRow: _origin.admittingRow,
      ),
    );
    Future<void> warning(String taskId, String label) => sendNotificationToOriginChannel(
      sessionId: session.id,
      taskId: taskId,
      text: 'private warning body',
      label: label,
      taskService: tasks,
      channelManager: manager,
      delivery: delivery,
    );

    await warning(malformed.id, 'budget');
    current = false;
    await warning(task.id, 'loop');
    expect(threads.sends, hasLength(2));
    current = true;
    threads.sendError = StateError('private provider error body');
    await warning(task.id, 'budget');
    expect(threads.sends, hasLength(3));
    expect(threads.sends.last.threadId, _origin.threadId);
    expect(chat.sentMessages.map((message) => message.$1), ['spaces/PLAIN']);
    expect(configured.sentMessages, hasLength(1));
    expect(deliveryWarnings, [
      contains('budget for missing-thread: original conversation unavailable'),
      contains('loop for task: original conversation unavailable'),
      allOf(contains('budget for task'), contains('StateError')),
    ]);
    expect(deliveryWarnings.join(), isNot(contains('private')));
    expect((await tasks.get(task.id))?.status, task.status);
  });
  for (final bindingEnabled in [false, true]) {
    test(
      'keeps work and delivery associated with the authorized origin after restart (binding: $bindingEnabled)',
      () async {
        final directory = await Directory.systemTemp.createTemp('work-revision-');
        addTearDown(() => directory.delete(recursive: true));
        final events = EventBus();
        addTearDown(events.dispose);
        final checkpoint = '${directory.path}/execution.json';
        final feedback = RecordingReviewFeedbackRepository();
        final posts = <(String, String?, String)>[];
        final client = FakeGoogleChatRestClient(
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
                final message = '$spaceName/messages/post-${posts.length + 1}';
                posts.add((spaceName, threadName, message));
                return (messageName: message, threadName: threadName, usedQuotedMessageMetadata: false);
              },
        );
        const config = GoogleChatConfig(enabled: true);
        final chat = GoogleChatChannel(config: config, restClient: client);
        final configured = FakeChannel(type: ChannelType.whatsapp, ownsAllJids: true);
        final channels = ChannelManager(queue: RecordingMessageQueue(), config: const ChannelConfig.defaults())
          ..registerChannel(chat)
          ..registerChannel(configured);
        final bindings = ThreadBindingStore(File('${directory.path}/bindings.json'));
        if (bindingEnabled) {
          await bindings.create(
            ThreadBinding.task(
              channelType: 'googlechat',
              threadId: 'spaces/TEAM/threads/B',
              taskId: 'task-in-b',
              createdAt: DateTime.utc(2026, 12, 1),
              lastActivity: DateTime.utc(2026, 12, 1),
            ),
          );
        }

        var current = true;
        final authority = ChannelWorkAuthority(
          (origin) =>
              current && origin.admittingRow == _origin.admittingRow ? const GroupEntry(id: 'spaces/TEAM') : null,
        );
        const adminSenders = ['users/123'];
        Future<
          ({
            FileExecutionStore store,
            FileWorkflowRunRepository runs,
            TaskService tasks,
            WorkflowService workflows,
            WorkflowRunNotificationSubscriber notices,
          })
        >
        start({String? statePath, _RevisionRestart? restart}) async {
          final store = await FileExecutionStore.open(statePath ?? checkpoint);
          final runs = FileWorkflowRunRepository(store);
          final taskRows = FileTaskRepository(store);
          final agentRows = FileAgentExecutionRepository(store);
          final stepRows = FileWorkflowStepExecutionRepository(store);
          final tasks = TaskService(
            taskRows,
            workflowRuns: runs,
            eventBus: events,
            executionTransactor: store,
            agentExecutionRepository: agentRows,
          );
          final workflows = WorkflowService(
            repository: runs,
            taskService: tasks,
            messageService: MessageService(baseDir: '${directory.path}/messages'),
            persistencePorts: WorkflowPersistencePorts(
              taskRepository: taskRows,
              agentExecutionRepository: agentRows,
              workflowStepExecutionRepository: stepRows,
              executionRepositoryTransactor: restart == null ? store : restart.withStore(store),
              reviewFeedback: feedback,
            ),
            eventBus: events,
            kvService: KvService(filePath: '${directory.path}/kv.json'),
            dataDir: directory.path,
          );
          final notices = WorkflowRunNotificationSubscriber(
            lookupRun: runs.getById,
            channelManager: channels,
            threadBindings: bindingEnabled ? bindings : null,
            authority: authority,
            issueInteraction: workflows.issueApprovalInteraction,
            bindPost: workflows.bindApprovalPost,
            configured: const WorkflowChatNotificationsConfig(channel: ChannelType.whatsapp, recipient: '+46700000001'),
          )..subscribe(events);
          return (store: store, runs: runs, tasks: tasks, workflows: workflows, notices: notices);
        }

        final initial = await start();
        final definition = WorkflowDefinition(
          name: 'revision',
          description: 'Revise the draft',
          steps: const [
            WorkflowStep(id: 'draft', name: 'Draft', prompts: ['Draft the summary'], allowedTools: ['workflow_status']),
            WorkflowStep(
              id: 'gate',
              name: 'Gate',
              taskType: WorkflowTaskType.approval,
              prompts: ['Review the draft'],
              revise: 'draft',
            ),
          ],
        );
        final now = DateTime.utc(2026, 12, 1);
        await initial.runs.insert(
          WorkflowRun(
            id: 'run',
            definitionName: definition.name,
            status: WorkflowRunStatus.awaitingApproval,
            startedAt: now,
            updatedAt: now,
            currentStepIndex: 2,
            definitionJson: definition.toJson(),
            contextJson: const {
              '_approval.pending.stepId': 'gate',
              '_approval.pending.stepIndex': 1,
              'gate.approval.status': 'pending',
              'data': <String, dynamic>{},
              'variables': <String, dynamic>{},
            },
            origin: _origin,
          ),
        );
        events.fire(
          WorkflowApprovalRequestedEvent(runId: 'run', stepId: 'gate', message: 'Review the draft', timestamp: now),
        );
        await pumpEventQueue();
        await initial.notices.settled();
        expect(posts.single.$2, _origin.threadId);
        final previous = WorkflowApprovalInteraction.of((await initial.runs.getById('run'))!)!;
        expect(previous.post?.threadId, _origin.threadId);
        await initial.notices.dispose();
        await initial.workflows.dispose();
        await initial.tasks.dispose();
        await initial.store.close();

        final restart = _RevisionRestart();
        final withApproval = await start(restart: restart);
        addTearDown(() async {
          restart.stop();
          await withApproval.notices.dispose();
          await withApproval.workflows.dispose();
          await withApproval.tasks.dispose();
          await withApproval.store.close();
        });
        await withApproval.workflows.recoverIncompleteRuns();
        WorkflowRunControl controlFor(WorkflowService workflows) => WorkflowRunControl(
          workflows: workflows,
          workAuthority: authority,
          isAdmin: const GovernanceConfig(adminSenders: adminSenders).isAdmin,
          auditLogger: RecordingGuardAuditLogger(),
          channelResolver: (channelType, senderId, displayName) => channelReviewResolver(
            channelType: channelType,
            senderId: senderId,
            displayName: displayName,
            adminSenders: adminSenders,
          ),
        );
        var control = controlFor(withApproval.workflows);
        final webhook = GoogleChatWebhookHandler(
          channel: chat,
          jwtVerifier: FakeGoogleJwtVerifier(),
          config: config,
          runApprovalHandler: (request) => control.handleApproval(request),
        );
        Future<String> interact(
          WorkflowApprovalInteraction approval,
          String action, {
          String? dialogType,
          String? text,
          String? thread = 'spaces/TEAM/threads/A',
          String sender = 'users/123',
          String runId = 'run',
          Map<String, String>? dialogParameters,
          String? clickedPost,
        }) async {
          final response = await webhook.handle(
            Request(
              'POST',
              Uri.parse('http://localhost/integrations/googlechat'),
              headers: const {'authorization': 'Bearer token'},
              body: jsonEncode({
                'type': 'CARD_CLICKED',
                'space': {'name': 'spaces/TEAM', 'spaceType': 'SPACE', 'spaceThreadingState': 'THREADED_MESSAGES'},
                if (dialogParameters == null)
                  'message': {
                    'name': clickedPost ?? approval.post!.messageId,
                    if (thread != null) 'thread': {'name': thread},
                  },
                if (dialogType != null) ...{'isDialogEvent': true, 'dialogEventType': dialogType},
                'user': {'name': sender, 'displayName': 'Member'},
                'common': {
                  'invokedFunction': action,
                  'parameters': dialogParameters ?? {'runId': runId, 'stepId': 'gate', 'nonce': approval.nonce},
                  if (text != null)
                    'formInputs': {
                      'feedback': {
                        'stringInputs': {
                          'value': [text],
                        },
                      },
                    },
                },
              }),
            ),
          );
          return response.readAsString();
        }

        for (final (sender, thread, post) in [
          ('users/999', _origin.threadId, previous.post!.messageId),
          ('users/123', 'spaces/TEAM/threads/B', previous.post!.messageId),
          ('users/123', _origin.threadId, 'spaces/TEAM/messages/forwarded'),
        ]) {
          final refusal = jsonDecode(
            await interact(previous, 'run_approve', sender: sender, thread: thread, clickedPost: post),
          );
          expect(refusal['privateMessageViewer'], {'name': sender});
          expect(refusal['text'], isNotEmpty);
        }
        final foreign = await interact(
          previous,
          'run_request_changes',
          dialogType: 'REQUEST_DIALOG',
          thread: 'spaces/TEAM/threads/B',
        );
        expect(
          foreign,
          await interact(previous, 'run_request_changes', dialogType: 'REQUEST_DIALOG', runId: 'missing'),
        );
        expect(foreign, isNot(contains('run_request_changes_submit')));
        final dialog = jsonDecode(await interact(previous, 'run_request_changes', dialogType: 'REQUEST_DIALOG'));
        final body = dialog['actionResponse']['dialogAction']['dialog']['body'];
        final widgets = body['sections'].single['widgets'] as List;
        final submit = widgets
            .singleWhere((w) => w['buttonList'] != null)['buttonList']['buttons']
            .single['onClick']['action'];
        expect(submit['function'], 'run_request_changes_submit');
        // Chat returns the button's parameters as a map and can omit the message.
        final parameters = {
          for (final entry in submit['parameters'] as List) entry['key'] as String: entry['value'] as String,
        };
        expect(parameters['postMessageId'], previous.post!.messageId);
        expect(parameters['postThreadId'], _origin.threadId);
        for (final altered in [
          {'postThreadId': 'spaces/TEAM/threads/B'},
          {'postMessageId': 'spaces/TEAM/messages/forwarded'},
        ]) {
          expect(
            await interact(
              previous,
              'run_request_changes_submit',
              dialogType: 'SUBMIT_DIALOG',
              dialogParameters: {...parameters, ...altered},
              text: 'wrong origin',
            ),
            contains('INVALID_ARGUMENT'),
          );
        }
        expect(
          await interact(
            previous,
            'run_request_changes_submit',
            dialogType: 'SUBMIT_DIALOG',
            text: 'wrong sender',
            sender: 'users/999',
            dialogParameters: parameters,
          ),
          contains('INVALID_ARGUMENT'),
        );
        expect(feedback.appended, isEmpty);
        expect(client.editedCards, isEmpty);
        expect((await withApproval.runs.getById('run'))!.status, WorkflowRunStatus.awaitingApproval);
        expect(
          await interact(
            previous,
            'run_request_changes_submit',
            dialogType: 'SUBMIT_DIALOG',
            text: 'Revise item three',
            dialogParameters: bindingEnabled ? parameters : null,
          ),
          contains('"statusCode":"OK"'),
        );
        await restart.dispatchReached.future.timeout(const Duration(seconds: 5));
        await withApproval.notices.settled();
        expect(client.editedCards.single.$1, previous.post?.messageId);
        expect(await withApproval.tasks.listByWorkflowRunIds(['run']), isEmpty);
        final recoveryPath = '${directory.path}/recovery.json';
        await File(checkpoint).copy(recoveryPath);
        await withApproval.notices.dispose();

        final restarted = await start(statePath: recoveryPath);
        addTearDown(() async {
          await restarted.notices.dispose();
          await restarted.workflows.dispose();
          await restarted.tasks.dispose();
          await restarted.store.close();
        });
        control = controlFor(restarted.workflows);
        final queued = events.on<TaskStatusChangedEvent>().firstWhere(
          (event) => event.trigger == 'workflow' && event.newStatus == TaskStatus.queued,
        );
        await restarted.workflows.recoverIncompleteRuns();
        final revision = await restarted.tasks.get((await queued.timeout(const Duration(seconds: 5))).taskId);
        expect(revision?.workflowRunId, 'run');
        expect(revision?.description, contains('Revise item three'));
        final provenance = await delegatedTurnProvenance(revision!, restarted.runs);
        expect(
          (provenance?.admittingRow, provenance?.requestId, provenance?.delegated),
          (_origin.admittingRow, _origin.requestId, true),
        );
        expect(revision.configJson['allowedTools'], ['workflow_status']);
        expect(
          await interact(previous, 'run_request_changes_submit', dialogType: 'SUBMIT_DIALOG', text: 'replay'),
          contains('INVALID_ARGUMENT'),
        );
        expect(feedback.appended.map((row) => (row.revision, row.text)), [(1, 'Revise item three')]);
        final pending = events.on<WorkflowApprovalRequestedEvent>().first;
        for (final status in [TaskStatus.running, TaskStatus.review, TaskStatus.accepted]) {
          await restarted.tasks.transition(revision.id, status);
        }
        await pending.timeout(const Duration(seconds: 5));
        await restarted.notices.settled();
        expect(client.editedCards.single.$1, previous.post?.messageId);
        final next = WorkflowApprovalInteraction.of((await restarted.runs.getById('run'))!)!;
        final completed = events.on<WorkflowRunStatusChangedEvent>().firstWhere(
          (event) => event.runId == 'run' && event.newStatus == WorkflowRunStatus.completed,
        );
        expect(await interact(next, 'run_approve'), anyOf('{}', isEmpty));
        await completed.timeout(const Duration(seconds: 5));
        await restarted.notices.settled();
        expect(posts.map((post) => (post.$1, post.$2)), everyElement((_origin.recipientId, _origin.threadId)));
        expect(posts, hasLength(3));
        expect(await restarted.tasks.listByWorkflowRunIds(['run']), hasLength(1));
        expect(client.editedCards.map((edit) => edit.$1), [previous.post?.messageId, next.post?.messageId]);
        expect(configured.sentMessages, isEmpty);

        current = false;
        events.fire(
          WorkflowRunStatusChangedEvent(
            runId: 'run',
            definitionName: definition.name,
            oldStatus: WorkflowRunStatus.running,
            newStatus: WorkflowRunStatus.failed,
            timestamp: now,
          ),
        );
        await pumpEventQueue();
        await restarted.notices.settled();
        expect(posts, hasLength(3));
        expect(configured.sentMessages, isEmpty);
        expect((await restarted.runs.getById('run'))!.status, WorkflowRunStatus.completed);
      },
    );
  }
}

// Holds the old executor before its first revision task write so the test can reopen its committed checkpoint.
final class _RevisionRestart implements ExecutionRepositoryTransactor {
  final dispatchReached = Completer<void>();
  final _stop = Completer<void>();
  FileExecutionStore? _store;
  var _committedResolution = false;

  _RevisionRestart withStore(FileExecutionStore store) {
    _store = store;
    return this;
  }

  void stop() {
    if (!_stop.isCompleted) _stop.complete();
  }

  @override
  Future<T> transaction<T>(FutureOr<T> Function() action) async {
    if (_committedResolution) {
      dispatchReached.complete();
      await _stop.future;
      throw StateError('First runtime stopped before revision dispatch');
    }
    final result = await _store!.transaction(action);
    _committedResolution = true;
    return result;
  }
}
