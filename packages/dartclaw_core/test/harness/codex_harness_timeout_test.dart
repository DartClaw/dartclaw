import 'dart:async';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

void main() {
  test('zero trusted turn timeout overrides the static provider deadline', () {
    fakeAsync((async) {
      final process = FakeCodexProcess(completeExitOnKill: true);
      final harness = CodexHarness(
        cwd: '/tmp',
        executable: 'codex',
        processFactory: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async => process,
        commandProbe: defaultCommandProbe,
        delayFactory: noOpDelay,
        environment: const {'OPENAI_API_KEY': 'sk-test-key'},
        killGracePeriod: Duration.zero,
        turnTimeout: const Duration(seconds: 1),
      );

      var started = false;
      harness.start().then((_) => started = true);
      async.flushMicrotasks();
      process.emitInitializeResponse(id: latestRequestId(process, 'initialize'));
      async.flushMicrotasks();
      expect(started, isTrue);

      harness.setTurnContext(
        const HarnessTurnContext(
          sessionId: 'unbounded',
          turnId: 'turn-1',
          source: 'workflow',
          agentName: 'main',
          turnTimeout: Duration.zero,
        ),
      );
      TurnResult? result;
      Object? error;
      harness
          .turn(
            sessionId: 'unbounded',
            messages: const [
              {'role': 'user', 'content': 'finish after the static deadline'},
            ],
            systemPrompt: '',
          )
          .then(
            (value) => result = value,
            onError: (Object value) {
              error = value;
            },
          );
      async.flushMicrotasks();
      process.emitThreadStartResponse(id: latestRequestId(process, 'thread/start'));
      async.flushMicrotasks();

      async.elapse(const Duration(seconds: 2));
      expect(error, isNull);
      expect(process.killCalled, isFalse);

      process.emitTurnCompleted(inputTokens: 1, outputTokens: 1);
      async.flushMicrotasks();
      expect(result?.stopReason, 'completed');

      unawaited(harness.dispose());
      async.flushMicrotasks();
    });
  });

  test('Codex timeout finishes teardown before an immediate next turn restarts', () async {
    final timedOut = FakeCodexProcess(completeExitOnKill: true);
    final recovered = FakeCodexProcess(completeExitOnKill: true, pid: 4243);
    final processes = [timedOut, recovered];
    var spawnIndex = 0;
    final harness = CodexHarness(
      cwd: '/tmp',
      executable: 'codex',
      processFactory: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async =>
          processes[spawnIndex++],
      commandProbe: defaultCommandProbe,
      delayFactory: noOpDelay,
      environment: const {'OPENAI_API_KEY': 'sk-test-key'},
      killGracePeriod: Duration.zero,
      turnTimeout: const Duration(milliseconds: 200),
    );
    addTearDown(() async => harness.dispose());
    await startHarness(harness, timedOut);

    final timedOutTurn = harness.turn(
      sessionId: 'timed-out',
      messages: const [
        {'role': 'user', 'content': 'never starts'},
      ],
      systemPrompt: '',
    );
    await waitForSentMessage(timedOut, 'thread/start');
    await expectLater(timedOutTurn, throwsA(isA<TimeoutException>()));
    expect(harness.state, WorkerState.stopped);

    final recoveredTurn = harness.turn(
      sessionId: 'recovered',
      messages: const [
        {'role': 'user', 'content': 'works'},
      ],
      systemPrompt: '',
    );
    await waitForSentMessage(recovered, 'initialize');
    recovered.emitInitializeResponse(id: latestRequestId(recovered, 'initialize'));
    await waitForSentMessage(recovered, 'thread/start');
    recovered.emitThreadStartResponse(id: latestRequestId(recovered, 'thread/start'));
    await waitForSentMessage(recovered, 'turn/start');
    recovered.emitTurnCompleted(inputTokens: 1, outputTokens: 1);

    expect((await recoveredTurn).stopReason, 'completed');
    expect(spawnIndex, 2);
  });

  test('busy stop requests Windows hard termination only once', () async {
    final process = FakeCodexProcess(completeExitOnKill: true);
    final replacement = FakeCodexProcess(completeExitOnKill: true, pid: 4243);
    final processes = [process, replacement];
    var spawnIndex = 0;
    final harness = CodexHarness(
      cwd: '/tmp',
      executable: 'codex',
      processFactory: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async =>
          processes[spawnIndex++],
      commandProbe: defaultCommandProbe,
      delayFactory: noOpDelay,
      environment: const {'OPENAI_API_KEY': 'sk-test-key'},
      killGracePeriod: Duration.zero,
      platformCapabilities: PlatformCapabilities(
        operatingSystem: 'windows',
        environment: const {'USERPROFILE': r'C:\Users\dev'},
      ),
    );
    addTearDown(() async => harness.dispose());
    await startHarness(harness, process);

    final turn = harness.turn(
      sessionId: 'busy-windows-stop',
      messages: const [
        {'role': 'user', 'content': 'wait'},
      ],
      systemPrompt: '',
    );
    await waitForSentMessage(process, 'thread/start');
    process.emitThreadStartResponse(id: latestRequestId(process, 'thread/start'));
    await waitForSentMessage(process, 'turn/start');
    final turnExpectation = expectLater(turn, throwsStateError);
    await harness.stop();

    await turnExpectation;
    expect(process.killSignals, [ProcessSignal.sigterm]);

    // A confirmed exit permits a new handshake. A stale ownership error must not pass as a failed handshake.
    final restart = expectLater(
      harness.start(),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('restart refused'))),
    );
    await waitForSentMessage(replacement, 'initialize');
    replacement.emitLine({'id': latestRequestId(replacement, 'initialize'), 'error': 'restart refused'});
    await restart;
    expect(process.killSignals, [ProcessSignal.sigterm]);
  });
}
