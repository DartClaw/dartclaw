import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/src/bridge/bridge_events.dart';
import 'package:dartclaw_core/src/harness/agent_harness.dart';
import 'package:dartclaw_core/src/harness/claude_code_harness.dart';
import 'package:dartclaw_core/src/harness/process_types.dart';
import 'package:dartclaw_core/src/worker/worker_state.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProcess;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'harness_test_support.dart';

// Claude Code 2.1.263 ends the model's turn with a `result` while a
// backgrounded subagent is still running, then runs a notification turn of its
// own that ends in a second `result`. A turn completed at the first one lets
// the caller's next turn restart the process, which kills the subagent.

Map<String, dynamic> _tasksChanged(List<({String id, String type})> tasks) => {
  'type': 'system',
  'subtype': 'background_tasks_changed',
  'tasks': [
    for (final task in tasks) {'task_id': task.id, 'task_type': task.type, 'description': task.id},
  ],
};

Map<String, dynamic> _result(
  String text, {
  int input = 0,
  int output = 0,
  int cacheRead = 0,
  int cacheWrite = 0,
  bool isError = false,
}) => {
  'type': 'result',
  'subtype': isError ? 'error' : 'success',
  'is_error': isError,
  'stop_reason': 'end_turn',
  'result': text,
  'total_cost_usd': 0.01,
  'usage': {
    'input_tokens': input,
    'output_tokens': output,
    'cache_read_input_tokens': cacheRead,
    'cache_creation_input_tokens': cacheWrite,
  },
  'session_id': 'sess',
};

