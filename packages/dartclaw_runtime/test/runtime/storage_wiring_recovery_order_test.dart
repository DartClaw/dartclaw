import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner, TurnManager;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show BehaviorFileService;
import 'package:dartclaw_runtime/src/turn_runner.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnRunner, TurnManager;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late List<LogRecord> logs;
  late StreamSubscription<LogRecord> subscription;
  late Level previous;
  final started = DateTime.utc(2026, 9, 1, 12);
  setUp(() async {
    directory = Directory.systemTemp.createTempSync('recovery_order_');
    logs = [];
    previous = Logger.root.level;
    Logger.root.level = Level.ALL;
    subscription = Logger.root.onRecord.listen(logs.add);
    await openTurnStateStore('${directory.path}/turn_state.json').set('orphan-session', 'orphan-turn', started);
  });
  tearDown(() async {
    await subscription.cancel();
    Logger.root.level = previous;
    directory.deleteSync(recursive: true);
  });

  test('storage leaves orphan acknowledgement to the runner', () async {
    final wiring = StorageWiring(
      config: DartclawConfig(server: ServerConfig(dataDir: directory.path)),
      eventBus: EventBus(),
      serving: true,
      personalMemoryEnabled: false,
      exitFn: (code) => throw _Exit(code),
      taskBackendFactory: (_) => openPreparedTaskBackend(),
    );
    await wiring.wire();
    try {
      expect((await wiring.turnStateStore.getAll()).keys, ['orphan-session']);
      final runner = TurnRunner(
        turnLimits: const TurnLimitsConfig.defaults(),
        harness: FakeAgentHarness(),
        messages: wiring.messages,
        behavior: BehaviorFileService(workspaceDir: directory.path),
        turnState: wiring.turnStateStore,
      );
      expect(runner.consumeRecoveryNotice('orphan-session'), isFalse);
      expect(await runner.detectAndCleanOrphanedTurns(), ['orphan-session']);
      expect(await wiring.turnStateStore.getAll(), isEmpty);
      expect(runner.consumeRecoveryNotice('orphan-session'), isTrue);
      expect(runner.consumeRecoveryNotice('orphan-session'), isFalse);
      expect(logs.where((record) => record.message.contains('Cleaned up')), hasLength(1));
    } finally {
      await wiring.dispose();
    }
  });

  test('headless staging defers its own turn state and preserves serving orphans', () async {
    final config = DartclawConfig(server: ServerConfig(dataDir: directory.path));
    final wiring = StorageWiring(
      config: config,
      eventBus: EventBus(),
      personalMemoryEnabled: false,
      exitFn: (code) => throw _Exit(code),
    );
    await wiring.wire();
    try {
      expect(File('${config.standaloneDir}/turn_state.json').existsSync(), isFalse);
      await wiring.wireHeadlessExecutionFiles();
      expect(await wiring.turnStateStore.getAll(), isEmpty);
      expect((await openTurnStateStore('${directory.path}/turn_state.json').getAll()).keys, ['orphan-session']);
    } finally {
      await wiring.dispose();
    }
  });
}

final class _Exit implements Exception {
  const new(this.code);
  final int code;
}
