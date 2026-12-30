part of 'codex_harness_test.dart';

void registerCodexNotificationCorrelationTests() {
  Future<TurnResult> start(CodexHarness harness) => harness.turn(
    sessionId: 's',
    messages: const [
      {'role': 'user', 'content': 'go'},
    ],
    systemPrompt: '',
  );

  test('exit during initialize reports the exit code instead of an unrelated handshake timeout', () async {
    final fake = FakeCodexProcess(completeExitOnKill: true);
    final harness = _buildHarness(process: fake, initializeTimeout: const Duration(milliseconds: 500));
    addTearDown(harness.dispose);
    final startup = expectLater(
      harness.start(),
      throwsA(isA<StateError>().having((e) => e.message, 'message', contains('42'))),
    );
    await waitForSentMessage(fake, 'initialize');
    fake.exit(42);
    await startup;
  });

  for (final resume in [false, true]) {
    final method = resume ? 'thread/resume' : 'thread/start';
    test('a crash during $method reports the error only to its caller', () async {
      final (:harness, :fake) = await _startedHarness();
      final pending = harness.turn(
        sessionId: 's',
        messages: const [
          {'role': 'user', 'content': 'go'},
        ],
        systemPrompt: '',
        providerSessionId: resume ? 'durable' : null,
      );
      final caught = expectLater(
        pending,
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('42'))),
      );
      await waitForSentMessage(fake, method);
      fake.exit(42);
      await caught;
      await pumpEventLoop();
      expect(harness.state, WorkerState.crashed);
    });
  }

  test('a rejected turn/start RPC fails immediately without turn/started', () async {
    final (:harness, :fake) = await _startedHarness();
    final turn = start(harness);
    await respondToLatestThreadStart(fake);
    fake.emitLine({
      'id': latestRequestId(fake, 'turn/start'),
      'error': {'code': -32600, 'message': 'Invalid sandboxPolicy'},
    });
    await pumpEventLoop();
    // Let a broken harness settle without running the ten-minute turn timer.
    fake.emitTurnCompleted(inputTokens: 0, outputTokens: 0);
    final result = await turn;
    expect(result.isError, isTrue);
    expect(result.error, contains('Invalid sandboxPolicy'));
  });

  test('the correlated turn/start reply wins over a late start on a reused thread', () async {
    final (:harness, :fake) = await _startedHarness();
    void begin(String id) => fake.emitLine({
      'method': 'turn/started',
      'params': {
        'threadId': 'thread-123',
        'turn': {'id': id},
      },
    });
    void finish(String id) => fake.emitLine({
      'method': 'turn/completed',
      'params': {
        'threadId': 'thread-123',
        'turn': {
          'id': id,
          'status': 'completed',
          'items': [
            {'type': 'agentMessage', 'phase': 'final_answer', 'text': id},
          ],
        },
      },
    });
    final first = start(harness);
    await respondToLatestThreadStart(fake);
    begin('previous');
    finish('previous');
    expect((await first).finalText, 'previous');
    final second = start(harness);
    await _pumpUntilSentMessageCount(fake, 'turn/start', 2);
    begin('previous');
    finish('previous');
    begin('unrelated');
    fake.emitLine({
      'id': latestRequestId(fake, 'turn/start'),
      'result': {
        'turn': {'id': 'current'},
      },
    });
    begin('current');
    finish('unrelated');
    finish('current');
    finish('previous');
    expect((await second).finalText, 'current');
  });

  test('an interrupted turn discards its unfinished answer', () async {
    final (:harness, :fake) = await _startedHarness();
    final turn = start(harness);
    await respondToLatestThreadStart(fake);
    fake.emitLine({
      'method': 'turn/completed',
      'params': {
        'turn': {
          'status': 'interrupted',
          'error': null,
          'items': [
            {'type': 'agentMessage', 'phase': 'final_answer', 'text': 'unfinished'},
          ],
        },
      },
    });
    final result = await turn;
    expect(result.isCancelled, isTrue);
    expect(result.finalText, isNull);
  });

  test('a background thread from an earlier root cannot interrupt a later approval or borrow its guard', () async {
    final guard = RecordingGuard();
    final (:harness, :fake) = await _startedHarness(guardChain: GuardChain(guards: [guard]));
    final first = start(harness);
    await respondToLatestThreadStart(fake);
    fake.emitLine({
      'method': 'turn/started',
      'params': {
        'threadId': 'thread-123',
        'turn': {'id': 'root'},
      },
    });
    fake.emitLine({
      'method': 'thread/started',
      'params': {
        'thread': {'id': 'child', 'parentThreadId': 'thread-123'},
      },
    });
    fake.emitLine({
      'method': 'turn/started',
      'params': {
        'threadId': 'child',
        'turn': {'id': 'late-child'},
      },
    });
    fake.emitTurnFailed();
    expect((await first).isError, isTrue);
    final second = start(harness);
    await pumpEventLoop();
    fake.emitLine({
      'method': 'turn/started',
      'params': {
        'threadId': 'thread-123',
        'turn': {'id': 'next'},
      },
    });
    void ask(String id, String thread, String turn) => fake.emitLine({
      'id': id,
      'method': 'item/commandExecution/requestApproval',
      'params': {'threadId': thread, 'turnId': turn, 'itemId': id, 'command': 'pwd'},
    });
    ask('orphan', 'child', 'late-child');
    ask('stale', 'thread-123', 'root');
    ask('valid', 'thread-123', 'next');
    await pumpEventLoop();
    expect(guard.contexts, hasLength(1));
    for (final id in ['orphan', 'stale', 'valid']) {
      expect(fake.sentMessages.singleWhere((message) => message['id'] == id)['result'], {
        'decision': id == 'valid' ? 'accept' : 'decline',
      });
    }
    fake.emitTurnCompleted(inputTokens: 3, outputTokens: 1);
    await second;
  });

  group('child status reconciliation', () {
    late FakeCodexProcess fake;
    late Future<TurnResult> turn;
    TurnResult? settled;

    void childTurn(String method, String id) => fake.emitLine({
      'method': method,
      'params': {
        'threadId': 'child',
        'turn': {'id': id, 'status': method == 'turn/started' ? 'inProgress' : 'completed'},
      },
    });
    void status(String type, {String thread = 'child'}) => fake.emitLine({
      'method': 'thread/status/changed',
      'params': {
        'threadId': thread,
        'status': {'type': type},
      },
    });
    void reply(int id, String type, {String thread = 'child'}) => fake.emitLine({
      'id': id,
      'result': {
        'thread': {
          'id': thread,
          'status': {'type': type},
        },
      },
    });
    void usage({String id = 'work', int input = 40}) => fake.emitLine({
      'method': 'thread/tokenUsage/updated',
      'params': {
        'threadId': 'child',
        'turnId': id,
        'tokenUsage': {
          'total': {'inputTokens': input, 'outputTokens': 3},
        },
      },
    });
    void register() =>
        fake.emitItemCompleted('subAgentActivity', 'spawn', {'kind': 'started', 'agentThreadId': 'child'});
    Iterable<Map<String, dynamic>> probes() => fake.sentMessages.where((m) => m['method'] == 'thread/read');
    void failRead() => fake.emitLine({
      'id': probes().single['id'],
      'error': {'code': -32600, 'message': 'read failed'},
    });
    setUp(() async {
      final started = await _startedHarness();
      fake = started.fake;
      settled = null;
      turn = start(started.harness);
      unawaited(turn.then((result) => settled = result));
      await respondToLatestThreadStart(fake);
      register();
    });

    for (final source in ['thread/started', 'subAgentActivity']) {
      test('$source cannot register the root as its own child', () async {
        fake.emitLine({
          'method': 'turn/started',
          'params': {
            'threadId': 'thread-123',
            'turn': {'id': 'root'},
          },
        });
        childTurn('turn/started', 'work');
        if (source == 'thread/started') {
          fake.emitLine({
            'method': 'thread/started',
            'params': {
              'thread': {'id': 'thread-123', 'parentThreadId': 'child'},
            },
          });
        } else {
          fake.emitLine({
            'method': 'item/completed',
            'params': {
              'threadId': 'child',
              'turnId': 'work',
              'item': {'type': 'subAgentActivity', 'kind': 'interacted', 'agentThreadId': 'thread-123'},
            },
          });
        }
        fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
        await pumpEventLoop();
        expect(settled, isNull);
        final reads = probes().map((m) => m['params']['threadId']).toList();
        childTurn('turn/completed', 'work');
        await pumpEventLoop();
        expect(reads, ['child']);
        expect(settled?.isError, isFalse);
      });
    }

    test('startup idle and notLoaded cannot finish a child, normal idle precedes its final usage receipt', () async {
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      expect(probes().single['params'], {'threadId': 'child', 'includeTurns': false});
      reply(probes().single['id'] as int, 'notLoaded');
      status('idle');
      status('active');
      childTurn('turn/started', 'work');
      status('idle', thread: 'orphan');
      status('idle', thread: 'thread-123');
      status('idle');
      status('idle');
      await pumpEventLoop();
      expect(settled, isNull);
      expect(probes(), hasLength(2));
      childTurn('turn/completed', 'work');
      reply(probes().last['id'] as int, 'idle');
      expect((await turn).isError, isFalse);
    });

    test('a child terminal without its start cannot leave a confirmed idle child pending', () async {
      childTurn('turn/completed', 'work');
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      reply(probes().single['id'] as int, 'idle');
      await pumpEventLoop();
      expect(settled?.isError, isTrue);
      expect(settled?.tokenUsageComplete, isFalse);
    });

    test('usage proves activity even when both child turn notifications are missing', () async {
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      reply(probes().single['id'] as int, 'idle');
      await pumpEventLoop();
      expect(settled, isNull);
      usage();
      await pumpEventLoop();
      expect(probes(), hasLength(2));
      reply(probes().last['id'] as int, 'idle');
      await pumpEventLoop();
      expect(settled?.isError, isTrue);
      expect(settled?.tokenUsageComplete, isFalse);
    });

    test('new usage invalidates a read issued while an unbound child was idle', () async {
      status('active');
      status('idle');
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      usage();
      failRead();
      await pumpEventLoop();
      expect(settled, isNull);
      expect(probes(), hasLength(2));
      reply(probes().last['id'] as int, 'idle');
      await pumpEventLoop();
      expect(settled?.error, contains('idle'));
    });

    test('an unbound terminal reuses the pending read issued after idle', () async {
      status('active');
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      status('idle');
      await pumpEventLoop();
      final idle = probes().last['id'] as int;
      childTurn('turn/completed', 'work');
      reply(idle, 'idle');
      await pumpEventLoop();
      expect(probes(), hasLength(2));
      expect(settled?.error, contains('idle'));
    });

    test('a resumed child owns the latest turn even when the previous completion arrives late', () async {
      childTurn('turn/started', 'first');
      usage(id: 'first', input: 20);
      const resume = {'kind': 'interacted', 'agentThreadId': 'child'};
      fake.emitItemStarted('subAgentActivity', 'resume', resume);
      childTurn('turn/started', 'work');
      fake.emitItemCompleted('subAgentActivity', 'resume', resume);
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      childTurn('turn/started', 'delayed');
      childTurn('turn/started', 'first');
      childTurn('turn/completed', 'first');
      fake.emitItemCompleted('subAgentActivity', 'old', {'kind': 'completed', 'agentThreadId': 'child'});
      for (final id in ['first', 'work']) {
        fake.emitLine({
          'id': id,
          'method': 'item/commandExecution/requestApproval',
          'params': {'threadId': 'child', 'turnId': id, 'itemId': id, 'command': 'pwd'},
        });
      }
      usage(id: 'first', input: 100);
      await pumpEventLoop();
      expect(settled, isNull);
      for (final id in ['first', 'work']) {
        expect(fake.sentMessages.singleWhere((m) => m['id'] == id)['result'], {
          'decision': id == 'first' ? 'decline' : 'accept',
        });
      }
      usage();
      childTurn('turn/completed', 'work');
      await pumpEventLoop();
      expect(settled?.inputTokens, 40);
      expect(settled?.tokenUsageComplete, isTrue);
    });

    test('a read error cannot release an active child', () async {
      childTurn('turn/started', 'work');
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      failRead();
      await pumpEventLoop();
      expect(settled, isNull);
      childTurn('turn/completed', 'work');
      expect((await turn).isError, isFalse);
    });

    for (final bound in [true, false]) {
      test('a failed read after activity ends fails the answer (bound: $bound)', () async {
        if (bound) {
          childTurn('turn/started', 'work');
        } else {
          status('active');
        }
        status('idle');
        if (!bound) childTurn('turn/completed', 'work');
        fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
        await pumpEventLoop();
        failRead();
        await pumpEventLoop();
        expect(settled?.error, contains('thread/read'));
        expect(settled?.tokenUsageComplete, isFalse);
      });
    }

    test('a confirmed idle after activity with a missing terminal fails the held answer', () async {
      childTurn('turn/started', 'work');
      usage();
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      reply(probes().single['id'] as int, 'active');
      await pumpEventLoop();
      expect(settled, isNull);
      status('idle');
      await pumpEventLoop();
      expect(probes(), hasLength(2));
      reply(probes().last['id'] as int, 'idle');
      await pumpEventLoop();
      childTurn('turn/completed', 'work');
      final result = await turn;
      expect(result.error, contains('child'));
      expect(result.error, contains('idle'));
      expect(result.isError, isTrue);
      expect(result.finalText, isNull);
      expect((result.inputTokens, result.outputTokens), (40, 3));
      expect(result.tokenUsageComplete, isFalse);
    });

    test('a missing terminal cannot abandon a sibling still spending tokens', () async {
      childTurn('turn/started', 'work');
      fake.emitItemCompleted('subAgentActivity', 'spawn-two', {'kind': 'started', 'agentThreadId': 'other'});
      fake.emitLine({
        'method': 'turn/started',
        'params': {
          'threadId': 'other',
          'turn': {'id': 'second'},
        },
      });
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      reply(probes().first['id'] as int, 'idle');
      await pumpEventLoop();
      expect(settled, isNull);
      fake.emitLine({
        'method': 'thread/tokenUsage/updated',
        'params': {
          'threadId': 'other',
          'turnId': 'second',
          'tokenUsage': {
            'total': {'inputTokens': 35, 'outputTokens': 7},
          },
        },
      });
      fake.emitItemCompleted('subAgentActivity', 'finish', {'kind': 'completed', 'agentThreadId': 'other'});
      final result = await turn;
      expect(result.isError, isTrue);
      expect(result.tokenUsageComplete, isFalse);
      expect((result.inputTokens, result.outputTokens), (35, 7));
    });

    test('a resumed thread cannot inherit an old probe or trust a mismatched reply', () async {
      childTurn('turn/started', 'first');
      fake.emitTurnCompleted(inputTokens: 10, outputTokens: 1);
      await pumpEventLoop();
      final old = probes().single['id'] as int;
      fake.emitItemCompleted('subAgentActivity', 'spawn-two', {'kind': 'started', 'agentThreadId': 'other'});
      childTurn('turn/completed', 'first');
      register();
      childTurn('turn/started', 'second');
      reply(old, 'idle');
      status('idle');
      await pumpEventLoop();
      reply(probes().last['id'] as int, 'idle', thread: 'wrong');
      await pumpEventLoop();
      expect(settled, isNull);
      childTurn('turn/completed', 'second');
      fake.emitItemCompleted('subAgentActivity', 'finish', {'kind': 'completed', 'agentThreadId': 'other'});
      expect((await turn).isError, isFalse);
    });
  });

  test('a child still working at root completion cannot bill or run tools in the next turn', () async {
    final (:harness, :fake) = await _startedHarness();
    final events = _collectEvents(harness);
    final first = start(harness);
    await respondToLatestThreadStart(fake);
    void begin(String thread, String id) => fake.emitLine({
      'method': 'turn/started',
      'params': {
        'threadId': thread,
        'turn': {'id': id},
      },
    });
    void usage(String thread, String id, int input) => fake.emitLine({
      'method': 'thread/tokenUsage/updated',
      'params': {
        'threadId': thread,
        'turnId': id,
        'tokenUsage': {
          'total': {'inputTokens': input, 'outputTokens': 1},
        },
      },
    });
    begin('thread-123', 'first');
    fake.emitLine({
      'method': 'item/completed',
      'params': {
        'threadId': 'thread-123',
        'turnId': 'first',
        'item': {'type': 'subAgentActivity', 'kind': 'started', 'agentThreadId': 'child', 'id': 'spawn'},
      },
    });
    begin('child', 'child-turn');
    usage('thread-123', 'first', 50);
    usage('child', 'child-turn', 40);
    fake.emitLine({
      'method': 'turn/completed',
      'params': {
        'threadId': 'child',
        'turn': {'id': 'child-turn', 'status': 'completed'},
      },
    });
    fake.emitLine({
      'method': 'item/completed',
      'params': {
        'threadId': 'thread-123',
        'turnId': 'first',
        'item': {'type': 'subAgentActivity', 'kind': 'interacted', 'agentThreadId': 'child', 'id': 'resume'},
      },
    });
    begin('child', 'resumed');
    fake.emitLine({
      'method': 'turn/completed',
      'params': {
        'threadId': 'thread-123',
        'turn': {'id': 'first', 'status': 'completed'},
      },
    });
    await pumpEventLoop();
    usage('child', 'resumed', 80);
    fake.emitLine({
      'method': 'turn/completed',
      'params': {
        'threadId': 'child',
        'turn': {'id': 'resumed', 'status': 'completed'},
      },
    });
    final launched = await first;
    expect(launched.inputTokens, 130);
    expect(launched.tokenUsageComplete, isTrue);
    expect(events.whereType<BackgroundTasksOutstandingEvent>().map((e) => e.count), [1, 0]);
    final second = start(harness);
    await pumpEventLoop();
    begin('thread-123', 'second');
    usage('child', 'child-turn', 100);
    usage('thread-123', 'second', 65);
    fake.emitLine({
      'method': 'item/started',
      'params': {
        'threadId': 'child',
        'turnId': 'child-turn',
        'item': {'type': 'commandExecution', 'id': 'late', 'command': 'pwd'},
      },
    });
    fake.emitTurnCompleted(inputTokens: 65, outputTokens: 2);
    final next = await second;
    expect(next.inputTokens, 15);
    expect(next.tokenUsageComplete, isTrue);
    expect(events.whereType<ToolUseEvent>().map((e) => e.toolId), isNot(contains('late')));
  });

  test('usage a spawned child thread reports during the turn is credited to it, its completion is not', () async {
    final (:harness, :fake) = await _startedHarness();

    Map<String, dynamic> usage(
      String threadId,
      String turnId, {
      required int input,
      required int cached,
      required int output,
    }) => {
      'method': 'thread/tokenUsage/updated',
      'params': {
        'threadId': threadId,
        'turnId': turnId,
        'tokenUsage': {
          'total': {
            'inputTokens': input,
            'cachedInputTokens': cached,
            'cacheWriteInputTokens': 0,
            'outputTokens': output,
          },
          'last': {'inputTokens': 1, 'cachedInputTokens': 0, 'cacheWriteInputTokens': 0, 'outputTokens': 1},
        },
      },
    };
    Map<String, dynamic> completed(String threadId, String turnId) => {
      'method': 'turn/completed',
      'params': {
        'threadId': threadId,
        'turn': {'id': turnId, 'status': 'completed', 'items': <Object>[]},
      },
    };

    final firstTurn = harness.turn(
      sessionId: 'sess-parent',
      messages: const [
        {'role': 'user', 'content': 'research this'},
      ],
      systemPrompt: 'test',
    );
    var settled = false;
    unawaited(firstTurn.then((_) => settled = true));
    await respondToLatestThreadStart(fake, threadId: 'thread-parent');
    fake.emitLine({
      'method': 'turn/started',
      'params': {
        'threadId': 'thread-parent',
        'turn': {'id': 'turn-parent'},
      },
    });
    fake.emitLine(usage('thread-parent', 'turn-parent', input: 1000, cached: 600, output: 10));
    fake.emitLine({
      'method': 'thread/started',
      'params': {
        'thread': {'id': 'thread-child', 'parentThreadId': 'thread-parent'},
      },
    });
    fake.emitLine({
      'method': 'turn/started',
      'params': {
        'threadId': 'thread-child',
        'turn': {'id': 'turn-child'},
      },
    });
    fake.emitLine(usage('thread-child', 'turn-child', input: 500, cached: 200, output: 40));
    fake.emitLine(completed('thread-child', 'turn-child'));
    await pumpEventLoop();
    expect(settled, isFalse, reason: 'a child thread must not settle the active parent turn');

    fake.emitLine(usage('thread-parent', 'turn-parent', input: 3000, cached: 2400, output: 25));
    fake.emitLine(completed('thread-parent', 'turn-parent'));
    final first = await firstTurn;

    // Parent 3000/2400/25 cumulative plus child 500/200/40; fresh input is total minus cached.
    expect(first.inputTokens, (3000 - 2400) + (500 - 200));
    expect(first.cacheReadTokens, 2400 + 200);
    expect(first.outputTokens, 25 + 40);

    final secondTurn = harness.turn(
      sessionId: 'sess-parent',
      messages: const [
        {'role': 'user', 'content': 'and then'},
      ],
      systemPrompt: 'test',
    );
    await pumpEventLoop();
    fake.emitLine({
      'method': 'turn/started',
      'params': {
        'threadId': 'thread-parent',
        'turn': {'id': 'turn-parent-2'},
      },
    });
    fake.emitLine(usage('thread-parent', 'turn-parent-2', input: 3700, cached: 3000, output: 30));
    fake.emitLine(completed('thread-parent', 'turn-parent-2'));
    final second = await secondTurn;

    expect(second.inputTokens, (3700 - 3000) - (3000 - 2400), reason: 'only the growth since the first turn');
    expect(second.cacheReadTokens, 3000 - 2400);
    expect(second.outputTokens, 5);
  });

  test('ignores a child thread completion while the parent turn remains active', () async {
    final (:harness, :fake) = await _startedHarness();
    final events = _collectEvents(harness);

    final turnFuture = harness.turn(
      sessionId: 'sess-parent',
      messages: const [
        {'role': 'user', 'content': 'review this change'},
      ],
      systemPrompt: 'test',
    );
    var settled = false;
    unawaited(turnFuture.then((_) => settled = true));

    await respondToLatestThreadStart(fake, threadId: 'thread-parent');
    fake.emitLine({
      'method': 'turn/started',
      'params': {
        'threadId': 'thread-parent',
        'turn': {'id': 'turn-parent'},
      },
    });
    fake.emitLine({
      'method': 'item/completed',
      'params': {
        'threadId': 'thread-child',
        'turnId': 'turn-child',
        'item': {'type': 'agentMessage', 'id': 'message-child', 'text': 'child review report', 'phase': 'final_answer'},
      },
    });
    fake.emitLine({
      'method': 'turn/completed',
      'params': {
        'threadId': 'thread-child',
        'turn': {
          'id': 'turn-child',
          'status': 'completed',
          'items': [
            {'type': 'agentMessage', 'id': 'message-child', 'text': 'child review report', 'phase': 'final_answer'},
          ],
        },
      },
    });
    fake.emitLine({
      'method': 'turn/completed',
      'params': {
        'threadId': 'thread-parent',
        'turn': {
          'id': 'turn-earlier',
          'status': 'completed',
          'items': [
            {'type': 'agentMessage', 'id': 'message-earlier', 'text': 'earlier result', 'phase': 'final_answer'},
          ],
        },
      },
    });
    await pumpEventLoop();

    expect(settled, isFalse, reason: 'a child thread must not settle the active parent turn');
    expect(
      events.whereType<DeltaEvent>().map((event) => event.text),
      isNot(anyOf(contains('child review report'), contains('earlier result'))),
    );

    fake.emitLine({
      'method': 'item/agentMessage/delta',
      'params': {
        'threadId': 'thread-parent',
        'turnId': 'turn-parent',
        'itemId': 'message-parent',
        'delta': 'parent result',
      },
    });
    fake.emitLine({
      'method': 'turn/completed',
      'params': {
        'threadId': 'thread-parent',
        'turn': {
          'id': 'turn-parent',
          'status': 'completed',
          'items': [
            {'type': 'agentMessage', 'id': 'message-parent', 'text': 'parent result', 'phase': 'final_answer'},
          ],
        },
        'usage': {'input_tokens': 10, 'output_tokens': 2},
      },
    });

    final result = await turnFuture;
    expect(result.finalText, 'parent result');
    expect(events.whereType<DeltaEvent>().map((event) => event.text), contains('parent result'));
  });
}