void main() {
  late List<FakeProcess> spawned;
  late List<String> spawnArgs;
  late List<BridgeEvent> events;
  late List<LogRecord> logs;

  ProcessFactory spawningFactory({bool completeExitOnKill = false}) =>
      (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async {
        spawnArgs = args;
        final fake = makeKillTrackingClaudeProcess(completeExitOnKill: completeExitOnKill);
        spawned.add(fake);
        fake.answerClaudeInitialize();
        return fake;
      };

  ClaudeCodeHarness harnessWith({Duration? turnTimeout}) {
    final h = turnTimeout == null
        ? buildClaudeHarness(processFactory: spawningFactory())
        : ClaudeCodeHarness(
            cwd: '/tmp',
            turnTimeout: turnTimeout,
            processFactory: spawningFactory(completeExitOnKill: true),
            commandProbe: defaultClaudeCommandProbe,
            delayFactory: noOpClaudeDelay,
            environment: const {'ANTHROPIC_API_KEY': 'sk-test-key'},
          );
    addTearDown(h.dispose);
    final sub = h.events.listen(events.add);
    addTearDown(sub.cancel);
    return h;
  }

  Future<TurnResult> startTurn(ClaudeCodeHarness h, {String sessionId = 's', bool persist = false}) => h.turn(
    sessionId: sessionId,
    requestProviderSessionResume: persist,
    messages: const [
      {'role': 'user', 'content': 'go'},
    ],
    systemPrompt: '',
  );

  void emit(Map<String, dynamic> line, {int process = 0}) => spawned[process].emitStdout(jsonEncode(line));

  Iterable<String> heldLogs() => logs.map((r) => r.message).where((m) => m.startsWith('Turn boundary held'));

  setUp(() {
    spawned = [];
    events = [];
    logs = [];
    final sub = Logger('ClaudeCodeHarness').onRecord.listen(logs.add);
    addTearDown(sub.cancel);
  });

  test(
    'holds the turn while background agents are listed and completes on the result that follows their end',
    () async {
      final h = harnessWith();
      await h.start();
      final turn = startTurn(h);
      var settled = false;
      unawaited(turn.whenComplete(() => settled = true));
      await pumpEventQueue();

      emit(_tasksChanged([(id: 'agent-a', type: 'local_agent'), (id: 'agent-b', type: 'local_agent')]));
      emit(_result('LAUNCHED', input: 10, output: 20, cacheRead: 30, cacheWrite: 40));
      await pumpEventQueue();
      expect(settled, isFalse);
      expect(h.state, WorkerState.busy);
      expect(
        events.whereType<ProviderProgressBridgeEvent>().map((e) => e.kind),
        contains('background_tasks'),
        reason: 'the hold is reported as provider progress so the runner sees activity, not a stall',
      );

      // The first agent reports; the CLI's notification turn ends while the
      // second is still running, so the boundary is held again.
      emit(_tasksChanged([(id: 'agent-b', type: 'local_agent')]));
      emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});
      emit(_result('agent-a done', input: 100, output: 200, cacheRead: 300, cacheWrite: 400));
      await pumpEventQueue();
      expect(settled, isFalse);
      expect(heldLogs(), hasLength(2));
      expect(heldLogs().first, contains('2 background task(s) outstanding (agent-a, agent-b)'));

      emit(_tasksChanged(const []));
      emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});
      emit(_result('all done', input: 1, output: 2, cacheRead: 3, cacheWrite: 4));
      final result = await turn;
      expect(result.finalText, 'all done');
      expect(result.isError, isFalse);
      expect(result.inputTokens, 111, reason: 'held results are charged to the turn that finally completes');
      expect(result.outputTokens, 222);
      expect(result.cacheReadTokens, 333);
      expect(result.cacheWriteTokens, 444);
      expect(h.state, WorkerState.idle);
      expect(logs.map((r) => r.message), contains(contains('after 2 held result(s)')));
    },
  );

  test('waits for the last agent notification after its task leaves the background list', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    var settled = false;
    unawaited(turn.whenComplete(() => settled = true));
    await pumpEventQueue();

    emit(_tasksChanged([(id: 'agent-a', type: 'local_agent'), (id: 'agent-b', type: 'local_agent')]));
    emit(_result('launched'));
    await pumpEventQueue();
    expect(settled, isFalse);

    emit(_tasksChanged([(id: 'agent-b', type: 'local_agent')]));
    emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});
    emit(_tasksChanged(const []));
    emit(_result('agent-a done'));
    await pumpEventQueue();
    expect(settled, isFalse, reason: 'agent-b still needs a notification turn after it leaves the task list');

    emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});
    emit(_result('both agents done'));
    final result = await turn;
    expect(result.finalText, 'both agents done');
  });

  for (final withBackgroundAgent in [false, true]) {
    test('SendMessage waits inline, with background agent: $withBackgroundAgent', () async {
      final h = harnessWith();
      await h.start();
      final turn = startTurn(h);
      await pumpEventQueue();

      emit({
        'type': 'system',
        'subtype': 'background_tasks_changed',
        'tasks': [
          {'task_id': 'resumed', 'task_type': 'local_agent', 'awaited': true},
          if (withBackgroundAgent) {'task_id': 'other', 'task_type': 'local_agent', 'awaited': false},
        ],
      });
      emit(_tasksChanged(const []));
      emit(_result('inline report received'));
      await pumpEventQueue();

      expect(
        events.whereType<BackgroundTasksOutstandingEvent>().map((e) => e.count),
        withBackgroundAgent ? [2, 1] : [1, 0],
      );
      if (withBackgroundAgent) {
        expect(heldLogs().single, contains('(other)'));
        emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});
        emit(_result('both reports received'));
      } else {
        expect(heldLogs(), isEmpty);
      }
      expect((await turn).finalText, withBackgroundAgent ? 'both reports received' : 'inline report received');
    });
  }

  test('a notification turn can start before Claude flushes the launch result', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();

    emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});
    emit(_tasksChanged([(id: 'agent-a', type: 'local_agent')]));
    emit(_tasksChanged(const []));
    emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});
    emit(_result('LAUNCHED', output: 3));
    emit(_result('END', output: 5));
    final result = await turn;
    expect(result.finalText, 'END');
    expect(result.outputTokens, 8);
  });

  test('a notification delivered mid-turn settles only its own run without another init', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();

    void replay(String runId) => emit({
      'type': 'user',
      'parent_tool_use_id': null,
      'isReplay': true,
      'origin': {'kind': 'task-notification', 'producer': 'session-task', 'runId': runId},
    });

    emit({
      'type': 'system',
      'subtype': 'background_tasks_changed',
      'tasks': [
        for (final id in ['a', 'b']) {'task_id': id, 'task_type': 'local_agent', 'run_id': 'run-$id'},
      ],
    });
    emit(_tasksChanged(const []));
    replay('stale');
    replay('run-b');
    emit(_result('b received'));
    await pumpEventQueue();
    expect(heldLogs().single, contains('(a)'));

    replay('run-a');
    emit(_result('both received'));
    await pumpEventQueue();
    expect(heldLogs(), hasLength(1));
    expect((await turn).finalText, 'both received');
    expect(spawnArgs, contains('--replay-user-messages'));
  });

  void init() => emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});

  void state(String value, {String session = 'sess'}) =>
      emit({'type': 'system', 'subtype': 'session_state_changed', 'session_id': session, 'state': value});

  void listRuns(List<String> ids) => emit({
    'type': 'system',
    'subtype': 'background_tasks_changed',
    'tasks': [
      for (final id in ids) {'task_id': id, 'task_type': 'local_agent', 'run_id': 'run-$id'},
    ],
  });

  void notification(String id, String text) => emit({
    ..._result(text),
    'origin': {'kind': 'task-notification', 'runId': 'run-$id'},
  });

  test('idle with a missing report fails the held turn without returning the launch reply', () async {
    final h = harnessWith();
    final turn = startTurn(h, persist: true);
    await pumpEventQueue();
    state('running');
    init();
    listRuns(['a']);
    emit(_result('LAUNCHED', input: 5, output: 7));
    listRuns([]);
    state('idle');
    await pumpEventQueue();
    expect(h.state, WorkerState.idle);
    final result = await turn;
    expect(result.isError, isTrue);
    expect(result.error, contains('missing'));
    expect(result.providerSessionId, 'sess');
    expect(result.providerInput, isNotNull);
    expect(result.finalText, isNull);
    expect((result.inputTokens, result.outputTokens), (5, 7));
    expect(result.tokenUsageComplete, isFalse);
    expect(events.whereType<BackgroundTasksOutstandingEvent>().map((e) => e.count), [1, 0]);
  });

  test('foreign idle, listed work and idle before a buffered notification result cannot settle the turn', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();
    state('idle');
    state('running');
    init();
    listRuns(['a']);
    emit(_result('LAUNCHED'));
    state('idle');
    listRuns([]);
    state('idle', session: 'other');
    state('requires_action');
    init();
    state('idle');
    await pumpEventQueue();
    expect(h.state, WorkerState.busy);
    notification('a', 'END');
    expect((await turn).finalText, 'END');
  });

  test('one notification cannot release two runs that left together', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();
    init();
    listRuns(['a', 'b']);
    listRuns([]);
    emit(_result('LAUNCHED'));
    init();
    notification('a', 'A');
    await pumpEventQueue();
    expect(heldLogs().last, contains('(b)'));
    init();
    emit({
      ..._result('A+B'),
      'origin': {'kind': 'peer', 'senderTaskId': 'b', 'handback': true},
    });
    expect((await turn).finalText, 'A+B');
  });

  test('a late receipt balances its init when the next caller loses a report', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();
    init();
    notification('old', '');
    init();
    listRuns(['a']);
    emit(_result('LAUNCHED', input: 5));
    listRuns([]);
    init();
    emit(_result('END', output: 7));
    state('idle');
    await pumpEventQueue();
    expect(h.state, WorkerState.idle);
    final result = await turn;
    expect(result.error, contains('missing'));
    expect(result.finalText, isNull);
    expect((result.inputTokens, result.outputTokens), (5, 7));
  });

  test('a receipt whose init predates the caller cannot discharge a buffered result at idle', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();
    notification('old', '');
    init();
    listRuns(['a']);
    emit(_result('LAUNCHED'));
    listRuns([]);
    init();
    state('idle');
    await pumpEventQueue();
    expect(h.state, WorkerState.busy);
    notification('a', 'END');
    expect((await turn).finalText, 'END');
  });

  test('a late empty receipt cannot answer the next caller', () async {
    final h = harnessWith();
    await h.start();
    final first = startTurn(h);
    await pumpEventQueue();
    init();
    listRuns(['a']);
    listRuns([]);
    init();
    emit(_result('LAUNCHED'));
    emit({
      ..._result('END'),
      'origin': {'kind': 'peer', 'senderTaskId': 'a', 'handback': true},
    });
    expect((await first).finalText, 'END');
    final second = startTurn(h);
    await pumpEventQueue();
    init();
    notification('a', '');
    init();
    emit(_result('NEXT'));
    expect((await second).finalText, 'NEXT');
  });

  test('an empty notification preserves the preceding answer and its schema payload', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();
    init();
    listRuns(['a']);
    listRuns([]);
    init();
    emit(_result('LAUNCHED', output: 3));
    init();
    emit({
      ..._result('END', output: 5),
      'structured_output': {'answer': 42},
    });
    notification('a', '');
    final result = await turn;
    expect(result.finalText, 'END');
    expect(result.structuredOutput, {'answer': 42});
    expect(result.outputTokens, 8);
  });

  test('replay before removal survives a repeated list and an extra init', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();
    init();
    listRuns(['a']);
    emit({
      'type': 'user',
      'isReplay': true,
      'parent_tool_use_id': null,
      'origin': {'kind': 'task-notification', 'runId': 'run-a'},
    });
    listRuns(['a']);
    listRuns([]);
    init();
    emit(_result('END'));
    await pumpEventQueue();
    expect(heldLogs(), isEmpty);
    expect((await turn).finalText, 'END');
  });

  test('reports the outstanding count on every change, owed notifications included', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();
    Iterable<int> counts() => events.whereType<BackgroundTasksOutstandingEvent>().map((e) => e.count);

    emit(_tasksChanged([(id: 'agent-a', type: 'local_agent'), (id: 'bash-1', type: 'local_bash')]));
    emit(_result('launched'));
    await pumpEventQueue();
    expect(counts(), [1], reason: 'a backgrounded shell is not awaited, so it is not work the turn waits for');

    emit(_tasksChanged([(id: 'bash-1', type: 'local_bash')]));
    await pumpEventQueue();
    expect(counts(), [1], reason: 'the agent left the list but its notification turn is still owed');

    emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});
    emit(_result('agent-a done'));
    await turn;
    expect(counts(), [1, 0]);
  });

  test('a backgrounded shell command does not hold the turn', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();

    emit(_tasksChanged([(id: 'bash-1', type: 'local_bash')]));
    emit(_result('LAUNCHED', input: 10, output: 20));
    final result = await turn;
    expect(result.finalText, 'LAUNCHED');
    expect(result.inputTokens, 10);
    expect(heldLogs(), isEmpty);
  });

  test('held and final cumulative snapshots remain one raw reading', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();
    final models = {
      'root': {'inputTokens': 1, 'outputTokens': 88, 'cacheReadInputTokens': 2, 'cacheCreationInputTokens': 3},
      'delegate': {'inputTokens': 4, 'outputTokens': 633, 'cacheReadInputTokens': 5, 'cacheCreationInputTokens': 6},
    };
    emit(_tasksChanged([(id: 'agent-a', type: 'local_agent')]));
    emit({..._result('held', output: 88), 'modelUsage': models});
    await pumpEventQueue();
    emit(_tasksChanged(const []));
    emit({'type': 'system', 'subtype': 'init', 'session_id': 'sess', 'tools': []});
    emit({..._result('final', output: 10), 'modelUsage': models});
    final result = await turn;
    expect(result.tokenUsageComplete, isFalse);
    expect(result.costUsd, isNull);
    expect(result.outputTokens, 98, reason: 'direct scalars are only root-session known contributions');
    expect(result.claudeUsageSnapshot!.models.values.fold<int>(0, (sum, model) => sum + model.output), 721);
    expect(result.claudeUsageSnapshot!.totalCostUsd, 0.01);
  });

  test('an error result ends the turn even with background agents listed', () async {
    final h = harnessWith();
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();

    emit(_tasksChanged([(id: 'agent-a', type: 'local_agent')]));
    emit(_result('rate limited', isError: true));
    final result = await turn;
    expect(result.isError, isTrue);
    expect(heldLogs(), isEmpty);
  });

  test('the hold is bounded by the turn timeout, which tears the process down', () async {
    final h = harnessWith(turnTimeout: const Duration(milliseconds: 100));
    await h.start();
    final turn = startTurn(h);
    await pumpEventQueue();

    emit(_tasksChanged([(id: 'agent-a', type: 'local_agent')]));
    emit(_result('LAUNCHED'));
    await expectLater(turn, throwsA(isA<TimeoutException>()));
    await pumpEventQueue();
    expect(heldLogs(), hasLength(1));
    expect(spawned.single.killCalled, isTrue);
    expect(h.state, WorkerState.stopped);
  });

  test('a new process starts with no background tasks, so a held inventory never outlives its process', () async {
    final h = harnessWith();
    await h.start();
    final crashed = startTurn(h);
    await pumpEventQueue();
    emit(_tasksChanged([(id: 'agent-a', type: 'local_agent')]));
    spawned[0].exit(1);
    await expectLater(crashed, throwsA(isA<StateError>()));
    expect(h.state, WorkerState.crashed);

    final recovered = startTurn(h);
    await pumpEventQueue();
    expect(spawned, hasLength(2));
    emit(_result('fresh'), process: 1);
    final result = await recovered;
    expect(result.finalText, 'fresh');
    expect(heldLogs(), isEmpty);
  });
}
