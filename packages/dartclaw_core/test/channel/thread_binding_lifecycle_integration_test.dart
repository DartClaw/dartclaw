@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show flushAsync;
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late File bindingsFile;
  late ThreadBindingStore store;
  late EventBus eventBus;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('thread_binding_lifecycle_test_');
    bindingsFile = File('${tempDir.path}/thread-bindings.json');
    store = ThreadBindingStore(bindingsFile);
    await store.load();
    eventBus = EventBus();
  });

  tearDown(() async {
    await eventBus.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  ThreadBinding makeBinding({
    String channelType = 'googlechat',
    String threadId = 'spaces/X/threads/A',
    String taskId = 'task-abc',
  }) {
    final now = DateTime.now();
    return ThreadBinding.task(
      channelType: channelType,
      threadId: threadId,
      taskId: taskId,
      createdAt: now,
      lastActivity: now,
    );
  }

  test('a task reply refreshes activity before returning the task ID', () async {
    final binding = makeBinding().copyWith(lastActivity: DateTime.utc(2025));
    await store.create(binding);
    final activity = DateTime.utc(2026);

    expect(await store.recordTaskReply(binding.channelType, binding.threadId, activity), binding.targetId);
    final reloaded = ThreadBindingStore(bindingsFile);
    await reloaded.load();
    expect(reloaded.lookupByThread(binding.channelType, binding.threadId)?.lastActivity, activity);
  });

  test('a run binding gives no task context or activity update', () async {
    final now = DateTime.utc(2025);
    await store.create(
      ThreadBinding.run(
        channelType: 'googlechat',
        threadId: 'spaces/X/threads/RUN',
        runId: 'run-1',
        createdAt: now,
        lastActivity: now,
      ),
    );

    expect(await store.recordTaskReply('googlechat', 'spaces/X/threads/RUN', DateTime.utc(2026)), isNull);
    expect(store.lookupByThread('googlechat', 'spaces/X/threads/RUN')?.lastActivity, now);
  });

  test('a terminal task loses the context for future thread replies', () async {
    final binding = makeBinding();
    await store.create(binding);
    expect(await store.recordTaskReply(binding.channelType, binding.threadId, DateTime.now()), binding.targetId);

    final manager = ThreadBindingLifecycleManager(
      store: store,
      eventBus: eventBus,
      idleTimeout: const Duration(hours: 1),
      cleanupInterval: const Duration(hours: 24),
    );
    manager.start();
    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: binding.targetId,
        oldStatus: TaskStatus.running,
        newStatus: TaskStatus.accepted,
        trigger: 'test',
        timestamp: DateTime.now(),
      ),
    );
    await flushAsync(2);
    await manager.dispose();

    expect(await store.recordTaskReply(binding.channelType, binding.threadId, DateTime.now()), isNull);
    expect(store.lookupByThread(binding.channelType, binding.threadId), isNull);
  });
}
