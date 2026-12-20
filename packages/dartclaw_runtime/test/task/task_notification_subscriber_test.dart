import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:test/test.dart';

import 'channel_notification_test_support.dart';

void main() {
  late InMemoryTaskRepository repo;
  late TaskService tasks;
  late EventBus eventBus;
  late FakeChannel channel;
  late RecordingMessageQueue queue;
  late ChannelManager channelManager;
  late TaskNotificationSubscriber subscriber;

  setUp(() async {
    repo = InMemoryTaskRepository();
    tasks = TaskService(repo);
    eventBus = EventBus();
    queue = RecordingMessageQueue();
    channel = FakeChannel(ownedJids: {'sender@s.whatsapp.net'});
    channelManager = ChannelManager(
      queue: queue,
      config: const ChannelConfig.defaults(),
      taskBridge: ChannelTaskBridge(),
    );
    channelManager.registerChannel(channel);
    subscriber = TaskNotificationSubscriber(
      authority: loadedNotificationOrigin,
      tasks: tasks,
      channelManager: channelManager,
    );
    subscriber.subscribe(eventBus);
  });

  tearDown(() async {
    await subscriber.dispose();
    await channelManager.dispose();
    await eventBus.dispose();
    await tasks.dispose();
  });

  test('task-shaped channel text follows normal routing and creates no task notification', () async {
    channelManager.handleInboundMessage(
      ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'sender@s.whatsapp.net',
        text: 'task: fix the login bug',
      ),
    );
    await flushAsync();

    expect(queue.enqueued, hasLength(1));
    expect(queue.enqueued.single.message.text, 'task: fix the login bug');
    expect(await tasks.list(), isEmpty);
    expect(channel.sentMessages, isEmpty);
  });

  test('sends review notification for channel-originated tasks', () async {
    final task = await _createChannelTask(tasks);
    await tasks.transition(task.id, TaskStatus.running);
    final review = await tasks.transition(task.id, TaskStatus.review);

    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: TaskStatus.running,
        newStatus: review.status,
        trigger: 'system',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect(
      channel.sentMessages.single.$2.text,
      "Task '${task.title}' needs review. Review it in the web UI, or tell me here to accept or reject it.",
    );
  });

  // Removing the host-side accept/reject grammar removed the only call to
  // action a channel without an interactive card had: the notification named
  // work and left the reader nowhere to go. Neither route named here is a
  // grammar — the host parses no reply, and "tell me" reaches the agent.
  test('a review-ready notification links the task when the deployment declares a base URL', () async {
    await subscriber.dispose();
    subscriber = TaskNotificationSubscriber(
      authority: loadedNotificationOrigin,
      tasks: tasks,
      channelManager: channelManager,
      baseUrl: 'https://dartclaw.example/',
    );
    subscriber.subscribe(eventBus);

    final task = await tasks.create(
      id: 'task-linked',
      title: 'Linked',
      description: 'Linked',
      autoStart: true,
      origin: channelOrigin(),
    );
    await tasks.transition(task.id, TaskStatus.running);
    final review = await tasks.transition(task.id, TaskStatus.review);
    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: TaskStatus.running,
        newStatus: review.status,
        trigger: 'system',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect(
      channel.sentMessages.single.$2.text,
      "Task 'Linked' needs review. Review it at https://dartclaw.example/tasks/task-linked, "
      'or tell me here to accept or reject it.',
    );
  });

  test('sends accepted and rejected notifications for review outcomes', () async {
    final cases = <(String, TaskStatus, String)>[
      ('task-accepted', TaskStatus.accepted, "Task 'Task' accepted."),
      ('task-rejected', TaskStatus.rejected, "Task 'Task' rejected. Changes discarded."),
    ];

    for (final (taskId, terminalStatus, expectedText) in cases) {
      channel.sentMessages.clear();
      final task = await tasks.create(
        id: taskId,
        title: 'Task',
        description: 'Task',
        autoStart: true,
        origin: channelOrigin(),
      );
      await tasks.transition(task.id, TaskStatus.running);
      final review = await tasks.transition(task.id, TaskStatus.review);
      final terminal = await tasks.transition(task.id, terminalStatus);

      eventBus.fire(
        TaskStatusChangedEvent(
          taskId: task.id,
          oldStatus: review.status,
          newStatus: terminal.status,
          trigger: 'system',
          timestamp: DateTime.now(),
        ),
      );
      await flushAsync();

      expect(channel.sentMessages, hasLength(1));
      expect(channel.sentMessages.single.$1, 'sender@s.whatsapp.net');
      expect(channel.sentMessages.single.$2.text, expectedText);
    }
  });

  test('keeps merge wording for accepted worktree-backed tasks', () async {
    final task = await tasks.create(
      id: 'task-accepted-worktree',
      title: 'Task',
      description: 'Task',
      autoStart: true,
      configJson: {'needsWorktree': true},
      origin: channelOrigin(),
    );
    await tasks.updateFields(
      task.id,
      worktreeJson: const {
        'path': '/tmp/worktree',
        'branch': 'dartclaw/task-task-accepted-worktree',
        'createdAt': '2026-03-13T10:00:00.000Z',
      },
    );
    await tasks.transition(task.id, TaskStatus.running);
    final review = await tasks.transition(task.id, TaskStatus.review);
    final accepted = await tasks.transition(task.id, TaskStatus.accepted);

    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: review.status,
        newStatus: accepted.status,
        trigger: 'system',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect(channel.sentMessages.single.$2.text, "Task 'Task' accepted. Changes merged.");
  });

  test('does not notify for non-channel tasks', () async {
    final task = await tasks.create(
      id: 'task-1',
      title: 'Task',
      description: 'Description',
      configJson: const {'needsWorktree': false},
      autoStart: true,
    );
    final running = await tasks.transition(task.id, TaskStatus.running);

    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: TaskStatus.queued,
        newStatus: running.status,
        trigger: 'system',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect(channel.sentMessages, isEmpty);
  });

  test('ignores non-notifiable transitions', () async {
    final task = await _createChannelTask(tasks, autoStart: false);

    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: TaskStatus.draft,
        newStatus: TaskStatus.draft,
        trigger: 'channel',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect(channel.sentMessages, isEmpty);
  });

  test('handles channel delivery failures without throwing', () async {
    channel.throwOnSend = true;
    final task = await _createChannelTask(tasks);
    await tasks.transition(task.id, TaskStatus.running);
    final review = await tasks.transition(task.id, TaskStatus.review);

    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: TaskStatus.running,
        newStatus: review.status,
        trigger: 'system',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect((await tasks.get(task.id))!.status, TaskStatus.review);
  });

  test('ignores unknown channel types in task origin', () async {
    // A stored row, because the task service writes only origins it is given.
    await repo.insert(
      Task(
        id: 'task-1',
        title: 'Task',
        description: 'Description',
        status: TaskStatus.running,
        configJson: const {
          'origin': {'channelType': 'bogus', 'sessionKey': 'agent:main:dm:contact:alice', 'recipientId': 'alice'},
        },
        createdAt: DateTime.parse('2026-03-13T10:00:00Z'),
      ),
    );

    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: 'task-1',
        oldStatus: TaskStatus.queued,
        newStatus: TaskStatus.running,
        trigger: 'system',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect(channel.sentMessages, isEmpty);
  });

  test('an mcp-origin task posts nothing', () async {
    final task = await tasks.create(
      id: 'task-mcp',
      title: 'Task',
      description: 'Task',
      autoStart: true,
      origin: const RunOrigin(surface: 'mcp'),
    );
    final running = await tasks.transition(task.id, TaskStatus.running);
    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: TaskStatus.queued,
        newStatus: running.status,
        trigger: 'system',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect(channel.sentMessages, isEmpty);
  });

  test('a task stored by 0.28.1 with a chat origin still posts to its recipient', () async {
    await repo.insert(
      Task(
        id: 'task-legacy',
        title: 'Legacy',
        description: 'Legacy',
        status: TaskStatus.running,
        configJson: const {
          'origin': {
            'channelType': 'whatsapp',
            'sessionKey': 'agent:main:dm:whatsapp:sender%40s.whatsapp.net',
            'recipientId': 'sender@s.whatsapp.net',
            'contactId': 'sender@s.whatsapp.net',
            'senderId': 'sender@s.whatsapp.net',
            'senderDisplayName': 'Ada',
          },
        },
        createdAt: DateTime.parse('2026-03-13T10:00:00Z'),
      ),
    );
    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: 'task-legacy',
        oldStatus: TaskStatus.queued,
        newStatus: TaskStatus.running,
        trigger: 'system',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect(channel.sentMessages.single.$1, 'sender@s.whatsapp.net');
    expect(channel.sentMessages.single.$2.text, "Task 'Legacy' is now running.");
  });

  test('formats failure notifications with error summaries when present', () async {
    final task = await tasks.create(
      id: 'task-1',
      title: 'Task',
      description: 'Description',
      autoStart: true,
      configJson: {'errorSummary': 'token budget exceeded'},
      origin: channelOrigin(),
    );
    final running = await tasks.transition(task.id, TaskStatus.running);
    await tasks.transition(task.id, TaskStatus.failed);

    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: running.status,
        newStatus: TaskStatus.failed,
        trigger: 'system',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync();

    expect(channel.sentMessages.single.$2.text, "Task 'Task' failed: token budget exceeded.");
  });
}

Future<Task> _createChannelTask(TaskService tasks, {bool autoStart = true}) {
  return tasks.create(id: 'task-1', title: 'Task', description: 'Task', autoStart: autoStart, origin: channelOrigin());
}
