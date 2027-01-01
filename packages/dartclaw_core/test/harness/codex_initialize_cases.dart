part of 'codex_harness_test.dart';

void registerCodexInitializeTests() {
  test('initialize timeout reaps the child and releases the startup lock', () async {
    final fake = FakeCodexProcess();
    final harness = _buildHarness(
      process: fake,
      initializeTimeout: Duration.zero,
      platformCapabilities: PlatformCapabilities(operatingSystem: 'windows'),
    );
    addTearDown(() async => harness.dispose());

    await expectLater(harness.start(), throwsStateError);

    expect(fake.killSignals, [ProcessSignal.sigterm]);
    await expectLater(harness.start(), throwsStateError);
  });

  for (final (name, end) in [
    ('cancel', (CodexHarness harness) => harness.cancel()),
    ('stop', (CodexHarness harness) => harness.stop()),
  ]) {
    test('$name during initialize ends the start without waiting for the handshake', () async {
      final fake = FakeCodexProcess(completeExitOnKill: true);
      final harness = _buildHarness(process: fake, initializeTimeout: const Duration(seconds: 6));
      addTearDown(() async => harness.dispose());

      final started = expectLater(harness.start(), throwsStateError);
      await pumpEventQueue();
      expect(fake.sentMessages.single['method'], 'initialize');
      await end(harness);
      await started;
      expect(harness.state, WorkerState.stopped);
    }, timeout: const Timeout(Duration(seconds: 3)));

    test('$name during skill root setup ends the start without waiting for the reply', () async {
      final fake = FakeCodexProcess(completeExitOnKill: true);
      final harness = _buildHarness(
        process: fake,
        skillWorkspaceDir: '/tmp/agents/a',
        initializeTimeout: const Duration(seconds: 6),
      );
      addTearDown(() async => harness.dispose());

      final started = expectLater(harness.start(), throwsStateError);
      await waitForSentMessage(fake, 'initialize');
      fake.emitInitializeResponse(id: latestRequestId(fake, 'initialize'));
      await waitForSentMessage(fake, 'skills/extraRoots/set');
      await end(harness);
      await started;
      expect(harness.state, WorkerState.stopped);
    }, timeout: const Timeout(Duration(seconds: 3)));
  }

  test('stop while the process spawns ends the start without a handshake', () async {
    final fake = FakeCodexProcess(completeExitOnKill: true);
    final spawning = Completer<void>();
    final spawned = Completer<Process>();
    final harness = _buildHarness(
      processFactory: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) {
        spawning.complete();
        return spawned.future;
      },
      initializeTimeout: const Duration(seconds: 6),
    );
    addTearDown(() async => harness.dispose());

    final started = expectLater(harness.start(), throwsStateError);
    await spawning.future;
    final stopped = harness.stop();
    spawned.complete(fake);
    await stopped;
    await started;
    expect(fake.sentMessages, isEmpty);
    expect(harness.state, WorkerState.stopped);
  }, timeout: const Timeout(Duration(seconds: 3)));
}
