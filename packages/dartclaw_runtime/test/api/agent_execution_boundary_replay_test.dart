import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/alerts/alert_router.dart';
import 'package:dartclaw_runtime/src/api/task_sse_routes.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../alerts/alert_test_support.dart';

void main() {
  late EventBus eventBus;
  late TaskService tasks;
  late AlertRouter alertRouter;
  late FakeAlertDeliveryAdapter adapter;
  late Handler handler;

  setUp(() async {
    eventBus = EventBus();
    tasks = TaskService(InMemoryTaskRepository(), eventBus: eventBus);
    adapter = FakeAlertDeliveryAdapter();
    alertRouter = AlertRouter(
      bus: eventBus,
      adapter: adapter,
      config: const AlertsConfig(
        enabled: true,
        targets: [AlertTarget(channel: 'signal', recipient: '+2000')],
        routes: {
          'task_failure': ['0'],
        },
        cooldownSeconds: 300,
        burstThreshold: 5,
      ),
      taskLookup: tasks.get,
    );
    handler = taskSseRoutes(tasks, eventBus).call;
  });

  tearDown(() async {
    await alertRouter.cancel();
    await eventBus.dispose();
    await tasks.dispose();
  });

  Future<Map<String, dynamic>> nextFrame(StreamIterator<String> iterator) async {
    final hasFrame = await iterator.moveNext().timeout(const Duration(seconds: 1));
    expect(hasFrame, isTrue);
    final dataLine = iterator.current.trim().split('\n').first;
    return jsonDecode(dataLine.substring('data: '.length)) as Map<String, dynamic>;
  }

  test('replay across AlertRouter and TaskSseRoutes stays stable', () async {
    final task = await tasks.create(
      id: 'task-1',
      title: 'Replay task',
      description: 'Fail deterministically',
      configJson: const {'needsWorktree': false},
      autoStart: true,
      createdBy: 'operator',
      now: DateTime.parse('2026-03-10T10:00:00Z'),
    );
    await tasks.transition(task.id, TaskStatus.running, now: DateTime.parse('2026-03-10T10:01:00Z'));

    final response = await handler(Request('GET', Uri.parse('http://localhost/api/tasks/events')));
    final iterator = StreamIterator(response.read().transform(utf8.decoder));
    addTearDown(iterator.cancel);
    await nextFrame(iterator);

    await tasks.transition(task.id, TaskStatus.failed, now: DateTime.parse('2026-03-10T10:02:00Z'));
    final ssePayload = await nextFrame(iterator);

    final replay = <String, dynamic>{
      'alerts': adapter.delivered
          .map((entry) => {'channel': entry.$1.channel, 'recipient': entry.$1.recipient, 'text': entry.$2.text})
          .toList(growable: false),
      'taskSsePayload': ssePayload,
    };

    expect(
      jsonEncode(replay),
      equals(
        '{"alerts":[{"channel":"signal","recipient":"+2000","text":"[WARNING] Task Failure: Task task-1 failed (trigger: system)"}],'
        '"taskSsePayload":{"type":"task_status_changed","taskId":"task-1","oldStatus":"running","newStatus":"failed","trigger":"system","timestamp":"2026-03-10T10:02:00.000Z","waitingCount":0}}',
      ),
    );
  });
}
