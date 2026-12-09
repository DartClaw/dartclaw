import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

/// Asserts [TaskEventService.firstRunningTimes] on [service], which must hold no events yet: a task moved to running
/// twice with a push-back between, one moved once, one never moved to running, and one not asked for.
Future<void> expectFirstRunningTimes(TaskEventService service) async {
  final base = DateTime.utc(2026, 11, 26, 9);
  var sequence = 0;
  Future<void> status(String taskId, String oldStatus, String newStatus, Duration after) => service.insert(
    TaskEvent(
      id: 'event-${sequence++}',
      taskId: taskId,
      timestamp: base.add(after),
      kind: TaskEventKind.statusChanged,
      details: {'oldStatus': oldStatus, 'newStatus': newStatus, 'trigger': 'system'},
    ),
  );

  await status('twice', 'queued', 'running', const Duration(minutes: 5));
  await status('twice', 'running', 'review', const Duration(minutes: 20));
  await service.insert(
    TaskEvent(
      id: 'event-${sequence++}',
      taskId: 'twice',
      timestamp: base.add(const Duration(minutes: 25)),
      kind: TaskEventKind.pushBack,
      details: const {'comment': 'Tighten the retry'},
    ),
  );
  await status('twice', 'review', 'queued', const Duration(minutes: 25));
  await status('twice', 'queued', 'running', const Duration(minutes: 30));
  await status('once', 'queued', 'running', const Duration(minutes: 2));
  await status('never', 'draft', 'queued', const Duration(minutes: 1));
  await status('unasked', 'queued', 'running', const Duration(minutes: 1));

  expect(await service.firstRunningTimes(['twice', 'once', 'never']), {
    'twice': base.add(const Duration(minutes: 5)),
    'once': base.add(const Duration(minutes: 2)),
  });
  expect(await service.firstRunningTimes(const []), isEmpty);
}
