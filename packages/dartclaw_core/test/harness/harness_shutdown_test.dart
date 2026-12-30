import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/src/harness/codex_harness.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

import 'harness_test_support.dart';

class _CloseGate extends SwitchableFailingSink {
  new(IOSink sink) : super(sink, () => false);
  final entered = Completer<void>(), release = Completer<void>();
  @override
  Future<void> close() async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    await super.close();
  }
}

class _BlockedProcess extends FakeCodexProcess {
  new() : super(completeExitOnKill: true, stdoutController: StreamController<List<int>>());
  late final gate = _CloseGate(super.stdin);
  @override
  IOSink get stdin => gate;
}

CodexHarness _codex(FakeCodexProcess f) => CodexHarness(
  cwd: Directory.current.path,
  processFactory: (e, a, {workingDirectory, environment, includeParentEnvironment = true}) async => f,
  commandProbe: defaultCommandProbe,
  delayFactory: noOpDelay,
  killGracePeriod: Duration.zero,
);

void main() {
  for (final claude in [true, false]) {
    final provider = claude ? 'Claude' : 'Codex';
    for (final cancel in [true, false]) {
      test('$provider ${cancel ? 'cancel' : 'stop'} reaches signal before blocked stdin drains', () async {
        final f = _BlockedProcess();
        final h = claude ? buildClaudeHarness(processFactory: capturingInitFactory(process: f)) : _codex(f);
        addTearDown(h.dispose);
        if (claude) {
          await h.start();
        } else {
          await startHarness(h as CodexHarness, f);
        }
        final stopping = cancel ? h.cancel() : h.stop();
        await f.gate.entered.future;
        await pumpEventQueue();
        final signal = f.killCalled;
        f.gate.release.complete();
        await stopping;
        expect(signal, isTrue);
      });
    }
    test('$provider stop interrupts initialize without a reply', () async {
      final process = FakeCodexProcess(completeExitOnKill: true);
      final h = claude
          ? buildClaudeHarness(
              processFactory: (e, a, {workingDirectory, environment, includeParentEnvironment = true}) async => process,
            )
          : _codex(process);
      addTearDown(h.dispose);
      final starting = expectLater(
        h.start(),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('Stopped'))),
      );
      while (process.sentMessages.isEmpty) {
        await pumpEventQueue();
      }
      final stopping = h.stop();
      await pumpEventQueue();
      final killed = process.killCalled;
      if (!killed) process.exit(42);
      await stopping;
      await starting;
      expect(killed, isTrue);
    });

    for (final turn in [false, true]) {
      test('$provider stop queued with ${turn ? 'turn' : 'start'} prevents a new probe', () async {
        var called = false;
        Future<ProcessResult> probe(String exe, List<String> args) async {
          called = true;
          return ProcessResult(0, 1, '', 'unexpected probe');
        }

        final h = claude
            ? buildClaudeHarness(commandProbe: probe)
            : CodexHarness(cwd: Directory.current.path, commandProbe: probe);
        addTearDown(h.dispose);
        final starting = expectLater(
          turn
              ? h.turn(
                  sessionId: 's',
                  messages: const [
                    {'role': 'user', 'content': 'go'},
                  ],
                  systemPrompt: '',
                )
              : h.start(),
          throwsStateError,
        );
        await h.stop();
        await starting;
        expect(called, isFalse);
      });
    }

    test('$provider stalled version probe permits stop', () async {
      final gate = Completer<ProcessResult>(), entered = Completer<void>();
      Future<ProcessResult> probe(String exe, List<String> args) {
        entered.complete();
        return gate.future;
      }

      final h = claude
          ? buildClaudeHarness(commandProbe: probe)
          : CodexHarness(cwd: Directory.current.path, commandProbe: probe);
      addTearDown(h.dispose);
      final starting = expectLater(h.start(), throwsStateError);
      await entered.future;
      var done = false;
      final stopping = h.stop().then((_) {
        done = true;
      });
      await pumpEventQueue();
      final before = done;
      gate.complete(ProcessResult(0, 1, '', 'probe refused'));
      await starting;
      await stopping;
      expect(before, isTrue);
    });
  }
}
